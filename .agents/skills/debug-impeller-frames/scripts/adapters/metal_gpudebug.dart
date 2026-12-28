// Pure-Dart Metal frame debugging adapter backed by Apple's `gpudebug` and
// `gpucapture` command-line utilities on macOS.
//
// Emits canonical `schema_version: 1` Impeller frame JSON so `frame_debug.dart`
// can inspect, dump, and diff `.gputrace` bundles uniformly alongside RenderDoc.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const _maxBatchCommands = 80;
const _maxChildLogChars = 65536;
final _safeNodePathRe = RegExp(r'^[A-Za-z0-9_./:@\[\]-]+$');

/// Resolves a macOS GPU CLI binary (`gpudebug` or `gpucapture`), falling back
/// to `/usr/bin/<name>` if `PATH` lookup is restricted. Returns `null` on
/// non-macOS platforms.
Future<String?> resolveMacGpuTool(String name) async {
  if (!Platform.isMacOS) return null;
  try {
    final xcrun = await Process.run('xcrun', ['--find', name])
        .timeout(const Duration(seconds: 10));
    if (xcrun.exitCode == 0) {
      final path = (xcrun.stdout as String).trim();
      if (path.isNotEmpty && File(path).existsSync()) {
        return path;
      }
    }
  } on ProcessException {
    // Fall through to standard system paths.
  } on TimeoutException {
    // Fall through to standard system paths.
  }

  final fallback = File('/usr/bin/$name');
  if (fallback.existsSync()) {
    return fallback.path;
  }
  return null;
}

/// Validates that a `gpudebug` node name or path contains no whitespace or
/// command-splitting characters before interpolating into `-c`.
String validateSafeNodePath(String path) {
  if (path.isEmpty || !_safeNodePathRe.hasMatch(path)) {
    throw ArgumentError.value(
      path,
      'path',
      'Unsafe gpudebug node path (contains whitespace or invalid characters)',
    );
  }
  return path;
}

/// Parses a stream of concatenated JSON objects (single-line or pretty-printed)
/// from `gpudebug --json` stdout, ignoring non-JSON preamble lines (including
/// stray `{` characters in diagnostic output).
List<Map<String, dynamic>> parseJsonObjects(String raw) {
  final results = <Map<String, dynamic>>[];
  var i = 0;

  while (i < raw.length) {
    final start = raw.indexOf('{', i);
    if (start < 0) break;

    final end = _findMatchingBrace(raw, start);
    if (end < 0) {
      // Unclosed `{` in preamble: advance past it so subsequent valid objects
      // can still be parsed.
      i = start + 1;
      continue;
    }

    final slice = raw.substring(start, end + 1);
    try {
      final decoded = jsonDecode(slice);
      if (decoded is Map<String, dynamic>) {
        results.add(decoded);
        i = end + 1;
        continue;
      }
    } catch (_) {
      // Malformed non-JSON braces in preamble; try again after `start`.
    }
    i = start + 1;
  }
  return results;
}

int _findMatchingBrace(String raw, int openIdx) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (var i = openIdx; i < raw.length; i++) {
    final ch = raw.codeUnitAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch == 0x5C /* \ */) {
        escaped = true;
      } else if (ch == 0x22 /* " */) {
        inString = false;
      }
      continue;
    }
    if (ch == 0x22 /* " */) {
      inString = true;
      continue;
    }
    if (ch == 0x7B /* { */) {
      depth++;
    } else if (ch == 0x7D /* } */) {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

/// Extracts a `gpudebug` session ID from a dedicated `Session <id> created.`
/// status line.
String? parseSessionId(String output) {
  final match =
      RegExp(r'^\s*Session\s+(\d+)\s+created\.\s*$', multiLine: true)
          .firstMatch(output);
  return match?.group(1);
}

/// Parses human-readable byte sizes emitted by `gpudebug` (for example
/// `"0 bytes"`, `"1,048,576 bytes"`, `"1000 KiB"`, `"12.5 MiB"`, `"1.5 TiB"`).
int parseByteSize(String? raw) {
  if (raw == null) return 0;
  final trimmed = raw.trim().replaceAll(',', '');
  if (trimmed.isEmpty) return 0;
  final match = RegExp(
    r'^([0-9]+(?:\.[0-9]+)?)\s*(bytes?|B|KiB|KB|MiB|MB|GiB|GB|TiB|TB)?(?:\s|$|\()',
    caseSensitive: false,
  ).firstMatch(trimmed);
  if (match == null) return 0;
  final value = double.tryParse(match.group(1)!) ?? 0;
  if (!value.isFinite) return 0;
  final unit = (match.group(2) ?? 'b').toLowerCase();
  double bytes;
  switch (unit) {
    case 'b':
    case 'byte':
    case 'bytes':
      bytes = value;
      break;
    case 'kib':
      bytes = value * 1024;
      break;
    case 'kb':
      bytes = value * 1000;
      break;
    case 'mib':
      bytes = value * 1024 * 1024;
      break;
    case 'mb':
      bytes = value * 1000 * 1000;
      break;
    case 'gib':
      bytes = value * 1024 * 1024 * 1024;
      break;
    case 'gb':
      bytes = value * 1000 * 1000 * 1000;
      break;
    case 'tib':
      bytes = value * 1024 * 1024 * 1024 * 1024;
      break;
    case 'tb':
      bytes = value * 1000 * 1000 * 1000 * 1000;
      break;
    default:
      bytes = value;
  }
  if (!bytes.isFinite) return 0;
  return bytes.round();
}

/// Parses `"2048x1536"`, `"2048×1536 [4x MSAA]"`, `"512x128x4"`, or `"256"`
/// into `[width, height, depth]`.
List<int> parseDimensions(String? raw) {
  if (raw == null || raw.trim().isEmpty) return [0, 0, 1];
  final match = RegExp(r'(\d+)(?:\s*[xX×]\s*(\d+)(?:\s*[xX×]\s*(\d+))?)?')
      .firstMatch(raw.trim());
  if (match == null) return [0, 0, 1];
  final w = int.tryParse(match.group(1)!) ?? 0;
  final h = match.group(2) != null ? (int.tryParse(match.group(2)!) ?? 0) : 1;
  final d = match.group(3) != null ? (int.tryParse(match.group(3)!) ?? 1) : 1;
  return [w, h, d];
}

/// Strips surrounding double quotes from `gpudebug` label strings.
String stripQuotes(String s) {
  final t = s.trim();
  if (t.length >= 2 && t.startsWith('"') && t.endsWith('"')) {
    return t.substring(1, t.length - 1);
  }
  return t;
}

/// Extracts the string values from a `gpudebug` JSON child node.
List<String> extractNodeValues(Map<String, dynamic> node) {
  final raw = node['values'];
  if (raw is! List) return const [];
  final out = <String>[];
  for (final item in raw) {
    if (item is Map<String, dynamic> && item['value'] != null) {
      out.add(item['value'].toString());
    } else if (item != null) {
      out.add(item.toString());
    }
  }
  return out;
}

/// Parses an API call link such as `"api_calls/api22"` into integer EID `22`.
int? parseEidFromApiLink(String? apiLink) {
  if (apiLink == null) return null;
  final match = RegExp(r'(?:^|/)api(\d+)/?$').firstMatch(apiLink.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

/// Extracts `@texN`, `@bufN`, `@rpsN`, or `@dssN` from a summary string.
String? extractResourceRef(String? text) {
  if (text == null) return null;
  final match = RegExp(r'(?:^|[\s(\[,])@([a-zA-Z]+\d+)').firstMatch(text);
  return match?.group(1);
}

bool _parseBoolFlag(String? raw) {
  if (raw == null) return false;
  final lower = raw.trim().toLowerCase();
  return lower == 'yes' || lower == 'true' || lower == '1';
}

/// Converts a Metal color write mask string (`"RGBA"`, `"RG"`, `"None"`, or
/// integer) to the canonical RenderDoc-compatible bitmask (`R=1, G=2, B=4, A=8`).
int parseWriteMask(String raw) {
  final trimmed = raw.trim();
  final asInt = int.tryParse(trimmed);
  if (asInt != null) return asInt;
  final upper = trimmed.toUpperCase();
  if (upper == 'NONE' || upper == '0' || upper.isEmpty) return 0;
  if (upper == 'ALL') return 15;
  var mask = 0;
  if (upper.contains('R')) mask |= 1;
  if (upper.contains('G')) mask |= 2;
  if (upper.contains('B')) mask |= 4;
  if (upper.contains('A')) mask |= 8;
  return mask;
}

/// Parses a `gpudebug` texture `info` JSON map into a canonical `schema_version: 1`
/// texture entry.
Map<String, dynamic> parseTextureInfo(
  String id,
  Map<String, dynamic> info, {
  String? fallbackName,
}) {
  final dims = parseDimensions(info['dimensions']?.toString());
  final rawLabel = info['label']?.toString();
  final label = (rawLabel == null || rawLabel.isEmpty || rawLabel == '(none)')
      ? (fallbackName ?? id)
      : rawLabel;
  final mips = int.tryParse(info['mipmapLevelCount']?.toString() ?? '') ?? 1;
  final samples = int.tryParse(info['sampleCount']?.toString() ?? '') ?? 1;
  final byteSize = parseByteSize(info['allocatedSize']?.toString());
  return {
    'id': id,
    'name': label,
    'width': dims[0],
    'height': dims[1],
    'depth': dims[2],
    'mips': mips,
    'ms_samp': samples,
    'format': info['pixelFormat']?.toString() ?? 'Unknown',
    'byte_size': byteSize,
  };
}

/// Parses a `gpudebug` buffer `info` JSON map into a canonical `schema_version: 1`
/// buffer entry.
Map<String, dynamic> parseBufferInfo(
  String id,
  Map<String, dynamic> info, {
  String? fallbackName,
}) {
  final rawLabel = info['label']?.toString();
  final label = (rawLabel == null || rawLabel.isEmpty || rawLabel == '(none)')
      ? (fallbackName ?? id)
      : rawLabel;
  final lengthBytes = parseByteSize(info['length']?.toString());
  final allocBytes = parseByteSize(info['allocatedSize']?.toString());
  return {
    'id': id,
    'name': label,
    'byte_size': lengthBytes > 0 ? lengthBytes : allocBytes,
  };
}

/// Parses `info pipeline`'s `colorAttachments` text block into canonical
/// `color_blends` entries matching RenderDoc's nested `color_blend`/`alpha_blend`
/// and integer `write_mask` shape.
List<Map<String, dynamic>> parseColorAttachments(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const [];
  final blends = <Map<String, dynamic>>[];
  Map<String, dynamic>? current;

  for (final line in const LineSplitter().convert(raw)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final headerMatch = RegExp(r'^color(\d+):\s*(.*)$').firstMatch(trimmed);
    if (headerMatch != null) {
      if (current != null) blends.add(current);
      final inlineFormat = headerMatch.group(2)?.trim() ?? '';
      current = {
        'attachment': int.parse(headerMatch.group(1)!),
        'enabled': false,
        'color_blend': {'src': 'One', 'dst': 'Zero', 'op': 'Add'},
        'alpha_blend': {'src': 'One', 'dst': 'Zero', 'op': 'Add'},
        'write_mask': 15,
        'write_mask_str': 'RGBA',
        if (inlineFormat.isNotEmpty) 'format': inlineFormat,
      };
      continue;
    }
    if (current == null) continue;
    final kvIdx = trimmed.indexOf(':');
    if (kvIdx < 0) continue;
    final key = trimmed.substring(0, kvIdx).trim();
    final val = trimmed.substring(kvIdx + 1).trim();
    final colorBlend = current['color_blend'] as Map<String, dynamic>;
    final alphaBlend = current['alpha_blend'] as Map<String, dynamic>;
    switch (key) {
      case 'format':
        current['format'] = val;
        break;
      case 'blendEnabled':
        current['enabled'] = _parseBoolFlag(val);
        break;
      case 'srcRGB':
        colorBlend['src'] = val;
        break;
      case 'dstRGB':
        colorBlend['dst'] = val;
        break;
      case 'opRGB':
        colorBlend['op'] = val;
        break;
      case 'srcAlpha':
        alphaBlend['src'] = val;
        break;
      case 'dstAlpha':
        alphaBlend['dst'] = val;
        break;
      case 'opAlpha':
        alphaBlend['op'] = val;
        break;
      case 'writeMask':
        current['write_mask'] = parseWriteMask(val);
        current['write_mask_str'] = val;
        break;
    }
  }
  if (current != null) blends.add(current);
  return blends;
}

int? _tryParseMaskInt(String raw) {
  final t = raw.trim();
  if (t.startsWith('0x') || t.startsWith('0X')) {
    return int.tryParse(t.substring(2), radix: 16);
  }
  return int.tryParse(t);
}

/// Parses a `gpudebug` stencil summary such as
/// `"Always, fail=Keep, zFail=Keep, pass=Keep"`.
Map<String, dynamic> parseStencilFace(String? raw) {
  if (raw == null) return {};
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.toLowerCase() == '(none)' ||
      trimmed.toLowerCase() == 'none') {
    return {};
  }
  final parts = trimmed.split(',').map((e) => e.trim()).toList();
  final out = <String, dynamic>{};
  if (parts.isNotEmpty && !parts[0].contains('=')) {
    out['func'] = parts[0];
  }
  for (final p in parts) {
    final eq = p.indexOf('=');
    if (eq > 0) {
      final k = p.substring(0, eq).trim();
      final v = p.substring(eq + 1).trim();
      if (k == 'func') out['func'] = v;
      if (k == 'fail') out['fail_op'] = v;
      if (k == 'zFail') out['depth_fail_op'] = v;
      if (k == 'pass') out['pass_op'] = v;
      if (k == 'readMask') out['compare_mask'] = _tryParseMaskInt(v) ?? v;
      if (k == 'writeMask') out['write_mask'] = _tryParseMaskInt(v) ?? v;
    }
  }
  return out;
}

/// Parses `gpudebug --list-devices` tabular output into structured device maps,
/// deriving column boundaries from the header line and omitting device UDIDs.
List<Map<String, dynamic>> parseDevicesTable(String raw) {
  final lines = const LineSplitter().convert(raw);
  int? nameStart;
  int? modelStart;
  int? osStart;
  int? udidStart;

  for (final line in lines) {
    if (line.trimLeft().startsWith('ID') && line.contains('Name')) {
      nameStart = line.indexOf('Name');
      modelStart = line.indexOf('Model');
      osStart = line.indexOf('OS');
      final u = line.indexOf('UDID');
      udidStart = u >= 0 ? u : null;
      break;
    }
  }

  final devices = <Map<String, dynamic>>[];
  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('ID') ||
        trimmed.startsWith('Remote device browsing')) {
      continue;
    }
    if (nameStart != null &&
        modelStart != null &&
        osStart != null &&
        line.length > osStart) {
      final idStr = line.substring(0, nameStart).trim();
      final id = int.tryParse(idStr);
      if (id == null) continue;
      final name = line.substring(nameStart, modelStart).trim();
      final model = line.substring(modelStart, osStart).trim();
      final osEnd =
          (udidStart != null && line.length > udidStart) ? udidStart : line.length;
      final os = line.substring(osStart, osEnd).trim();
      devices.add({
        'id': id,
        'name': name,
        'model': model,
        'os': os,
      });
      continue;
    }
    final match = RegExp(r'^(\d+)\s+(.+?)\s{2,}(.+?)\s{2,}(.+)$')
        .firstMatch(trimmed);
    if (match != null) {
      devices.add({
        'id': int.parse(match.group(1)!),
        'name': match.group(2)!.trim(),
        'model': match.group(3)!.trim(),
        'os': match.group(4)!.trim(),
      });
    }
  }
  return devices;
}

/// Result of executing a single `gpudebug` command.
class GpudebugCommandResult {
  GpudebugCommandResult({
    required this.exitCode,
    required this.objects,
    required this.stderr,
  });

  final int exitCode;
  final List<Map<String, dynamic>> objects;
  final String stderr;

  bool get ok =>
      exitCode == 0 && !objects.any((o) => o.containsKey('error'));
}

/// Abstract client interface for `gpudebug` sessions so `overviewMetal`,
/// `inspectMetal`, and `dumpMetal` can be unit-tested cross-platform with
/// fixture runners.
abstract class GpudebugClient {
  /// Runs a batch of commands and returns parsed JSON objects.
  Future<List<Map<String, dynamic>>> runCommands(
    List<String> commands, {
    bool allowPartialErrors = false,
  });

  /// Runs a single command and returns its exit code, parsed JSON objects, and
  /// stderr without throwing on non-zero exit.
  Future<GpudebugCommandResult> runSingleCommand(String command);

  /// Terminates the underlying session.
  Future<void> close();
}

/// Manages a single `gpudebug` backend session so a `.gputrace` is loaded once
/// across multiple batched `-c` queries and terminated cleanly on [close].
class GpudebugSession implements GpudebugClient {
  GpudebugSession._(this._binary, this.sessionId);

  final String _binary;
  final String sessionId;

  static Future<GpudebugSession> open(
    String tracePath, {
    String? outputDir,
    String? device,
    int idleTimeoutSec = 300,
  }) async {
    if (!Platform.isMacOS) {
      throw UnsupportedError('Metal gpudebug replay requires macOS.');
    }
    final binary = await resolveMacGpuTool('gpudebug');
    if (binary == null) {
      throw StateError(
        'gpudebug not found. Install Xcode Command Line Tools on macOS.',
      );
    }
    final absTrace = _normalizeTracePath(tracePath);
    if (!Directory(absTrace).existsSync() && !File(absTrace).existsSync()) {
      throw StateError('Metal trace not found: $tracePath');
    }

    final args = <String>[
      '-t',
      absTrace,
      '--timeout',
      '$idleTimeoutSec',
      if (outputDir != null && outputDir.isNotEmpty) ...['-o', outputDir],
      if (device != null && device.isNotEmpty) ...['-d', device],
      '--json',
      '-c',
      'list',
    ];
    final proc =
        await Process.run(binary, args).timeout(const Duration(seconds: 120));
    final combined = '${proc.stdout}\n${proc.stderr}';
    final sessionId = parseSessionId(combined);
    if (proc.exitCode != 0 || sessionId == null) {
      if (sessionId != null) {
        try {
          await Process.run(binary, ['--terminate', sessionId]);
        } catch (_) {}
      }
      throw StateError(
        'Failed to open gpudebug session (exit ${proc.exitCode}):\n'
        '${combined.trim()}',
      );
    }
    return GpudebugSession._(binary, sessionId);
  }

  /// Executes commands in chunks (respecting `ARG_MAX`) and returns all parsed
  /// JSON objects in order.
  @override
  Future<List<Map<String, dynamic>>> runCommands(
    List<String> commands, {
    bool allowPartialErrors = false,
  }) async {
    if (commands.isEmpty) return const [];
    final allObjects = <Map<String, dynamic>>[];

    for (var offset = 0; offset < commands.length; offset += _maxBatchCommands) {
      final end = (offset + _maxBatchCommands < commands.length)
          ? offset + _maxBatchCommands
          : commands.length;
      final chunk = commands.sublist(offset, end);
      final args = <String>[
        '-s',
        sessionId,
        '-q',
        '--json',
        for (final cmd in chunk) ...['-c', cmd],
      ];
      final proc = await Process.run(_binary, args)
          .timeout(const Duration(seconds: 120));
      final stdoutStr = proc.stdout as String;
      final stderrStr = proc.stderr as String;
      if (proc.exitCode != 0 && !allowPartialErrors) {
        throw StateError(
          'gpudebug command failed (exit ${proc.exitCode}): '
          '${stderrStr.trim().isNotEmpty ? stderrStr.trim() : stdoutStr.trim()}',
        );
      }
      allObjects.addAll(parseJsonObjects(stdoutStr));
    }
    return allObjects;
  }

  @override
  Future<GpudebugCommandResult> runSingleCommand(String command) async {
    final args = <String>[
      '-s',
      sessionId,
      '-q',
      '--json',
      '-c',
      command,
    ];
    final proc =
        await Process.run(_binary, args).timeout(const Duration(seconds: 120));
    return GpudebugCommandResult(
      exitCode: proc.exitCode,
      objects: parseJsonObjects(proc.stdout as String),
      stderr: (proc.stderr as String).trim(),
    );
  }

  @override
  Future<void> close() async {
    try {
      await Process.run(_binary, ['--terminate', sessionId])
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      // Best-effort cleanup.
    }
  }
}

String _normalizeTracePath(String path) {
  var cleaned = path;
  while (cleaned.length > 1 &&
      (cleaned.endsWith('/') || cleaned.endsWith('\\'))) {
    cleaned = cleaned.substring(0, cleaned.length - 1);
  }
  return Directory(cleaned).absolute.path;
}

String _safeFileStem(String label) {
  final truncated = label.length > 40 ? label.substring(0, 40) : label;
  final sanitized = truncated
      .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  return sanitized.isEmpty ? 'pass' : sanitized;
}

/// Verifies macOS `gpudebug` and `gpucapture` availability.
Future<Map<String, dynamic>> checkMetal() async {
  if (!Platform.isMacOS) {
    return {
      'schema_version': 1,
      'backend': 'metal',
      'ok': false,
      'capture_ok': false,
      'replay_ok': false,
      'platform': Platform.operatingSystem,
      'gpudebug_path': null,
      'gpudebug_version': null,
      'gpucapture_path': null,
      'gpucapture_version': null,
      'devices': const <Map<String, dynamic>>[],
      'error': 'Metal backend requires macOS.',
    };
  }

  final gpudebugPath = await resolveMacGpuTool('gpudebug');
  final gpucapturePath = await resolveMacGpuTool('gpucapture');

  String? gpudebugVersion;
  String? gpucaptureVersion;
  var devices = <Map<String, dynamic>>[];
  String? error;

  if (gpudebugPath != null) {
    try {
      final ver = await Process.run(gpudebugPath, ['--version'])
          .timeout(const Duration(seconds: 10));
      if (ver.exitCode == 0) {
        gpudebugVersion = (ver.stdout as String).trim();
      }
      final dev = await Process.run(gpudebugPath, ['--list-devices'])
          .timeout(const Duration(seconds: 15));
      if (dev.exitCode == 0) {
        devices = parseDevicesTable(dev.stdout as String);
      } else {
        final errText = (dev.stderr as String).trim().isNotEmpty
            ? (dev.stderr as String).trim()
            : (dev.stdout as String).trim();
        error = errText.isNotEmpty
            ? errText
            : 'gpudebug --list-devices failed (exit ${dev.exitCode}).';
      }
    } catch (e) {
      error = 'Failed to run gpudebug: $e';
    }
  } else {
    error = 'gpudebug not found via xcrun --find or /usr/bin/gpudebug.';
  }

  if (gpucapturePath != null) {
    try {
      final ver = await Process.run(gpucapturePath, ['--version'])
          .timeout(const Duration(seconds: 10));
      if (ver.exitCode == 0) {
        gpucaptureVersion = (ver.stdout as String).trim();
      }
    } catch (_) {}
  }

  final replayOk = gpudebugPath != null && error == null;
  final captureOk = gpucapturePath != null && gpucaptureVersion != null;
  return {
    'schema_version': 1,
    'backend': 'metal',
    'ok': replayOk,
    'replay_ok': replayOk,
    'capture_ok': captureOk,
    'platform': Platform.operatingSystem,
    'gpudebug_path': gpudebugPath,
    'gpudebug_version': gpudebugVersion,
    'gpucapture_path': gpucapturePath,
    'gpucapture_version': gpucaptureVersion,
    'devices': devices,
    if (error != null && error.isNotEmpty) 'error': error,
  };
}

/// Checks whether `gpucapture boundaries --pid <pid>` output lists at least one
/// capturable boundary row.
bool hasCapturableBoundaries(String output, int pid) {
  if (!output.contains('boundaries for $pid')) return false;
  return RegExp(
    r'^\s*\d+\s+(?:Device|Queue|Layer|Scope)\b',
    multiLine: true,
  ).hasMatch(output);
}

/// Launches a Metal executable with `MTL_CAPTURE_ENABLED=1` and captures one or
/// more `.gputrace` bundles via `gpucapture`.
Future<Map<String, dynamic>> captureMetal({
  required String exe,
  required String outputPrefix,
  String? workdir,
  String? argsString,
  int count = 1,
  int skipFrames = 1,
  int timeoutSec = 30,
  List<String> extraEnv = const [],
}) async {
  if (!Platform.isMacOS) {
    throw UnsupportedError('Metal capture requires macOS.');
  }
  if (count < 1) {
    throw ArgumentError.value(count, 'count', 'Must be >= 1');
  }
  if (skipFrames < 0) {
    throw ArgumentError.value(skipFrames, 'skipFrames', 'Must be >= 0');
  }
  if (timeoutSec < 1) {
    throw ArgumentError.value(timeoutSec, 'timeoutSec', 'Must be >= 1');
  }

  final gpucapturePath = await resolveMacGpuTool('gpucapture');
  if (gpucapturePath == null) {
    throw StateError(
      'gpucapture not found. Install Xcode Command Line Tools on macOS.',
    );
  }

  final env = Map<String, String>.from(Platform.environment);
  env['MTL_CAPTURE_ENABLED'] = '1';
  for (final item in extraEnv) {
    final eq = item.indexOf('=');
    if (eq <= 0) {
      throw ArgumentError.value(item, 'env', 'Expected KEY=VALUE format');
    }
    env[item.substring(0, eq)] = item.substring(eq + 1);
  }

  final childArgs = splitCommandArgs(argsString ?? '');
  final effectiveWorkdir =
      (workdir != null && workdir.isNotEmpty) ? workdir : null;
  final proc = await Process.start(
    exe,
    childArgs,
    workingDirectory: effectiveWorkdir,
    environment: env,
  );

  // Drain child streams with malformed-UTF8 tolerance and bounded memory.
  final childLog = StringBuffer();
  void appendLog(String chunk) {
    if (childLog.length < _maxChildLogChars) {
      final remaining = _maxChildLogChars - childLog.length;
      childLog.write(
        chunk.length <= remaining ? chunk : chunk.substring(0, remaining),
      );
    }
  }

  final stdoutSub = proc.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(appendLog);
  final stderrSub = proc.stderr
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(appendLog);

  var childExited = false;
  int? childExitCode;
  proc.exitCode.then((code) {
    childExited = true;
    childExitCode = code;
  });

  final stageDir = Directory.systemTemp.createTempSync('impeller_metal_cap_');
  try {
    final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
    var ready = false;
    while (DateTime.now().isBefore(deadline)) {
      if (childExited) {
        throw StateError(
          'Target process (PID ${proc.pid}) exited early with code '
          '$childExitCode before exposing Metal capture boundaries.\n'
          'Output:\n${childLog.toString().trim()}',
        );
      }
      final probe = await Process.run(
        gpucapturePath,
        ['boundaries', '--pid', '${proc.pid}'],
      ).timeout(const Duration(seconds: 10));
      if (probe.exitCode == 0 &&
          hasCapturableBoundaries(probe.stdout as String, proc.pid)) {
        ready = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }

    if (!ready) {
      throw StateError(
        'Target process (PID ${proc.pid}) did not expose capturable Metal '
        'boundaries within ${timeoutSec}s.\nOutput:\n${childLog.toString().trim()}',
      );
    }

    // Time-based warmup delay when skipFrames > 0 so initial setup frames finish.
    if (skipFrames > 0) {
      await Future<void>.delayed(
        Duration(milliseconds: (skipFrames * 200).clamp(100, 3000)),
      );
    }

    final captures = <Map<String, dynamic>>[];
    var normalizedPrefix = outputPrefix;
    while (normalizedPrefix.length > 1 &&
        (normalizedPrefix.endsWith('/') || normalizedPrefix.endsWith('\\'))) {
      normalizedPrefix =
          normalizedPrefix.substring(0, normalizedPrefix.length - 1);
    }
    final baseOut = normalizedPrefix.toLowerCase().endsWith('.gputrace')
        ? normalizedPrefix.substring(
            0, normalizedPrefix.length - '.gputrace'.length)
        : normalizedPrefix;

    for (var frameIdx = 1; frameIdx <= count; frameIdx++) {
      final outPath = count == 1
          ? '$baseOut.gputrace'
          : '${baseOut}_frame$frameIdx.gputrace';
      final absOut = File(outPath).absolute.path;
      Directory(absOut).parent.createSync(recursive: true);

      // Stage into a temp bundle so an existing trace at absOut is never
      // destroyed if gpucapture fails or times out.
      final stagedPath =
          '${stageDir.path}${Platform.pathSeparator}frame_$frameIdx.gputrace';
      late final ProcessResult capProc;
      try {
        capProc = await Process.run(gpucapturePath, [
          'start',
          '--pid',
          '${proc.pid}',
          '--count',
          '1',
          '--output',
          stagedPath,
        ]).timeout(Duration(seconds: timeoutSec));
      } on TimeoutException {
        try {
          await Process.run(
            gpucapturePath,
            ['stop', '--pid', '${proc.pid}'],
          ).timeout(const Duration(seconds: 5));
        } catch (_) {}
        throw StateError(
          'gpucapture start timed out after ${timeoutSec}s for PID ${proc.pid}.',
        );
      }

      if (capProc.exitCode != 0) {
        throw StateError(
          'gpucapture start failed (exit ${capProc.exitCode}):\n'
          '${capProc.stderr}\n${capProc.stdout}',
        );
      }

      final stagedDir = Directory(stagedPath);
      final stagedFile = File(stagedPath);
      if (!stagedDir.existsSync() && !stagedFile.existsSync()) {
        throw StateError(
          'gpucapture start exited 0 but did not write $stagedPath.',
        );
      }

      // Replace destination only after capture succeeded.
      if (Directory(absOut).existsSync()) {
        Directory(absOut).deleteSync(recursive: true);
      } else if (File(absOut).existsSync()) {
        File(absOut).deleteSync();
      }
      if (stagedDir.existsSync()) {
        _moveDirectory(stagedDir, Directory(absOut));
      } else {
        stagedFile.copySync(absOut);
        stagedFile.deleteSync();
      }

      captures.add({
        'frame_number': frameIdx,
        'path': absOut,
      });
    }

    return {
      'schema_version': 1,
      'backend': 'metal',
      'captures': captures,
    };
  } finally {
    if (!childExited) {
      proc.kill(ProcessSignal.sigterm);
      try {
        await proc.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        proc.kill(ProcessSignal.sigkill);
        try {
          await proc.exitCode.timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
    }
    await stdoutSub.cancel();
    await stderrSub.cancel();
    try {
      stageDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

void _moveDirectory(Directory src, Directory dst) {
  try {
    src.renameSync(dst.path);
  } on FileSystemException {
    // Cross-filesystem move fallback (e.g. /var/folders -> /tmp or external volume).
    dst.createSync(recursive: true);
    for (final entity in src.listSync(recursive: false)) {
      final name = entity.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .last;
      final targetPath = '${dst.path}${Platform.pathSeparator}$name';
      if (entity is File) {
        entity.copySync(targetPath);
      } else if (entity is Directory) {
        _moveDirectory(entity, Directory(targetPath));
      }
    }
    src.deleteSync(recursive: true);
  }
}

/// Splits a shell-style argument string respecting single and double quotes.
List<String> splitCommandArgs(String input) {
  final args = <String>[];
  final buf = StringBuffer();
  String? quote;
  var escaped = false;
  var hasToken = false;

  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (escaped) {
      buf.write(ch);
      hasToken = true;
      escaped = false;
      continue;
    }
    if (ch == '\\' && quote != "'") {
      escaped = true;
      continue;
    }
    if (quote != null) {
      if (ch == quote) {
        quote = null;
      } else {
        buf.write(ch);
      }
      hasToken = true;
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      hasToken = true;
      continue;
    }
    if (ch.trim().isEmpty) {
      if (hasToken) {
        args.add(buf.toString());
        buf.clear();
        hasToken = false;
      }
      continue;
    }
    buf.write(ch);
    hasToken = true;
  }
  if (quote != null) {
    throw FormatException('Unclosed quote ($quote) in arguments: $input');
  }
  if (escaped) {
    buf.write('\\');
    hasToken = true;
  }
  if (hasToken) {
    args.add(buf.toString());
  }
  return args;
}

class _DiscoveredDraw {
  _DiscoveredDraw({
    required this.path,
    required this.name,
    required this.shaderSummary,
    required this.markers,
    required this.discoveryOrder,
  });

  final String path;
  final String name;
  final String shaderSummary;
  final List<String> markers;
  final int discoveryOrder;
  int? eid;
  String? selector;
}

class _DiscoveredPass {
  _DiscoveredPass({
    required this.index,
    required this.encoderPath,
    required this.encoderLabel,
  });

  final int index;
  final String encoderPath;
  final String encoderLabel;
  final List<Map<String, dynamic>> colorTargets = [];
  Map<String, dynamic>? depthTarget;
  final List<_DiscoveredDraw> draws = [];
  final Set<int> resolvedSlots = {};
  int clearCount = 0;
}

/// Runs paired commands (`[cmd1, cmd2, ...]`) with strict 1:1 count validation,
/// falling back to individual single-command execution on any mismatch or error
/// so one failing item never shifts subsequent indices.
Future<List<Map<String, dynamic>>> _runAlignedCommands(
  GpudebugClient client,
  List<String> commands,
) async {
  if (commands.isEmpty) return const [];
  try {
    final batch = await client.runCommands(commands);
    if (batch.length == commands.length) {
      return batch;
    }
  } catch (_) {
    // Fall back to per-command execution below.
  }

  final fallback = <Map<String, dynamic>>[];
  for (final cmd in commands) {
    final res = await client.runSingleCommand(cmd);
    if (res.ok && res.objects.isNotEmpty) {
      fallback.add(res.objects.last);
    } else {
      fallback.add(const {});
    }
  }
  return fallback;
}

/// Runs `go <path>` + `list --all` pairs for every path and returns the
/// child list for each path, falling back individually if batch alignment breaks.
Future<List<List<Map<String, dynamic>>>> _listAllChildrenForPaths(
  GpudebugClient client,
  List<String> paths,
) async {
  if (paths.isEmpty) return const [];
  final cmds = <String>[];
  for (final p in paths) {
    final safe = validateSafeNodePath(p);
    cmds.add('go $safe');
    cmds.add('list --all');
  }
  try {
    final res = await client.runCommands(cmds);
    if (res.length == cmds.length) {
      return [
        for (var i = 0; i < paths.length; i++) _childrenOf(res, i * 2 + 1),
      ];
    }
  } catch (_) {
    // Fall back to per-path execution below.
  }

  final out = <List<Map<String, dynamic>>>[];
  for (final p in paths) {
    final safe = validateSafeNodePath(p);
    try {
      final res = await client.runCommands(['go $safe', 'list --all']);
      out.add(res.isNotEmpty ? _childrenOf(res, res.length - 1) : const []);
    } catch (_) {
      out.add(const []);
    }
  }
  return out;
}

/// Builds the canonical `schema_version: 1` `overview` JSON using an open
/// [GpudebugClient]. Exposed for both `dumpMetal` session reuse and unit tests.
Future<Map<String, dynamic>> overviewMetalWithClient(
  GpudebugClient client,
  String absTrace,
) async {
  // 1. Fetch command buffers and resource lists.
  final topLists = await _listAllChildrenForPaths(
    client,
    const ['/commands', '/resources/textures', '/resources/buffers'],
  );
  final cbChildren = topLists[0];
  final texChildren = topLists[1];
  final bufChildren = topLists[2];

  // 2. Fetch detailed info for every texture and buffer with alignment safety.
  final resInfoCmds = <String>[
    for (final t in texChildren)
      'info @${validateSafeNodePath(t['name']?.toString() ?? '')}',
    for (final b in bufChildren)
      'info @${validateSafeNodePath(b['name']?.toString() ?? '')}',
  ];
  final resInfos = await _runAlignedCommands(client, resInfoCmds);

  final textures = <Map<String, dynamic>>[];
  var totalTextureBytes = 0;
  for (var i = 0; i < texChildren.length; i++) {
    final id = texChildren[i]['name']?.toString() ?? 'tex$i';
    final vals = extractNodeValues(texChildren[i]);
    final fallbackName = vals.isNotEmpty ? stripQuotes(vals[0]) : id;
    final parsed = parseTextureInfo(
      id,
      i < resInfos.length ? resInfos[i] : const {},
      fallbackName: fallbackName,
    );
    textures.add(parsed);
    totalTextureBytes += (parsed['byte_size'] as int?) ?? 0;
  }

  final buffers = <Map<String, dynamic>>[];
  var totalBufferBytes = 0;
  for (var i = 0; i < bufChildren.length; i++) {
    final id = bufChildren[i]['name']?.toString() ?? 'buf$i';
    final vals = extractNodeValues(bufChildren[i]);
    final fallbackName = vals.isNotEmpty ? stripQuotes(vals[0]) : id;
    final infoIdx = texChildren.length + i;
    final parsed = parseBufferInfo(
      id,
      infoIdx < resInfos.length ? resInfos[infoIdx] : const {},
      fallbackName: fallbackName,
    );
    buffers.add(parsed);
    totalBufferBytes += (parsed['byte_size'] as int?) ?? 0;
  }

  // 3. Walk command buffers (including nested cb-level debug groups) -> encoders.
  final passes = <_DiscoveredPass>[];
  var copyCount = 0;
  var passIndex = 0;
  var drawOrderCounter = 0;

  final encoderEntries = <({
    String path,
    String name,
    String label,
    List<String> prefixMarkers,
    List<int> orderKey,
  })>[];

  var cbFrontier = <({String path, List<String> markers, List<int> orderKey})>[
    for (var idx = 0; idx < cbChildren.length; idx++)
      (
        path: '/commands/${cbChildren[idx]['name']?.toString() ?? ''}',
        markers: const <String>[],
        orderKey: [idx],
      ),
  ];

  while (cbFrontier.isNotEmpty) {
    final lists = await _listAllChildrenForPaths(
      client,
      [for (final f in cbFrontier) f.path],
    );
    final nextCbFrontier =
        <({String path, List<String> markers, List<int> orderKey})>[];
    for (var i = 0; i < cbFrontier.length; i++) {
      final parent = cbFrontier[i];
      for (var cIdx = 0; cIdx < lists[i].length; cIdx++) {
        final ch = lists[i][cIdx];
        final chName = ch['name']?.toString() ?? '';
        if (chName.isEmpty) continue;
        final vals = extractNodeValues(ch);
        final label = vals.isNotEmpty ? stripQuotes(vals[0]) : chName;
        final childPath = '${parent.path}/$chName';
        final childKey = [...parent.orderKey, cIdx];
        if (chName.startsWith('grp')) {
          nextCbFrontier.add((
            path: childPath,
            markers: [...parent.markers, label],
            orderKey: childKey,
          ));
        } else if (chName.startsWith('re') || chName.startsWith('be')) {
          encoderEntries.add((
            path: childPath,
            name: chName,
            label: label,
            prefixMarkers: parent.markers,
            orderKey: childKey,
          ));
        }
      }
    }
    cbFrontier = nextCbFrontier;
  }

  encoderEntries.sort((a, b) {
    final len = a.orderKey.length < b.orderKey.length
        ? a.orderKey.length
        : b.orderKey.length;
    for (var i = 0; i < len; i++) {
      if (a.orderKey[i] != b.orderKey[i]) {
        return a.orderKey[i].compareTo(b.orderKey[i]);
      }
    }
    return a.orderKey.length.compareTo(b.orderKey.length);
  });

  if (encoderEntries.isNotEmpty) {
    final encLists = await _listAllChildrenForPaths(
      client,
      [for (final enc in encoderEntries) enc.path],
    );

    final reGroupQueue =
        <({_DiscoveredPass pass, String path, List<String> markers})>[];
    final beGroupQueue = <String>[];
    final attachmentInfoRequests =
        <({_DiscoveredPass pass, String path, String attachmentName, int? colorSlot})>[];

    for (var i = 0; i < encoderEntries.length; i++) {
      final enc = encoderEntries[i];
      final children = encLists[i];

      if (enc.name.startsWith('be')) {
        for (final ch in children) {
          final chName = ch['name']?.toString() ?? '';
          if (chName.startsWith('blit')) {
            copyCount++;
          } else if (chName.startsWith('grp')) {
            beGroupQueue.add('${enc.path}/$chName');
          }
        }
        continue;
      }

      if (!enc.name.startsWith('re')) continue;

      final pass = _DiscoveredPass(
        index: passIndex++,
        encoderPath: enc.path,
        encoderLabel: enc.label,
      );
      passes.add(pass);

      for (final ch in children) {
        final chName = ch['name']?.toString() ?? '';
        final vals = extractNodeValues(ch);
        final label = vals.isNotEmpty ? stripQuotes(vals[0]) : chName;
        final summary = vals.length > 1 ? vals[1] : '';

        if (RegExp(r'^color\d+$').hasMatch(chName)) {
          final idx = int.parse(chName.substring(5));
          final ref = extractResourceRef(summary) ?? chName;
          if (idx < 8) {
            pass.colorTargets.add({'id': ref, 'name': label});
            attachmentInfoRequests.add((
              pass: pass,
              path: enc.path,
              attachmentName: chName,
              colorSlot: idx,
            ));
          } else {
            // color10+ are resolve targets (color10 -> slot 0, etc.).
            pass.resolvedSlots.add(idx >= 10 ? idx - 10 : idx);
          }
        } else if (chName == 'depth') {
          final ref = extractResourceRef(summary) ?? chName;
          pass.depthTarget = {'id': ref, 'name': label};
          attachmentInfoRequests.add((
            pass: pass,
            path: enc.path,
            attachmentName: chName,
            colorSlot: null,
          ));
        } else if (chName == 'stencil') {
          if (pass.depthTarget == null) {
            final ref = extractResourceRef(summary) ?? chName;
            pass.depthTarget = {'id': ref, 'name': label};
          }
          attachmentInfoRequests.add((
            pass: pass,
            path: enc.path,
            attachmentName: chName,
            colorSlot: null,
          ));
        } else if (chName.startsWith('grp')) {
          reGroupQueue.add((
            pass: pass,
            path: '${enc.path}/$chName',
            markers: [...enc.prefixMarkers, label],
          ));
        } else if (chName.startsWith('draw')) {
          pass.draws.add(_DiscoveredDraw(
            path: '${enc.path}/$chName',
            name: chName,
            shaderSummary: label,
            markers: enc.prefixMarkers,
            discoveryOrder: drawOrderCounter++,
          ));
        }
      }
    }

    // Expand nested debug groups inside blit encoders.
    var beFrontier = beGroupQueue;
    while (beFrontier.isNotEmpty) {
      final lists = await _listAllChildrenForPaths(client, beFrontier);
      final next = <String>[];
      for (var i = 0; i < beFrontier.length; i++) {
        for (final ch in lists[i]) {
          final chName = ch['name']?.toString() ?? '';
          if (chName.startsWith('blit')) {
            copyCount++;
          } else if (chName.startsWith('grp')) {
            next.add('${beFrontier[i]}/$chName');
          }
        }
      }
      beFrontier = next;
    }

    // Expand nested debug groups inside render encoders.
    var reFrontier = reGroupQueue;
    while (reFrontier.isNotEmpty) {
      final lists = await _listAllChildrenForPaths(
        client,
        [for (final f in reFrontier) f.path],
      );
      final next = <({_DiscoveredPass pass, String path, List<String> markers})>[];
      for (var i = 0; i < reFrontier.length; i++) {
        final item = reFrontier[i];
        for (final ch in lists[i]) {
          final chName = ch['name']?.toString() ?? '';
          final vals = extractNodeValues(ch);
          final label = vals.isNotEmpty ? stripQuotes(vals[0]) : chName;
          if (chName.startsWith('grp')) {
            next.add((
              pass: item.pass,
              path: '${item.path}/$chName',
              markers: [...item.markers, label],
            ));
          } else if (chName.startsWith('draw')) {
            item.pass.draws.add(_DiscoveredDraw(
              path: '${item.path}/$chName',
              name: chName,
              shaderSummary: label,
              markers: item.markers,
              discoveryOrder: drawOrderCounter++,
            ));
          }
        }
      }
      reFrontier = next;
    }

    // Fetch attachment load/store actions to compute clear_count/resolve_count.
    if (attachmentInfoRequests.isNotEmpty) {
      final attCmds = <String>[];
      for (final req in attachmentInfoRequests) {
        attCmds.add('go ${validateSafeNodePath(req.path)}');
        attCmds.add('info ${validateSafeNodePath(req.attachmentName)}');
      }
      final attResults = await _runAlignedCommands(client, attCmds);
      for (var i = 0; i < attachmentInfoRequests.length; i++) {
        final req = attachmentInfoRequests[i];
        final info =
            (i * 2 + 1) < attResults.length ? attResults[i * 2 + 1] : const {};
        final loadAction = info['loadAction']?.toString() ?? '';
        final storeAction = info['storeAction']?.toString() ?? '';
        if (loadAction.toLowerCase() == 'clear') {
          req.pass.clearCount++;
        }
        if (req.colorSlot != null &&
            storeAction.toLowerCase().contains('resolve')) {
          req.pass.resolvedSlots.add(req.colorSlot!);
        }
      }
    }

    // Fetch draw EIDs (from links.a) and Metal selectors.
    final allDraws = [for (final p in passes) ...p.draws];
    if (allDraws.isNotEmpty) {
      final drawCmds = <String>[];
      for (final d in allDraws) {
        drawCmds.add('go ${validateSafeNodePath(d.path)}');
        drawCmds.add('info');
      }
      final drawResults = await _runAlignedCommands(client, drawCmds);
      for (var i = 0; i < allDraws.length; i++) {
        final goObj =
            (i * 2) < drawResults.length ? drawResults[i * 2] : const {};
        final infoObj = (i * 2 + 1) < drawResults.length
            ? drawResults[i * 2 + 1]
            : const {};
        final links = goObj['links'] as Map<String, dynamic>?;
        allDraws[i].eid = parseEidFromApiLink(links?['a']?.toString());
        allDraws[i].selector = infoObj['text']?.toString();
      }
    }
  }

  // 4. Sort draws chronologically by EID and assemble canonical render_passes.
  var totalDraws = 0;
  var totalClears = 0;
  var totalResolves = 0;
  final renderPassesJson = <Map<String, dynamic>>[];

  for (final p in passes) {
    p.draws.sort((a, b) {
      if (a.eid != null && b.eid != null && a.eid != b.eid) {
        return a.eid!.compareTo(b.eid!);
      }
      return a.discoveryOrder.compareTo(b.discoveryOrder);
    });

    final passLabel = p.colorTargets.isNotEmpty
        ? (p.colorTargets.first['name'] as String)
        : (p.depthTarget != null
            ? (p.depthTarget!['name'] as String)
            : p.encoderLabel);
    final eids = p.draws.map((d) => d.eid).whereType<int>().toList();
    final startEid = eids.isNotEmpty ? eids.first : null;
    final endEid = eids.isNotEmpty ? eids.last : null;
    final resolveCount = p.resolvedSlots.length;

    totalDraws += p.draws.length;
    totalClears += p.clearCount;
    totalResolves += resolveCount;

    renderPassesJson.add({
      'index': p.index,
      'label': passLabel,
      'encoder_label': p.encoderLabel,
      'encoder_path': p.encoderPath,
      'start_eid': startEid ?? 0,
      'end_eid': endEid ?? 0,
      'last_draw_eid': endEid,
      'draw_count': p.draws.length,
      'clear_count': p.clearCount,
      'resolve_count': resolveCount,
      'color_targets': p.colorTargets,
      'depth_target': p.depthTarget,
      'draws': [
        for (final d in p.draws)
          {
            'eid': d.eid ?? 0,
            'name': d.selector ?? d.shaderSummary,
            'markers': d.markers,
            'path': d.path,
          },
      ],
    });
  }

  return {
    'schema_version': 1,
    'backend': 'metal',
    'capture_path': absTrace,
    'graphics_api': 'Metal',
    'summary': {
      'render_pass_count': renderPassesJson.length,
      'draw_call_count': totalDraws,
      'clear_count': totalClears,
      'copy_count': copyCount,
      'resolve_count': totalResolves,
      'texture_count': textures.length,
      'total_texture_bytes': totalTextureBytes,
      'buffer_count': buffers.length,
      'total_buffer_bytes': totalBufferBytes,
    },
    'render_passes': renderPassesJson,
    'textures': textures,
    'buffers': buffers,
  };
}

/// Builds the canonical `schema_version: 1` `overview` JSON for a `.gputrace`.
Future<Map<String, dynamic>> overviewMetal(
  String tracePath, {
  String? device,
}) async {
  final absTrace = _normalizeTracePath(tracePath);
  final session = await GpudebugSession.open(absTrace, device: device);
  try {
    return await overviewMetalWithClient(session, absTrace);
  } finally {
    await session.close();
  }
}

/// Inspects pipeline, depth/stencil, blend, and shader state at [eid] using an
/// open [GpudebugClient].
Future<Map<String, dynamic>> inspectMetalWithClient(
  GpudebugClient client,
  String tracePath, {
  required int eid,
  bool includeDisasm = false,
}) async {
  final nav = await client.runCommands([
    'go /api_calls/api$eid',
    'go :d',
    'list --all',
    'info',
    'info pipeline',
  ]);
  if (nav.length < 5) {
    throw StateError(
      'Event ID $eid is not a navigable Metal draw/dispatch call in $tracePath.',
    );
  }

  final apiLinkObj = nav[0];
  final drawListObj = nav[2];
  final drawInfo = nav[3];
  final pipeInfo = nav[4];
  final links = apiLinkObj['links'] as Map<String, dynamic>?;
  final rawDrawPath = links?['d']?.toString() ?? '';
  final absDrawPath = rawDrawPath.isEmpty
      ? ''
      : (rawDrawPath.startsWith('/') ? rawDrawPath : '/$rawDrawPath');

  final drawChildren = (drawListObj['children'] as List<dynamic>?)
          ?.whereType<Map<String, dynamic>>()
          .toList() ??
      const [];
  final dssRef = extractResourceRef(drawInfo['Depth stencil state']?.toString());
  final hasColor0 = drawChildren.any((c) => c['name'] == 'color0');
  final hasVertex = drawChildren.any((c) => c['name'] == 'vertex');
  final hasFragment = drawChildren.any((c) => c['name'] == 'fragment');

  // Execute optional queries independently with absolute paths so a single
  // failure never shifts another field's JSON object.
  Map<String, dynamic> dssInfo = const {};
  if (dssRef != null) {
    final res = await client.runSingleCommand(
      'info @${validateSafeNodePath(dssRef)}',
    );
    if (res.ok && res.objects.isNotEmpty) {
      dssInfo = res.objects.last;
    }
  }

  Map<String, dynamic> color0Info = const {};
  if (hasColor0 && absDrawPath.isNotEmpty) {
    try {
      final res = await client.runCommands([
        'go ${validateSafeNodePath(absDrawPath)}',
        'info color0',
      ]);
      if (res.length == 2) {
        color0Info = res[1];
      }
    } catch (_) {}
  }

  List<Map<String, dynamic>> vertexChildren = const [];
  if (hasVertex && absDrawPath.isNotEmpty) {
    final lists = await _listAllChildrenForPaths(
      client,
      ['$absDrawPath/vertex'],
    );
    vertexChildren = lists.first;
  }

  List<Map<String, dynamic>> fragmentChildren = const [];
  if (hasFragment && absDrawPath.isNotEmpty) {
    final lists = await _listAllChildrenForPaths(
      client,
      ['$absDrawPath/fragment'],
    );
    fragmentChildren = lists.first;
  }

  final colorBlends =
      parseColorAttachments(pipeInfo['colorAttachments']?.toString());

  final stencilRef = _parseStencilRef(drawInfo);
  final frontFace = parseStencilFace(dssInfo['frontFaceStencil']?.toString());
  final backFace = parseStencilFace(dssInfo['backFaceStencil']?.toString());
  if (stencilRef != null) {
    if (frontFace.isNotEmpty) frontFace['ref'] = stencilRef;
    if (backFace.isNotEmpty) backFace['ref'] = stencilRef;
  }
  final depthFunction = dssInfo['depthCompareFunction']?.toString() ?? 'Unknown';
  final depthWriteEnable = _parseBoolFlag(dssInfo['depthWriteEnabled']?.toString());
  final stencilTestEnable = frontFace.isNotEmpty || backFace.isNotEmpty;

  final depthStencil = <String, dynamic>{
    'depth_test_enable':
        depthFunction.toLowerCase() != 'always' || depthWriteEnable,
    'depth_write_enable': depthWriteEnable,
    'depth_function': depthFunction,
    'stencil_test_enable': stencilTestEnable,
    'front_face': frontFace,
    'back_face': backFace,
    if (dssRef != null) 'resource': '@$dssRef',
  };

  final shaders = <String, dynamic>{};
  if (pipeInfo['vertex'] != null || hasVertex) {
    shaders['vertex'] = _buildShaderStageInfo(
      entrySummary: pipeInfo['vertex']?.toString() ?? '',
      children: vertexChildren,
      includeDisasm: includeDisasm,
    );
  }
  if (pipeInfo['fragment'] != null || hasFragment) {
    shaders['fragment'] = _buildShaderStageInfo(
      entrySummary: pipeInfo['fragment']?.toString() ?? '',
      children: fragmentChildren,
      includeDisasm: includeDisasm,
    );
  }

  final dims = parseDimensions(color0Info['dimensions']?.toString());

  return {
    'schema_version': 1,
    'backend': 'metal',
    'eid': eid,
    'action': {
      'eid': eid,
      'name': drawInfo['text']?.toString() ?? 'draw',
      'path': rawDrawPath,
      'pipeline_label': pipeInfo['label']?.toString() ?? '',
      'primitive_type': drawInfo['primitiveType']?.toString(),
      'cull_mode': drawInfo['Cull mode']?.toString(),
      'front_facing_winding': drawInfo['Front facing winding']?.toString(),
      if (drawInfo['indexCount'] != null)
        'index_count': int.tryParse(drawInfo['indexCount'].toString()),
      if (drawInfo['vertexCount'] != null)
        'vertex_count': int.tryParse(drawInfo['vertexCount'].toString()),
    },
    // Apple gpudebug v1.0 does not expose numeric viewport/scissor rects on
    // draw info; emit null rather than fabricating full-attachment rectangles.
    'viewport': null,
    'scissor': null,
    if (dims[0] > 0 && dims[1] > 0)
      'attachment_dimensions': {'width': dims[0], 'height': dims[1]},
    'depth_stencil': depthStencil,
    'color_blends': colorBlends,
    'shaders': shaders,
  };
}

int? _parseStencilRef(Map<String, dynamic> drawInfo) {
  for (final key in const [
    'Stencil reference value',
    'Front stencil reference value',
    'stencilReferenceValue',
  ]) {
    final val = drawInfo[key]?.toString();
    if (val != null) {
      final parsed = _tryParseMaskInt(val);
      if (parsed != null) return parsed;
    }
  }
  return null;
}

/// Inspects pipeline, depth/stencil, blend, and shader state at [eid].
Future<Map<String, dynamic>> inspectMetal(
  String tracePath, {
  required int eid,
  bool includeDisasm = false,
  String? device,
}) async {
  final absTrace = _normalizeTracePath(tracePath);
  final session = await GpudebugSession.open(absTrace, device: device);
  try {
    return await inspectMetalWithClient(
      session,
      tracePath,
      eid: eid,
      includeDisasm: includeDisasm,
    );
  } finally {
    await session.close();
  }
}

Map<String, dynamic> _buildShaderStageInfo({
  required String entrySummary,
  required List<Map<String, dynamic>> children,
  required bool includeDisasm,
}) {
  final entryName = entrySummary.split(' ').first;
  final bindings = <Map<String, dynamic>>[];
  for (final ch in children) {
    final name = ch['name']?.toString() ?? '';
    if (name.isEmpty || name == 'sources') continue;
    final vals = extractNodeValues(ch);
    bindings.add({
      'slot': name,
      'label': vals.isNotEmpty ? stripQuotes(vals[0]) : '',
      'summary': vals.length > 1 ? vals[1] : '',
    });
  }
  return {
    'name': entryName,
    'entry_point': entryName,
    'library': entrySummary,
    'bindings': bindings,
    if (includeDisasm)
      'disassembly_note':
          'Use gpudebug "go <draw>/<stage>/sources" and "fetch <file>" to export MSL source files.',
  };
}

/// Exports color attachments to PNG using an open [GpudebugClient] and a safe
/// temporary fetch directory (avoiding whitespace/injection in `--out`).
Future<Map<String, dynamic>> dumpMetalWithClient(
  GpudebugClient client,
  String absTrace, {
  required String outDir,
  required Directory fetchTempDir,
  List<int>? eids,
  bool allPasses = false,
  bool allRts = false,
}) async {
  final outDirObj = Directory(outDir)..createSync(recursive: true);
  final absOutDir = outDirObj.absolute.path;

  final targets = <({int? eid, String navCmd, bool isApiLink, String stem})>[];
  if (eids != null && eids.isNotEmpty) {
    for (final eid in eids) {
      targets.add((
        eid: eid,
        navCmd: 'go /api_calls/api$eid',
        isApiLink: true,
        stem: 'eid_$eid',
      ));
    }
  } else {
    final ov = await overviewMetalWithClient(client, absTrace);
    final passes = (ov['render_passes'] as List<dynamic>?)
            ?.whereType<Map<String, dynamic>>()
            .toList() ??
        const [];
    if (passes.isEmpty) {
      throw StateError('No render passes found in Metal trace: $absTrace');
    }
    if (allPasses) {
      for (final p in passes) {
        final idx = (p['index'] as num?)?.toInt() ?? 0;
        final eid = (p['last_draw_eid'] as num?)?.toInt();
        final label = p['label']?.toString() ?? 'pass';
        final encPath = p['encoder_path']?.toString() ?? '';
        final safe = _safeFileStem(label);
        final eidTag = eid != null ? 'eid_$eid' : 'clear_only';
        targets.add((
          eid: eid,
          navCmd: 'go ${validateSafeNodePath(encPath)}',
          isApiLink: false,
          stem: 'pass_${idx.toString().padLeft(2, '0')}_${eidTag}_$safe',
        ));
      }
    } else {
      // Pick the last pass that actually has color targets (matching RenderDoc).
      Map<String, dynamic>? lastColorPass;
      for (final p in passes.reversed) {
        final colorTargets = p['color_targets'] as List<dynamic>?;
        if (colorTargets != null && colorTargets.isNotEmpty) {
          lastColorPass = p;
          break;
        }
      }
      if (lastColorPass == null) {
        throw StateError(
          'No render pass with color attachments found in Metal trace: $absTrace',
        );
      }
      final eid = (lastColorPass['last_draw_eid'] as num?)?.toInt();
      final encPath = lastColorPass['encoder_path']?.toString() ?? '';
      final eidTag = eid != null ? 'eid_$eid' : 'clear_only';
      targets.add((
        eid: eid,
        navCmd: 'go ${validateSafeNodePath(encPath)}',
        isApiLink: false,
        stem: 'final_$eidTag',
      ));
    }
  }

  final exported = <Map<String, dynamic>>[];
  var tempFileCounter = 0;

  for (final target in targets) {
    final navCmds = target.isApiLink
        ? [target.navCmd, 'go :d', 'list --all']
        : [target.navCmd, 'list --all'];
    final navRes = await client.runCommands(navCmds);
    if (navRes.length < navCmds.length) {
      continue;
    }
    final node = navRes.last;
    final children = (node['children'] as List<dynamic>?)
            ?.whereType<Map<String, dynamic>>()
            .toList() ??
        const [];

    var colorNodes = children
        .where(
            (c) => RegExp(r'^color[0-7]$').hasMatch(c['name']?.toString() ?? ''))
        .toList();
    if (colorNodes.isEmpty) {
      colorNodes = children
          .where(
              (c) => RegExp(r'^color\d+$').hasMatch(c['name']?.toString() ?? ''))
          .toList();
    }
    if (!allRts && colorNodes.isNotEmpty) {
      colorNodes = [colorNodes.first];
    }

    for (var rtIdx = 0; rtIdx < colorNodes.length; rtIdx++) {
      final col = colorNodes[rtIdx];
      final colName = validateSafeNodePath(col['name']?.toString() ?? '');
      final vals = extractNodeValues(col);
      final texLabel = vals.isNotEmpty ? stripQuotes(vals[0]) : colName;
      final texRef =
          extractResourceRef(vals.length > 1 ? vals[1] : null) ?? colName;
      final suffix = colorNodes.length > 1 ? '_rt$rtIdx' : '';
      final pngPath =
          '$absOutDir${Platform.pathSeparator}${target.stem}$suffix.png';

      // Delete any stale pre-existing PNG so failed fetches cannot report saved:true.
      final destFile = File(pngPath);
      if (destFile.existsSync()) {
        destFile.deleteSync();
      }

      // Fetch into the safe temp directory (no spaces/metacharacters) then move.
      final safeTempName = 'rt_${tempFileCounter++}.png';
      final safeTempPath =
          '${fetchTempDir.path}${Platform.pathSeparator}$safeTempName';
      final tempFile = File(safeTempPath);
      if (tempFile.existsSync()) {
        tempFile.deleteSync();
      }

      // Include navigation in the same invocation so cwd never drifts.
      var saved = false;
      final outArg = Platform.isMacOS
          ? validateSafeNodePath(safeTempPath)
          : safeTempPath;
      final fetchCmd = 'fetch $colName --out $outArg';
      try {
        final fetchBatch = await client.runCommands(
          [
            if (target.isApiLink) ...[target.navCmd, 'go :d'] else target.navCmd,
            fetchCmd,
          ],
          allowPartialErrors: true,
        );
        final hasError = fetchBatch.any((o) => o.containsKey('error'));
        if (!hasError && tempFile.existsSync() && tempFile.lengthSync() > 0) {
          try {
            tempFile.renameSync(pngPath);
          } on FileSystemException {
            tempFile.copySync(pngPath);
            tempFile.deleteSync();
          }
          saved = destFile.existsSync() && destFile.lengthSync() > 0;
        }
      } catch (_) {
        saved = false;
      }

      exported.add({
        'eid': target.eid,
        'rt_index': rtIdx,
        'texture_id': texRef,
        'texture_name': texLabel,
        'png_path': pngPath,
        'saved': saved,
      });
    }
  }

  return {
    'schema_version': 1,
    'backend': 'metal',
    'capture_path': absTrace,
    'output_dir': absOutDir,
    'exported': exported,
  };
}

/// Exports color attachments to PNG for target EIDs, all passes, or the final pass.
Future<Map<String, dynamic>> dumpMetal(
  String tracePath, {
  required String outDir,
  List<int>? eids,
  bool allPasses = false,
  bool allRts = false,
  String? device,
}) async {
  final absTrace = _normalizeTracePath(tracePath);
  final fetchTempDir = Directory.systemTemp.createTempSync('impeller_dump_');
  final session = await GpudebugSession.open(
    absTrace,
    outputDir: fetchTempDir.path,
    device: device,
  );
  try {
    return await dumpMetalWithClient(
      session,
      absTrace,
      outDir: outDir,
      fetchTempDir: fetchTempDir,
      eids: eids,
      allPasses: allPasses,
      allRts: allRts,
    );
  } finally {
    await session.close();
    try {
      fetchTempDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

/// `gpudebug` v1.0 does not expose per-pixel draw history.
Never pixelHistoryMetal() {
  throw UnsupportedError(
    'pixel-history is not supported by Apple gpudebug (v1.0) on Metal traces. '
    'Use "dump --all-passes" or "dump --eids <list>" paired with '
    'pixel-diff-images to isolate which draw call diverges.',
  );
}

List<Map<String, dynamic>> _childrenOf(
  List<Map<String, dynamic>> results,
  int index,
) {
  if (index < 0 || index >= results.length) return const [];
  final raw = results[index]['children'];
  if (raw is! List) return const [];
  return raw.whereType<Map<String, dynamic>>().toList();
}
