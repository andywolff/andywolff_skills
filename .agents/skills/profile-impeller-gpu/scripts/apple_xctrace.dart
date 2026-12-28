// Pure-Dart Apple `xcrun xctrace` ("Metal System Trace") CLI adapter for
// profile-impeller-gpu on macOS and iOS.
//
// Zero external dependencies (dart:io only, plus local xctrace_parser.dart).

import 'dart:io';

import 'xctrace_parser.dart';

export 'xctrace_parser.dart';

const String defaultMetalTemplate = 'Metal System Trace';

final RegExp _deviceWithOsRe = RegExp(r'^(.+?)\s+\(([^()]+)\)\s+\(([^()]+)\)$');
final RegExp _deviceWithoutOsRe = RegExp(r'^(.+?)\s+\(([^()]+)\)$');

/// Returns true if [inputPath] looks like an Apple `.trace` bundle directory.
bool isXctraceBundlePath(String inputPath) {
  var normalized = inputPath.trimRight();
  while (normalized.length > 1 &&
      (normalized.endsWith('/') || normalized.endsWith('\\'))) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.toLowerCase().endsWith('.trace')) return true;
  if (!Directory(normalized).existsSync()) return false;
  return File('$normalized${Platform.pathSeparator}form.template').existsSync() ||
      Directory('$normalized${Platform.pathSeparator}corespace').existsSync();
}

/// Parses `xcrun xctrace version` output.
String? parseXctraceVersion(String stdoutText) {
  for (final line in stdoutText.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

/// Parses `xcrun xctrace list templates` output into template names.
List<String> parseXctraceTemplates(String stdoutText) {
  final templates = <String>[];
  for (final line in stdoutText.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (trimmed.startsWith('==') && trimmed.endsWith('==')) continue;
    templates.add(trimmed);
  }
  return templates;
}

/// Parses `xcrun xctrace list devices` output into structured device entries.
List<Map<String, dynamic>> parseXctraceDevices(String stdoutText) {
  final devices = <Map<String, dynamic>>[];
  var inSimulators = false;

  for (final line in stdoutText.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (trimmed.startsWith('==') && trimmed.endsWith('==')) {
      inSimulators = trimmed.toLowerCase().contains('simulator');
      continue;
    }

    final mOs = _deviceWithOsRe.firstMatch(trimmed);
    if (mOs != null) {
      devices.add(<String, dynamic>{
        'name': mOs.group(1)!.trim(),
        'os_version': mOs.group(2)!.trim(),
        'udid': mOs.group(3)!.trim(),
        'is_simulator': inSimulators,
      });
      continue;
    }

    final mNoOs = _deviceWithoutOsRe.firstMatch(trimmed);
    if (mNoOs != null) {
      devices.add(<String, dynamic>{
        'name': mNoOs.group(1)!.trim(),
        'udid': mNoOs.group(2)!.trim(),
        'is_simulator': inSimulators,
      });
    }
  }
  return devices;
}

/// Builds the argument list for `xcrun xctrace record`.
List<String> buildXctraceRecordArgs({
  required String outputPath,
  required int durationSeconds,
  String template = defaultMetalTemplate,
  String? device,
  String? attachTarget,
  String? launchTarget,
  List<String> launchArgs = const <String>[],
}) {
  if (durationSeconds <= 0) {
    throw ArgumentError.value(
      durationSeconds,
      'durationSeconds',
      'must be > 0',
    );
  }
  final hasAttach = attachTarget != null && attachTarget.trim().isNotEmpty;
  final hasLaunch = launchTarget != null && launchTarget.trim().isNotEmpty;
  if (hasAttach && hasLaunch) {
    throw ArgumentError('Cannot specify both --attach and --launch.');
  }

  final args = <String>[
    'xctrace',
    'record',
    '--template',
    template,
    '--time-limit',
    '${durationSeconds}s',
    '--no-prompt',
    '--output',
    outputPath,
  ];

  if (device != null && device.trim().isNotEmpty) {
    args.addAll(<String>['--device', device.trim()]);
  }

  if (hasLaunch) {
    args.addAll(<String>['--launch', '--', launchTarget.trim(), ...launchArgs]);
  } else if (hasAttach) {
    args.addAll(<String>['--attach', attachTarget.trim()]);
  } else {
    args.add('--all-processes');
  }

  return args;
}

/// Probes macOS/iOS `xcrun xctrace` availability, templates, and devices.
Future<Map<String, dynamic>> probeAppleXctrace({
  required String platform,
  String? device,
}) async {
  final issues = <String>[];
  final notes = <String>[];

  if (!Platform.isMacOS) {
    issues.add('`xcrun xctrace` profiling is only supported on macOS hosts.');
    return <String, dynamic>{
      'schema_version': 1,
      'backend': 'xctrace',
      'platform': platform,
      'ok': false,
      'issues': issues,
    };
  }

  final versionRes = await Process.run('xcrun', const <String>[
    'xctrace',
    'version',
  ]);
  final xctraceVersion = versionRes.exitCode == 0
      ? parseXctraceVersion(versionRes.stdout as String)
      : null;
  if (xctraceVersion == null) {
    issues.add(
      '`xcrun xctrace` not available (exit ${versionRes.exitCode}). '
      'Install Xcode and select it with `xcode-select`.',
    );
    return <String, dynamic>{
      'schema_version': 1,
      'backend': 'xctrace',
      'platform': platform,
      'ok': false,
      'xctrace_version': null,
      'metal_system_trace_available': false,
      'devices': const <Map<String, dynamic>>[],
      'issues': issues,
    };
  }

  var hasMetalTemplate = false;
  final tplRes = await Process.run('xcrun', const <String>[
    'xctrace',
    'list',
    'templates',
  ]);
  if (tplRes.exitCode != 0) {
    issues.add(
      '`xcrun xctrace list templates` failed (exit ${tplRes.exitCode}): '
      '${(tplRes.stderr as String).trim()}',
    );
  } else {
    final templates = parseXctraceTemplates(tplRes.stdout as String);
    hasMetalTemplate = templates.contains(defaultMetalTemplate);
    if (!hasMetalTemplate) {
      issues.add(
        '"$defaultMetalTemplate" template not found in `xcrun xctrace list templates`.',
      );
    }
  }

  final devRes = await Process.run('xcrun', const <String>[
    'xctrace',
    'list',
    'devices',
  ]);
  final allDevices = devRes.exitCode == 0
      ? parseXctraceDevices(devRes.stdout as String)
      : const <Map<String, dynamic>>[];

  final physicalDevices =
      allDevices.where((d) => d['is_simulator'] != true).toList();
  final simulators =
      allDevices.where((d) => d['is_simulator'] == true).toList();
  final iosPhysicalDevices = physicalDevices
      .where((d) => d.containsKey('os_version'))
      .toList();

  if (platform == 'ios') {
    if (device != null && device.isNotEmpty) {
      final matched = allDevices.any(
        (d) => d['udid'] == device || d['name'] == device,
      );
      if (!matched) {
        issues.add(
          'Requested iOS device "$device" not found in `xcrun xctrace list devices`.',
        );
      }
    } else if (iosPhysicalDevices.isEmpty) {
      notes.add(
        'No physical iOS device detected; pass `--device <udid-or-name>` to '
        'target a connected iPhone/iPad or simulator.',
      );
    }
  }

  return <String, dynamic>{
    'schema_version': 1,
    'backend': 'xctrace',
    'platform': platform,
    'ok': issues.isEmpty,
    'xctrace_version': xctraceVersion,
    'metal_system_trace_available': hasMetalTemplate,
    'devices': physicalDevices,
    if (platform == 'ios') 'ios_devices': iosPhysicalDevices,
    if (platform == 'ios') 'simulator_count': simulators.length,
    if (device != null && device.isNotEmpty) 'selected_device': device,
    'issues': issues,
    if (notes.isNotEmpty) 'notes': notes,
  };
}

int _directorySizeBytes(Directory dir) {
  var total = 0;
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is File) {
      total += entity.lengthSync();
    }
  }
  return total;
}

/// Resolves [launchTarget] against the caller's working directory before
/// switching `workingDirectory` for `xcrun xctrace record --launch`.
String resolveLaunchTargetForWorkdir(String launchTarget) {
  final trimmed = launchTarget.trim();
  if (trimmed.isEmpty) return trimmed;
  final asFile = File(trimmed);
  if (asFile.existsSync()) return asFile.absolute.path;
  final asDir = Directory(trimmed);
  if (asDir.existsSync()) return asDir.absolute.path;
  return trimmed;
}

/// Records a `.trace` bundle via `xcrun xctrace record`.
Future<int> captureXctrace({
  required String outputPath,
  required int durationSeconds,
  String template = defaultMetalTemplate,
  String? device,
  String? attachTarget,
  String? launchTarget,
  String? workingDirectory,
  List<String> launchArgs = const <String>[],
}) async {
  if (!Platform.isMacOS) {
    throw StateError('`xcrun xctrace` capture is only supported on macOS.');
  }

  String? resolvedWorkdir;
  if (workingDirectory != null && workingDirectory.trim().isNotEmpty) {
    final dir = Directory(workingDirectory.trim());
    if (!dir.existsSync()) {
      throw ArgumentError.value(
        workingDirectory,
        'workingDirectory',
        'directory does not exist',
      );
    }
    resolvedWorkdir = dir.absolute.path;
  }

  final resolvedLaunch =
      resolvedWorkdir != null && launchTarget != null && launchTarget.isNotEmpty
      ? resolveLaunchTargetForWorkdir(launchTarget)
      : launchTarget;

  final outDir = Directory(outputPath);
  outDir.parent.createSync(recursive: true);
  if (outDir.existsSync()) {
    outDir.deleteSync(recursive: true);
  }
  final outFile = File(outputPath);
  if (outFile.existsSync()) {
    outFile.deleteSync();
  }

  final args = buildXctraceRecordArgs(
    outputPath: outDir.absolute.path,
    durationSeconds: durationSeconds,
    template: template,
    device: device,
    attachTarget: attachTarget,
    launchTarget: resolvedLaunch,
    launchArgs: launchArgs,
  );

  final res = await Process.run(
    'xcrun',
    args,
    workingDirectory: resolvedWorkdir,
  );
  if (res.exitCode != 0) {
    throw StateError(
      'xcrun xctrace record failed (exit ${res.exitCode}): '
      '${(res.stderr as String).trim()} ${(res.stdout as String).trim()}'
          .trim(),
    );
  }

  if (!outDir.existsSync()) {
    throw StateError(
      'Recorded .trace bundle not found at ${outDir.absolute.path}',
    );
  }
  return _directorySizeBytes(outDir);
}

Future<String> _exportXctraceXml(
  String tracePath,
  List<String> extraArgs,
) async {
  final res = await Process.run('xcrun', <String>[
    'xctrace',
    'export',
    '--input',
    tracePath,
    ...extraArgs,
  ]);
  if (res.exitCode != 0) {
    throw StateError(
      'xcrun xctrace export failed (exit ${res.exitCode}): '
      '${(res.stderr as String).trim()}',
    );
  }
  return res.stdout as String;
}

Future<XctraceTable?> _exportOptionalTable(
  String tracePath,
  Set<String> availableSchemas,
  String schemaName,
) async {
  if (!availableSchemas.contains(schemaName)) return null;
  try {
    final xml = await _exportXctraceXml(tracePath, <String>[
      '--xpath',
      '/trace-toc/run[@number="1"]/data/table[@schema="$schemaName"]',
    ]);
    return parseXctraceTableXml(xml);
  } catch (_) {
    return null;
  }
}

/// Exports and summarizes a `.trace` bundle into `schema_version: 1` JSON.
Future<Map<String, dynamic>> summarizeXctrace({
  required String tracePath,
  String? processFilter,
  int topSlowestCount = 10,
}) async {
  if (!Platform.isMacOS) {
    throw StateError('Summarizing .trace bundles requires macOS `xcrun xctrace`.');
  }
  final traceDir = Directory(tracePath);
  if (!traceDir.existsSync()) {
    throw StateError('Trace bundle not found: $tracePath');
  }
  final absPath = traceDir.absolute.path;

  final tocXml = await _exportXctraceXml(absPath, const <String>['--toc']);
  final toc = parseXctraceToc(tocXml);

  final gpuIntervals = await _exportOptionalTable(
    absPath,
    toc.schemas,
    'metal-gpu-intervals',
  );
  final appIntervals = await _exportOptionalTable(
    absPath,
    toc.schemas,
    'metal-application-intervals',
  );
  final surfaceSwaps = await _exportOptionalTable(
    absPath,
    toc.schemas,
    'display-surface-swap',
  );
  final compositorIntervals = (surfaceSwaps == null || surfaceSwaps.rows.isEmpty)
      ? await _exportOptionalTable(
          absPath,
          toc.schemas,
          'display-compositor-interval',
        )
      : null;
  final allocatedSize = await _exportOptionalTable(
    absPath,
    toc.schemas,
    'metal-current-allocated-size',
  );
  final surfacesPerSec = await _exportOptionalTable(
    absPath,
    toc.schemas,
    'displayed-surfaces-per-second',
  );
  final gpuCounters = await _exportOptionalTable(
    absPath,
    toc.schemas,
    'gpu-counter-value',
  );

  return buildXctraceSummary(
    tracePath: absPath,
    traceDurationMs: toc.durationSeconds * 1000.0,
    processFilter: processFilter,
    gpuIntervalsTable: gpuIntervals,
    appIntervalsTable: appIntervals,
    surfaceSwapTable: surfaceSwaps,
    compositorTable: compositorIntervals,
    allocatedSizeTable: allocatedSize,
    surfacesPerSecondTable: surfacesPerSec,
    gpuCounterValueTable: gpuCounters,
    topSlowestCount: topSlowestCount,
  );
}
