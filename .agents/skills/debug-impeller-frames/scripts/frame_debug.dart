#!/usr/bin/env dart
// Backend-agnostic CLI for capturing, inspecting, and diffing Impeller frames.
//
// Owns CLI dispatch, host/xvfb environment plumbing, canonical Impeller frame
// JSON diffing, and adapter orchestration. Delegates RenderDoc-specific replay
// and capture calls to the thin Python FFI bridge (adapters/renderdoc_bridge.py).

import 'dart:convert';
import 'dart:io';

import 'adapters/android_adb.dart' as android_adb;

void main(List<String> args) async {
  try {
    final exitCodeValue = await _run(args);
    exit(exitCodeValue);
  } on _UsageException catch (e) {
    stderr.writeln('Error: ${e.message}');
    _printUsage();
    exit(2);
  } catch (e) {
    stderr.writeln('Error: $e');
    exit(1);
  }
}

class _UsageException implements Exception {
  _UsageException(this.message);
  final String message;
}

void _printUsage() {
  stderr.writeln('''
Usage: dart frame_debug.dart [--backend renderdoc] <command> [options]

Commands:
  check [--json-out <file>]
  capture --exe <path> [--workdir <dir>] [--args <str>] --output-prefix <path>
          [--count <n>] [--skip-frames <n>] [--timeout <sec>]
          [--no-swiftshader] [--env KEY=VALUE]... [--json-out <file>]
  capture-android --package <pkg> --output-dir <dir> [--serial <adb-serial>]
                  [--activity <component>] [--api vulkan|gles]
                  [--count <n>] [--skip-frames <n>] [--delay <sec>]
                  [--timeout <sec>] [--apk <renderdoc.apk>] [--json-out <file>]
  overview <capture> [--icd <json>] [--android-serial <serial>]
           [--remote-path <path>] [--json-out <file>]
  inspect <capture> --eid <id> [--disasm] [--icd <json>]
          [--android-serial <serial>] [--remote-path <path>] [--json-out <file>]
  pixel-history <capture> --x <x> --y <y> [--eid <id>] [--texture <id>]
                [--icd <json>] [--android-serial <serial>]
                [--remote-path <path>] [--json-out <file>]
  dump <capture> --out-dir <dir> [--eids <a,b>] [--all-passes] [--all-rts]
       [--icd <json>] [--android-serial <serial>] [--remote-path <path>]
       [--json-out <file>]
  diff <baseline> <candidate> [--icd <json>] [--android-serial <serial>]
       [--json-out <file>]
''');
}

class _ParsedArgs {
  final Map<String, String> options = {};
  final Map<String, List<String>> multiOptions = {};
  final Set<String> flags = {};
  final List<String> positionals = [];
}

_ParsedArgs _parseArgs(
  List<String> args, {
  Set<String> valueOptions = const {},
  Set<String> multiValueOptions = const {},
  Set<String> flagOptions = const {},
}) {
  final parsed = _ParsedArgs();
  var i = 0;
  while (i < args.length) {
    final arg = args[i];
    if (arg == '--') {
      parsed.positionals.addAll(args.sublist(i + 1));
      break;
    }
    if (arg.startsWith('--')) {
      final eqIdx = arg.indexOf('=');
      final name = eqIdx >= 0 ? arg.substring(2, eqIdx) : arg.substring(2);
      if (flagOptions.contains(name)) {
        parsed.flags.add(name);
        i++;
        continue;
      }
      if (valueOptions.contains(name) || multiValueOptions.contains(name)) {
        String value;
        if (eqIdx >= 0) {
          value = arg.substring(eqIdx + 1);
          i++;
        } else {
          if (i + 1 >= args.length) {
            throw _UsageException('Missing value for --$name');
          }
          value = args[i + 1];
          i += 2;
        }
        if (multiValueOptions.contains(name)) {
          parsed.multiOptions.putIfAbsent(name, () => []).add(value);
        } else {
          parsed.options[name] = value;
        }
        continue;
      }
      throw _UsageException('Unknown option: --$name');
    }
    parsed.positionals.add(arg);
    i++;
  }
  return parsed;
}

String _resolveBackend(String? explicitBackend, [String? path]) {
  if (explicitBackend != null && explicitBackend.isNotEmpty) {
    return explicitBackend;
  }
  if (path != null && path.toLowerCase().endsWith('.rdc')) {
    return 'renderdoc';
  }
  return 'renderdoc';
}

File _bridgeScript() {
  final scriptFile = File.fromUri(Platform.script).resolveSymbolicLinksSync();
  final scriptsDir = File(scriptFile).parent;
  return File('${scriptsDir.path}${Platform.pathSeparator}adapters${Platform.pathSeparator}renderdoc_bridge.py');
}

String? _which(String binary) {
  final pathEnv = Platform.environment['PATH'] ?? '';
  for (final dir in pathEnv.split(Platform.isWindows ? ';' : ':')) {
    if (dir.isEmpty) continue;
    final candidate = File('$dir${Platform.pathSeparator}$binary');
    if (candidate.existsSync()) {
      return candidate.path;
    }
  }
  return null;
}

Future<Map<String, dynamic>> _invokeRenderDocBridge(
  List<String> bridgeArgs, {
  String? icdPath,
}) async {
  final bridge = _bridgeScript();
  if (!bridge.existsSync()) {
    throw StateError('RenderDoc bridge script not found at ${bridge.path}');
  }

  final tmpDir = Directory.systemTemp.createTempSync('impeller_frame_debug_');
  final resultFile = File('${tmpDir.path}${Platform.pathSeparator}result.json');

  try {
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
    }

    final needsXvfb = Platform.isLinux &&
        (env['DISPLAY'] == null || env['DISPLAY']!.isEmpty) &&
        _which('xvfb-run') != null;

    final String exe;
    final List<String> procArgs;
    if (needsXvfb) {
      exe = 'xvfb-run';
      procArgs = [
        '-a',
        'python3',
        bridge.path,
        '--result-file',
        resultFile.path,
        ...bridgeArgs,
      ];
    } else {
      exe = 'python3';
      procArgs = [
        bridge.path,
        '--result-file',
        resultFile.path,
        ...bridgeArgs,
      ];
    }

    final proc = await Process.run(exe, procArgs, environment: env);
    if (proc.exitCode != 0) {
      final errOut = '${proc.stderr}\n${proc.stdout}'.trim();
      throw StateError(
        'RenderDoc bridge failed (exit ${proc.exitCode}):\n$errOut',
      );
    }

    if (!resultFile.existsSync()) {
      throw StateError(
        'RenderDoc bridge exited 0 but did not write ${resultFile.path}',
      );
    }
    final decoded = jsonDecode(resultFile.readAsStringSync());
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Expected JSON object from RenderDoc bridge');
    }
    return decoded;
  } finally {
    try {
      tmpDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

Future<Map<String, dynamic>> _invokeReplayBridge(
  List<String> bridgeArgs, {
  required String capturePath,
  String? icdPath,
  String? androidSerial,
  String? remotePath,
}) async {
  if (androidSerial == null || androidSerial.isEmpty) {
    return _invokeRenderDocBridge(bridgeArgs, icdPath: icdPath);
  }
  final serial = await android_adb.resolveSerial(androidSerial);
  final handle = await android_adb.prepareRemoteReplay(
    serial: serial,
    localCapturePath: capturePath,
    remotePathOverride: remotePath,
  );
  try {
    return await _invokeRenderDocBridge(
      [
        ...bridgeArgs,
        '--remote-url',
        handle.remoteUrl,
        '--remote-path',
        handle.remotePath,
      ],
      icdPath: icdPath,
    );
  } finally {
    await handle.close();
  }
}

Future<Map<String, dynamic>> _loadOrComputeOverview(
  String path,
  String? explicitBackend, {
  String? icdPath,
  String? androidSerial,
}) async {
  if (path.toLowerCase().endsWith('.json')) {
    final file = File(path);
    if (!file.existsSync()) {
      throw StateError('Overview JSON not found: $path');
    }
    return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  }
  final backend = _resolveBackend(explicitBackend, path);
  if (backend != 'renderdoc') {
    throw _UsageException('Unsupported backend: $backend');
  }
  return _invokeReplayBridge(
    ['overview', path],
    capturePath: path,
    icdPath: icdPath,
    androidSerial: androidSerial,
  );
}

Map<String, dynamic> diffOverviews(
  Map<String, dynamic> baseline,
  Map<String, dynamic> candidate,
) {
  final bSum = (baseline['summary'] as Map<String, dynamic>?) ?? {};
  final cSum = (candidate['summary'] as Map<String, dynamic>?) ?? {};

  const summaryKeys = [
    'render_pass_count',
    'draw_call_count',
    'clear_count',
    'copy_count',
    'resolve_count',
    'texture_count',
    'total_texture_bytes',
    'buffer_count',
    'total_buffer_bytes',
  ];

  final summaryDeltas = <String, dynamic>{};
  for (final key in summaryKeys) {
    final bv = (bSum[key] as num?)?.toInt() ?? 0;
    final cv = (cSum[key] as num?)?.toInt() ?? 0;
    summaryDeltas[key] = {'baseline': bv, 'candidate': cv, 'delta': cv - bv};
  }

  final bPasses = (baseline['render_passes'] as List<dynamic>?) ?? [];
  final cPasses = (candidate['render_passes'] as List<dynamic>?) ?? [];

  final bPassCounts = <String, int>{};
  final bDrawCounts = <String, int>{};
  final bEntityDraws = <String, int>{};
  for (final raw in bPasses) {
    final p = raw as Map<String, dynamic>;
    final label = p['label'] as String? ?? '';
    bPassCounts[label] = (bPassCounts[label] ?? 0) + 1;
    bDrawCounts[label] =
        (bDrawCounts[label] ?? 0) + ((p['draw_count'] as num?)?.toInt() ?? 0);
    for (final rawDraw in (p['draws'] as List<dynamic>?) ?? const []) {
      final d = rawDraw as Map<String, dynamic>;
      final markers = (d['markers'] as List<dynamic>?) ?? const [];
      final key = markers.isNotEmpty
          ? markers.last.toString()
          : (d['name'] as String? ?? '');
      bEntityDraws[key] = (bEntityDraws[key] ?? 0) + 1;
    }
  }

  final cPassCounts = <String, int>{};
  final cDrawCounts = <String, int>{};
  final cEntityDraws = <String, int>{};
  for (final raw in cPasses) {
    final p = raw as Map<String, dynamic>;
    final label = p['label'] as String? ?? '';
    cPassCounts[label] = (cPassCounts[label] ?? 0) + 1;
    cDrawCounts[label] =
        (cDrawCounts[label] ?? 0) + ((p['draw_count'] as num?)?.toInt() ?? 0);
    for (final rawDraw in (p['draws'] as List<dynamic>?) ?? const []) {
      final d = rawDraw as Map<String, dynamic>;
      final markers = (d['markers'] as List<dynamic>?) ?? const [];
      final key = markers.isNotEmpty
          ? markers.last.toString()
          : (d['name'] as String? ?? '');
      cEntityDraws[key] = (cEntityDraws[key] ?? 0) + 1;
    }
  }

  final allLabels = {...bPassCounts.keys, ...cPassCounts.keys}.toList()..sort();
  final passLabelDeltas = <Map<String, dynamic>>[];
  final drawDeltasByPass = <Map<String, dynamic>>[];
  for (final label in allLabels) {
    final bc = bPassCounts[label] ?? 0;
    final cc = cPassCounts[label] ?? 0;
    if (bc != cc) {
      passLabelDeltas.add({
        'label': label,
        'baseline_count': bc,
        'candidate_count': cc,
        'delta': cc - bc,
      });
    }
    final bd = bDrawCounts[label] ?? 0;
    final cd = cDrawCounts[label] ?? 0;
    if (bd != cd) {
      drawDeltasByPass.add({
        'label': label,
        'baseline_draws': bd,
        'candidate_draws': cd,
        'delta': cd - bd,
      });
    }
  }

  final allEntityLabels = {...bEntityDraws.keys, ...cEntityDraws.keys}.toList()
    ..sort();
  final drawDeltasByMarker = <Map<String, dynamic>>[];
  for (final marker in allEntityLabels) {
    final bd = bEntityDraws[marker] ?? 0;
    final cd = cEntityDraws[marker] ?? 0;
    if (bd != cd) {
      drawDeltasByMarker.add({
        'marker': marker,
        'baseline_draws': bd,
        'candidate_draws': cd,
        'delta': cd - bd,
      });
    }
  }

  final unnamedBufferRe = RegExp(r'^Buffer \d+$');

  String _normalizeResourceName(String field, String name) {
    if (field == 'buffers' && unnamedBufferRe.hasMatch(name)) {
      return '<unnamed buffer>';
    }
    return name;
  }

  List<Map<String, dynamic>> _diffResources(String field) {
    final bMap = <String, int>{};
    for (final raw in (baseline[field] as List<dynamic>?) ?? []) {
      final r = raw as Map<String, dynamic>;
      final name = _normalizeResourceName(field, r['name'] as String? ?? '');
      bMap[name] = (bMap[name] ?? 0) + ((r['byte_size'] as num?)?.toInt() ?? 0);
    }
    final cMap = <String, int>{};
    for (final raw in (candidate[field] as List<dynamic>?) ?? []) {
      final r = raw as Map<String, dynamic>;
      final name = _normalizeResourceName(field, r['name'] as String? ?? '');
      cMap[name] = (cMap[name] ?? 0) + ((r['byte_size'] as num?)?.toInt() ?? 0);
    }
    final allNames = {...bMap.keys, ...cMap.keys}.toList()..sort();
    final deltas = <Map<String, dynamic>>[];
    for (final name in allNames) {
      final bb = bMap[name] ?? 0;
      final cb = cMap[name] ?? 0;
      if (bb != cb) {
        deltas.add({
          'name': name,
          'baseline_bytes': bb,
          'candidate_bytes': cb,
          'delta': cb - bb,
        });
      }
    }
    return deltas;
  }

  return {
    'schema_version': 1,
    'baseline': baseline['capture_path'],
    'candidate': candidate['capture_path'],
    'summary_deltas': summaryDeltas,
    'pass_label_deltas': passLabelDeltas,
    'draw_deltas_by_pass': drawDeltasByPass,
    'draw_deltas_by_marker': drawDeltasByMarker,
    'texture_deltas': _diffResources('textures'),
    'buffer_deltas': _diffResources('buffers'),
  };
}

void _emitJson(Map<String, dynamic> data, String? jsonOut) {
  final text = const JsonEncoder.withIndent('  ').convert(data);
  if (jsonOut != null && jsonOut.isNotEmpty) {
    final outFile = File(jsonOut);
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync('$text\n');
  }
  stdout.writeln(text);
}

Future<int> _run(List<String> rawArgs) async {
  if (rawArgs.isEmpty || rawArgs.contains('--help') || rawArgs.contains('-h')) {
    _printUsage();
    return 0;
  }

  String? explicitBackend;
  var idx = 0;
  while (idx < rawArgs.length && rawArgs[idx].startsWith('--')) {
    if (rawArgs[idx] == '--backend') {
      if (idx + 1 >= rawArgs.length) {
        throw _UsageException('Missing value for --backend');
      }
      explicitBackend = rawArgs[idx + 1];
      idx += 2;
    } else if (rawArgs[idx].startsWith('--backend=')) {
      explicitBackend = rawArgs[idx].substring('--backend='.length);
      idx++;
    } else {
      break;
    }
  }

  if (idx >= rawArgs.length) {
    throw _UsageException('Missing command');
  }
  final command = rawArgs[idx];
  final cmdArgs = rawArgs.sublist(idx + 1);

  switch (command) {
    case 'check':
      final parsed = _parseArgs(cmdArgs, valueOptions: {'json-out'});
      final backend = _resolveBackend(explicitBackend);
      if (backend != 'renderdoc') {
        throw _UsageException('Unsupported backend: $backend');
      }
      final res = await _invokeRenderDocBridge(['check']);
      _emitJson(res, parsed.options['json-out']);
      return (res['ok'] == true) ? 0 : 1;

    case 'capture':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'exe',
          'workdir',
          'args',
          'output-prefix',
          'count',
          'skip-frames',
          'timeout',
          'json-out',
        },
        multiValueOptions: {'env'},
        flagOptions: {'no-swiftshader'},
      );
      final exe = parsed.options['exe'];
      final outPrefix = parsed.options['output-prefix'];
      if (exe == null || outPrefix == null) {
        throw _UsageException('capture requires --exe and --output-prefix');
      }
      final bridgeArgs = <String>[
        'capture',
        '--exe',
        exe,
        '--output-prefix',
        outPrefix,
      ];
      if (parsed.options.containsKey('workdir')) {
        bridgeArgs.addAll(['--workdir', parsed.options['workdir']!]);
      }
      if (parsed.options.containsKey('args')) {
        bridgeArgs.addAll(['--args', parsed.options['args']!]);
      }
      if (parsed.options.containsKey('count')) {
        bridgeArgs.addAll(['--count', parsed.options['count']!]);
      }
      if (parsed.options.containsKey('skip-frames')) {
        bridgeArgs.addAll(['--skip-frames', parsed.options['skip-frames']!]);
      }
      if (parsed.options.containsKey('timeout')) {
        bridgeArgs.addAll(['--timeout', parsed.options['timeout']!]);
      }
      if (parsed.flags.contains('no-swiftshader')) {
        bridgeArgs.add('--no-swiftshader');
      }
      for (final envItem in parsed.multiOptions['env'] ?? const <String>[]) {
        bridgeArgs.addAll(['--env', envItem]);
      }
      final res = await _invokeRenderDocBridge(bridgeArgs);
      _emitJson(res, parsed.options['json-out']);
      return 0;

    case 'capture-android':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'serial',
          'package',
          'activity',
          'api',
          'output-dir',
          'count',
          'skip-frames',
          'delay',
          'timeout',
          'apk',
          'json-out',
        },
        flagOptions: {'keep-layers'},
      );
      final packageName = parsed.options['package'];
      final outDir = parsed.options['output-dir'];
      if (packageName == null || outDir == null) {
        throw _UsageException(
          'capture-android requires --package and --output-dir',
        );
      }
      final api = (parsed.options['api'] ?? 'vulkan').toLowerCase();
      if (api != 'vulkan' && api != 'gles') {
        throw _UsageException('--api must be vulkan or gles');
      }
      final serial = await android_adb.resolveSerial(parsed.options['serial']);
      final rdPackage = await android_adb.ensureRenderDocInstalled(
        serial,
        explicitApkPath: parsed.options['apk'],
      );
      final activity = parsed.options['activity'] ??
          await android_adb.resolveLaunchActivity(serial, packageName);
      final delaySec = double.tryParse(parsed.options['delay'] ?? '3.0') ?? 3.0;
      final localPort = await android_adb.findFreeLocalPort();

      await android_adb.configureGpuDebugLayers(
        serial: serial,
        packageName: packageName,
        rdPackage: rdPackage,
        api: api,
      );
      var forwardCreated = false;
      try {
        await android_adb.runAdb(serial, ['shell', 'am', 'force-stop', packageName]);
        await android_adb.runAdb(serial, ['shell', 'am', 'start', '-W', '-n', activity]);
        if (delaySec > 0) {
          await Future<void>.delayed(
            Duration(milliseconds: (delaySec * 1000).round()),
          );
        }

        final targetSocket = await android_adb.findTargetControlSocket(serial);
        await android_adb.runAdb(
          serial,
          ['forward', 'tcp:$localPort', 'localabstract:$targetSocket'],
        );
        forwardCreated = true;

        final bridgeArgs = <String>[
          'capture-socket',
          '--host',
          '127.0.0.1',
          '--port',
          '$localPort',
          if (parsed.options.containsKey('count')) ...[
            '--count',
            parsed.options['count']!,
          ],
          if (parsed.options.containsKey('skip-frames')) ...[
            '--skip-frames',
            parsed.options['skip-frames']!,
          ],
          if (parsed.options.containsKey('timeout')) ...[
            '--timeout',
            parsed.options['timeout']!,
          ],
        ];
        final rawRes = await _invokeRenderDocBridge(bridgeArgs);

        final outDirObj = Directory(outDir)..createSync(recursive: true);
        final capturesOut = <Map<String, dynamic>>[];
        for (final rawCap in (rawRes['captures'] as List<dynamic>?) ?? const []) {
          final cap = rawCap as Map<String, dynamic>;
          final remotePath = cap['remote_path'] as String;
          final frameNum = cap['frame_number'];
          final baseName = remotePath.split('/').last;
          final localPath =
              '${outDirObj.absolute.path}${Platform.pathSeparator}$baseName';
          await android_adb.runAdb(serial, ['pull', remotePath, localPath]);
          capturesOut.add({
            'frame_number': frameNum,
            'remote_path': remotePath,
            'path': localPath,
          });
        }

        final res = <String, dynamic>{
          'backend': 'renderdoc',
          'platform': 'android',
          'serial': serial,
          'package': packageName,
          'activity': activity,
          'api': api,
          'apis': rawRes['apis'],
          'captures': capturesOut,
        };
        _emitJson(res, parsed.options['json-out']);
        return 0;
      } finally {
        if (forwardCreated) {
          await android_adb.runAdb(
            serial,
            ['forward', '--remove', 'tcp:$localPort'],
            allowFailure: true,
          );
        }
        if (!parsed.flags.contains('keep-layers')) {
          await android_adb.clearGpuDebugLayers(serial);
        }
      }

    case 'overview':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {'icd', 'android-serial', 'remote-path', 'json-out'},
      );
      if (parsed.positionals.length != 1) {
        throw _UsageException('overview requires <capture>');
      }
      final res = await _invokeReplayBridge(
        ['overview', parsed.positionals[0]],
        capturePath: parsed.positionals[0],
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        remotePath: parsed.options['remote-path'],
      );
      _emitJson(res, parsed.options['json-out']);
      return 0;

    case 'inspect':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'eid',
          'icd',
          'android-serial',
          'remote-path',
          'json-out',
        },
        flagOptions: {'disasm'},
      );
      if (parsed.positionals.length != 1 || !parsed.options.containsKey('eid')) {
        throw _UsageException('inspect requires <capture> and --eid <id>');
      }
      final bridgeArgs = <String>[
        'inspect',
        parsed.positionals[0],
        '--eid',
        parsed.options['eid']!,
      ];
      if (parsed.flags.contains('disasm')) {
        bridgeArgs.add('--disasm');
      }
      final res = await _invokeReplayBridge(
        bridgeArgs,
        capturePath: parsed.positionals[0],
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        remotePath: parsed.options['remote-path'],
      );
      _emitJson(res, parsed.options['json-out']);
      return 0;

    case 'pixel-history':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'x',
          'y',
          'eid',
          'texture',
          'icd',
          'android-serial',
          'remote-path',
          'json-out',
        },
      );
      if (parsed.positionals.length != 1 ||
          !parsed.options.containsKey('x') ||
          !parsed.options.containsKey('y')) {
        throw _UsageException(
          'pixel-history requires <capture>, --x <x>, and --y <y>',
        );
      }
      final bridgeArgs = <String>[
        'pixel-history',
        parsed.positionals[0],
        '--x',
        parsed.options['x']!,
        '--y',
        parsed.options['y']!,
      ];
      if (parsed.options.containsKey('eid')) {
        bridgeArgs.addAll(['--eid', parsed.options['eid']!]);
      }
      if (parsed.options.containsKey('texture')) {
        bridgeArgs.addAll(['--texture', parsed.options['texture']!]);
      }
      final res = await _invokeReplayBridge(
        bridgeArgs,
        capturePath: parsed.positionals[0],
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        remotePath: parsed.options['remote-path'],
      );
      _emitJson(res, parsed.options['json-out']);
      return 0;

    case 'dump':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'out-dir',
          'eids',
          'icd',
          'android-serial',
          'remote-path',
          'json-out',
        },
        flagOptions: {'all-passes', 'all-rts'},
      );
      if (parsed.positionals.length != 1 ||
          !parsed.options.containsKey('out-dir')) {
        throw _UsageException('dump requires <capture> and --out-dir <dir>');
      }
      final bridgeArgs = <String>[
        'dump',
        parsed.positionals[0],
        '--out-dir',
        parsed.options['out-dir']!,
      ];
      if (parsed.options.containsKey('eids')) {
        bridgeArgs.addAll(['--eids', parsed.options['eids']!]);
      }
      if (parsed.flags.contains('all-passes')) {
        bridgeArgs.add('--all-passes');
      }
      if (parsed.flags.contains('all-rts')) {
        bridgeArgs.add('--all-rts');
      }
      final res = await _invokeReplayBridge(
        bridgeArgs,
        capturePath: parsed.positionals[0],
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        remotePath: parsed.options['remote-path'],
      );
      _emitJson(res, parsed.options['json-out']);
      return 0;

    case 'diff':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {'icd', 'android-serial', 'json-out'},
      );
      if (parsed.positionals.length != 2) {
        throw _UsageException('diff requires <baseline> and <candidate>');
      }
      final baseOv = await _loadOrComputeOverview(
        parsed.positionals[0],
        explicitBackend,
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
      );
      final candOv = await _loadOrComputeOverview(
        parsed.positionals[1],
        explicitBackend,
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
      );
      final diff = diffOverviews(baseOv, candOv);
      _emitJson(diff, parsed.options['json-out']);
      return 0;

    default:
      throw _UsageException('Unknown command: $command');
  }
}
