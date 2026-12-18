// Pure-Dart Android ADB orchestration for RenderDoc capture and remote replay.
// Uses only standard `adb` CLI commands and dart:io.

import 'dart:async';
import 'dart:io';

class AndroidRemoteReplayHandle {
  AndroidRemoteReplayHandle({
    required this.remoteUrl,
    required this.remotePath,
    required this.localPort,
    required this.serial,
  });

  final String remoteUrl;
  final String remotePath;
  final int localPort;
  final String serial;

  Future<void> close() async {
    await runAdb(
      serial,
      ['forward', '--remove', 'tcp:$localPort'],
      allowFailure: true,
    );
  }
}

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

Future<String> resolveSerial(String? explicitSerial) async {
  if (explicitSerial != null && explicitSerial.isNotEmpty) {
    return explicitSerial;
  }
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

Future<int> findFreeLocalPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<String> detectRenderDocPackageName(String serial) async {
  final abiRes = await runAdb(serial, ['shell', 'getprop', 'ro.product.cpu.abi']);
  final abi = (abiRes.stdout as String).trim();
  if (abi.contains('arm64')) {
    return 'org.renderdoc.renderdoccmd.arm64';
  }
  if (abi.contains('armeabi')) {
    return 'org.renderdoc.renderdoccmd.arm32';
  }
  throw StateError(
    'Unsupported Android ABI "$abi" for RenderDoc Android capture '
    '(requires arm64-v8a or armeabi-v7a).',
  );
}

Future<bool> isPackageInstalled(String serial, String packageName) async {
  final res = await runAdb(
    serial,
    ['shell', 'pm', 'list', 'packages', packageName],
    allowFailure: true,
  );
  final out = (res.stdout as String).trim();
  return out
      .split('\n')
      .any((line) => line.trim() == 'package:$packageName');
}

String? findDefaultRenderDocApk(String rdPackage) {
  final env = Platform.environment;
  final rdDir = env['RENDERDOC_PYTHON_DIR'] ??
      '${env['HOME'] ?? ''}${Platform.pathSeparator}.renderdoc_python';
  final candidate = File(
    '$rdDir${Platform.pathSeparator}plugins${Platform.pathSeparator}'
    'android${Platform.pathSeparator}$rdPackage.apk',
  );
  return candidate.existsSync() ? candidate.path : null;
}

Future<String> ensureRenderDocInstalled(
  String serial, {
  String? explicitApkPath,
}) async {
  final rdPackage = await detectRenderDocPackageName(serial);
  if (await isPackageInstalled(serial, rdPackage)) {
    return rdPackage;
  }
  final apkPath = explicitApkPath ?? findDefaultRenderDocApk(rdPackage);
  if (apkPath == null || !File(apkPath).existsSync()) {
    throw StateError(
      '$rdPackage is not installed on $serial and no APK was found. '
      'Pass --apk /path/to/$rdPackage.apk or install it manually.',
    );
  }
  await runAdb(serial, ['install', '-r', '-g', '--force-queryable', apkPath]);
  return rdPackage;
}

Future<String> resolveLaunchActivity(String serial, String packageName) async {
  final res = await runAdb(
    serial,
    ['shell', 'cmd', 'package', 'resolve-activity', '--brief', packageName],
  );
  final lines = (res.stdout as String)
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.contains('/'))
      .toList();
  if (lines.isEmpty) {
    throw StateError(
      'Could not resolve launch activity for $packageName; '
      'pass --activity explicitly.',
    );
  }
  return lines.last;
}

Future<void> configureGpuDebugLayers({
  required String serial,
  required String packageName,
  required String rdPackage,
  required String api,
}) async {
  await runAdb(serial, ['shell', 'settings', 'put', 'global', 'enable_gpu_debug_layers', '1']);
  await runAdb(serial, ['shell', 'settings', 'put', 'global', 'gpu_debug_app', packageName]);
  await runAdb(serial, ['shell', 'settings', 'put', 'global', 'gpu_debug_layer_app', rdPackage]);
  if (api == 'gles') {
    await runAdb(serial, [
      'shell',
      'settings',
      'put',
      'global',
      'gpu_debug_layers_gles',
      'libVkLayer_GLES_RenderDoc.so',
    ]);
  } else {
    await runAdb(serial, [
      'shell',
      'settings',
      'put',
      'global',
      'gpu_debug_layers',
      'VK_LAYER_RENDERDOC_Capture',
    ]);
  }
}

Future<void> clearGpuDebugLayers(String serial) async {
  for (final key in const [
    'enable_gpu_debug_layers',
    'gpu_debug_app',
    'gpu_debug_layer_app',
    'gpu_debug_layers',
    'gpu_debug_layers_gles',
  ]) {
    await runAdb(
      serial,
      ['shell', 'settings', 'delete', 'global', key],
      allowFailure: true,
    );
  }
}

Future<String> findTargetControlSocket(
  String serial, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  final socketRe = RegExp(r'@(renderdoc_\d+)');
  while (DateTime.now().isBefore(deadline)) {
    final res = await runAdb(
      serial,
      ['shell', 'cat', '/proc/net/unix'],
      allowFailure: true,
    );
    final matches = socketRe.allMatches(res.stdout as String).toList();
    // Target control sockets use ports 38920..38929 (remote server uses 39920).
    for (final m in matches) {
      final name = m.group(1)!;
      if (name.startsWith('renderdoc_3892')) {
        return name;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  return 'renderdoc_38920';
}

Future<bool> _isRemoteServerListening(String serial) async {
  final res = await runAdb(
    serial,
    ['shell', 'cat', '/proc/net/unix'],
    allowFailure: true,
  );
  return (res.stdout as String).contains('@renderdoc_39920');
}

Future<AndroidRemoteReplayHandle> prepareRemoteReplay({
  required String serial,
  required String localCapturePath,
  String? remotePathOverride,
  String? explicitApkPath,
}) async {
  final rdPackage = await ensureRenderDocInstalled(
    serial,
    explicitApkPath: explicitApkPath,
  );

  if (!await _isRemoteServerListening(serial)) {
    await runAdb(serial, [
      'shell',
      'am',
      'start',
      '-n',
      '$rdPackage/.Loader',
      '-e',
      'renderdoccmd',
      'remoteserver',
    ]);
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      if (await _isRemoteServerListening(serial)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }

  final targetRemotePath = remotePathOverride ??
      '/sdcard/Android/media/$rdPackage/files/impeller_replay.rdc';

  final localFile = File(localCapturePath);
  if (localFile.existsSync()) {
    await runAdb(serial, [
      'shell',
      'mkdir',
      '-p',
      File(targetRemotePath).parent.path,
    ]);
    await runAdb(serial, ['push', localFile.absolute.path, targetRemotePath]);
  }

  final localPort = await findFreeLocalPort();
  await runAdb(serial, [
    'forward',
    'tcp:$localPort',
    'localabstract:renderdoc_39920',
  ]);

  return AndroidRemoteReplayHandle(
    remoteUrl: '127.0.0.1:$localPort',
    remotePath: targetRemotePath,
    localPort: localPort,
    serial: serial,
  );
}
