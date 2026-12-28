// Zero-dependency self-contained HTML/SVG visual report generator for
// debug-impeller-frames `schema_version: 1` overview, dump, diff, and
// pixel-history JSON outputs.
//
// Uses plain inline SVG, CSS, minimal safe DOM JS (no innerHTML), and Dart
// stdlib only so reports open completely offline and screenshot cleanly.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// Escapes untrusted dynamic text for safe HTML and SVG attribute/body output.
String escapeHtml(Object? input) {
  final text = input?.toString() ?? '';
  return text
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

Map<String, dynamic> _asMap(Object? value) =>
    value is Map<String, dynamic> ? value : const <String, dynamic>{};

List<dynamic> _asList(Object? value) =>
    value is List<dynamic> ? value : const <dynamic>[];

int _asInt(Object? value) => value is num ? value.toInt() : 0;
double _asDouble(Object? value) => value is num ? value.toDouble() : 0.0;

String _basename(String path) {
  if (path.isEmpty) return '(unknown)';
  final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? path : parts.last;
}

String _fmtBytes(int bytes) {
  final abs = bytes.abs();
  final sign = bytes < 0 ? '-' : '';
  if (abs >= 1024 * 1024) {
    return '$sign${(abs / (1024 * 1024)).toStringAsFixed(2)} MiB';
  }
  if (abs >= 1024) {
    return '$sign${(abs / 1024).toStringAsFixed(1)} KiB';
  }
  return '$bytes B';
}

String _fmtSignedInt(int delta) => delta > 0 ? '+$delta' : '$delta';

String _fmtSignedBytes(int delta) {
  final prefix = delta > 0 ? '+' : '';
  return '$prefix${_fmtBytes(delta)}';
}

/// Reads width and height from a PNG IHDR header without external packages.
///
/// Validates the 8-byte PNG signature, the 13-byte IHDR chunk length and type,
/// and the PNG 31-bit dimension bounds (`1..0x7FFFFFFF`).
({int width, int height})? readPngDimensions(List<int> bytes) {
  if (bytes.length < 24) return null;
  const header = <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
    0x00, 0x00, 0x00, 0x0D, // IHDR length (13)
    0x49, 0x48, 0x44, 0x52, // 'IHDR'
  ];
  for (var i = 0; i < header.length; i++) {
    if (bytes[i] != header[i]) return null;
  }
  final width = (bytes[16] << 24) |
      (bytes[17] << 16) |
      (bytes[18] << 8) |
      bytes[19];
  final height = (bytes[20] << 24) |
      (bytes[21] << 16) |
      (bytes[22] << 8) |
      bytes[23];
  if (width <= 0 || width > 0x7FFFFFFF || height <= 0 || height > 0x7FFFFFFF) {
    return null;
  }
  return (width: width, height: height);
}

List<int> _readFileHeaderBytes(File file, int count) {
  final raf = file.openSync(mode: FileMode.read);
  try {
    return raf.readSync(count);
  } finally {
    raf.closeSync();
  }
}

({String src, int width, int height})? _resolveImage(
  String? pngPath, {
  required bool embedImages,
  String? htmlOutPath,
}) {
  if (pngPath == null || pngPath.isEmpty) return null;
  if (!pngPath.toLowerCase().endsWith('.png')) return null;
  final file = File(pngPath);
  if (!file.existsSync()) return null;

  if (embedImages) {
    final bytes = file.readAsBytesSync();
    final dims = readPngDimensions(bytes);
    if (dims == null) return null;
    return (
      src: 'data:image/png;base64,${base64Encode(bytes)}',
      width: dims.width,
      height: dims.height,
    );
  }

  final headerBytes = _readFileHeaderBytes(file, 24);
  final dims = readPngDimensions(headerBytes);
  if (dims == null) return null;
  final src = _relativeOrFileUri(file.absolute.path, htmlOutPath);
  return (
    src: src,
    width: dims.width,
    height: dims.height,
  );
}

String _normalizePath(String path) =>
    Uri.file(File(path).absolute.path, windows: Platform.isWindows)
        .normalizePath()
        .toFilePath(windows: Platform.isWindows);

String _relativeOrFileUri(String targetAbs, String? htmlOutPath) {
  final targetUri =
      Uri.file(targetAbs, windows: Platform.isWindows).normalizePath();
  if (htmlOutPath == null || htmlOutPath.isEmpty) {
    return targetUri.toString();
  }
  final outDirUri = Uri.directory(
    File(htmlOutPath).absolute.parent.path,
    windows: Platform.isWindows,
  ).normalizePath();

  // Compute relative POSIX segments when both share the same root/drive.
  final fromSegs = outDirUri.pathSegments.where((s) => s.isNotEmpty).toList();
  final toSegs = targetUri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (Platform.isWindows &&
      (fromSegs.isEmpty ||
          toSegs.isEmpty ||
          fromSegs.first.toLowerCase() != toSegs.first.toLowerCase())) {
    return targetUri.toString();
  }
  var common = 0;
  while (common < fromSegs.length &&
      common < toSegs.length &&
      (Platform.isWindows
          ? fromSegs[common].toLowerCase() == toSegs[common].toLowerCase()
          : fromSegs[common] == toSegs[common])) {
    common++;
  }
  final relSegs = <String>[
    for (var i = common; i < fromSegs.length; i++) '..',
    ...toSegs.sublist(common),
  ];
  return Uri(pathSegments: relSegs).toString();
}

/// Lists PNG files in [dirPath] sorted deterministically by basename.
List<String> _listPngsInDir(String? dirPath) {
  if (dirPath == null || dirPath.isEmpty) return const <String>[];
  final dir = Directory(dirPath);
  if (!dir.existsSync()) return const <String>[];
  final files = <String>[];
  for (final entity in dir.listSync()) {
    if (entity is File && entity.path.toLowerCase().endsWith('.png')) {
      files.add(_normalizePath(entity.path));
    }
  }
  files.sort((a, b) => _basename(a).compareTo(_basename(b)));
  return files;
}

/// Detects the schema type of a `debug-impeller-frames` JSON document, or
/// returns `null` if the object does not match any supported schema.
String? detectReportType(Map<String, dynamic> payload) {
  if (payload.containsKey('events') &&
      payload.containsKey('x') &&
      payload.containsKey('y')) {
    return 'pixel-history';
  }
  if (payload.containsKey('summary_deltas')) {
    return 'diff';
  }
  if (payload.containsKey('exported')) {
    return 'dump';
  }
  if (payload.containsKey('render_passes') || payload.containsKey('summary')) {
    return 'overview';
  }
  return null;
}

/// Auto-detects the payload type and renders the corresponding HTML report.
String renderFrameHtmlReport(
  Map<String, dynamic> payload, {
  String? title,
  String? dumpDir,
  Map<String, dynamic>? dumpJson,
  String? baselineDumpDir,
  String? candidateDumpDir,
  String? heatmapDir,
  String? imagePath,
  bool embedImages = true,
  String? htmlOutPath,
}) {
  final reportType = detectReportType(payload);
  switch (reportType) {
    case 'pixel-history':
      return renderPixelHistoryHtmlReport(
        payload,
        imagePath: imagePath,
        title: title,
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      );
    case 'diff':
      return renderDiffHtmlReport(
        payload,
        baselineDumpDir: baselineDumpDir,
        candidateDumpDir: candidateDumpDir,
        heatmapDir: heatmapDir,
        title: title,
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      );
    case 'dump':
      return renderDumpHtmlReport(
        payload,
        title: title,
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      );
    case 'overview':
      return renderOverviewHtmlReport(
        payload,
        dumpDir: dumpDir,
        dumpJson: dumpJson,
        title: title,
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      );
    default:
      throw FormatException(
        'Unrecognized frame debug JSON: expected overview, dump, diff, or '
        'pixel-history schema_version: 1 document.',
      );
  }
}

({
  Map<String, Map<String, dynamic>> byId,
  Map<String, Map<String, dynamic>> byName,
}) _indexTextures(List<dynamic> textures) {
  final byId = <String, Map<String, dynamic>>{};
  final byName = <String, Map<String, dynamic>>{};
  for (final raw in textures) {
    final t = _asMap(raw);
    final id = (t['id'] as String?) ?? '';
    final name = (t['name'] as String?) ?? '';
    if (id.isNotEmpty) byId[id] = t;
    if (name.isNotEmpty) byName[name] = t;
  }
  return (byId: byId, byName: byName);
}

final RegExp _passIndexPngRe = RegExp(r'^pass_(\d+)_(?:eid_(\d+)|clear_only)');
final RegExp _eidOnlyPngRe = RegExp(r'^(?:final_)?eid_(\d+)');

void _indexSinglePassPng(
  String rawPath,
  Map<int, String> pngByEid,
  Map<int, String> pngByPassIndex, {
  int? explicitEid,
}) {
  final norm = _normalizePath(rawPath);
  if (explicitEid != null && explicitEid > 0) {
    pngByEid.putIfAbsent(explicitEid, () => norm);
  }
  final base = _basename(norm);
  final mPass = _passIndexPngRe.firstMatch(base);
  if (mPass != null) {
    final pIdx = int.tryParse(mPass.group(1)!);
    final eidStr = mPass.group(2);
    final eid = eidStr != null ? int.tryParse(eidStr) : null;
    if (pIdx != null) pngByPassIndex.putIfAbsent(pIdx, () => norm);
    if (eid != null && eid > 0) pngByEid.putIfAbsent(eid, () => norm);
    return;
  }
  final mEid = _eidOnlyPngRe.firstMatch(base);
  if (mEid == null) return;
  final eid = int.tryParse(mEid.group(1)!);
  if (eid != null && eid > 0) pngByEid.putIfAbsent(eid, () => norm);
}

({
  Map<int, String> byEid,
  Map<int, String> byPassIndex,
  List<String> dirPngs,
}) _indexPassPngs(String? dumpDir, Map<String, dynamic>? dumpJson) {
  final byEid = <int, String>{};
  final byPassIndex = <int, String>{};
  for (final raw in _asList(dumpJson?['exported'])) {
    final item = _asMap(raw);
    if (item['saved'] == false) continue;
    final p = (item['png_path'] as String?) ?? '';
    if (p.isEmpty || !File(p).existsSync()) continue;
    final rawEid = item['eid'];
    _indexSinglePassPng(
      p,
      byEid,
      byPassIndex,
      explicitEid: rawEid is num ? rawEid.toInt() : null,
    );
  }
  final dirPngs = _listPngsInDir(dumpDir);
  for (final png in dirPngs) {
    _indexSinglePassPng(png, byEid, byPassIndex);
  }
  return (byEid: byEid, byPassIndex: byPassIndex, dirPngs: dirPngs);
}

Map<String, dynamic>? _lookupPassTexture(
  Map<String, dynamic> pass,
  String label,
  Map<String, Map<String, dynamic>> texById,
  Map<String, Map<String, dynamic>> texByName,
) {
  final colorTargets = _asList(pass['color_targets']);
  if (colorTargets.isNotEmpty) {
    final ct = _asMap(colorTargets.first);
    final byId = texById[(ct['id'] as String?) ?? ''];
    if (byId != null) return byId;
    final byName = texByName[(ct['name'] as String?) ?? ''];
    if (byName != null) return byName;
  }
  return texByName[label];
}

String _renderDrawDetails(List<dynamic> draws) {
  if (draws.isEmpty) return '';
  final sb = StringBuffer()
    ..writeln('      <details class="draw-details">')
    ..writeln('        <summary>Draws (${draws.length})</summary>')
    ..writeln('        <ul class="draw-list">');
  for (final rawDraw in draws) {
    final d = _asMap(rawDraw);
    final markers = _asList(d['markers']).map((m) => m.toString()).join(' / ');
    final markerHtml = markers.isNotEmpty
        ? ' <span class="marker-tag">${escapeHtml(markers)}</span>'
        : '';
    sb.writeln(
      '          <li><code>EID ${_asInt(d['eid'])}</code> '
      '${escapeHtml(d['name'])}$markerHtml</li>',
    );
  }
  sb
    ..writeln('        </ul>')
    ..writeln('      </details>');
  return sb.toString();
}

String _renderPassCard({
  required Map<String, dynamic> pass,
  required int fallbackIndex,
  required Map<String, Map<String, dynamic>> texById,
  required Map<String, Map<String, dynamic>> texByName,
  required Map<int, String> pngByEid,
  required Map<int, String> pngByPassIndex,
  required Set<String> matchedPngs,
  required bool embedImages,
  required String? htmlOutPath,
}) {
  final passIndex = pass.containsKey('index') ? _asInt(pass['index']) : fallbackIndex;
  final label = (pass['label'] as String?) ?? 'Pass #$passIndex';
  final startEid = _asInt(pass['start_eid']);
  final endEid = _asInt(pass['end_eid']);
  final lastDrawEid = _asInt(pass['last_draw_eid']);
  final drawCount = _asInt(pass['draw_count']);

  final resFormat = _formatTextureMeta(
    _lookupPassTexture(pass, label, texById, texByName),
  );
  final pngPath = (lastDrawEid > 0 ? pngByEid[lastDrawEid] : null) ??
      (endEid > 0 ? pngByEid[endEid] : null) ??
      pngByPassIndex[passIndex];
  if (pngPath != null) matchedPngs.add(pngPath);
  final img = _resolveImage(
    pngPath,
    embedImages: embedImages,
    htmlOutPath: htmlOutPath,
  );
  final eidText = lastDrawEid > 0
      ? 'EID $startEid..$endEid (last draw $lastDrawEid)'
      : (endEid > 0 ? 'EID $startEid..$endEid' : 'EID n/a');

  final sb = StringBuffer()
    ..writeln('    <article class="pass-card">')
    ..writeln('      <div class="pass-head">')
    ..writeln('        <span class="pass-idx">#$passIndex</span>')
    ..writeln('        <strong class="pass-label" title="${escapeHtml(label)}">${escapeHtml(label)}</strong>')
    ..writeln('      </div>')
    ..writeln('      <div class="pass-meta">')
    ..writeln('        <span>${escapeHtml(eidText)}</span>')
    ..writeln('        <span>$drawCount draws</span>');
  if (resFormat.isNotEmpty) {
    sb.writeln('        <span>${escapeHtml(resFormat)}</span>');
  }
  sb.writeln('      </div>');

  if (img != null) {
    final suffix = resFormat.isNotEmpty ? ' — $resFormat' : '';
    final caption = '#$passIndex $label — $eidText — $drawCount draws$suffix';
    sb
      ..writeln('      <div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="${escapeHtml(caption)}">')
      ..writeln('        <img src="${escapeHtml(img.src)}" alt="${escapeHtml(label)}" loading="lazy">')
      ..writeln('      </div>');
  } else {
    sb.writeln('      <div class="no-img">No dumped PNG matched for this pass</div>');
  }
  sb
    ..write(_renderDrawDetails(_asList(pass['draws'])))
    ..writeln('    </article>');
  return sb.toString();
}

String _renderExtraAttachments(
  List<String> extraPngs, {
  required bool embedImages,
  required String? htmlOutPath,
}) {
  if (extraPngs.isEmpty) return '';
  final sb = StringBuffer()
    ..writeln('  <h3>Additional Exported Attachments</h3>')
    ..writeln('  <div class="filmstrip">');
  for (final p in extraPngs) {
    final img = _resolveImage(p, embedImages: embedImages, htmlOutPath: htmlOutPath);
    if (img == null) continue;
    final name = _basename(p);
    sb
      ..writeln('    <article class="pass-card">')
      ..writeln('      <div class="pass-head"><strong class="pass-label">${escapeHtml(name)}</strong></div>')
      ..writeln('      <div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="${escapeHtml(name)}">')
      ..writeln('        <img src="${escapeHtml(img.src)}" alt="${escapeHtml(name)}" loading="lazy">')
      ..writeln('      </div>')
      ..writeln('    </article>');
  }
  sb.writeln('  </div>');
  return sb.toString();
}

/// Renders an ordered pass filmstrip and resource report from `overview` JSON
/// plus optional dumped pass PNGs.
String renderOverviewHtmlReport(
  Map<String, dynamic> overview, {
  String? dumpDir,
  Map<String, dynamic>? dumpJson,
  String? title,
  bool embedImages = true,
  String? htmlOutPath,
}) {
  final backend = (overview['backend'] as String?) ?? 'renderdoc';
  final api = (overview['graphics_api'] as String?) ?? '';
  final capturePath = (overview['capture_path'] as String?) ?? '';
  final summary = _asMap(overview['summary']);
  final passes = _asList(overview['render_passes']);
  final textures = _asList(overview['textures']);
  final buffers = _asList(overview['buffers']);

  final pageTitle = title ?? 'Impeller Frame Overview - ${_basename(capturePath)}';
  final texIndex = _indexTextures(textures);
  final pngIndex = _indexPassPngs(dumpDir, dumpJson);
  final matchedPngs = <String>{};

  final body = StringBuffer()
    ..writeln('<header class="hero">')
    ..writeln('  <div class="hero-top">')
    ..writeln('    <h1>${escapeHtml(pageTitle)}</h1>')
    ..writeln('    <span class="badge badge-backend">${escapeHtml(backend)}</span>');
  if (api.isNotEmpty) {
    body.writeln('    <span class="badge badge-api">${escapeHtml(api)}</span>');
  }
  body
    ..writeln('  </div>')
    ..writeln('  <div class="meta-row">')
    ..writeln('    <span><strong>Capture:</strong> <code title="${escapeHtml(capturePath)}">${escapeHtml(_basename(capturePath))}</code></span>')
    ..writeln('  </div>')
    ..writeln('</header>')
    ..writeln('<section class="kpi-grid">')
    ..writeln(_kpiCard('Render Passes', '${_asInt(summary['render_pass_count'])}', '${_asInt(summary['resolve_count'])} resolves'))
    ..writeln(_kpiCard('Draw Calls', '${_asInt(summary['draw_call_count'])}', '${_asInt(summary['clear_count'])} clears / ${_asInt(summary['copy_count'])} copies'))
    ..writeln(_kpiCard('Textures', '${_asInt(summary['texture_count'])}', _fmtBytes(_asInt(summary['total_texture_bytes']))))
    ..writeln(_kpiCard('Buffers', '${_asInt(summary['buffer_count'])}', _fmtBytes(_asInt(summary['total_buffer_bytes']))))
    ..writeln('</section>')
    ..writeln('<section class="card">')
    ..writeln('  <h2>Ordered Render Pass Filmstrip</h2>')
    ..writeln('  <p class="subtitle">Attachments render on a checkerboard transparency backdrop so alpha and clip bugs stand out. Click any frame to zoom.</p>');

  if (passes.isEmpty) {
    body.writeln('  <p class="empty">No render passes recorded in this capture.</p>');
  } else {
    body.writeln('  <div class="filmstrip">');
    for (var i = 0; i < passes.length; i++) {
      body.write(_renderPassCard(
        pass: _asMap(passes[i]),
        fallbackIndex: i,
        texById: texIndex.byId,
        texByName: texIndex.byName,
        pngByEid: pngIndex.byEid,
        pngByPassIndex: pngIndex.byPassIndex,
        matchedPngs: matchedPngs,
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      ));
    }
    body.writeln('  </div>');
  }

  final extraPngs =
      pngIndex.dirPngs.where((p) => !matchedPngs.contains(p)).toList();
  body
    ..write(_renderExtraAttachments(
      extraPngs,
      embedImages: embedImages,
      htmlOutPath: htmlOutPath,
    ))
    ..writeln('</section>');

  if (textures.isNotEmpty) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>Textures (${textures.length})</h2>')
      ..writeln(_renderTexturesTable(textures))
      ..writeln('</section>');
  }
  if (buffers.isNotEmpty) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>Buffers (${buffers.length})</h2>')
      ..writeln(_renderBuffersTable(buffers))
      ..writeln('</section>');
  }

  return _wrapHtmlDocument(pageTitle, body.toString(), includeLightbox: true);
}

String _renderDumpCard(
  int index,
  Map<String, dynamic> item, {
  required bool embedImages,
  required String? htmlOutPath,
}) {
  final saved = item['saved'] != false;
  final rawEid = item['eid'];
  final eidLabel = rawEid is num ? 'EID ${rawEid.toInt()}' : 'EID n/a';
  final rtIdx = _asInt(item['rt_index']);
  final texName = (item['texture_name'] as String?) ?? 'RT$rtIdx';
  final pngPath = (item['png_path'] as String?) ?? '';
  final img = saved
      ? _resolveImage(
          pngPath,
          embedImages: embedImages,
          htmlOutPath: htmlOutPath,
        )
      : null;
  final dimsStr = img != null ? '${img.width}x${img.height}' : '';
  final dimsSuffix = dimsStr.isNotEmpty ? ' — $dimsStr' : '';
  final caption = '$eidLabel (RT$rtIdx) — $texName$dimsSuffix';

  final sb = StringBuffer()
    ..writeln('    <article class="pass-card">')
    ..writeln('      <div class="pass-head">')
    ..writeln('        <span class="pass-idx">#$index</span>')
    ..writeln('        <strong class="pass-label" title="${escapeHtml(texName)}">${escapeHtml(texName)}</strong>')
    ..writeln('      </div>')
    ..writeln('      <div class="pass-meta">')
    ..writeln('        <span>${escapeHtml(eidLabel)}</span>')
    ..writeln('        <span>RT$rtIdx</span>');
  if (dimsStr.isNotEmpty) {
    sb.writeln('        <span>${escapeHtml(dimsStr)}</span>');
  }
  sb.writeln('      </div>');

  if (img != null) {
    sb
      ..writeln('      <div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="${escapeHtml(caption)}">')
      ..writeln('        <img src="${escapeHtml(img.src)}" alt="${escapeHtml(texName)}" loading="lazy">')
      ..writeln('      </div>');
  } else if (!saved) {
    sb.writeln('      <div class="no-img">Attachment export failed (saved: false)</div>');
  } else {
    sb.writeln('      <div class="no-img">PNG missing or invalid at ${escapeHtml(_basename(pngPath))}</div>');
  }
  sb.writeln('    </article>');
  return sb.toString();
}

/// Renders a standalone filmstrip report directly from a `dump` JSON output.
String renderDumpHtmlReport(
  Map<String, dynamic> dump, {
  String? title,
  bool embedImages = true,
  String? htmlOutPath,
}) {
  final backend = (dump['backend'] as String?) ?? 'renderdoc';
  final capturePath = (dump['capture_path'] as String?) ?? '';
  final exported = _asList(dump['exported']);
  final pageTitle = title ?? 'Impeller Pass Dump - ${_basename(capturePath)}';

  final body = StringBuffer()
    ..writeln('<header class="hero">')
    ..writeln('  <div class="hero-top">')
    ..writeln('    <h1>${escapeHtml(pageTitle)}</h1>')
    ..writeln('    <span class="badge badge-backend">${escapeHtml(backend)}</span>')
    ..writeln('  </div>')
    ..writeln('  <div class="meta-row">')
    ..writeln('    <span><strong>Capture:</strong> <code title="${escapeHtml(capturePath)}">${escapeHtml(_basename(capturePath))}</code></span>')
    ..writeln('    <span><strong>Exported:</strong> ${exported.length} attachments</span>')
    ..writeln('  </div>')
    ..writeln('</header>')
    ..writeln('<section class="card">')
    ..writeln('  <h2>Exported Pass Attachments</h2>')
    ..writeln('  <p class="subtitle">Displayed over a checkerboard transparency backdrop. Click any image to zoom.</p>');

  if (exported.isEmpty) {
    body.writeln('  <p class="empty">No exported PNG attachments found.</p>');
  } else {
    body.writeln('  <div class="filmstrip">');
    for (var i = 0; i < exported.length; i++) {
      body.write(_renderDumpCard(
        i,
        _asMap(exported[i]),
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      ));
    }
    body.writeln('  </div>');
  }
  body.writeln('</section>');
  return _wrapHtmlDocument(pageTitle, body.toString(), includeLightbox: true);
}

String _renderPassAndDrawDeltasSection(
  List<dynamic> passDeltas,
  List<dynamic> drawByPass,
  List<dynamic> drawByMarker,
) {
  final sb = StringBuffer()
    ..writeln('<section class="card">')
    ..writeln('  <h2>Pass &amp; Draw Count Deltas</h2>');
  if (passDeltas.isEmpty && drawByPass.isEmpty && drawByMarker.isEmpty) {
    sb
      ..writeln('  <p class="empty">No render pass or draw count differences detected.</p>')
      ..writeln('</section>');
    return sb.toString();
  }
  if (passDeltas.isNotEmpty) {
    sb
      ..writeln('  <h3>Added / Removed Render Passes</h3>')
      ..writeln(_renderCountDeltaTable(
        passDeltas,
        labelKey: 'label',
        baseKey: 'baseline_count',
        candKey: 'candidate_count',
        headerLabel: 'Pass Label',
      ));
  }
  if (drawByPass.isNotEmpty) {
    sb
      ..writeln('  <h3>Draw Deltas by Render Pass</h3>')
      ..writeln(_renderCountDeltaTable(
        drawByPass,
        labelKey: 'label',
        baseKey: 'baseline_draws',
        candKey: 'candidate_draws',
        headerLabel: 'Pass Label',
      ));
  }
  if (drawByMarker.isNotEmpty) {
    sb
      ..writeln('  <h3>Draw Deltas by Impeller Marker</h3>')
      ..writeln(_renderCountDeltaTable(
        drawByMarker,
        labelKey: 'marker',
        baseKey: 'baseline_draws',
        candKey: 'candidate_draws',
        headerLabel: 'Marker',
      ));
  }
  sb.writeln('</section>');
  return sb.toString();
}

String _renderMemoryDeltasSection(
  List<dynamic> texDeltas,
  List<dynamic> bufDeltas,
) {
  final sb = StringBuffer()
    ..writeln('<section class="card">')
    ..writeln('  <h2>Texture &amp; Buffer Memory Deltas</h2>');
  if (texDeltas.isEmpty && bufDeltas.isEmpty) {
    sb
      ..writeln('  <p class="empty">No texture or buffer byte-size changes detected.</p>')
      ..writeln('</section>');
    return sb.toString();
  }
  if (texDeltas.isNotEmpty) {
    sb
      ..writeln('  <h3>Texture Memory Deltas</h3>')
      ..writeln(_renderMemoryDeltaTable(texDeltas));
  }
  if (bufDeltas.isNotEmpty) {
    sb
      ..writeln('  <h3>Buffer Memory Deltas</h3>')
      ..writeln(_renderMemoryDeltaTable(bufDeltas));
  }
  sb.writeln('</section>');
  return sb.toString();
}

/// Renders a visual diff report comparing two Impeller captures with optional
/// side-by-side/slider pass comparisons and `pixel-diff-images` heatmaps.
String renderDiffHtmlReport(
  Map<String, dynamic> diff, {
  String? baselineDumpDir,
  String? candidateDumpDir,
  String? heatmapDir,
  String? title,
  bool embedImages = true,
  String? htmlOutPath,
}) {
  final basePath = (diff['baseline'] as String?) ?? '';
  final candPath = (diff['candidate'] as String?) ?? '';
  final pageTitle = title ??
      'Impeller Frame Diff - ${_basename(basePath)} vs ${_basename(candPath)}';
  final summaryDeltas = _asMap(diff['summary_deltas']);

  final body = StringBuffer()
    ..writeln('<header class="hero">')
    ..writeln('  <div class="hero-top">')
    ..writeln('    <h1>${escapeHtml(pageTitle)}</h1>')
    ..writeln('  </div>')
    ..writeln('  <div class="meta-row">')
    ..writeln('    <span><strong>Baseline:</strong> <code title="${escapeHtml(basePath)}">${escapeHtml(_basename(basePath))}</code></span>')
    ..writeln('    <span><strong>Candidate:</strong> <code title="${escapeHtml(candPath)}">${escapeHtml(_basename(candPath))}</code></span>')
    ..writeln('  </div>')
    ..writeln('</header>')
    ..writeln('<section class="kpi-grid">')
    ..writeln(_deltaIntKpi('Render Passes', _asMap(summaryDeltas['render_pass_count'])))
    ..writeln(_deltaIntKpi('Draw Calls', _asMap(summaryDeltas['draw_call_count'])))
    ..writeln(_deltaIntKpi('Textures', _asMap(summaryDeltas['texture_count'])))
    ..writeln(_deltaBytesKpi('Texture Memory', _asMap(summaryDeltas['total_texture_bytes'])))
    ..writeln(_deltaBytesKpi('Buffer Memory', _asMap(summaryDeltas['total_buffer_bytes'])))
    ..writeln('</section>');

  final basePngs = _listPngsInDir(baselineDumpDir);
  final candPngs = _listPngsInDir(candidateDumpDir);
  final heatPngs = _listPngsInDir(heatmapDir);
  if (basePngs.isNotEmpty || candPngs.isNotEmpty) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>Visual Pass Comparison</h2>')
      ..writeln('  <p class="subtitle">Compare matched passes side-by-side or drag the split slider to inspect pixel differences.</p>')
      ..writeln(_renderVisualPassComparisons(
        basePngs,
        candPngs,
        heatPngs,
        embedImages: embedImages,
        htmlOutPath: htmlOutPath,
      ))
      ..writeln('</section>');
  }

  body
    ..write(_renderPassAndDrawDeltasSection(
      _asList(diff['pass_label_deltas']),
      _asList(diff['draw_deltas_by_pass']),
      _asList(diff['draw_deltas_by_marker']),
    ))
    ..write(_renderMemoryDeltasSection(
      _asList(diff['texture_deltas']),
      _asList(diff['buffer_deltas']),
    ));

  return _wrapHtmlDocument(
    pageTitle,
    body.toString(),
    includeLightbox: true,
    includeSliderJs: basePngs.isNotEmpty && candPngs.isNotEmpty,
  );
}

String _renderCrosshairStage({
  required ({String src, int width, int height})? img,
  required int x,
  required int y,
  required String texName,
}) {
  if (img == null) {
    return '  <p class="empty">No target attachment PNG was supplied (pass <code>--image &lt;attachment.png&gt;</code> to render the crosshair overlay on the framebuffer image).</p>';
  }
  final imgW = img.width;
  final imgH = img.height;
  final minDim = math.min(imgW, imgH).toDouble();
  final cx = x + 0.5;
  final cy = y + 0.5;
  final radius = math.max(2.5, minDim * 0.02);
  final strokeW = math.max(0.75, minDim * 0.003);
  final dashA = (strokeW * 4.0).toStringAsFixed(1);
  final dashB = (strokeW * 2.5).toStringAsFixed(1);
  final fontSize = math.max(6.0, minDim * 0.032).clamp(6.0, 28.0);
  final labelText = '($x, $y)';
  final boxW = math.min(imgW - 4.0, labelText.length * fontSize * 0.65 + fontSize * 0.8);
  final boxH = fontSize * 1.5;
  final labelX = (cx + radius + fontSize * 0.5 + boxW < imgW)
      ? cx + radius + fontSize * 0.5
      : math.max(2.0, cx - radius - fontSize * 0.5 - boxW);
  final labelY = (cy - boxH - 4.0 > 0)
      ? cy - boxH - 4.0
      : math.min(imgH - boxH - 2.0, cy + radius + 4.0);
  return '''
  <p class="subtitle">Attachment dimensions: ${imgW}x$imgH. Crosshair centered at pixel ($x, $y).</p>
  <div class="crosshair-stage checker-box" data-crosshair-x="$x" data-crosshair-y="$y">
    <img src="${escapeHtml(img.src)}" alt="${escapeHtml(texName)}" width="$imgW" height="$imgH">
    <svg class="crosshair-svg" viewBox="0 0 $imgW $imgH" preserveAspectRatio="none" aria-label="Crosshair at ($x, $y)">
      <line x1="${cx.toStringAsFixed(1)}" y1="0" x2="${cx.toStringAsFixed(1)}" y2="$imgH" stroke="#ff00ff" stroke-width="${strokeW.toStringAsFixed(2)}" stroke-dasharray="$dashA $dashB"/>
      <line x1="0" y1="${cy.toStringAsFixed(1)}" x2="$imgW" y2="${cy.toStringAsFixed(1)}" stroke="#ff00ff" stroke-width="${strokeW.toStringAsFixed(2)}" stroke-dasharray="$dashA $dashB"/>
      <circle cx="${cx.toStringAsFixed(1)}" cy="${cy.toStringAsFixed(1)}" r="${radius.toStringAsFixed(1)}" fill="none" stroke="#ff00ff" stroke-width="${(strokeW * 1.4).toStringAsFixed(2)}"/>
      <rect x="${labelX.toStringAsFixed(1)}" y="${labelY.toStringAsFixed(1)}" width="${boxW.toStringAsFixed(1)}" height="${boxH.toStringAsFixed(1)}" rx="${(fontSize * 0.25).toStringAsFixed(1)}" fill="rgba(15,23,42,0.85)"/>
      <text x="${(labelX + fontSize * 0.35).toStringAsFixed(1)}" y="${(labelY + fontSize * 1.1).toStringAsFixed(1)}" fill="#ffffff" font-size="${fontSize.toStringAsFixed(1)}" font-family="monospace">${escapeHtml(labelText)}</text>
    </svg>
  </div>''';
}

String _renderPixelHistoryRow(int index, Map<String, dynamic> ev) {
  final passed = ev['passed'] == true;
  final markers = _asList(ev['markers']).map((m) => m.toString()).toList();
  final failedReasons = _asMap(ev['failed_reasons']);
  final activeFailures = failedReasons.entries
      .where((e) => e.value == true)
      .map((e) => e.key)
      .toList();
  final failurePills = activeFailures
      .map((r) => ' <span class="pill pill-warn">${escapeHtml(r)}</span>')
      .join();
  final statusHtml = passed
      ? '<span class="pill pill-good">PASS</span>'
      : '<span class="pill pill-bad">FAIL</span>$failurePills';
  final markerHtml = markers.isNotEmpty
      ? '<div class="marker-chain">${markers.map(escapeHtml).join(' &rsaquo; ')}</div>'
      : '';
  return '      <tr class="${passed ? 'row-pass' : 'row-fail'}">'
      '<td>$index</td>'
      '<td><code>${_asInt(ev['eid'])}</code></td>'
      '<td><strong>${escapeHtml(ev['name'])}</strong>$markerHtml</td>'
      '<td>$statusHtml</td>'
      '<td>${_renderPixelSample(_asMap(ev['pre_mod']))}</td>'
      '<td>${_renderPixelSample(_asMap(ev['shader_out']))}</td>'
      '<td>${_renderPixelSample(_asMap(ev['post_mod']))}</td>'
      '</tr>';
}

String _renderPixelHistoryTimeline(List<dynamic> events, int x, int y) {
  if (events.isEmpty) {
    return '  <p class="empty">No draw calls touched pixel ($x, $y).</p>';
  }
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>#</th><th>EID</th><th>Draw &amp; Markers</th><th>Status / Tests</th><th>Pre-Mod</th><th>Shader Out</th><th>Post-Mod</th></tr></thead>')
    ..writeln('    <tbody>');
  for (var i = 0; i < events.length; i++) {
    sb.writeln(_renderPixelHistoryRow(i, _asMap(events[i])));
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

/// Renders a visual `pixel-history` report overlaying a crosshair at `(x, y)`
/// on the target attachment PNG alongside the ordered timeline of draws.
String renderPixelHistoryHtmlReport(
  Map<String, dynamic> history, {
  String? imagePath,
  String? title,
  bool embedImages = true,
  String? htmlOutPath,
}) {
  final backend = (history['backend'] as String?) ?? 'renderdoc';
  final capturePath = (history['capture_path'] as String?) ?? '';
  final x = _asInt(history['x']);
  final y = _asInt(history['y']);
  final refEid = _asInt(history['reference_eid']);
  final tex = _asMap(history['texture']);
  final texName = (tex['name'] as String?) ?? (tex['id'] as String?) ?? '';
  final events = _asList(history['events']);

  final pageTitle = title ?? 'Pixel History ($x, $y) - ${_basename(capturePath)}';
  final img = _resolveImage(
    imagePath,
    embedImages: embedImages,
    htmlOutPath: htmlOutPath,
  );
  final passedCount = events.where((e) => _asMap(e)['passed'] == true).length;
  final failedCount = events.length - passedCount;

  final body = StringBuffer()
    ..writeln('<header class="hero">')
    ..writeln('  <div class="hero-top">')
    ..writeln('    <h1>${escapeHtml(pageTitle)}</h1>')
    ..writeln('    <span class="badge badge-backend">${escapeHtml(backend)}</span>')
    ..writeln('  </div>')
    ..writeln('  <div class="meta-row">')
    ..writeln('    <span><strong>Pixel:</strong> <code>($x, $y)</code></span>')
    ..writeln('    <span><strong>Reference EID:</strong> <code>$refEid</code></span>')
    ..writeln('    <span><strong>Target Texture:</strong> <code>${escapeHtml(texName)}</code></span>')
    ..writeln('    <span><strong>Events:</strong> ${events.length} ($passedCount passed, $failedCount failed)</span>')
    ..writeln('  </div>')
    ..writeln('</header>')
    ..writeln('<section class="card">')
    ..writeln('  <h2>Target Attachment Crosshair ($x, $y)</h2>')
    ..writeln(_renderCrosshairStage(img: img, x: x, y: y, texName: texName))
    ..writeln('</section>')
    ..writeln('<section class="card">')
    ..writeln('  <h2>Ordered Draw Timeline at ($x, $y)</h2>')
    ..writeln(_renderPixelHistoryTimeline(events, x, y))
    ..writeln('</section>');

  return _wrapHtmlDocument(pageTitle, body.toString());
}

String _renderPixelSample(Map<String, dynamic> sample) {
  final rgba = _asList(sample['rgba']).map((v) => _asDouble(v)).toList();
  if (rgba.length < 4) return '-';
  final r = (rgba[0].clamp(0.0, 1.0) * 255).round();
  final g = (rgba[1].clamp(0.0, 1.0) * 255).round();
  final b = (rgba[2].clamp(0.0, 1.0) * 255).round();
  final a = rgba[3].clamp(0.0, 1.0);
  final rgbaCss = 'rgba($r,$g,$b,${a.toStringAsFixed(3)})';
  final rgbaText = rgba.map((v) => v.toStringAsFixed(2)).join(', ');
  final extra = <String>[];
  if (sample['depth'] is num) {
    extra.add('d=${_asDouble(sample['depth']).toStringAsFixed(3)}');
  }
  if (sample['stencil'] is num) {
    extra.add('s=${_asInt(sample['stencil'])}');
  }
  return '<div class="pixel-cell">'
      '<span class="color-chip"><span class="color-fill" style="background:$rgbaCss"></span></span>'
      '<span><code>[$rgbaText]</code>'
      '${extra.isNotEmpty ? '<div class="pixel-ds">${escapeHtml(extra.join(' '))}</div>' : ''}'
      '</span></div>';
}

String _formatTextureMeta(Map<String, dynamic>? tex) {
  if (tex == null) return '';
  final w = _asInt(tex['width']);
  final h = _asInt(tex['height']);
  final fmt = (tex['format'] as String?) ?? '';
  final ms = _asInt(tex['ms_samp']);
  final parts = <String>[];
  if (w > 0 && h > 0) parts.add('${w}x$h');
  if (ms > 1) parts.add('${ms}x MSAA');
  if (fmt.isNotEmpty) parts.add(fmt);
  return parts.join(' · ');
}

String _renderTexturesTable(List<dynamic> textures) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Name</th><th>Dimensions</th><th>Format</th><th class="num">MSAA</th><th class="num">Size</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in textures) {
    final t = _asMap(raw);
    final w = _asInt(t['width']);
    final h = _asInt(t['height']);
    sb.writeln(
      '      <tr>'
      '<td>${escapeHtml(t['name'])}</td>'
      '<td>${w > 0 && h > 0 ? '${w}x$h' : '-'}</td>'
      '<td><code>${escapeHtml(t['format'] ?? '-')}</code></td>'
      '<td class="num">${_asInt(t['ms_samp']) > 0 ? '${_asInt(t['ms_samp'])}x' : '-'}</td>'
      '<td class="num">${escapeHtml(_fmtBytes(_asInt(t['byte_size'])))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _renderBuffersTable(List<dynamic> buffers) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>ID</th><th>Name</th><th class="num">Size</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in buffers) {
    final b = _asMap(raw);
    sb.writeln(
      '      <tr>'
      '<td><code>${escapeHtml(b['id'])}</code></td>'
      '<td>${escapeHtml(b['name'])}</td>'
      '<td class="num">${escapeHtml(_fmtBytes(_asInt(b['byte_size'])))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _normalizedPassStem(String pngPath) {
  final base = _basename(pngPath);
  final mPass = RegExp(r'^pass_\d+_(?:eid_\d+|clear_only)_(.*)\.png$').firstMatch(base);
  if (mPass != null) return mPass.group(1)!;
  final mFinal = RegExp(r'^final_(?:eid_\d+|clear_only)(_rt\d+)?\.png$').firstMatch(base);
  if (mFinal != null) return 'final${mFinal.group(1) ?? ''}';
  return base.replaceFirst(RegExp(r'\.png$', caseSensitive: false), '');
}

Map<String, String> _indexDumpPngsByOccurrence(List<String> pngs) {
  final counts = <String, int>{};
  final out = <String, String>{};
  for (final p in pngs) {
    final stem = _normalizedPassStem(p);
    final occ = (counts[stem] ?? 0) + 1;
    counts[stem] = occ;
    final key = occ == 1 ? stem : '$stem (#$occ)';
    out[key] = p;
  }
  return out;
}

bool _isCropSidecarPng(String pngPath) {
  final lower = _basename(pngPath).toLowerCase();
  return lower.endsWith('_baseline_crop.png') ||
      lower.endsWith('_candidate_crop.png');
}

({
  List<String> filtered,
  Map<String, String> byExact,
  Map<String, String> byStem,
  Map<String, String> byPassNum,
}) _indexHeatmaps(List<String> heatPngs) {
  final filtered = heatPngs.where((p) => !_isCropSidecarPng(p)).toList();
  final byExact = <String, String>{};
  final byStem = <String, String>{};
  final byPassNum = <String, String>{};
  final passNumRe = RegExp(r'(pass_\d+)');
  for (final p in filtered) {
    final base = _basename(p);
    byExact.putIfAbsent(base, () => p);
    byStem.putIfAbsent(_normalizedPassStem(p), () => p);
    final m = passNumRe.firstMatch(base);
    if (m != null) byPassNum.putIfAbsent(m.group(1)!, () => p);
  }
  return (filtered: filtered, byExact: byExact, byStem: byStem, byPassNum: byPassNum);
}

String? _resolveHeatmapPath({
  required String key,
  required String? bPath,
  required String? cPath,
  required int totalKeys,
  required ({
    List<String> filtered,
    Map<String, String> byExact,
    Map<String, String> byStem,
    Map<String, String> byPassNum,
  }) heatIndex,
}) {
  if (bPath != null) {
    final exact = heatIndex.byExact[_basename(bPath)];
    if (exact != null) return exact;
  }
  final byStem = heatIndex.byStem[key];
  if (byStem != null) return byStem;
  final samplePath = bPath ?? cPath;
  final prefix = samplePath != null
      ? RegExp(r'^(pass_\d+)').firstMatch(_basename(samplePath))?.group(1)
      : null;
  if (prefix != null && heatIndex.byPassNum.containsKey(prefix)) {
    return heatIndex.byPassNum[prefix];
  }
  if (heatIndex.filtered.length == 1 && totalKeys == 1) {
    return heatIndex.filtered.first;
  }
  return null;
}

String _renderMatchedCompareBody({
  required int index,
  required String key,
  required String bPath,
  required String cPath,
  required String? hPath,
  required ({String src, int width, int height}) bImg,
  required ({String src, int width, int height}) cImg,
  required ({String src, int width, int height})? hImg,
}) {
  final sb = StringBuffer()
    ..writeln('      <div id="cmp-$index" class="cmp-container mode-side">')
    ..writeln('        <div class="side-grid">')
    ..writeln('          <figure><figcaption>Baseline (${escapeHtml(_basename(bPath))})</figcaption><div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="Baseline: ${escapeHtml(key)}"><img class="side-base" src="${escapeHtml(bImg.src)}" alt="Baseline ${escapeHtml(key)}"></div></figure>')
    ..writeln('          <figure><figcaption>Candidate (${escapeHtml(_basename(cPath))})</figcaption><div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="Candidate: ${escapeHtml(key)}"><img class="side-cand" src="${escapeHtml(cImg.src)}" alt="Candidate ${escapeHtml(key)}"></div></figure>');
  if (hImg != null && hPath != null) {
    sb.writeln(
      '          <figure><figcaption>Diff Heatmap (${escapeHtml(_basename(hPath))})</figcaption><div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="Heatmap: ${escapeHtml(key)}"><img src="${escapeHtml(hImg.src)}" alt="Heatmap ${escapeHtml(key)}"></div></figure>',
    );
  }
  sb
    ..writeln('        </div>')
    ..writeln('        <div class="slider-view">')
    ..writeln('          <div class="slider-stage checker-box">')
    ..writeln('            <img class="slider-base" alt="Baseline ${escapeHtml(key)}" style="clip-path:inset(0 50% 0 0)">')
    ..writeln('            <img class="slider-cand" alt="Candidate ${escapeHtml(key)}" style="clip-path:inset(0 0 0 50%)">')
    ..writeln('            <div class="slider-divider" style="left:50%"></div>')
    ..writeln('          </div>')
    ..writeln('          <label class="slider-control"><span>Baseline</span><input type="range" min="0" max="100" value="50" class="cmp-range"><span>Candidate</span></label>')
    ..writeln('        </div>')
    ..writeln('      </div>');
  return sb.toString();
}

String _renderCompareCard({
  required int index,
  required String key,
  required String? bPath,
  required String? cPath,
  required String? hPath,
  required bool embedImages,
  required String? htmlOutPath,
}) {
  final bImg = _resolveImage(bPath, embedImages: embedImages, htmlOutPath: htmlOutPath);
  final cImg = _resolveImage(cPath, embedImages: embedImages, htmlOutPath: htmlOutPath);
  final hImg = _resolveImage(hPath, embedImages: embedImages, htmlOutPath: htmlOutPath);
  final isMatched = bImg != null && cImg != null;
  final statusPill = isMatched
      ? '<span class="pill pill-neutral">MATCHED</span>'
      : (cImg != null
          ? '<span class="pill pill-good">ADDED</span>'
          : '<span class="pill pill-bad">REMOVED</span>');

  final sb = StringBuffer()
    ..writeln('    <article class="compare-card">')
    ..writeln('      <div class="compare-head">')
    ..writeln('        <strong>${escapeHtml(key)}</strong>')
    ..writeln('        $statusPill');
  if (isMatched) {
    sb.writeln(
      '        <div class="mode-toggle">'
      '<button type="button" class="mode-btn active" data-target="cmp-$index" data-mode="side">Side-by-Side</button>'
      '<button type="button" class="mode-btn" data-target="cmp-$index" data-mode="slider">Slider</button>'
      '</div>',
    );
  }
  sb.writeln('      </div>');

  if (isMatched) {
    sb.write(_renderMatchedCompareBody(
      index: index,
      key: key,
      bPath: bPath!,
      cPath: cPath!,
      hPath: hPath,
      bImg: bImg,
      cImg: cImg,
      hImg: hImg,
    ));
  } else if (cImg != null) {
    sb.writeln(
      '      <div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="Added: ${escapeHtml(key)}"><img src="${escapeHtml(cImg.src)}" alt="Added ${escapeHtml(key)}"></div>',
    );
  } else if (bImg != null) {
    sb.writeln(
      '      <div class="checker-box zoom-trigger" role="button" tabindex="0" data-zoom-caption="Removed: ${escapeHtml(key)}"><img src="${escapeHtml(bImg.src)}" alt="Removed ${escapeHtml(key)}"></div>',
    );
  }
  sb.writeln('    </article>');
  return sb.toString();
}

String _renderVisualPassComparisons(
  List<String> basePngs,
  List<String> candPngs,
  List<String> heatPngs, {
  required bool embedImages,
  String? htmlOutPath,
}) {
  final baseMap = _indexDumpPngsByOccurrence(basePngs);
  final candMap = _indexDumpPngsByOccurrence(candPngs);
  final heatIndex = _indexHeatmaps(heatPngs);
  final keys = <String>[
    ...baseMap.keys,
    for (final k in candMap.keys)
      if (!baseMap.containsKey(k)) k,
  ];

  final sb = StringBuffer()..writeln('  <div class="compare-list">');
  for (var i = 0; i < keys.length; i++) {
    final key = keys[i];
    final bPath = baseMap[key];
    final cPath = candMap[key];
    final hPath = _resolveHeatmapPath(
      key: key,
      bPath: bPath,
      cPath: cPath,
      totalKeys: keys.length,
      heatIndex: heatIndex,
    );
    sb.write(_renderCompareCard(
      index: i,
      key: key,
      bPath: bPath,
      cPath: cPath,
      hPath: hPath,
      embedImages: embedImages,
      htmlOutPath: htmlOutPath,
    ));
  }
  sb.writeln('  </div>');
  return sb.toString();
}

String _renderCountDeltaTable(
  List<dynamic> items, {
  required String labelKey,
  required String baseKey,
  required String candKey,
  required String headerLabel,
}) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>${escapeHtml(headerLabel)}</th><th class="num">Baseline</th><th class="num">Candidate</th><th class="num">Delta</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in items) {
    final item = _asMap(raw);
    final delta = _asInt(item['delta']);
    final cls = delta < 0 ? 'delta-good' : (delta > 0 ? 'delta-bad' : '');
    sb.writeln(
      '      <tr>'
      '<td>${escapeHtml(item[labelKey])}</td>'
      '<td class="num">${_asInt(item[baseKey])}</td>'
      '<td class="num">${_asInt(item[candKey])}</td>'
      '<td class="num $cls">${escapeHtml(_fmtSignedInt(delta))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _renderMemoryDeltaTable(List<dynamic> items) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Resource</th><th class="num">Baseline</th><th class="num">Candidate</th><th class="num">Delta</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in items) {
    final item = _asMap(raw);
    final delta = _asInt(item['delta']);
    final cls = delta < 0 ? 'delta-good' : (delta > 0 ? 'delta-bad' : '');
    sb.writeln(
      '      <tr>'
      '<td>${escapeHtml(item['name'])}</td>'
      '<td class="num">${escapeHtml(_fmtBytes(_asInt(item['baseline_bytes'])))}</td>'
      '<td class="num">${escapeHtml(_fmtBytes(_asInt(item['candidate_bytes'])))}</td>'
      '<td class="num $cls">${escapeHtml(_fmtSignedBytes(delta))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _kpiCard(
  String label,
  String value,
  String detail, {
  String accent = 'neutral',
}) {
  return '''
<div class="kpi kpi-${escapeHtml(accent)}">
  <div class="kpi-label">${escapeHtml(label)}</div>
  <div class="kpi-value">${escapeHtml(value)}</div>
  <div class="kpi-detail">${escapeHtml(detail)}</div>
</div>''';
}

String _deltaIntKpi(String label, Map<String, dynamic> d) {
  final b = _asInt(d['baseline']);
  final c = _asInt(d['candidate']);
  final delta = _asInt(d['delta']);
  final accent = delta == 0 ? 'neutral' : (delta < 0 ? 'good' : 'bad');
  return _kpiCard(label, _fmtSignedInt(delta), '$b -> $c', accent: accent);
}

String _deltaBytesKpi(String label, Map<String, dynamic> d) {
  final b = _asInt(d['baseline']);
  final c = _asInt(d['candidate']);
  final delta = _asInt(d['delta']);
  final accent = delta == 0 ? 'neutral' : (delta < 0 ? 'good' : 'bad');
  return _kpiCard(
    label,
    _fmtSignedBytes(delta),
    '${_fmtBytes(b)} -> ${_fmtBytes(c)}',
    accent: accent,
  );
}

String _wrapHtmlDocument(
  String title,
  String bodyHtml, {
  bool includeLightbox = false,
  bool includeSliderJs = false,
}) {
  final scriptBuf = StringBuffer();
  if (includeLightbox || includeSliderJs) {
    scriptBuf.writeln('<script>');
    scriptBuf.writeln('(function () {');
    if (includeLightbox) {
      scriptBuf.writeln('''
  var modal = document.getElementById("zoom-modal");
  var modalImg = document.getElementById("zoom-img");
  var modalCap = document.getElementById("zoom-caption");
  var closeBtn = document.getElementById("zoom-close");
  function openZoom(trigger) {
    var img = trigger.querySelector("img");
    if (!img || !modal) return;
    modalImg.setAttribute("src", img.getAttribute("src") || "");
    modalImg.setAttribute("alt", img.getAttribute("alt") || "");
    modalCap.textContent = trigger.getAttribute("data-zoom-caption") || "";
    modal.classList.add("open");
  }
  function closeZoom() {
    if (modal) modal.classList.remove("open");
  }
  document.querySelectorAll(".zoom-trigger").forEach(function (el) {
    el.addEventListener("click", function () { openZoom(el); });
    el.addEventListener("keydown", function (ev) {
      if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); openZoom(el); }
    });
  });
  if (closeBtn) closeBtn.addEventListener("click", closeZoom);
  if (modal) modal.addEventListener("click", function (ev) { if (ev.target === modal) closeZoom(); });
  document.addEventListener("keydown", function (ev) { if (ev.key === "Escape") closeZoom(); });
''');
    }
    if (includeSliderJs) {
      scriptBuf.writeln('''
  document.querySelectorAll(".mode-btn").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var target = document.getElementById(btn.getAttribute("data-target"));
      var mode = btn.getAttribute("data-mode");
      if (!target) return;
      if (mode === "slider") {
        var sideBase = target.querySelector(".side-base");
        var sideCand = target.querySelector(".side-cand");
        var slBase = target.querySelector(".slider-base");
        var slCand = target.querySelector(".slider-cand");
        if (sideBase && slBase && !slBase.getAttribute("src")) {
          slBase.setAttribute("src", sideBase.getAttribute("src") || "");
        }
        if (sideCand && slCand && !slCand.getAttribute("src")) {
          slCand.setAttribute("src", sideCand.getAttribute("src") || "");
        }
      }
      target.classList.toggle("mode-side", mode === "side");
      target.classList.toggle("mode-slider", mode === "slider");
      btn.parentNode.querySelectorAll(".mode-btn").forEach(function (b) {
        b.classList.toggle("active", b === btn);
      });
    });
  });
  document.querySelectorAll(".cmp-range").forEach(function (input) {
    input.addEventListener("input", function () {
      var pct = Number(input.value);
      var stage = input.closest(".slider-view").querySelector(".slider-stage");
      var base = stage.querySelector(".slider-base");
      var cand = stage.querySelector(".slider-cand");
      var div = stage.querySelector(".slider-divider");
      if (base) base.style.clipPath = "inset(0 " + (100 - pct) + "% 0 0)";
      if (cand) cand.style.clipPath = "inset(0 0 0 " + pct + "%)";
      if (div) div.style.left = pct + "%";
    });
  });
''');
    }
    scriptBuf.writeln('})();');
    scriptBuf.writeln('</script>');
  }

  final modalHtml = includeLightbox
      ? '''
<div id="zoom-modal" class="modal" role="dialog" aria-modal="true" aria-label="Zoomed pass attachment">
  <div class="modal-inner">
    <div class="modal-bar">
      <span id="zoom-caption"></span>
      <button id="zoom-close" type="button" class="close-btn">Close (Esc)</button>
    </div>
    <div class="checker-box modal-img-wrap">
      <img id="zoom-img" alt="">
    </div>
  </div>
</div>'''
      : '';

  return '''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title)}</title>
<style>
:root {
  --bg: #f8fafc;
  --surface: #ffffff;
  --border: #e2e8f0;
  --text: #0f172a;
  --muted: #475569;
  --code-bg: #f1f5f9;
  --good: #16a34a;
  --warn: #d97706;
  --bad: #dc2626;
  --accent: #2563eb;
  --checker-a: #e2e8f0;
  --checker-b: #f8fafc;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #0b1120;
    --surface: #111827;
    --border: #1f2937;
    --text: #f1f5f9;
    --muted: #94a3b8;
    --code-bg: #1e293b;
    --good: #4ade80;
    --warn: #fbbf24;
    --bad: #f87171;
    --accent: #60a5fa;
    --checker-a: #1e293b;
    --checker-b: #0f172a;
  }
}
* { box-sizing: border-box; }
body {
  margin: 0;
  padding: 24px;
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.5;
}
.container { max-width: 1180px; margin: 0 auto; }
.hero { margin-bottom: 18px; }
.hero-top { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
h1 { font-size: 1.45rem; margin: 0; }
h2 { font-size: 1.12rem; margin: 0 0 8px; }
h3 { font-size: 0.95rem; margin: 16px 0 8px; color: var(--muted); }
.subtitle { margin: 0 0 12px; font-size: 0.875rem; color: var(--muted); }
.meta-row { display: flex; gap: 18px; flex-wrap: wrap; margin-top: 8px; font-size: 0.875rem; color: var(--muted); }
code { background: var(--code-bg); padding: 2px 6px; border-radius: 4px; font-size: 0.85em; }
.badge { padding: 3px 10px; border-radius: 999px; font-size: 0.75rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; }
.badge-backend { background: var(--accent); color: #fff; }
.badge-api { background: var(--code-bg); color: var(--text); border: 1px solid var(--border); }
.kpi-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(175px, 1fr)); gap: 12px; margin-bottom: 18px; }
.kpi { background: var(--surface); border: 1px solid var(--border); border-radius: 10px; padding: 14px; border-top: 3px solid var(--border); }
.kpi-good { border-top-color: var(--good); }
.kpi-bad { border-top-color: var(--bad); }
.kpi-label { font-size: 0.78rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
.kpi-value { font-size: 1.15rem; font-weight: 700; margin-top: 4px; }
.kpi-detail { font-size: 0.8rem; color: var(--muted); margin-top: 4px; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: 10px; padding: 18px; margin-bottom: 18px; }
.filmstrip { display: grid; grid-template-columns: repeat(auto-fill, minmax(290px, 1fr)); gap: 14px; }
.pass-card { border: 1px solid var(--border); border-radius: 8px; padding: 12px; background: var(--bg); display: flex; flex-direction: column; gap: 8px; }
.pass-head { display: flex; align-items: center; gap: 8px; }
.pass-idx { background: var(--accent); color: #fff; font-size: 0.75rem; font-weight: 700; padding: 2px 7px; border-radius: 4px; flex-shrink: 0; }
.pass-label { font-size: 0.9rem; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.pass-meta { display: flex; flex-wrap: wrap; gap: 8px; font-size: 0.78rem; color: var(--muted); }
.checker-box {
  background-image: repeating-conic-gradient(var(--checker-a) 0% 25%, var(--checker-b) 0% 50%);
  background-size: 16px 16px;
  border: 1px solid var(--border);
  border-radius: 6px;
  overflow: hidden;
  display: flex;
  align-items: center;
  justify-content: center;
}
.checker-box img { max-width: 100%; height: auto; display: block; }
.zoom-trigger { cursor: zoom-in; }
.no-img { padding: 22px 12px; text-align: center; font-size: 0.8rem; color: var(--muted); border: 1px dashed var(--border); border-radius: 6px; }
.draw-details summary { font-size: 0.82rem; color: var(--muted); cursor: pointer; }
.draw-list { margin: 6px 0 0; padding-left: 18px; font-size: 0.78rem; max-height: 160px; overflow-y: auto; }
.marker-tag { color: var(--accent); font-size: 0.76rem; }
.marker-chain { font-size: 0.78rem; color: var(--muted); margin-top: 2px; }
.compare-list { display: flex; flex-direction: column; gap: 16px; }
.compare-card { border: 1px solid var(--border); border-radius: 8px; padding: 14px; background: var(--bg); }
.compare-head { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; margin-bottom: 10px; }
.mode-toggle { margin-left: auto; display: inline-flex; gap: 4px; }
.mode-btn { border: 1px solid var(--border); background: var(--surface); color: var(--text); padding: 4px 10px; border-radius: 6px; font-size: 0.8rem; cursor: pointer; }
.mode-btn.active { background: var(--accent); color: #fff; border-color: var(--accent); }
.side-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(240px, 1fr)); gap: 12px; }
.side-grid figure { margin: 0; }
.side-grid figcaption { font-size: 0.8rem; color: var(--muted); margin-bottom: 4px; }
.cmp-container.mode-side .slider-view { display: none; }
.cmp-container.mode-slider .side-grid { display: none; }
.slider-stage { position: relative; width: fit-content; max-width: 100%; margin: 0 auto; }
.slider-stage .slider-cand { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: contain; }
.slider-divider { position: absolute; top: 0; bottom: 0; width: 2px; background: #ff00ff; pointer-events: none; }
.slider-control { display: flex; align-items: center; gap: 10px; justify-content: center; margin-top: 8px; font-size: 0.82rem; color: var(--muted); }
.slider-control input { width: 260px; }
.crosshair-stage { position: relative; display: inline-block; max-width: 100%; }
.crosshair-stage img { display: block; max-width: 100%; height: auto; }
.crosshair-svg { position: absolute; inset: 0; width: 100%; height: 100%; pointer-events: none; }
.pill { display: inline-block; font-size: 0.72rem; font-weight: 600; padding: 2px 8px; border-radius: 999px; color: #fff; }
.pill-good { background: #16a34a; }
.pill-bad { background: #dc2626; }
.pill-warn { background: #d97706; }
.pill-neutral { background: #475569; }
.pixel-cell { display: flex; align-items: center; gap: 6px; }
.color-chip { width: 18px; height: 18px; border-radius: 3px; border: 1px solid var(--border); flex-shrink: 0; background-image: repeating-conic-gradient(var(--checker-a) 0% 25%, var(--checker-b) 0% 50%); background-size: 8px 8px; overflow: hidden; }
.color-fill { display: block; width: 100%; height: 100%; }
.pixel-ds { font-size: 0.74rem; color: var(--muted); }
.data-table { width: 100%; border-collapse: collapse; font-size: 0.85rem; margin-top: 6px; }
.data-table th, .data-table td { padding: 8px 10px; border-bottom: 1px solid var(--border); text-align: left; vertical-align: top; }
.data-table th { color: var(--muted); font-weight: 600; font-size: 0.76rem; text-transform: uppercase; letter-spacing: 0.03em; }
.data-table .num { text-align: right; font-variant-numeric: tabular-nums; }
.delta-good { color: var(--good); font-weight: 600; }
.delta-bad { color: var(--bad); font-weight: 600; }
.empty { color: var(--muted); font-size: 0.9rem; margin: 6px 0; }
.modal { display: none; position: fixed; inset: 0; background: rgba(2,6,23,0.82); z-index: 1000; padding: 24px; align-items: center; justify-content: center; }
.modal.open { display: flex; }
.modal-inner { background: var(--surface); border-radius: 10px; padding: 14px; max-width: 94vw; max-height: 92vh; display: flex; flex-direction: column; gap: 10px; }
.modal-bar { display: flex; justify-content: space-between; align-items: center; gap: 16px; font-size: 0.88rem; }
.close-btn { border: 1px solid var(--border); background: var(--code-bg); color: var(--text); padding: 4px 10px; border-radius: 6px; cursor: pointer; }
.modal-img-wrap { overflow: auto; max-height: 82vh; }
.modal-img-wrap img { max-width: 90vw; max-height: 80vh; object-fit: contain; }
</style>
</head>
<body>
<div class="container">
$bodyHtml
</div>
$modalHtml
$scriptBuf
</body>
</html>
''';
}
