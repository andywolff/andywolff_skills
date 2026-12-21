// Pure-Dart Android ADB orchestration for Perfetto GPU trace capture.
// Uses only standard `adb` CLI commands and dart:io.

import 'dart:convert';
import 'dart:io';

Future<ProcessResult> runAdb(
  String? serial,
  List<String> args, {
  bool allowFailure = false,
}) async {
  final fullArgs = <String>[
    if (serial != null && serial.isNotEmpty) ...['-s', serial],
    ...args,
  ];
  final res = await Process.run('adb', fullArgs);
  if (!allowFailure && res.exitCode != 0) {
    throw StateError(
      'adb ${fullArgs.join(' ')} failed (exit ${res.exitCode}): '
      '${res.stderr} ${res.stdout}'.trim(),
    );
  }
  return res;
}

Future<List<String>> listOnlineDevices() async {
  final res = await runAdb(null, ['devices']);
  final lines = (res.stdout as String).split('\n');
  final devices = <String>[];
  for (final line in lines.skip(1)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final parts = trimmed.split(RegExp(r'\s+'));
    if (parts.length >= 2 && parts[1] == 'device') {
      devices.add(parts[0]);
    }
  }
  return devices;
}

Future<String> resolveSerial(String? explicitSerial) async {
  if (explicitSerial != null && explicitSerial.isNotEmpty) {
    return explicitSerial;
  }
  final devices = await listOnlineDevices();
  if (devices.isEmpty) {
    throw StateError('No online Android devices found via `adb devices`.');
  }
  if (devices.length > 1) {
    throw StateError(
      'Multiple Android devices found (${devices.join(', ')}); '
      'pass --serial explicitly.',
    );
  }
  return devices.first;
}

Future<Map<String, String>> probeDeviceInfo(String serial) async {
  final props = <String, String>{};
  for (final entry in const <String, String>{
    'model': 'ro.product.model',
    'abi': 'ro.product.cpu.abi',
    'sdk': 'ro.build.version.sdk',
    'hardware': 'ro.hardware',
    'gpu_profiler_support': 'graphics.gpu.profiler.support',
    'gpu_profiler_perfetto': 'debug.graphics.gpu.profiler.perfetto',
  }.entries) {
    final res = await runAdb(
      serial,
      ['shell', 'getprop', entry.value],
      allowFailure: true,
    );
    if (res.exitCode == 0) {
      props[entry.key] = (res.stdout as String).trim();
    }
  }
  return props;
}

Future<bool> hasDevicePerfetto(String serial) async {
  final res = await runAdb(
    serial,
    ['shell', 'which', 'perfetto'],
    allowFailure: true,
  );
  return res.exitCode == 0 && (res.stdout as String).trim().isNotEmpty;
}

Future<int> capturePerfettoTrace({
  required String serial,
  required String pbtxConfig,
  required String localOutputPath,
}) async {
  final stamp = DateTime.now().millisecondsSinceEpoch;
  final remotePath = '/data/misc/perfetto-traces/impeller_gpu_$stamp.pftrace';

  final fullArgs = <String>[
    '-s',
    serial,
    'shell',
    'perfetto',
    '--txt',
    '-c',
    '-',
    '-o',
    remotePath,
  ];

  final proc = await Process.start('adb', fullArgs);
  final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
  final stderrFuture = proc.stderr.transform(utf8.decoder).join();

  proc.stdin.write(pbtxConfig);
  await proc.stdin.close();

  final exitCode = await proc.exitCode;
  final stdoutText = await stdoutFuture;
  final stderrText = await stderrFuture;

  if (exitCode != 0) {
    await runAdb(serial, ['shell', 'rm', '-f', remotePath], allowFailure: true);
    throw StateError(
      'Device perfetto capture failed (exit $exitCode): '
      '${stderrText.trim()} ${stdoutText.trim()}'.trim(),
    );
  }

  final outFile = File(localOutputPath);
  outFile.parent.createSync(recursive: true);

  try {
    await runAdb(serial, ['pull', remotePath, outFile.absolute.path]);
  } finally {
    await runAdb(serial, ['shell', 'rm', '-f', remotePath], allowFailure: true);
  }

  if (!outFile.existsSync()) {
    throw StateError('Pulled trace file not found at ${outFile.path}');
  }
  return outFile.lengthSync();
}
