#!/usr/bin/env dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'batch_diff.dart';
import 'diff_images.dart';

void _expect(bool condition, String message) {
  if (!condition) {
    throw AssertionError('FAILED: $message');
  }
}

void _writeSolidPng(String path, int w, int h, int r, int g, int b, int a) {
  final rgba = Uint8List(w * h * 4);
  for (var i = 0; i < w * h; i++) {
    rgba[i * 4] = r;
    rgba[i * 4 + 1] = g;
    rgba[i * 4 + 2] = b;
    rgba[i * 4 + 3] = a;
  }
  writePng(w, h, rgba, path);
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('batch_diff_test_');
  try {
    final baseDir = Directory('${tmp.path}/base')..createSync();
    final candDir = Directory('${tmp.path}/cand')..createSync();
    final outDir = Directory('${tmp.path}/out');
    final jsonOut = '${tmp.path}/summary.json';

    // 1. Unchanged PNG
    _writeSolidPng('${baseDir.path}/same.png', 4, 4, 10, 20, 30, 255);
    _writeSolidPng('${candDir.path}/same.png', 4, 4, 10, 20, 30, 255);

    // 2. Changed PNG (nested + special HTML chars in filename to test escaping)
    _writeSolidPng('${baseDir.path}/sub/a<1>&b.png', 4, 4, 10, 20, 30, 255);
    _writeSolidPng('${candDir.path}/sub/a<1>&b.png', 4, 4, 200, 20, 30, 255);

    // 3. Added PNG
    _writeSolidPng('${candDir.path}/added.png', 2, 2, 0, 255, 0, 255);

    // 4. Removed PNG
    _writeSolidPng('${baseDir.path}/removed.png', 2, 2, 255, 0, 0, 255);

    final scriptPath = File(Platform.script.toFilePath())
        .parent
        .uri
        .resolve('batch_diff.dart')
        .toFilePath();

    final res = await Process.run(Platform.resolvedExecutable, [
      scriptPath,
      '--baseline-dir',
      baseDir.path,
      '--candidate-dir',
      candDir.path,
      '--out-dir',
      outDir.path,
      '--json-out',
      jsonOut,
    ]);
    _expect(res.exitCode == 1, 'batch_diff should exit 1 when diffs exist');

    final summary =
        jsonDecode(File(jsonOut).readAsStringSync()) as Map<String, dynamic>;
    final counts = summary['counts'] as Map<String, dynamic>;
    _expect(counts['total'] == 4, 'expected 4 total PNGs');
    _expect(counts['changed'] == 1, 'expected 1 changed PNG');
    _expect(counts['added'] == 1, 'expected 1 added PNG');
    _expect(counts['removed'] == 1, 'expected 1 removed PNG');
    _expect(counts['unchanged'] == 1, 'expected 1 unchanged PNG');

    final heatmap = File('${outDir.path}/heatmaps/sub/a<1>&b.png');
    _expect(heatmap.existsSync(), 'heatmap PNG should be written');

    final htmlFile = File('${outDir.path}/report.html');
    _expect(htmlFile.existsSync(), 'HTML report should be written');
    final html = htmlFile.readAsStringSync();
    _expect(
      html.contains('sub/a&lt;1&gt;&amp;b.png'),
      'HTML report must escape special characters in filenames',
    );
    _expect(
      !html.contains('sub/a<1>&b.png'),
      'raw unescaped filename must not appear in HTML',
    );
    _expect(
      html.contains('data:image/png;base64,'),
      'HTML report must embed base64 PNGs',
    );
    _expect(
      !html.contains('same.png'),
      'unchanged PNGs should be omitted from HTML by default',
    );

    // Identical directory run should exit 0.
    final identicalRes = await Process.run(Platform.resolvedExecutable, [
      scriptPath,
      '--baseline-dir',
      baseDir.path,
      '--candidate-dir',
      baseDir.path,
      '--html-out',
      '${tmp.path}/identical.html',
    ]);
    _expect(
      identicalRes.exitCode == 0,
      'identical dirs should exit 0 (got ${identicalRes.exitCode})',
    );
    _expect(
      File('${tmp.path}/identical.html')
          .readAsStringSync()
          .contains('No visual differences detected'),
      'identical HTML report should show empty-diff message',
    );

    // Pure escapeHtml check
    _expect(
      escapeHtml('<script>"\'&</script>') ==
          '&lt;script&gt;&quot;&#39;&amp;&lt;/script&gt;',
      'escapeHtml escapes all five HTML metacharacters',
    );

    stdout.writeln('All batch_diff tests passed!');
  } finally {
    tmp.deleteSync(recursive: true);
  }
}
