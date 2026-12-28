#!/usr/bin/env dart
// Pure-Dart CLI for GPU timing and render-stage profiling of Flutter Impeller
// workloads across Android/Linux (Perfetto) and macOS/iOS (xcrun xctrace).
//
// Zero external dependencies (dart:convert, dart:io, dart:math only).

import 'dart:convert';
import 'dart:io';

import 'android_adb.dart' as adb;
import 'apple_xctrace.dart' as apple_xctrace;
import 'html_report.dart' as html_report;
import 'linux_perfetto.dart' as linux_perfetto;
import 'perfetto_config.dart';
import 'trace_summary.dart';

void main(List<String> args) async {
  try {
    final code = await _run(args);
    exit(code);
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
Usage: dart profile_gpu.dart <command> [options]

Commands:
  check [--platform android|linux|macos|ios] [--serial <adb-serial>]
        [--device <udid-or-name>] [--perfetto-bin <path>]
        [--trace-processor <path>] [--json-out <file>]
  capture --output <file.pftrace|dir.trace> [--platform android|linux|macos|ios]
          [--serial <adb-serial>] [--device <udid-or-name>] [--package <pkg>]
          [--process <name>] [--attach <pid-or-name>] [--launch <app>]
          [--workdir <dir>] [--template <name>] [--duration <sec>] [--buffer-kb <kb>]
          [--perfetto-bin <path>] [--gpu-counters | --no-gpu-counters]
          [--ftrace] [--atrace-categories <a,b,c>] [--config-out <file.pbtx>]
          [--json-out <file>] [-- <launch-args...>]
  summarize <trace.pftrace|capture.trace> [--package <pkg>] [--process <name>]
            [--trace-processor <path>] [--top-slowest <n>] [--json-out <file>]
            [--html-out <file.html>] [--title <text>]
  diff <baseline> <candidate> [--package <pkg>] [--process <name>]
       [--trace-processor <path>] [--json-out <file>]
       [--html-out <file.html>] [--title <text>]
  report <summary_or_diff.json> --html-out <file.html> [--title <text>]
         [--json-out <file>]
''');
}

class _ParsedArgs {
  final Map<String, String> options = <String, String>{};
  final Set<String> flags = <String>{};
  final List<String> positionals = <String>[];
}

_ParsedArgs _parseArgs(
  List<String> args, {
  Set<String> valueOptions = const <String>{},
  Set<String> flagOptions = const <String>{},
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
      if (valueOptions.contains(name)) {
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
        parsed.options[name] = value;
        continue;
      }
      throw _UsageException('Unknown option: --$name');
    }
    parsed.positionals.add(arg);
    i++;
  }
  return parsed;
}

/// Selects the best executable match from Windows `where` output, skipping
/// extensionless POSIX scripts and preferring `.exe` over `.cmd`/`.bat`/`.com`.
String? selectWindowsWhereCandidate(String stdoutText) {
  final lines = stdoutText
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  for (final ext in const <String>['.exe', '.com', '.cmd', '.bat']) {
    for (final line in lines) {
      if (line.toLowerCase().endsWith(ext)) return line;
    }
  }
  return null;
}

Future<String?> _which(String binary) async {
  final res = await Process.run(
    Platform.isWindows ? 'where' : 'which',
    <String>[binary],
  );
  if (res.exitCode != 0) return null;
  final out = res.stdout as String;
  if (Platform.isWindows) {
    return selectWindowsWhereCandidate(out);
  }
  final first = out
      .split('\n')
      .map((l) => l.trim())
      .firstWhere((l) => l.isNotEmpty, orElse: () => '');
  return first.isEmpty ? null : first;
}

String resolveUserHome({Map<String, String>? env}) {
  final source = env ?? Platform.environment;
  for (final key in const <String>['HOME', 'USERPROFILE']) {
    final val = source[key];
    if (val != null && val.isNotEmpty) return val;
  }
  return '';
}

List<String> defaultTraceProcessorCandidates(
  String home, {
  required bool isWindows,
}) {
  if (home.isEmpty) return const <String>[];
  final sep = isWindows ? r'\' : '/';
  final ext = isWindows ? '.exe' : '';
  return <String>[
    '$home$sep.local${sep}share${sep}perfetto${sep}trace_processor_shell$ext',
    '$home$sep.local${sep}share${sep}perfetto${sep}trace_processor$ext',
    '$home$sep.local${sep}bin${sep}trace_processor_shell$ext',
    '$home$sep.local${sep}bin${sep}trace_processor$ext',
    '$home${sep}bin${sep}trace_processor_shell$ext',
    '$home${sep}bin${sep}trace_processor$ext',
  ];
}

/// Scans Perfetto's prebuilt cache (`~/.local/share/perfetto/prebuilts/`) for a
/// cached native `trace_processor_shell*.exe` binary on Windows (newest first).
String? findCachedPrebuiltTraceProcessor(
  String home, {
  required bool isWindows,
}) {
  if (home.isEmpty || !isWindows) return null;
  final prebuiltsDir = Directory(
    '$home${Platform.pathSeparator}.local${Platform.pathSeparator}'
    'share${Platform.pathSeparator}perfetto${Platform.pathSeparator}prebuilts',
  );
  if (!prebuiltsDir.existsSync()) return null;
  final matches = <File>[];
  for (final entity in prebuiltsDir.listSync(followLinks: false)) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments
        .where((s) => s.isNotEmpty)
        .lastOrNull
        ?.toLowerCase();
    if (name != null &&
        name.startsWith('trace_processor_shell') &&
        name.endsWith('.exe')) {
      matches.add(entity);
    }
  }
  if (matches.isEmpty) return null;
  matches.sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
  return matches.first.path;
}

Future<String?> resolveTraceProcessorPath(String? explicitPath) async {
  if (explicitPath != null && explicitPath.isNotEmpty) {
    return File(explicitPath).existsSync() ? explicitPath : null;
  }
  final envPath = Platform.environment['TRACE_PROCESSOR_SHELL'];
  if (envPath != null && envPath.isNotEmpty && File(envPath).existsSync()) {
    return envPath;
  }

  for (final name in const <String>['trace_processor_shell', 'trace_processor']) {
    final found = await _which(name);
    if (found != null) return found;
  }

  final home = resolveUserHome();
  for (final candidate in defaultTraceProcessorCandidates(
    home,
    isWindows: Platform.isWindows,
  )) {
    if (File(candidate).existsSync()) return candidate;
  }
  return findCachedPrebuiltTraceProcessor(home, isWindows: Platform.isWindows);
}

Future<List<Map<String, String>>> _runSqlQuery(
  String traceProcessorPath,
  String tracePath,
  String sql,
) async {
  final tmpDir = Directory.systemTemp.createTempSync('profile_gpu_sql_');
  try {
    final sqlFile = File('${tmpDir.path}${Platform.pathSeparator}query.sql');
    sqlFile.writeAsStringSync(sql);
    final res = await Process.run(
      traceProcessorPath,
      <String>['-q', sqlFile.path, tracePath],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (res.exitCode != 0) {
      throw StateError(
        'trace_processor_shell query failed (exit ${res.exitCode}): '
        '${(res.stderr as String).trim()}',
      );
    }
    return parseCsvRows(res.stdout as String);
  } finally {
    try {
      tmpDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

Future<List<Map<String, String>>> _runOptionalSqlQuery(
  String traceProcessorPath,
  String tracePath,
  String sql,
) async {
  try {
    return await _runSqlQuery(traceProcessorPath, tracePath, sql);
  } catch (_) {
    return const <Map<String, String>>[];
  }
}

String _escapeSqlLiteral(String value) => value.replaceAll("'", "''");

String _packageWhereClause(String? packageFilter) {
  final trimmed = packageFilter?.trim() ?? '';
  if (trimmed.isEmpty) return '';
  return "AND p.name = '${_escapeSqlLiteral(trimmed)}'";
}

Future<List<Map<String, String>>> _queryThreadSlices({
  required String traceProcessorPath,
  required String tracePath,
  required String threadPredicate,
  required String slicePredicate,
  required String pkgClause,
  bool optional = false,
}) {
  final sql = '''
SELECT
  s.name AS slice_name,
  s.ts AS ts_ns,
  s.dur AS dur_ns,
  COALESCE(p.name, '') AS process_name
FROM slice s
JOIN thread_track tt ON s.track_id = tt.id
JOIN thread t ON tt.utid = t.utid
LEFT JOIN process p ON t.upid = p.upid
WHERE $threadPredicate
  AND s.dur > 0
  AND $slicePredicate
  $pkgClause
ORDER BY s.ts;
''';
  return optional
      ? _runOptionalSqlQuery(traceProcessorPath, tracePath, sql)
      : _runSqlQuery(traceProcessorPath, tracePath, sql);
}

Future<List<Map<String, String>>> _queryRasterFrames(
  String traceProcessorPath,
  String tracePath,
  String pkgClause,
) async {
  const canonicalRasterSlices = <String>[
    'GPURasterizer::Draw',
    'Rasterizer::DrawToSurfaces',
    'Rasterizer::DoDraw',
  ];

  for (final targetSlice in canonicalRasterSlices) {
    final rows = await _queryThreadSlices(
      traceProcessorPath: traceProcessorPath,
      tracePath: tracePath,
      threadPredicate: "t.name GLOB '*.raster'",
      slicePredicate: "s.name = '${_escapeSqlLiteral(targetSlice)}'",
      pkgClause: pkgClause,
    );
    if (rows.isNotEmpty) return rows;
  }

  // Fallback to top-level `*.raster` slices if canonical Flutter draw slice
  // names are absent in a trace.
  return _queryThreadSlices(
    traceProcessorPath: traceProcessorPath,
    tracePath: tracePath,
    threadPredicate: "t.name GLOB '*.raster'",
    slicePredicate: 's.depth = 0',
    pkgClause: pkgClause,
  );
}

Future<List<Map<String, String>>> _queryGpuCounters(
  String traceProcessorPath,
  String tracePath,
  String? packageFilter,
) async {
  final globalRows = await _runOptionalSqlQuery(
    traceProcessorPath,
    tracePath,
    '''
SELECT
  t.name AS counter_name,
  COALESCE(t.unit, '') AS unit,
  COUNT(*) AS sample_count,
  MIN(c.value) AS min_val,
  AVG(c.value) AS avg_val,
  MAX(c.value) AS max_val
FROM counter c
JOIN gpu_counter_track t ON c.track_id = t.id
WHERE COALESCE(t.type, '') != 'process_gpu_memory'
GROUP BY t.name, COALESCE(t.unit, '');
''',
  );

  final trimmedPkg = packageFilter?.trim() ?? '';
  if (trimmedPkg.isEmpty) return globalRows;

  final appMemRows = await _runOptionalSqlQuery(
    traceProcessorPath,
    tracePath,
    '''
SELECT
  'GPU Memory (app)' AS counter_name,
  COALESCE(t.unit, 'bytes') AS unit,
  COUNT(*) AS sample_count,
  MIN(c.value) AS min_val,
  AVG(c.value) AS avg_val,
  MAX(c.value) AS max_val
FROM counter c
JOIN process_counter_track t ON c.track_id = t.id
JOIN process p ON t.upid = p.upid
WHERE t.name = 'GPU Memory'
  AND p.name = '${_escapeSqlLiteral(trimmedPkg)}'
GROUP BY t.name, COALESCE(t.unit, 'bytes');
''',
  );
  return <Map<String, String>>[...globalRows, ...appMemRows];
}

Future<Map<String, dynamic>> _summarizeTrace({
  required String tracePath,
  required String traceProcessorPath,
  String? packageFilter,
  int topSlowestCount = 10,
}) async {
  final traceFile = File(tracePath);
  if (!traceFile.existsSync()) {
    throw StateError('Trace file not found: $tracePath');
  }

  final absPath = traceFile.absolute.path;
  final pkgClause = _packageWhereClause(packageFilter);

  final boundsRows = await _runSqlQuery(
    traceProcessorPath,
    absPath,
    'SELECT (end_ts - start_ts) / 1e6 AS duration_ms FROM trace_bounds;',
  );
  final traceDurationMs = boundsRows.isEmpty
      ? 0.0
      : (double.tryParse(boundsRows.first['duration_ms'] ?? '') ?? 0.0);

  final gpuStageRows = await _runSqlQuery(
    traceProcessorPath,
    absPath,
    '''
SELECT
  s.name AS stage_name,
  s.ts AS ts_ns,
  s.dur AS dur_ns,
  COALESCE(CAST(s.submission_id AS TEXT), '') AS submission_id,
  COALESCE(s.render_target_name, CAST(s.render_target AS TEXT), '') AS render_target
FROM gpu_slice s
JOIN gpu_track t ON s.track_id = t.id
WHERE t.scope = 'gpu_render_stage'
  AND s.dur > 0
ORDER BY s.ts;
''',
  );

  final rasterSliceRows = await _queryRasterFrames(
    traceProcessorPath,
    absPath,
    pkgClause,
  );

  final renderThreadSliceRows = await _queryThreadSlices(
    traceProcessorPath: traceProcessorPath,
    tracePath: absPath,
    threadPredicate: "t.name = 'RenderThread'",
    slicePredicate:
        "(s.name = 'DrawFrame' OR s.name LIKE 'DrawFrame %' OR s.name LIKE 'DrawFrames %')",
    pkgClause: pkgClause,
    optional: true,
  );

  final frameTimelineRows = await _runOptionalSqlQuery(
    traceProcessorPath,
    absPath,
    '''
SELECT
  s.dur AS dur_ns,
  COALESCE(s.jank_type, '') AS jank_type,
  COALESCE(s.jank_tag, '') AS jank_tag,
  COALESCE(s.present_type, '') AS present_type
FROM actual_frame_timeline_slice s
LEFT JOIN process p ON s.upid = p.upid
WHERE s.dur > 0
  $pkgClause;
''',
  );

  final gpuCounterRows = await _queryGpuCounters(
    traceProcessorPath,
    absPath,
    packageFilter,
  );

  return buildTraceSummary(
    tracePath: absPath,
    traceDurationMs: traceDurationMs,
    packageFilter: packageFilter,
    gpuStageRows: gpuStageRows,
    rasterSliceRows: rasterSliceRows,
    renderThreadSliceRows: renderThreadSliceRows,
    frameTimelineRows: frameTimelineRows,
    gpuCounterRows: gpuCounterRows,
    topSlowestCount: topSlowestCount,
  );
}

Future<Map<String, dynamic>> _loadOrSummarize({
  required String inputPath,
  String? packageFilter,
  String? explicitTraceProcessor,
}) async {
  if (apple_xctrace.isXctraceBundlePath(inputPath)) {
    return apple_xctrace.summarizeXctrace(
      tracePath: inputPath,
      processFilter: packageFilter,
    );
  }
  final file = File(inputPath);
  if (!file.existsSync()) {
    throw StateError('Input file not found: $inputPath');
  }
  if (inputPath.toLowerCase().endsWith('.json')) {
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Expected JSON object in $inputPath');
    }
    return decoded;
  }
  final tp = await resolveTraceProcessorPath(explicitTraceProcessor);
  if (tp == null) {
    final installHint = Platform.isWindows
        ? 'Install `trace_processor_shell.exe` (or run `python trace_processor --version` once after downloading https://get.perfetto.dev/trace_processor to populate `%USERPROFILE%\\.local\\share\\perfetto\\prebuilts\\`) or set TRACE_PROCESSOR_SHELL / pass --trace-processor <path>.'
        : 'Install it via `curl -LO https://get.perfetto.dev/trace_processor && chmod +x trace_processor` or pass --trace-processor <path>.';
    throw StateError('trace_processor_shell not found. $installHint');
  }
  return _summarizeTrace(
    tracePath: inputPath,
    traceProcessorPath: tp,
    packageFilter: packageFilter,
  );
}

void _emitJson(Map<String, dynamic> payload, String? jsonOutPath) {
  const encoder = JsonEncoder.withIndent('  ');
  final formatted = '${encoder.convert(payload)}\n';
  if (jsonOutPath != null && jsonOutPath.isNotEmpty) {
    final outFile = File(jsonOutPath);
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync(formatted);
  }
  stdout.write(formatted);
}

void _writeHtmlOut(String? htmlOutPath, String htmlContent) {
  if (htmlOutPath == null || htmlOutPath.isEmpty) return;
  final outFile = File(htmlOutPath);
  outFile.parent.createSync(recursive: true);
  outFile.writeAsStringSync(htmlContent);
}

Future<int> _run(List<String> args) async {
  if (args.isEmpty || args.first == '--help' || args.first == '-h') {
    _printUsage();
    return 0;
  }

  final command = args.first;
  final rest = args.sublist(1);

  switch (command) {
    case 'check':
      return _handleCheck(rest);
    case 'capture':
      return _handleCapture(rest);
    case 'summarize':
      return _handleSummarize(rest);
    case 'diff':
      return _handleDiff(rest);
    case 'report':
      return _handleReport(rest);
    default:
      throw _UsageException('Unknown command: $command');
  }
}

enum _TargetPlatform { android, linux, macos, ios }

_TargetPlatform _parsePlatform(String? raw) {
  final value = (raw ?? 'android').trim().toLowerCase();
  switch (value) {
    case 'android':
      return _TargetPlatform.android;
    case 'linux':
      return _TargetPlatform.linux;
    case 'macos':
      return _TargetPlatform.macos;
    case 'ios':
      return _TargetPlatform.ios;
    default:
      throw _UsageException(
        'Unsupported --platform "$raw" (expected "android", "linux", "macos", or "ios").',
      );
  }
}

Future<int> _handleCheck(List<String> args) async {
  final parsed = _parseArgs(
    args,
    valueOptions: const <String>{
      'platform',
      'serial',
      'device',
      'perfetto-bin',
      'trace-processor',
      'json-out',
    },
  );

  final platform = _parsePlatform(parsed.options['platform']);

  if (platform == _TargetPlatform.macos || platform == _TargetPlatform.ios) {
    final result = await apple_xctrace.probeAppleXctrace(
      platform: platform.name,
      device: parsed.options['device'],
    );
    _emitJson(result, parsed.options['json-out']);
    return result['ok'] == true ? 0 : 1;
  }

  final tpPath = await resolveTraceProcessorPath(parsed.options['trace-processor']);

  if (platform == _TargetPlatform.linux) {
    if (!Platform.isLinux) {
      final result = <String, dynamic>{
        'ok': false,
        'platform': 'linux',
        'host_os': Platform.operatingSystem,
        'issues': <String>[
          '--platform linux capture requires a Linux host (current OS: ${Platform.operatingSystem}).',
        ],
      };
      _emitJson(result, parsed.options['json-out']);
      return 1;
    }
    final perfettoBin = await linux_perfetto.resolveLinuxPerfettoPath(
      parsed.options['perfetto-bin'],
    );
    final linuxEnv = await linux_perfetto.probeLinuxEnvironment();
    final issues = <String>[];
    final notes = <String>[];

    if (perfettoBin == null) {
      issues.add(
        '`tracebox` or `perfetto` not found. Download Perfetto tracebox '
        '(https://get.perfetto.dev/tracebox) or pass --perfetto-bin <path>.',
      );
    }
    if (tpPath == null) {
      issues.add(
        '`trace_processor_shell` not found. Download Perfetto trace processor '
        '(https://get.perfetto.dev/trace_processor) or set TRACE_PROCESSOR_SHELL.',
      );
    }
    if (linuxEnv['has_hardware_gpu_node'] != true) {
      notes.add(
        'No /dev/dri/renderD* hardware GPU node detected; headless SwiftShader '
        'uses CPU software rasterization and does not emit hardware GPU render stages.',
      );
    }
    if (linuxEnv['pps_producer_path'] == null) {
      notes.add(
        'Mesa `pps-producer` not found on PATH; hardware `gpu.renderstages` and '
        '`gpu.counters` on Linux require a GPU driver Perfetto producer.',
      );
    }
    if (linuxEnv['ftrace_readable'] != true) {
      notes.add(
        'Linux tracefs is not readable by the current user; `capture --platform linux` '
        'disables `linux.ftrace` by default unless `--ftrace` is passed.',
      );
    }

    final result = <String, dynamic>{
      'schema_version': 1,
      'backend': 'perfetto',
      'platform': 'linux',
      'ok': issues.isEmpty,
      'perfetto_bin_path': perfettoBin,
      'trace_processor_path': tpPath,
      'linux_env': linuxEnv,
      'issues': issues,
      if (notes.isNotEmpty) 'notes': notes,
    };
    _emitJson(result, parsed.options['json-out']);
    return issues.isEmpty ? 0 : 1;
  }

  final adbPath = await _which('adb');

  List<String> devices = const <String>[];
  String? selectedSerial;
  bool? devicePerfetto;
  Map<String, String>? deviceInfo;

  if (adbPath != null) {
    try {
      devices = await adb.listOnlineDevices();
      if (parsed.options['serial'] != null) {
        selectedSerial = parsed.options['serial'];
      } else if (devices.length == 1) {
        selectedSerial = devices.first;
      }
      if (selectedSerial != null) {
        devicePerfetto = await adb.hasDevicePerfetto(selectedSerial);
        deviceInfo = await adb.probeDeviceInfo(selectedSerial);
      }
    } catch (_) {
      // Keep check non-fatal when adb daemon has no devices.
    }
  }

  final issues = <String>[];
  final notes = <String>[];
  if (adbPath == null) {
    issues.add('`adb` not found on PATH. Install Android platform-tools.');
  }
  if (tpPath == null) {
    issues.add(
      '`trace_processor_shell` not found. Download Perfetto trace processor '
      '(https://get.perfetto.dev/trace_processor) or set TRACE_PROCESSOR_SHELL.',
    );
  }
  if (selectedSerial != null && devicePerfetto == false) {
    issues.add('Device $selectedSerial does not have `perfetto` on shell PATH.');
  }
  if (deviceInfo != null && deviceInfo['gpu_profiler_perfetto'] != '1') {
    notes.add(
      'Set `adb -s $selectedSerial shell setprop debug.graphics.gpu.profiler.perfetto 1` '
      'before starting the target app to enable driver `gpu.renderstages` tracks.',
    );
  }

  final result = <String, dynamic>{
    'schema_version': 1,
    'backend': 'perfetto',
    'platform': 'android',
    'ok': issues.isEmpty,
    'adb_path': adbPath,
    'trace_processor_path': tpPath,
    'online_devices': devices,
    if (selectedSerial != null) 'selected_serial': selectedSerial,
    if (devicePerfetto != null) 'device_perfetto_available': devicePerfetto,
    if (deviceInfo != null) 'device_info': deviceInfo,
    'issues': issues,
    if (notes.isNotEmpty) 'notes': notes,
  };

  _emitJson(result, parsed.options['json-out']);
  return issues.isEmpty ? 0 : 1;
}

Future<int> _handleCaptureApple({
  required _TargetPlatform platform,
  required String outputPath,
  required int duration,
  required _ParsedArgs parsed,
}) async {
  if (!outputPath.trimRight().toLowerCase().endsWith('.trace')) {
    throw _UsageException(
      'Apple xctrace capture requires --output to end with .trace '
      '(got "$outputPath").',
    );
  }
  final template =
      parsed.options['template'] ?? apple_xctrace.defaultMetalTemplate;
  final launchTarget = parsed.options['launch'];
  final attachTarget = parsed.options['attach'] ??
      (launchTarget == null ? parsed.options['process'] : null);
  if (attachTarget != null && launchTarget != null) {
    throw _UsageException('Cannot combine --attach and --launch.');
  }
  final device = parsed.options['device'];
  final workdir = parsed.options['workdir'];
  if (workdir != null && workdir.trim().isNotEmpty && !Directory(workdir.trim()).existsSync()) {
    throw _UsageException('--workdir directory does not exist: $workdir');
  }
  final byteSize = await apple_xctrace.captureXctrace(
    outputPath: outputPath,
    durationSeconds: duration,
    template: template,
    device: device,
    attachTarget: attachTarget,
    launchTarget: launchTarget,
    workingDirectory: workdir,
    launchArgs: parsed.positionals,
  );

  final result = <String, dynamic>{
    'schema_version': 1,
    'backend': 'xctrace',
    'platform': platform.name,
    'template': template,
    'output_path': Directory(outputPath).absolute.path,
    'byte_size': byteSize,
    'duration_seconds': duration,
    if (device != null && device.isNotEmpty) 'device': device,
    if (attachTarget != null && attachTarget.isNotEmpty) 'attach': attachTarget,
    if (launchTarget != null && launchTarget.isNotEmpty) 'launch': launchTarget,
    if (workdir != null && workdir.trim().isNotEmpty)
      'workdir': Directory(workdir.trim()).absolute.path,
  };
  _emitJson(result, parsed.options['json-out']);
  return 0;
}

Future<int> _handleCapture(List<String> args) async {
  final parsed = _parseArgs(
    args,
    valueOptions: const <String>{
      'output',
      'platform',
      'serial',
      'device',
      'package',
      'process',
      'attach',
      'launch',
      'workdir',
      'template',
      'duration',
      'buffer-kb',
      'perfetto-bin',
      'atrace-categories',
      'config-out',
      'json-out',
    },
    flagOptions: const <String>{'gpu-counters', 'no-gpu-counters', 'ftrace'},
  );

  final outputPath = parsed.options['output'];
  if (outputPath == null || outputPath.isEmpty) {
    throw _UsageException('capture requires --output <file.pftrace|dir.trace>');
  }

  final platform = _parsePlatform(parsed.options['platform']);
  final duration = int.tryParse(parsed.options['duration'] ?? '5');
  if (duration == null || duration <= 0) {
    throw _UsageException('--duration must be a positive integer');
  }

  if (platform == _TargetPlatform.macos || platform == _TargetPlatform.ios) {
    return _handleCaptureApple(
      platform: platform,
      outputPath: outputPath,
      duration: duration,
      parsed: parsed,
    );
  }

  final bufferKb = int.tryParse(parsed.options['buffer-kb'] ?? '65536');
  if (bufferKb == null || bufferKb < 1024) {
    throw _UsageException('--buffer-kb must be an integer >= 1024');
  }

  final enableGpuCounters = !parsed.flags.contains('no-gpu-counters');
  final targetName = parsed.options['package'] ?? parsed.options['process'];

  if (platform == _TargetPlatform.linux) {
    if (!Platform.isLinux) {
      throw StateError(
        '--platform linux capture requires a Linux host (current OS: ${Platform.operatingSystem}).',
      );
    }
    final perfettoBin = await linux_perfetto.resolveLinuxPerfettoPath(
      parsed.options['perfetto-bin'],
    );
    if (perfettoBin == null) {
      throw StateError(
        'Linux `tracebox` or `perfetto` binary not found. Download Perfetto '
        'tracebox (https://get.perfetto.dev/tracebox) or pass --perfetto-bin <path>.',
      );
    }

    final config = PerfettoCaptureConfig(
      platform: PerfettoPlatform.linux,
      durationSeconds: duration,
      bufferSizeKb: bufferKb,
      packageName: targetName,
      enableGpuCounters: enableGpuCounters,
      enableFrameTimeline: false,
      enableFtrace: parsed.flags.contains('ftrace'),
    );
    final pbtx = config.toPbtx();

    final configOut = parsed.options['config-out'];
    if (configOut != null && configOut.isNotEmpty) {
      final f = File(configOut);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(pbtx);
    }

    final byteSize = await linux_perfetto.captureLinuxPerfettoTrace(
      perfettoBinPath: perfettoBin,
      pbtxConfig: pbtx,
      localOutputPath: outputPath,
    );

    final result = <String, dynamic>{
      'schema_version': 1,
      'backend': 'perfetto',
      'platform': 'linux',
      'perfetto_bin_path': perfettoBin,
      'output_path': File(outputPath).absolute.path,
      'byte_size': byteSize,
      'duration_seconds': duration,
      'gpu_counters_enabled': enableGpuCounters,
      'ftrace_enabled': parsed.flags.contains('ftrace'),
      if (targetName != null) 'process': targetName,
      if (configOut != null) 'config_path': File(configOut).absolute.path,
    };
    _emitJson(result, parsed.options['json-out']);
    return 0;
  }

  final categoriesRaw = parsed.options['atrace-categories'];
  final categories = (categoriesRaw != null && categoriesRaw.trim().isNotEmpty)
      ? categoriesRaw
          .split(',')
          .map((c) => c.trim())
          .where((c) => c.isNotEmpty)
          .toList()
      : PerfettoCaptureConfig.defaultAtraceCategories;

  final serial = await adb.resolveSerial(parsed.options['serial']);
  final config = PerfettoCaptureConfig(
    platform: PerfettoPlatform.android,
    durationSeconds: duration,
    bufferSizeKb: bufferKb,
    packageName: targetName,
    enableGpuCounters: enableGpuCounters,
    atraceCategories: categories,
  );
  final pbtx = config.toPbtx();

  final configOut = parsed.options['config-out'];
  if (configOut != null && configOut.isNotEmpty) {
    final f = File(configOut);
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(pbtx);
  }

  final byteSize = await adb.capturePerfettoTrace(
    serial: serial,
    pbtxConfig: pbtx,
    localOutputPath: outputPath,
  );

  final result = <String, dynamic>{
    'schema_version': 1,
    'backend': 'perfetto',
    'platform': 'android',
    'serial': serial,
    'output_path': File(outputPath).absolute.path,
    'byte_size': byteSize,
    'duration_seconds': duration,
    'gpu_counters_enabled': enableGpuCounters,
    if (targetName != null) 'package': targetName,
    if (configOut != null) 'config_path': File(configOut).absolute.path,
  };

  _emitJson(result, parsed.options['json-out']);
  return 0;
}

Future<int> _handleSummarize(List<String> args) async {
  final parsed = _parseArgs(
    args,
    valueOptions: const <String>{
      'package',
      'process',
      'trace-processor',
      'top-slowest',
      'json-out',
      'html-out',
      'title',
    },
  );
  if (parsed.positionals.length != 1) {
    throw _UsageException(
      'summarize requires exactly one <trace.pftrace|capture.trace> path',
    );
  }

  final topSlowest = int.tryParse(parsed.options['top-slowest'] ?? '10');
  if (topSlowest == null || topSlowest < 0) {
    throw _UsageException('--top-slowest must be a non-negative integer');
  }

  final inputPath = parsed.positionals.first;
  final filter = parsed.options['package'] ?? parsed.options['process'];

  final Map<String, dynamic> summary;
  if (apple_xctrace.isXctraceBundlePath(inputPath)) {
    summary = await apple_xctrace.summarizeXctrace(
      tracePath: inputPath,
      processFilter: filter,
      topSlowestCount: topSlowest,
    );
  } else {
    final tp = await resolveTraceProcessorPath(parsed.options['trace-processor']);
    if (tp == null) {
      throw StateError(
        'trace_processor_shell not found. Download Perfetto trace processor '
        '(https://get.perfetto.dev/trace_processor) or pass --trace-processor <path>.',
      );
    }

    summary = await _summarizeTrace(
      tracePath: inputPath,
      traceProcessorPath: tp,
      packageFilter: filter,
      topSlowestCount: topSlowest,
    );
  }

  _emitJson(summary, parsed.options['json-out']);
  final htmlOut = parsed.options['html-out'];
  if (htmlOut != null && htmlOut.isNotEmpty) {
    _writeHtmlOut(
      htmlOut,
      html_report.renderSummaryHtmlReport(
        summary,
        title: parsed.options['title'],
      ),
    );
  }
  return 0;
}

Future<int> _handleDiff(List<String> args) async {
  final parsed = _parseArgs(
    args,
    valueOptions: const <String>{
      'package',
      'process',
      'trace-processor',
      'json-out',
      'html-out',
      'title',
    },
  );
  if (parsed.positionals.length != 2) {
    throw _UsageException('diff requires <baseline> and <candidate> paths');
  }

  final targetFilter = parsed.options['package'] ?? parsed.options['process'];
  final baseline = await _loadOrSummarize(
    inputPath: parsed.positionals[0],
    packageFilter: targetFilter,
    explicitTraceProcessor: parsed.options['trace-processor'],
  );
  final candidate = await _loadOrSummarize(
    inputPath: parsed.positionals[1],
    packageFilter: targetFilter,
    explicitTraceProcessor: parsed.options['trace-processor'],
  );

  final diff = diffTraceSummaries(baseline, candidate);
  _emitJson(diff, parsed.options['json-out']);
  final htmlOut = parsed.options['html-out'];
  if (htmlOut != null && htmlOut.isNotEmpty) {
    _writeHtmlOut(
      htmlOut,
      html_report.renderDiffHtmlReport(
        diff,
        title: parsed.options['title'],
      ),
    );
  }
  return 0;
}

Future<int> _handleReport(List<String> args) async {
  final parsed = _parseArgs(
    args,
    valueOptions: const <String>{'html-out', 'title', 'json-out'},
  );
  if (parsed.positionals.length != 1) {
    throw _UsageException('report requires <summary_or_diff.json>');
  }
  final htmlOut = parsed.options['html-out'];
  if (htmlOut == null || htmlOut.isEmpty) {
    throw _UsageException('report requires --html-out <file.html>');
  }

  final inputPath = parsed.positionals.first;
  final inputFile = File(inputPath);
  if (!inputFile.existsSync()) {
    throw StateError('Input JSON file not found: $inputPath');
  }
  final decoded = jsonDecode(inputFile.readAsStringSync());
  if (decoded is! Map<String, dynamic>) {
    throw StateError('Expected JSON object in $inputPath');
  }

  final reportType = html_report.detectProfileReportType(decoded);
  if (reportType == null) {
    throw StateError(
      'Unrecognized profile JSON in $inputPath: expected summarize or diff output.',
    );
  }
  final html = html_report.renderProfileHtmlReport(
    decoded,
    title: parsed.options['title'],
  );
  _writeHtmlOut(htmlOut, html);

  _emitJson(<String, dynamic>{
    'schema_version': 1,
    'report_type': reportType,
    'input_path': inputFile.absolute.path,
    'html_out': File(htmlOut).absolute.path,
  }, parsed.options['json-out']);
  return 0;
}
