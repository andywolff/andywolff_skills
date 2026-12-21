// Pure-Dart Linux local Perfetto (tracebox / perfetto) orchestration for
// Impeller GPU profiling on Linux hosts.

import 'dart:convert';
import 'dart:io';

Future<String?> _which(String binary) async {
  final res = await Process.run(
    Platform.isWindows ? 'where' : 'which',
    <String>[binary],
  );
  if (res.exitCode != 0) return null;
  final first = (res.stdout as String)
      .split('\n')
      .map((l) => l.trim())
      .firstWhere((l) => l.isNotEmpty, orElse: () => '');
  return first.isEmpty ? null : first;
}

Future<String?> resolveLinuxPerfettoPath(String? explicitPath) async {
  if (explicitPath != null && explicitPath.isNotEmpty) {
    return File(explicitPath).existsSync() ? explicitPath : null;
  }
  final envPath = Platform.environment['PERFETTO_BIN'];
  if (envPath != null && envPath.isNotEmpty && File(envPath).existsSync()) {
    return envPath;
  }

  for (final name in const <String>['tracebox', 'perfetto']) {
    final found = await _which(name);
    if (found != null) return found;
  }

  final home = Platform.environment['HOME'] ?? '';
  if (home.isNotEmpty) {
    final candidates = <String>[
      '$home/.local/share/perfetto/tracebox',
      '$home/.local/share/perfetto/perfetto',
      '$home/.local/bin/tracebox',
      '$home/.local/bin/perfetto',
      '$home/bin/tracebox',
      '$home/bin/perfetto',
    ];
    for (final candidate in candidates) {
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}

Future<Map<String, dynamic>> probeLinuxEnvironment() async {
  final renderNodes = <String>[];
  final driDir = Directory('/dev/dri');
  if (driDir.existsSync()) {
    try {
      for (final entity in driDir.listSync()) {
        final name = entity.path.split(Platform.pathSeparator).last;
        if (name.startsWith('renderD') || name.startsWith('card')) {
          renderNodes.add(entity.path);
        }
      }
      renderNodes.sort();
    } catch (_) {
      // Ignore permission errors enumerating /dev/dri.
    }
  }

  final ppsProducerPath = await _which('pps-producer');
  final ftraceReadable = _isTracefsReadable();

  return <String, dynamic>{
    'dri_nodes': renderNodes,
    'has_hardware_gpu_node': renderNodes.any((p) => p.contains('renderD')),
    'pps_producer_path': ppsProducerPath,
    'ftrace_readable': ftraceReadable,
  };
}

bool _isTracefsReadable() {
  for (final path in const <String>[
    '/sys/kernel/tracing/trace_marker',
    '/sys/kernel/debug/tracing/trace_marker',
  ]) {
    try {
      final file = File(path);
      if (file.existsSync()) {
        final raf = file.openSync(mode: FileMode.read);
        raf.closeSync();
        return true;
      }
    } catch (_) {
      // Tracefs is typically root-only unless explicitly granted.
    }
  }
  return false;
}

Future<int> captureLinuxPerfettoTrace({
  required String perfettoBinPath,
  required String pbtxConfig,
  required String localOutputPath,
}) async {
  final outFile = File(localOutputPath);
  outFile.parent.createSync(recursive: true);

  final proc = await Process.start(
    perfettoBinPath,
    <String>['--txt', '-c', '-', '-o', outFile.absolute.path],
  );
  final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
  final stderrFuture = proc.stderr.transform(utf8.decoder).join();

  proc.stdin.write(pbtxConfig);
  await proc.stdin.close();

  final exitCode = await proc.exitCode;
  final stdoutText = await stdoutFuture;
  final stderrText = await stderrFuture;

  if (exitCode != 0) {
    throw StateError(
      'Linux perfetto capture failed (exit $exitCode): '
      '${stderrText.trim()} ${stdoutText.trim()}'.trim(),
    );
  }

  if (!outFile.existsSync()) {
    throw StateError('Captured trace file not found at ${outFile.path}');
  }
  return outFile.lengthSync();
}
