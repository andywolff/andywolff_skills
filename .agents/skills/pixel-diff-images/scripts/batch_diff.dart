#!/usr/bin/env dart
// Zero-dependency batch PNG directory comparator and self-contained HTML
// visual diff gallery generator for golden tests and exported GPU passes.
//
// Usage:
//   dart batch_diff.dart --baseline-dir <dir> --candidate-dir <dir> [options]
//
// Options:
//   --baseline-dir <dir>   Baseline golden PNG directory (required)
//   --candidate-dir <dir>  Candidate golden PNG directory (required)
//   --out-dir <dir>        Output directory for diff heatmaps (and default report.html)
//   --html-out <file>      Path for self-contained HTML gallery report
//   --json-out <file>      Path for machine-readable JSON summary
//   --threshold <delta>    Max channel delta tolerance before mismatch (default: 0)
//   --include-unchanged    Include unchanged PNGs in the HTML gallery

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'diff_images.dart';

class BatchDiffEntry {
  const BatchDiffEntry({
    required this.relativePath,
    required this.status, // changed | added | removed | unchanged
    this.baselinePath,
    this.candidatePath,
    this.heatmapPath,
    this.diff,
    this.heatmapPngBytes,
  });

  final String relativePath;
  final String status;
  final String? baselinePath;
  final String? candidatePath;
  final String? heatmapPath;
  final PixelDiffResult? diff;
  final Uint8List? heatmapPngBytes;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'relativePath': relativePath,
    'status': status,
    if (baselinePath != null) 'baselinePath': baselinePath,
    if (candidatePath != null) 'candidatePath': candidatePath,
    if (heatmapPath != null) 'heatmapPath': heatmapPath,
    if (diff != null) ...<String, dynamic>{
      'regionSize': '${diff!.width}x${diff!.height}',
      'baselineSize': '${diff!.baselineWidth}x${diff!.baselineHeight}',
      'candidateSize': '${diff!.candidateWidth}x${diff!.candidateHeight}',
      'dimensionsDiffer': diff!.dimensionsDiffer,
      'mismatchedPixels': diff!.mismatchedPixels,
      'totalPixels': diff!.totalPixels,
      'diffPercent': double.parse(diff!.diffPercent.toStringAsFixed(4)),
      'maxChannelDelta': diff!.maxDelta,
      if (diff!.mismatchedPixels > 0)
        'boundingBox': <String, int>{
          'minX': diff!.minX,
          'maxX': diff!.maxX,
          'minY': diff!.minY,
          'maxY': diff!.maxY,
        },
    },
  };
}

String escapeHtml(String input) => input
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');

Map<String, String> discoverPngs(Directory root) {
  final results = <String, String>{};
  if (!root.existsSync()) return results;
  final rootPath = root.resolveSymbolicLinksSync();
  final prefix = rootPath.endsWith(Platform.pathSeparator)
      ? rootPath
      : '$rootPath${Platform.pathSeparator}';
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    final lower = entity.path.toLowerCase();
    if (!lower.endsWith('.png')) continue;
    final resolved = entity.resolveSymbolicLinksSync();
    if (!resolved.startsWith(prefix)) continue;
    final rel = resolved
        .substring(prefix.length)
        .replaceAll(Platform.pathSeparator, '/');
    results[rel] = resolved;
  }
  return results;
}

List<BatchDiffEntry> compareDirectories(
  Directory baselineDir,
  Directory candidateDir, {
  int threshold = 0,
  String? outDir,
  bool captureHeatmapBytes = false,
}) {
  final baseMap = discoverPngs(baselineDir);
  final candMap = discoverPngs(candidateDir);
  final allPaths = <String>{...baseMap.keys, ...candMap.keys}.toList()..sort();

  final entries = <BatchDiffEntry>[];
  for (final rel in allPaths) {
    final basePath = baseMap[rel];
    final candPath = candMap[rel];
    if (basePath == null && candPath != null) {
      entries.add(
        BatchDiffEntry(
          relativePath: rel,
          status: 'added',
          candidatePath: candPath,
        ),
      );
      continue;
    }
    if (basePath != null && candPath == null) {
      entries.add(
        BatchDiffEntry(
          relativePath: rel,
          status: 'removed',
          baselinePath: basePath,
        ),
      );
      continue;
    }

    final img1 = decodePng(basePath!);
    final img2 = decodePng(candPath!);
    final res = compareImages(img1, img2, threshold: threshold);
    final isChanged = res.mismatchedPixels > 0 || res.dimensionsDiffer;

    String? heatmapPath;
    Uint8List? heatmapBytes;
    if (isChanged && (outDir != null || captureHeatmapBytes)) {
      heatmapBytes = encodePngBytes(res.width, res.height, res.diffPixels);
      if (outDir != null) {
        heatmapPath = '$outDir/heatmaps/$rel';
        final outFile = File(heatmapPath);
        outFile.parent.createSync(recursive: true);
        outFile.writeAsBytesSync(heatmapBytes);
      }
    }

    entries.add(
      BatchDiffEntry(
        relativePath: rel,
        status: isChanged ? 'changed' : 'unchanged',
        baselinePath: basePath,
        candidatePath: candPath,
        heatmapPath: heatmapPath,
        diff: res,
        heatmapPngBytes: heatmapBytes,
      ),
    );
  }

  entries.sort((a, b) {
    const order = <String, int>{
      'changed': 0,
      'added': 1,
      'removed': 2,
      'unchanged': 3,
    };
    final cmp = (order[a.status] ?? 9).compareTo(order[b.status] ?? 9);
    if (cmp != 0) return cmp;
    if (a.status == 'changed' && b.status == 'changed') {
      final pctCmp = (b.diff?.diffPercent ?? 0).compareTo(
        a.diff?.diffPercent ?? 0,
      );
      if (pctCmp != 0) return pctCmp;
    }
    return a.relativePath.compareTo(b.relativePath);
  });

  return entries;
}

String _pngDataUri(String path) {
  final bytes = File(path).readAsBytesSync();
  return 'data:image/png;base64,${base64Encode(bytes)}';
}

String generateHtmlReport(
  List<BatchDiffEntry> entries, {
  required String baselineLabel,
  required String candidateLabel,
  required int threshold,
  bool includeUnchanged = false,
}) {
  final changed = entries.where((e) => e.status == 'changed').length;
  final added = entries.where((e) => e.status == 'added').length;
  final removed = entries.where((e) => e.status == 'removed').length;
  final unchanged = entries.where((e) => e.status == 'unchanged').length;
  final visible = entries
      .where((e) => includeUnchanged || e.status != 'unchanged')
      .toList();

  final cards = StringBuffer();
  for (final entry in visible) {
    final safePath = escapeHtml(entry.relativePath);
    final badgeClass = 'badge-${entry.status}';
    final meta = StringBuffer();
    if (entry.diff != null) {
      final d = entry.diff!;
      meta.write(
        '${d.mismatchedPixels} / ${d.totalPixels} px '
        '(${d.diffPercent.toStringAsFixed(2)}%) | '
        'max delta ${d.maxDelta} | '
        '${d.baselineWidth}x${d.baselineHeight}',
      );
      if (d.dimensionsDiffer) {
        meta.write(' -&gt; ${d.candidateWidth}x${d.candidateHeight}');
      }
      if (d.mismatchedPixels > 0) {
        meta.write(' | bbox x=[${d.minX}..${d.maxX}], y=[${d.minY}..${d.maxY}]');
      }
    } else if (entry.status == 'added') {
      meta.write('Only present in candidate directory');
    } else if (entry.status == 'removed') {
      meta.write('Only present in baseline directory');
    }

    cards.writeln(
      '<section class="card" data-status="${escapeHtml(entry.status)}">',
    );
    cards.writeln(
      '  <div class="card-header">'
      '<span class="badge $badgeClass">${escapeHtml(entry.status.toUpperCase())}</span>'
      '<code class="path">$safePath</code>'
      '<span class="meta">$meta</span>'
      '</div>',
    );
    cards.writeln('  <div class="panels">');
    if (entry.baselinePath != null) {
      cards.writeln(
        '    <figure><figcaption>Baseline</figcaption>'
        '<div class="checker"><img src="${_pngDataUri(entry.baselinePath!)}" alt="Baseline $safePath" onclick="zoom(this)"></div>'
        '</figure>',
      );
    }
    if (entry.candidatePath != null) {
      cards.writeln(
        '    <figure><figcaption>Candidate</figcaption>'
        '<div class="checker"><img src="${_pngDataUri(entry.candidatePath!)}" alt="Candidate $safePath" onclick="zoom(this)"></div>'
        '</figure>',
      );
    }
    if (entry.status == 'changed') {
      final heatBytes =
          entry.heatmapPngBytes ??
          encodePngBytes(
            entry.diff!.width,
            entry.diff!.height,
            entry.diff!.diffPixels,
          );
      final heatUri = 'data:image/png;base64,${base64Encode(heatBytes)}';
      cards.writeln(
        '    <figure><figcaption>Diff Heatmap</figcaption>'
        '<div class="checker"><img src="$heatUri" alt="Diff $safePath" onclick="zoom(this)"></div>'
        '</figure>',
      );
    }
    cards.writeln('  </div>');
    cards.writeln('</section>');
  }

  final emptyMsg = visible.isEmpty
      ? '<p class="empty">No visual differences detected across ${entries.length} PNG(s).</p>'
      : '';

  return '''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Batch Golden Diff Report</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 24px; background: #111418; color: #e6edf3; }
  h1 { margin: 0 0 8px; font-size: 20px; }
  .subtitle { color: #8b949e; font-size: 13px; margin-bottom: 16px; }
  .summary { display: flex; gap: 10px; flex-wrap: wrap; margin-bottom: 16px; }
  .pill { padding: 6px 12px; border-radius: 999px; font-size: 13px; background: #1f242c; border: 1px solid #30363d; cursor: pointer; color: #e6edf3; }
  .pill.active { border-color: #58a6ff; background: #1b2a3d; }
  .card { background: #161b22; border: 1px solid #30363d; border-radius: 8px; margin-bottom: 16px; padding: 14px; }
  .card-header { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; margin-bottom: 12px; }
  .badge { font-size: 11px; font-weight: 700; padding: 2px 8px; border-radius: 4px; }
  .badge-changed { background: #6e1d3b; color: #ff85b3; }
  .badge-added { background: #194d2e; color: #7ee787; }
  .badge-removed { background: #5c3c10; color: #f2cc60; }
  .badge-unchanged { background: #21262d; color: #8b949e; }
  .path { font-size: 13px; color: #e6edf3; }
  .meta { font-size: 12px; color: #8b949e; margin-left: auto; }
  .panels { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 12px; }
  figure { margin: 0; }
  figcaption { font-size: 12px; color: #8b949e; margin-bottom: 6px; }
  .checker { background-image: linear-gradient(45deg, #2a2f38 25%, transparent 25%), linear-gradient(-45deg, #2a2f38 25%, transparent 25%), linear-gradient(45deg, transparent 75%, #2a2f38 75%), linear-gradient(-45deg, transparent 75%, #2a2f38 75%); background-size: 16px 16px; background-position: 0 0, 0 8px, 8px -8px, -8px 0; background-color: #1c2026; border: 1px solid #30363d; border-radius: 4px; padding: 6px; text-align: center; }
  .checker img { max-width: 100%; max-height: 360px; image-rendering: pixelated; cursor: zoom-in; }
  .empty { color: #7ee787; font-size: 14px; }
  #modal { display: none; position: fixed; inset: 0; background: rgba(0,0,0,0.85); align-items: center; justify-content: center; z-index: 999; cursor: zoom-out; }
  #modal img { max-width: 92vw; max-height: 92vh; image-rendering: pixelated; }
</style>
</head>
<body>
<h1>Batch Golden Diff Report</h1>
<div class="subtitle">Baseline: <code>${escapeHtml(baselineLabel)}</code> &rarr; Candidate: <code>${escapeHtml(candidateLabel)}</code> (threshold=$threshold)</div>
<div class="summary">
  <button class="pill active" onclick="filterCards('all', this)">All (${visible.length})</button>
  <button class="pill" onclick="filterCards('changed', this)">Changed ($changed)</button>
  <button class="pill" onclick="filterCards('added', this)">Added ($added)</button>
  <button class="pill" onclick="filterCards('removed', this)">Removed ($removed)</button>
  <span class="pill" style="cursor:default">Unchanged ($unchanged)</span>
</div>
$emptyMsg
$cards
<div id="modal" onclick="this.style.display='none'"><img id="modal-img" alt="Zoomed image"></div>
<script>
function filterCards(status, btn) {
  document.querySelectorAll('.summary button.pill').forEach(b => b.classList.remove('active'));
  btn.classList.add('active');
  document.querySelectorAll('.card').forEach(c => {
    c.style.display = (status === 'all' || c.dataset.status === status) ? '' : 'none';
  });
}
function zoom(img) {
  document.getElementById('modal-img').src = img.src;
  document.getElementById('modal').style.display = 'flex';
}
</script>
</body>
</html>
''';
}

void main(List<String> args) {
  String? baselineDir;
  String? candidateDir;
  String? outDir;
  String? htmlOut;
  String? jsonOut;
  var threshold = 0;
  var includeUnchanged = false;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    String nextVal(String flag) {
      if (i + 1 >= args.length) {
        stderr.writeln('Error: Missing value for $flag');
        exit(2);
      }
      return args[++i];
    }

    if (arg == '--baseline-dir') {
      baselineDir = nextVal(arg);
    } else if (arg.startsWith('--baseline-dir=')) {
      baselineDir = arg.substring('--baseline-dir='.length);
    } else if (arg == '--candidate-dir') {
      candidateDir = nextVal(arg);
    } else if (arg.startsWith('--candidate-dir=')) {
      candidateDir = arg.substring('--candidate-dir='.length);
    } else if (arg == '--out-dir') {
      outDir = nextVal(arg);
    } else if (arg.startsWith('--out-dir=')) {
      outDir = arg.substring('--out-dir='.length);
    } else if (arg == '--html-out') {
      htmlOut = nextVal(arg);
    } else if (arg.startsWith('--html-out=')) {
      htmlOut = arg.substring('--html-out='.length);
    } else if (arg == '--json-out') {
      jsonOut = nextVal(arg);
    } else if (arg.startsWith('--json-out=')) {
      jsonOut = arg.substring('--json-out='.length);
    } else if (arg == '--threshold') {
      threshold = int.parse(nextVal(arg));
    } else if (arg.startsWith('--threshold=')) {
      threshold = int.parse(arg.substring('--threshold='.length));
    } else if (arg == '--include-unchanged') {
      includeUnchanged = true;
    } else if (arg == '--help' || arg == '-h') {
      stdout.writeln(
        'Usage: dart batch_diff.dart --baseline-dir <dir> --candidate-dir <dir> '
        '[--out-dir <dir>] [--html-out <file>] [--json-out <file>] '
        '[--threshold <int>] [--include-unchanged]',
      );
      exit(0);
    } else {
      stderr.writeln('Error: Unknown argument: $arg');
      exit(2);
    }
  }

  if (baselineDir == null || candidateDir == null) {
    stderr.writeln('Error: --baseline-dir and --candidate-dir are required.');
    exit(2);
  }
  final baseDirObj = Directory(baselineDir);
  final candDirObj = Directory(candidateDir);
  if (!baseDirObj.existsSync()) {
    stderr.writeln('Error: Baseline directory not found: $baselineDir');
    exit(1);
  }
  if (!candDirObj.existsSync()) {
    stderr.writeln('Error: Candidate directory not found: $candidateDir');
    exit(1);
  }

  final effectiveHtmlOut =
      htmlOut ?? (outDir != null ? '$outDir/report.html' : null);

  final entries = compareDirectories(
    baseDirObj,
    candDirObj,
    threshold: threshold,
    outDir: outDir,
    captureHeatmapBytes: effectiveHtmlOut != null,
  );

  final changed = entries.where((e) => e.status == 'changed').length;
  final added = entries.where((e) => e.status == 'added').length;
  final removed = entries.where((e) => e.status == 'removed').length;
  final unchanged = entries.where((e) => e.status == 'unchanged').length;

  stdout.writeln('Batch Golden Diff Summary:');
  stdout.writeln(
    '  Total: ${entries.length} | Changed: $changed | Added: $added | Removed: $removed | Unchanged: $unchanged',
  );
  for (final e in entries.where((e) => e.status != 'unchanged')) {
    if (e.diff != null) {
      stdout.writeln(
        '  [${e.status.toUpperCase()}] ${e.relativePath} '
        '(${e.diff!.mismatchedPixels}/${e.diff!.totalPixels} px, '
        '${e.diff!.diffPercent.toStringAsFixed(2)}%, maxDelta=${e.diff!.maxDelta})',
      );
    } else {
      stdout.writeln('  [${e.status.toUpperCase()}] ${e.relativePath}');
    }
  }

  if (jsonOut != null) {
    final jsonFile = File(jsonOut);
    jsonFile.parent.createSync(recursive: true);
    jsonFile.writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
        'baselineDir': baselineDir,
        'candidateDir': candidateDir,
        'threshold': threshold,
        'counts': <String, int>{
          'total': entries.length,
          'changed': changed,
          'added': added,
          'removed': removed,
          'unchanged': unchanged,
        },
        'entries': entries.map((e) => e.toJson()).toList(),
      })}\n',
    );
    stdout.writeln('JSON summary saved to: $jsonOut');
  }

  if (effectiveHtmlOut != null) {
    final html = generateHtmlReport(
      entries,
      baselineLabel: baselineDir,
      candidateLabel: candidateDir,
      threshold: threshold,
      includeUnchanged: includeUnchanged,
    );
    final htmlFile = File(effectiveHtmlOut);
    htmlFile.parent.createSync(recursive: true);
    htmlFile.writeAsStringSync(html);
    stdout.writeln('HTML report saved to: $effectiveHtmlOut');
  }

  exit((changed + added + removed) > 0 ? 1 : 0);
}
