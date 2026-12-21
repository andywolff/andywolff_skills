#!/usr/bin/env dart
// Stateful stdio MCP server for interactive Flutter Impeller frame debugging.
//
// Keeps a single warm RenderDoc bridge daemon alive so repeated overview,
// inspect, pixel-history, dump, and diff queries execute without reloading
// the capture or reinitializing Vulkan/Android remote replay.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'adapters/android_adb.dart' as android_adb;
import 'frame_diff.dart';

const _protocolVersion = '2024-11-05';
const _serverName = 'debug-impeller-frames';
const _serverVersion = '0.1.0';

String? _which(String binary) {
  final pathEnv = Platform.environment['PATH'] ?? '';
  for (final dir in pathEnv.split(Platform.isWindows ? ';' : ':')) {
    if (dir.isEmpty) continue;
    final candidate = File('$dir${Platform.pathSeparator}$binary');
    if (candidate.existsSync()) return candidate.path;
  }
  return null;
}

File _bridgeScript() {
  final scriptFile = File.fromUri(Platform.script).resolveSymbolicLinksSync();
  final scriptsDir = File(scriptFile).parent;
  return File(
    '${scriptsDir.path}${Platform.pathSeparator}adapters'
    '${Platform.pathSeparator}renderdoc_bridge.py',
  );
}

class _BridgeDaemon {
  Process? _proc;
  String? _icdPath;
  int _nextReqId = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final Map<String, android_adb.AndroidRemoteReplayHandle> _androidHandles = {};

  Future<void> _ensureStarted({String? icdPath}) async {
    if (_proc != null) {
      if (icdPath != null && icdPath.isNotEmpty && _icdPath != icdPath) {
        // Restart daemon only if caller explicitly switches Vulkan ICD and no sessions are open.
        if (_androidHandles.isEmpty) {
          await shutdown();
        }
      } else {
        return;
      }
    }

    final bridge = _bridgeScript();
    if (!bridge.existsSync()) {
      throw StateError('RenderDoc bridge script not found at ${bridge.path}');
    }

    final env = Map<String, String>.from(Platform.environment);
    final rdDir = env['RENDERDOC_PYTHON_DIR'] ??
        '${env['HOME'] ?? ''}${Platform.pathSeparator}.renderdoc_python';
    if (Directory(rdDir).existsSync()) {
      final existingPyPath = env['PYTHONPATH'] ?? '';
      env['PYTHONPATH'] =
          existingPyPath.isEmpty ? rdDir : '$rdDir:$existingPyPath';
    }
    if (icdPath != null && icdPath.isNotEmpty) {
      env['VK_ICD_FILENAMES'] = File(icdPath).absolute.path;
      _icdPath = icdPath;
    }

    final needsXvfb = Platform.isLinux &&
        (env['DISPLAY'] == null || env['DISPLAY']!.isEmpty) &&
        _which('xvfb-run') != null;

    final String exe;
    final List<String> args;
    if (needsXvfb) {
      exe = 'xvfb-run';
      args = ['-a', 'python3', '-u', bridge.path, '--daemon'];
    } else {
      exe = 'python3';
      args = ['-u', bridge.path, '--daemon'];
    }

    final proc = await Process.start(exe, args, environment: env);
    _proc = proc;

    proc.stderr.transform(utf8.decoder).listen((chunk) {
      stderr.write('[renderdoc-daemon] $chunk');
    });

    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim().isEmpty) return;
      try {
        final msg = jsonDecode(line) as Map<String, dynamic>;
        final id = msg['id'] as int?;
        if (id != null && _pending.containsKey(id)) {
          final completer = _pending.remove(id)!;
          if (msg['ok'] == true) {
            completer.complete(
              (msg['result'] as Map<String, dynamic>?) ?? <String, dynamic>{},
            );
          } else {
            completer.completeError(
              StateError(msg['error']?.toString() ?? 'Unknown daemon error'),
            );
          }
        }
      } catch (e) {
        stderr.writeln('[renderdoc-daemon] Unparseable stdout line: $line ($e)');
      }
    }, onDone: () {
      for (final c in _pending.values) {
        if (!c.isCompleted) {
          c.completeError(StateError('RenderDoc daemon exited unexpectedly'));
        }
      }
      _pending.clear();
      _proc = null;
    });
  }

  Future<Map<String, dynamic>> call(
    String op,
    Map<String, dynamic> params, {
    String? icdPath,
  }) async {
    await _ensureStarted(icdPath: icdPath);
    final proc = _proc!;
    final id = _nextReqId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    proc.stdin.writeln(jsonEncode({'id': id, 'op': op, 'params': params}));
    await proc.stdin.flush();
    return completer.future;
  }

  Future<Map<String, dynamic>> openCapture(Map<String, dynamic> args) async {
    final capturePath = args['capture_path'] as String?;
    if (capturePath == null || capturePath.isEmpty) {
      throw ArgumentError('capture_path is required');
    }
    final icdPath = args['icd_path'] as String?;
    final androidSerial = args['android_serial'] as String?;
    final remotePathOverride = args['remote_path'] as String?;

    android_adb.AndroidRemoteReplayHandle? handle;
    if (androidSerial != null && androidSerial.isNotEmpty) {
      final serial = await android_adb.resolveSerial(androidSerial);
      handle = await android_adb.prepareRemoteReplay(
        serial: serial,
        localCapturePath: capturePath,
        remotePathOverride: remotePathOverride,
      );
    }

    try {
      final res = await call(
        'open',
        {
          'capture_path': capturePath,
          if (handle != null) 'remote_url': handle.remoteUrl,
          if (handle != null) 'remote_path': handle.remotePath,
        },
        icdPath: icdPath,
      );
      if (handle != null) {
        final sid = res['session_id'] as String;
        _androidHandles[sid] = handle;
      }
      return res;
    } catch (_) {
      await handle?.close();
      rethrow;
    }
  }

  Future<Map<String, dynamic>> closeCapture(String sessionId) async {
    try {
      return await call('close', {'session_id': sessionId});
    } finally {
      final handle = _androidHandles.remove(sessionId);
      await handle?.close();
    }
  }

  Future<void> shutdown() async {
    final handles = _androidHandles.values.toList();
    _androidHandles.clear();
    for (final h in handles) {
      await h.close();
    }
    final proc = _proc;
    if (proc != null) {
      try {
        await call('shutdown', {}).timeout(const Duration(seconds: 3));
      } catch (_) {}
      proc.kill();
      _proc = null;
    }
  }
}

final List<Map<String, dynamic>> _tools = [
  {
    'name': 'check_environment',
    'description': 'Verify RenderDoc Python module, xvfb-run, and adb availability.',
    'inputSchema': {'type': 'object', 'properties': <String, dynamic>{}},
  },
  {
    'name': 'open_capture',
    'description':
        'Open a RenderDoc .rdc capture and keep its replay controller warm for fast follow-up queries. Returns session_id and frame summary.',
    'inputSchema': {
      'type': 'object',
      'required': ['capture_path'],
      'properties': {
        'capture_path': {'type': 'string', 'description': 'Path to local .rdc file.'},
        'icd_path': {
          'type': 'string',
          'description': 'Optional Vulkan ICD JSON path (e.g. vk_swiftshader_icd.json).',
        },
        'android_serial': {
          'type': 'string',
          'description': 'Optional ADB serial for remote replay on an attached Android GPU.',
        },
        'remote_path': {
          'type': 'string',
          'description': 'Optional device-side .rdc path when using android_serial.',
        },
      },
    },
  },
  {
    'name': 'close_capture',
    'description': 'Close a warm capture session and release any Android ADB port forward.',
    'inputSchema': {
      'type': 'object',
      'required': ['session_id'],
      'properties': {
        'session_id': {'type': 'string'},
      },
    },
  },
  {
    'name': 'list_sessions',
    'description': 'List currently open warm capture sessions.',
    'inputSchema': {'type': 'object', 'properties': <String, dynamic>{}},
  },
  {
    'name': 'get_overview',
    'description':
        'Return the canonical schema_version 1 Impeller frame overview (passes, draws, textures, buffers) for an open session.',
    'inputSchema': {
      'type': 'object',
      'required': ['session_id'],
      'properties': {
        'session_id': {'type': 'string'},
      },
    },
  },
  {
    'name': 'inspect_event',
    'description':
        'Inspect viewport, scissor, depth/stencil, color blend state, shader uniforms, and optional disassembly at an Event ID.',
    'inputSchema': {
      'type': 'object',
      'required': ['session_id', 'eid'],
      'properties': {
        'session_id': {'type': 'string'},
        'eid': {'type': 'integer'},
        'include_disasm': {'type': 'boolean'},
      },
    },
  },
  {
    'name': 'pixel_history',
    'description':
        'Trace every draw call affecting pixel (x, y) in an open session, including depth/stencil/scissor rejection reasons.',
    'inputSchema': {
      'type': 'object',
      'required': ['session_id', 'x', 'y'],
      'properties': {
        'session_id': {'type': 'string'},
        'x': {'type': 'integer'},
        'y': {'type': 'integer'},
        'eid': {'type': 'integer'},
        'texture_id': {'type': 'string'},
      },
    },
  },
  {
    'name': 'dump_attachments',
    'description': 'Export color attachments from an open session to PNG files.',
    'inputSchema': {
      'type': 'object',
      'required': ['session_id', 'output_dir'],
      'properties': {
        'session_id': {'type': 'string'},
        'output_dir': {'type': 'string'},
        'eids': {
          'type': 'array',
          'items': {'type': 'integer'},
        },
        'all_passes': {'type': 'boolean'},
        'all_rts': {'type': 'boolean'},
      },
    },
  },
  {
    'name': 'diff_captures',
    'description':
        'Diff two open warm capture sessions using the canonical schema_version 1 Impeller diff engine.',
    'inputSchema': {
      'type': 'object',
      'required': ['baseline_session_id', 'candidate_session_id'],
      'properties': {
        'baseline_session_id': {'type': 'string'},
        'candidate_session_id': {'type': 'string'},
      },
    },
  },
];

void _writeRpc(Map<String, dynamic> msg) {
  stdout.writeln(jsonEncode(msg));
}

Future<void> _handleMessage(
  _BridgeDaemon daemon,
  Map<String, dynamic> msg,
) async {
  final id = msg['id'];
  final method = msg['method'] as String?;
  final params = (msg['params'] as Map<String, dynamic>?) ?? <String, dynamic>{};

  if (method == null) return;

  // Notifications have no id and expect no reply.
  if (id == null) {
    return;
  }

  try {
    switch (method) {
      case 'initialize':
        _writeRpc({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'protocolVersion': _protocolVersion,
            'capabilities': {'tools': <String, dynamic>{}},
            'serverInfo': {'name': _serverName, 'version': _serverVersion},
          },
        });
        return;

      case 'ping':
        _writeRpc({'jsonrpc': '2.0', 'id': id, 'result': <String, dynamic>{}});
        return;

      case 'tools/list':
        _writeRpc({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'tools': _tools},
        });
        return;

      case 'tools/call':
        final toolName = params['name'] as String?;
        final toolArgs =
            (params['arguments'] as Map<String, dynamic>?) ?? <String, dynamic>{};
        final Map<String, dynamic> result;
        switch (toolName) {
          case 'check_environment':
            result = await daemon.call('check', {});
          case 'open_capture':
            result = await daemon.openCapture(toolArgs);
          case 'close_capture':
            result = await daemon.closeCapture(toolArgs['session_id'] as String);
          case 'list_sessions':
            result = await daemon.call('list', {});
          case 'get_overview':
            result = await daemon.call(
              'overview',
              {'session_id': toolArgs['session_id']},
            );
          case 'inspect_event':
            result = await daemon.call('inspect', {
              'session_id': toolArgs['session_id'],
              'eid': toolArgs['eid'],
              'include_disasm': toolArgs['include_disasm'] ?? false,
            });
          case 'pixel_history':
            result = await daemon.call('pixel_history', {
              'session_id': toolArgs['session_id'],
              'x': toolArgs['x'],
              'y': toolArgs['y'],
              if (toolArgs['eid'] != null) 'eid': toolArgs['eid'],
              if (toolArgs['texture_id'] != null)
                'texture_id': toolArgs['texture_id'],
            });
          case 'dump_attachments':
            result = await daemon.call('dump', {
              'session_id': toolArgs['session_id'],
              'output_dir': toolArgs['output_dir'],
              if (toolArgs['eids'] != null) 'eids': toolArgs['eids'],
              'all_passes': toolArgs['all_passes'] ?? false,
              'all_rts': toolArgs['all_rts'] ?? false,
            });
          case 'diff_captures':
            final baseOv = await daemon.call(
              'overview',
              {'session_id': toolArgs['baseline_session_id']},
            );
            final candOv = await daemon.call(
              'overview',
              {'session_id': toolArgs['candidate_session_id']},
            );
            result = diffOverviews(baseOv, candOv);
          default:
            _writeRpc({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': -32601, 'message': 'Unknown tool: $toolName'},
            });
            return;
        }
        _writeRpc({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'content': [
              {
                'type': 'text',
                'text': const JsonEncoder.withIndent('  ').convert(result),
              },
            ],
            'isError': false,
          },
        });
        return;

      default:
        _writeRpc({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32601, 'message': 'Method not found: $method'},
        });
    }
  } catch (e) {
    if (method == 'tools/call') {
      _writeRpc({
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'content': [
            {'type': 'text', 'text': 'Error: $e'},
          ],
          'isError': true,
        },
      });
    } else {
      _writeRpc({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': -32603, 'message': '$e'},
      });
    }
  }
}

Future<void> main() async {
  final daemon = _BridgeDaemon();
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.trim().isEmpty) continue;
      Map<String, dynamic> msg;
      try {
        msg = jsonDecode(line) as Map<String, dynamic>;
      } catch (e) {
        _writeRpc({
          'jsonrpc': '2.0',
          'id': null,
          'error': {'code': -32700, 'message': 'Parse error: $e'},
        });
        continue;
      }
      await _handleMessage(daemon, msg);
    }
  } finally {
    await daemon.shutdown();
  }
}
