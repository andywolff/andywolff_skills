#!/usr/bin/env dart
// Backend-agnostic CLI for capturing, inspecting, and diffing Impeller frames.
//
// Owns CLI dispatch, host/xvfb environment plumbing, canonical Impeller frame
// JSON diffing, and adapter orchestration. Delegates RenderDoc replay/capture
// calls to adapters/renderdoc_bridge.py (Linux/Android) and macOS Metal
// `.gputrace` calls to adapters/metal_gpudebug.dart (`gpudebug`/`gpucapture`).

import 'dart:convert';
import 'dart:io';

import 'adapters/android_adb.dart' as android_adb;
import 'adapters/metal_gpudebug.dart' as metal_gpudebug;
import 'frame_diff.dart';
import 'html_report.dart' as html_report;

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
Usage: dart frame_debug.dart [--backend renderdoc|metal] <command> [options]

Commands:
  check [--backend renderdoc|metal] [--json-out <file>]
  capture --exe <path> [--workdir <dir>] [--args <str>] --output-prefix <path>
          [--backend renderdoc|metal] [--count <n>] [--skip-frames <n>]
          [--timeout <sec>] [--no-swiftshader] [--env KEY=VALUE]...
          [--json-out <file>]
  capture-android --package <pkg> --output-dir <dir> [--serial <adb-serial>]
                  [--activity <component>] [--api vulkan|gles]
                  [--count <n>] [--skip-frames <n>] [--delay <sec>]
                  [--timeout <sec>] [--apk <renderdoc.apk>] [--json-out <file>]
  overview <capture> [--backend renderdoc|metal] [--icd <json>]
           [--android-serial <serial>] [--remote-path <path>]
           [--device <id>] [--dump-dir <dir>] [--json-out <file>]
           [--html-out <file.html>] [--link-images] [--title <text>]
  inspect <capture> --eid <id> [--disasm] [--backend renderdoc|metal]
          [--icd <json>] [--android-serial <serial>] [--remote-path <path>]
          [--device <id>] [--json-out <file>]
  pixel-history <capture> --x <x> --y <y> [--eid <id>] [--texture <id>]
                [--image <png>] [--backend renderdoc|metal] [--icd <json>]
                [--android-serial <serial>] [--remote-path <path>]
                [--json-out <file>] [--html-out <file.html>] [--link-images]
                [--title <text>]
  dump <capture> --out-dir <dir> [--eids <a,b>] [--all-passes] [--all-rts]
       [--backend renderdoc|metal] [--icd <json>] [--android-serial <serial>]
       [--remote-path <path>] [--device <id>] [--json-out <file>]
       [--html-out <file.html>] [--link-images] [--title <text>]
  diff <baseline> <candidate> [--backend renderdoc|metal] [--icd <json>]
       [--android-serial <serial>] [--device <id>] [--baseline-dump <dir>]
       [--candidate-dump <dir>] [--heatmap-dir <dir>] [--json-out <file>]
       [--html-out <file.html>] [--link-images] [--title <text>]
  report <input.json> --html-out <file.html> [--dump-dir <dir>]
         [--dump-json <file>] [--baseline-dump <dir>] [--candidate-dump <dir>]
         [--heatmap-dir <dir>] [--image <png>] [--link-images] [--title <text>]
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
    final normalized = explicitBackend.toLowerCase();
    if (normalized != 'renderdoc' && normalized != 'metal') {
      throw _UsageException('Unsupported backend: $explicitBackend');
    }
    return normalized;
  }
  if (path != null && path.isNotEmpty) {
    var trimmed = path;
    while (trimmed.length > 1 &&
        (trimmed.endsWith('/') || trimmed.endsWith('\\'))) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final lower = trimmed.toLowerCase();
    if (lower.endsWith('.gputrace')) {
      return 'metal';
    }
    if (lower.endsWith('.rdc')) {
      return 'renderdoc';
    }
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
  String? device,
}) async {
  if (path.toLowerCase().endsWith('.json')) {
    final file = File(path);
    if (!file.existsSync()) {
      throw StateError('Overview JSON not found: $path');
    }
    return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  }
  final backend = _resolveBackend(explicitBackend, path);
  if (backend == 'metal') {
    return metal_gpudebug.overviewMetal(path, device: device);
  }
  return _invokeReplayBridge(
    ['overview', path],
    capturePath: path,
    icdPath: icdPath,
    androidSerial: androidSerial,
  );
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

void _writeHtmlOut(String? htmlOut, String htmlContent) {
  if (htmlOut == null || htmlOut.isEmpty) return;
  final outFile = File(htmlOut);
  outFile.parent.createSync(recursive: true);
  outFile.writeAsStringSync(htmlContent);
}

Map<String, dynamic> _readJsonMap(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    throw StateError('JSON file not found: $path');
  }
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map<String, dynamic>) {
    throw StateError('Expected JSON object in $path');
  }
  return decoded;
}

void _requireDirIfPresent(String? dirPath, String flagName) {
  if (dirPath == null || dirPath.isEmpty) return;
  if (!Directory(dirPath).existsSync()) {
    throw StateError('$flagName directory not found: $dirPath');
  }
}

void _requireFileIfPresent(String? filePath, String flagName) {
  if (filePath == null || filePath.isEmpty) return;
  if (!File(filePath).existsSync()) {
    throw StateError('$flagName file not found: $filePath');
  }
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
      final parsed = _parseArgs(cmdArgs, valueOptions: {'backend', 'json-out'});
      final backend = _resolveBackend(
        parsed.options['backend'] ?? explicitBackend,
      );
      final res = backend == 'metal'
          ? await metal_gpudebug.checkMetal()
          : await _invokeRenderDocBridge(['check']);
      _emitJson(res, parsed.options['json-out']);
      return (res['ok'] == true) ? 0 : 1;

    case 'capture':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'backend',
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
      final backend = _resolveBackend(
        parsed.options['backend'] ?? explicitBackend,
        outPrefix,
      );
      if (backend == 'metal') {
        int parseIntOpt(String name, int defaultVal, {int min = 0}) {
          final raw = parsed.options[name];
          if (raw == null) return defaultVal;
          final val = int.tryParse(raw);
          if (val == null || val < min) {
            throw _UsageException('--$name must be an integer >= $min');
          }
          return val;
        }

        final res = await metal_gpudebug.captureMetal(
          exe: exe,
          outputPrefix: outPrefix,
          workdir: parsed.options['workdir'],
          argsString: parsed.options['args'],
          count: parseIntOpt('count', 1, min: 1),
          skipFrames: parseIntOpt('skip-frames', 1, min: 0),
          timeoutSec: parseIntOpt('timeout', 30, min: 1),
          extraEnv: parsed.multiOptions['env'] ?? const <String>[],
        );
        _emitJson(res, parsed.options['json-out']);
        return 0;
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
        valueOptions: {
          'backend',
          'icd',
          'android-serial',
          'remote-path',
          'device',
          'dump-dir',
          'json-out',
          'html-out',
          'title',
        },
        flagOptions: {'link-images'},
      );
      if (parsed.positionals.length != 1) {
        throw _UsageException('overview requires <capture>');
      }
      final capturePath = parsed.positionals[0];
      final backend = _resolveBackend(
        parsed.options['backend'] ?? explicitBackend,
        capturePath,
      );
      _requireDirIfPresent(parsed.options['dump-dir'], '--dump-dir');
      final res = backend == 'metal'
          ? await metal_gpudebug.overviewMetal(
              capturePath,
              device: parsed.options['device'],
            )
          : await _invokeReplayBridge(
              ['overview', capturePath],
              capturePath: capturePath,
              icdPath: parsed.options['icd'],
              androidSerial: parsed.options['android-serial'],
              remotePath: parsed.options['remote-path'],
            );
      _emitJson(res, parsed.options['json-out']);
      final htmlOut = parsed.options['html-out'];
      if (htmlOut != null && htmlOut.isNotEmpty) {
        _writeHtmlOut(
          htmlOut,
          html_report.renderOverviewHtmlReport(
            res,
            dumpDir: parsed.options['dump-dir'],
            title: parsed.options['title'],
            embedImages: !parsed.flags.contains('link-images'),
            htmlOutPath: htmlOut,
          ),
        );
      }
      return 0;

    case 'inspect':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'backend',
          'eid',
          'icd',
          'android-serial',
          'remote-path',
          'device',
          'json-out',
        },
        flagOptions: {'disasm'},
      );
      if (parsed.positionals.length != 1 || !parsed.options.containsKey('eid')) {
        throw _UsageException('inspect requires <capture> and --eid <id>');
      }
      final capturePath = parsed.positionals[0];
      final backend = _resolveBackend(
        parsed.options['backend'] ?? explicitBackend,
        capturePath,
      );
      if (backend == 'metal') {
        final eid = int.tryParse(parsed.options['eid']!);
        if (eid == null) {
          throw _UsageException('--eid must be an integer');
        }
        final res = await metal_gpudebug.inspectMetal(
          capturePath,
          eid: eid,
          includeDisasm: parsed.flags.contains('disasm'),
          device: parsed.options['device'],
        );
        _emitJson(res, parsed.options['json-out']);
        return 0;
      }
      final bridgeArgs = <String>[
        'inspect',
        capturePath,
        '--eid',
        parsed.options['eid']!,
      ];
      if (parsed.flags.contains('disasm')) {
        bridgeArgs.add('--disasm');
      }
      final res = await _invokeReplayBridge(
        bridgeArgs,
        capturePath: capturePath,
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
          'backend',
          'x',
          'y',
          'eid',
          'texture',
          'image',
          'icd',
          'android-serial',
          'remote-path',
          'device',
          'json-out',
          'html-out',
          'title',
        },
        flagOptions: {'link-images'},
      );
      if (parsed.positionals.length != 1 ||
          !parsed.options.containsKey('x') ||
          !parsed.options.containsKey('y')) {
        throw _UsageException(
          'pixel-history requires <capture>, --x <x>, and --y <y>',
        );
      }
      final capturePath = parsed.positionals[0];
      final backend = _resolveBackend(
        parsed.options['backend'] ?? explicitBackend,
        capturePath,
      );
      if (backend == 'metal') {
        metal_gpudebug.pixelHistoryMetal();
      }
      final bridgeArgs = <String>[
        'pixel-history',
        capturePath,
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
      _requireFileIfPresent(parsed.options['image'], '--image');
      final res = await _invokeReplayBridge(
        bridgeArgs,
        capturePath: capturePath,
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        remotePath: parsed.options['remote-path'],
      );
      _emitJson(res, parsed.options['json-out']);
      final htmlOut = parsed.options['html-out'];
      if (htmlOut != null && htmlOut.isNotEmpty) {
        _writeHtmlOut(
          htmlOut,
          html_report.renderPixelHistoryHtmlReport(
            res,
            imagePath: parsed.options['image'],
            title: parsed.options['title'],
            embedImages: !parsed.flags.contains('link-images'),
            htmlOutPath: htmlOut,
          ),
        );
      }
      return 0;

    case 'dump':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'backend',
          'out-dir',
          'eids',
          'icd',
          'android-serial',
          'remote-path',
          'device',
          'json-out',
          'html-out',
          'title',
        },
        flagOptions: {'all-passes', 'all-rts', 'link-images'},
      );
      if (parsed.positionals.length != 1 ||
          !parsed.options.containsKey('out-dir')) {
        throw _UsageException('dump requires <capture> and --out-dir <dir>');
      }
      final capturePath = parsed.positionals[0];
      final backend = _resolveBackend(
        parsed.options['backend'] ?? explicitBackend,
        capturePath,
      );
      final Map<String, dynamic> res;
      if (backend == 'metal') {
        List<int>? eids;
        if (parsed.options.containsKey('eids')) {
          eids = parsed.options['eids']!
              .split(',')
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .map((s) {
                final v = int.tryParse(s);
                if (v == null) {
                  throw _UsageException('Invalid EID in --eids: $s');
                }
                return v;
              })
              .toList();
        }
        res = await metal_gpudebug.dumpMetal(
          capturePath,
          outDir: parsed.options['out-dir']!,
          eids: eids,
          allPasses: parsed.flags.contains('all-passes'),
          allRts: parsed.flags.contains('all-rts'),
          device: parsed.options['device'],
        );
      } else {
        final bridgeArgs = <String>[
          'dump',
          capturePath,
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
        res = await _invokeReplayBridge(
          bridgeArgs,
          capturePath: capturePath,
          icdPath: parsed.options['icd'],
          androidSerial: parsed.options['android-serial'],
          remotePath: parsed.options['remote-path'],
        );
      }
      _emitJson(res, parsed.options['json-out']);
      final htmlOut = parsed.options['html-out'];
      if (htmlOut != null && htmlOut.isNotEmpty) {
        _writeHtmlOut(
          htmlOut,
          html_report.renderDumpHtmlReport(
            res,
            title: parsed.options['title'],
            embedImages: !parsed.flags.contains('link-images'),
            htmlOutPath: htmlOut,
          ),
        );
      }
      return 0;

    case 'diff':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'backend',
          'icd',
          'android-serial',
          'device',
          'baseline-dump',
          'candidate-dump',
          'heatmap-dir',
          'json-out',
          'html-out',
          'title',
        },
        flagOptions: {'link-images'},
      );
      if (parsed.positionals.length != 2) {
        throw _UsageException('diff requires <baseline> and <candidate>');
      }
      _requireDirIfPresent(parsed.options['baseline-dump'], '--baseline-dump');
      _requireDirIfPresent(parsed.options['candidate-dump'], '--candidate-dump');
      _requireDirIfPresent(parsed.options['heatmap-dir'], '--heatmap-dir');
      final effectiveBackend = parsed.options['backend'] ?? explicitBackend;
      final baseOv = await _loadOrComputeOverview(
        parsed.positionals[0],
        effectiveBackend,
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        device: parsed.options['device'],
      );
      final candOv = await _loadOrComputeOverview(
        parsed.positionals[1],
        effectiveBackend,
        icdPath: parsed.options['icd'],
        androidSerial: parsed.options['android-serial'],
        device: parsed.options['device'],
      );
      final diff = diffOverviews(baseOv, candOv);
      _emitJson(diff, parsed.options['json-out']);
      final htmlOut = parsed.options['html-out'];
      if (htmlOut != null && htmlOut.isNotEmpty) {
        _writeHtmlOut(
          htmlOut,
          html_report.renderDiffHtmlReport(
            diff,
            baselineDumpDir: parsed.options['baseline-dump'],
            candidateDumpDir: parsed.options['candidate-dump'],
            heatmapDir: parsed.options['heatmap-dir'],
            title: parsed.options['title'],
            embedImages: !parsed.flags.contains('link-images'),
            htmlOutPath: htmlOut,
          ),
        );
      }
      return 0;

    case 'report':
      final parsed = _parseArgs(
        cmdArgs,
        valueOptions: {
          'html-out',
          'dump-dir',
          'dump-json',
          'baseline-dump',
          'candidate-dump',
          'heatmap-dir',
          'image',
          'title',
          'json-out',
        },
        flagOptions: {'link-images'},
      );
      if (parsed.positionals.length != 1) {
        throw _UsageException('report requires <input.json>');
      }
      final htmlOut = parsed.options['html-out'];
      if (htmlOut == null || htmlOut.isEmpty) {
        throw _UsageException('report requires --html-out <file.html>');
      }
      _requireDirIfPresent(parsed.options['dump-dir'], '--dump-dir');
      _requireFileIfPresent(parsed.options['dump-json'], '--dump-json');
      _requireDirIfPresent(parsed.options['baseline-dump'], '--baseline-dump');
      _requireDirIfPresent(parsed.options['candidate-dump'], '--candidate-dump');
      _requireDirIfPresent(parsed.options['heatmap-dir'], '--heatmap-dir');
      _requireFileIfPresent(parsed.options['image'], '--image');
      final inputPath = parsed.positionals[0];
      final payload = _readJsonMap(inputPath);
      final reportType = html_report.detectReportType(payload);
      if (reportType == null) {
        throw StateError(
          'Unrecognized frame debug JSON in $inputPath: expected overview, '
          'dump, diff, or pixel-history output.',
        );
      }
      final dumpJsonPath = parsed.options['dump-json'];
      final dumpJson = dumpJsonPath != null && dumpJsonPath.isNotEmpty
          ? _readJsonMap(dumpJsonPath)
          : null;
      final html = html_report.renderFrameHtmlReport(
        payload,
        title: parsed.options['title'],
        dumpDir: parsed.options['dump-dir'],
        dumpJson: dumpJson,
        baselineDumpDir: parsed.options['baseline-dump'],
        candidateDumpDir: parsed.options['candidate-dump'],
        heatmapDir: parsed.options['heatmap-dir'],
        imagePath: parsed.options['image'],
        embedImages: !parsed.flags.contains('link-images'),
        htmlOutPath: htmlOut,
      );
      _writeHtmlOut(htmlOut, html);
      _emitJson({
        'schema_version': 1,
        'report_type': reportType,
        'input_path': File(inputPath).absolute.path,
        'html_out': File(htmlOut).absolute.path,
      }, parsed.options['json-out']);
      return 0;

    default:
      throw _UsageException('Unknown command: $command');
  }
}
