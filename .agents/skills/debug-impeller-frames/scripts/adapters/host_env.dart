// Shared cross-platform host environment, PATH lookup, and Python launcher
// helpers for debug-impeller-frames (CLI, MCP server, and Android ADB adapter).

import 'dart:io';

/// Returns the first non-empty home directory from `HOME` or `USERPROFILE`.
String resolveUserHome({Map<String, String>? env}) {
  final source = env ?? Platform.environment;
  for (final key in const <String>['HOME', 'USERPROFILE']) {
    final val = source[key];
    if (val != null && val.isNotEmpty) return val;
  }
  return '';
}

/// Prepends [entry] to a `PATH`/`PYTHONPATH`-style string using `;` on Windows
/// and `:` on POSIX.
String prependPathEntry(
  String existing,
  String entry, {
  required bool isWindows,
}) {
  if (existing.isEmpty) return entry;
  final sep = isWindows ? ';' : ':';
  return '$entry$sep$existing';
}

/// Resolves the RenderDoc Python directory from `RENDERDOC_PYTHON_DIR` or
/// `<home>/.renderdoc_python`, returning empty string if neither is set.
String resolveRenderDocPythonDir({Map<String, String>? env, bool? isWindows}) {
  final source = env ?? Platform.environment;
  final win = isWindows ?? Platform.isWindows;
  final explicit = source['RENDERDOC_PYTHON_DIR'];
  if (explicit != null && explicit.isNotEmpty) return explicit;
  final home = resolveUserHome(env: source);
  if (home.isEmpty) return '';
  final sep = win ? r'\' : '/';
  return '$home$sep.renderdoc_python';
}

/// Searches `PATH` for [binary]. On Windows, strips surrounding quotes from
/// `PATH` entries and checks `.exe`, `.cmd`, and `.bat` suffixes (skipping
/// extensionless POSIX scripts that `CreateProcessW` cannot launch).
String? whichExecutable(
  String binary, {
  bool? isWindows,
  Map<String, String>? env,
}) {
  final win = isWindows ?? Platform.isWindows;
  final source = env ?? Platform.environment;
  final pathEnv = source['PATH'] ?? source['Path'] ?? '';
  final sep = win ? ';' : ':';
  final pathSep = win ? r'\' : '/';
  final suffixes = win && !binary.contains('.')
      ? const <String>['.exe', '.cmd', '.bat']
      : const <String>[''];
  for (var dir in pathEnv.split(sep)) {
    dir = dir.trim();
    if (win && dir.length >= 2 && dir.startsWith('"') && dir.endsWith('"')) {
      dir = dir.substring(1, dir.length - 1);
    }
    if (dir.isEmpty) continue;
    for (final suffix in suffixes) {
      final candidate = File('$dir$pathSep$binary$suffix');
      if (candidate.existsSync()) {
        return candidate.path;
      }
    }
  }
  return null;
}

({String exe, List<String> prefixArgs}) _wrapResolvedPython(
  String resolvedPath,
  List<String> extraArgs, {
  required bool isWindows,
}) {
  final lower = resolvedPath.toLowerCase();
  if (isWindows && (lower.endsWith('.bat') || lower.endsWith('.cmd'))) {
    return (
      exe: 'cmd.exe',
      prefixArgs: <String>['/d', '/c', resolvedPath, ...extraArgs],
    );
  }
  return (exe: resolvedPath, prefixArgs: extraArgs);
}

bool _defaultProbePythonVersion(String exe, List<String> prefixArgs) {
  try {
    final res = Process.runSync(exe, <String>[...prefixArgs, '--version']);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Resolves the Python 3 launcher command for `renderdoc_bridge.py`.
///
/// On Windows, returns the full resolved executable path (wrapping `.bat`/`.cmd`
/// shims via `cmd.exe /d /c`), probes candidates with `--version` to skip
/// non-functional Microsoft Store stubs (exit 9009), and falls back consistently
/// to `python`.
({String exe, List<String> prefixArgs}) resolvePythonCommand({
  required bool isWindows,
  String? Function(String)? whichLookup,
  bool Function(String exe, List<String> prefixArgs)? probeVersion,
}) {
  if (!isWindows) {
    return (exe: 'python3', prefixArgs: const <String>[]);
  }
  final lookup = whichLookup ?? (String b) => whichExecutable(b, isWindows: true);
  final probe = probeVersion ??
      (whichLookup == null ? _defaultProbePythonVersion : (_, __) => true);

  const candidates = <({String name, List<String> extraArgs})>[
    (name: 'python', extraArgs: <String>[]),
    (name: 'python3', extraArgs: <String>[]),
    (name: 'py', extraArgs: <String>['-3']),
  ];
  for (final c in candidates) {
    final resolved = lookup(c.name);
    if (resolved == null) continue;
    final cmd = _wrapResolvedPython(resolved, c.extraArgs, isWindows: true);
    if (probe(cmd.exe, cmd.prefixArgs)) return cmd;
  }
  // Fallback probes for Store-only Python installs whose reparse points return
  // false from File.existsSync().
  if (whichLookup == null) {
    for (final c in candidates) {
      if (probe(c.name, c.extraArgs)) {
        return (exe: c.name, prefixArgs: c.extraArgs);
      }
    }
  }
  return (exe: 'python', prefixArgs: const <String>[]);
}

/// Builds the child environment for launching `renderdoc_bridge.py`.
Map<String, String> buildRenderDocBridgeEnv({
  Map<String, String>? baseEnv,
  String? icdPath,
  bool? isWindows,
}) {
  final win = isWindows ?? Platform.isWindows;
  final env = Map<String, String>.from(baseEnv ?? Platform.environment);
  env.putIfAbsent('PYTHONUTF8', () => '1');

  final rdDir = resolveRenderDocPythonDir(env: env, isWindows: win);
  if (rdDir.isNotEmpty && Directory(rdDir).existsSync()) {
    env['PYTHONPATH'] = prependPathEntry(
      env['PYTHONPATH'] ?? '',
      rdDir,
      isWindows: win,
    );
  }
  if (icdPath != null && icdPath.isNotEmpty) {
    final absIcd = File(icdPath).absolute.path;
    env['VK_ICD_FILENAMES'] = absIcd;
    env['VK_DRIVER_FILES'] = absIcd;
  }
  return env;
}
