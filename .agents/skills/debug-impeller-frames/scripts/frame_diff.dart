// Canonical Impeller frame overview diffing (schema_version: 1).

Map<String, dynamic> diffOverviews(
  Map<String, dynamic> baseline,
  Map<String, dynamic> candidate,
) {
  final bSum = (baseline['summary'] as Map<String, dynamic>?) ?? {};
  final cSum = (candidate['summary'] as Map<String, dynamic>?) ?? {};

  const summaryKeys = [
    'render_pass_count',
    'draw_call_count',
    'clear_count',
    'copy_count',
    'resolve_count',
    'texture_count',
    'total_texture_bytes',
    'buffer_count',
    'total_buffer_bytes',
  ];

  final summaryDeltas = <String, dynamic>{};
  for (final key in summaryKeys) {
    final bv = (bSum[key] as num?)?.toInt() ?? 0;
    final cv = (cSum[key] as num?)?.toInt() ?? 0;
    summaryDeltas[key] = {'baseline': bv, 'candidate': cv, 'delta': cv - bv};
  }

  final bPasses = (baseline['render_passes'] as List<dynamic>?) ?? [];
  final cPasses = (candidate['render_passes'] as List<dynamic>?) ?? [];

  final bPassCounts = <String, int>{};
  final bDrawCounts = <String, int>{};
  final bEntityDraws = <String, int>{};
  for (final raw in bPasses) {
    final p = raw as Map<String, dynamic>;
    final label = p['label'] as String? ?? '';
    bPassCounts[label] = (bPassCounts[label] ?? 0) + 1;
    bDrawCounts[label] =
        (bDrawCounts[label] ?? 0) + ((p['draw_count'] as num?)?.toInt() ?? 0);
    for (final rawDraw in (p['draws'] as List<dynamic>?) ?? const []) {
      final d = rawDraw as Map<String, dynamic>;
      final markers = (d['markers'] as List<dynamic>?) ?? const [];
      final key = markers.isNotEmpty
          ? markers.last.toString()
          : (d['name'] as String? ?? '');
      bEntityDraws[key] = (bEntityDraws[key] ?? 0) + 1;
    }
  }

  final cPassCounts = <String, int>{};
  final cDrawCounts = <String, int>{};
  final cEntityDraws = <String, int>{};
  for (final raw in cPasses) {
    final p = raw as Map<String, dynamic>;
    final label = p['label'] as String? ?? '';
    cPassCounts[label] = (cPassCounts[label] ?? 0) + 1;
    cDrawCounts[label] =
        (cDrawCounts[label] ?? 0) + ((p['draw_count'] as num?)?.toInt() ?? 0);
    for (final rawDraw in (p['draws'] as List<dynamic>?) ?? const []) {
      final d = rawDraw as Map<String, dynamic>;
      final markers = (d['markers'] as List<dynamic>?) ?? const [];
      final key = markers.isNotEmpty
          ? markers.last.toString()
          : (d['name'] as String? ?? '');
      cEntityDraws[key] = (cEntityDraws[key] ?? 0) + 1;
    }
  }

  final allLabels = {...bPassCounts.keys, ...cPassCounts.keys}.toList()..sort();
  final passLabelDeltas = <Map<String, dynamic>>[];
  final drawDeltasByPass = <Map<String, dynamic>>[];
  for (final label in allLabels) {
    final bc = bPassCounts[label] ?? 0;
    final cc = cPassCounts[label] ?? 0;
    if (bc != cc) {
      passLabelDeltas.add({
        'label': label,
        'baseline_count': bc,
        'candidate_count': cc,
        'delta': cc - bc,
      });
    }
    final bd = bDrawCounts[label] ?? 0;
    final cd = cDrawCounts[label] ?? 0;
    if (bd != cd) {
      drawDeltasByPass.add({
        'label': label,
        'baseline_draws': bd,
        'candidate_draws': cd,
        'delta': cd - bd,
      });
    }
  }

  final allEntityLabels = {...bEntityDraws.keys, ...cEntityDraws.keys}.toList()
    ..sort();
  final drawDeltasByMarker = <Map<String, dynamic>>[];
  for (final marker in allEntityLabels) {
    final bd = bEntityDraws[marker] ?? 0;
    final cd = cEntityDraws[marker] ?? 0;
    if (bd != cd) {
      drawDeltasByMarker.add({
        'marker': marker,
        'baseline_draws': bd,
        'candidate_draws': cd,
        'delta': cd - bd,
      });
    }
  }

  final unnamedBufferRe = RegExp(r'^Buffer \d+$');
  final unnamedMtlBufferRe = RegExp(r'^MTLBuffer \d+$');

  String normalizeResourceName(String field, String name, String? backend) {
    if (field == 'buffers') {
      if (unnamedBufferRe.hasMatch(name) ||
          (backend == 'metal' && unnamedMtlBufferRe.hasMatch(name))) {
        return '<unnamed buffer>';
      }
    }
    return name;
  }

  List<Map<String, dynamic>> diffResources(String field) {
    final bBackend = baseline['backend'] as String?;
    final cBackend = candidate['backend'] as String?;
    final bMap = <String, int>{};
    for (final raw in (baseline[field] as List<dynamic>?) ?? []) {
      final r = raw as Map<String, dynamic>;
      final name = normalizeResourceName(
        field,
        r['name'] as String? ?? '',
        bBackend,
      );
      bMap[name] = (bMap[name] ?? 0) + ((r['byte_size'] as num?)?.toInt() ?? 0);
    }
    final cMap = <String, int>{};
    for (final raw in (candidate[field] as List<dynamic>?) ?? []) {
      final r = raw as Map<String, dynamic>;
      final name = normalizeResourceName(
        field,
        r['name'] as String? ?? '',
        cBackend,
      );
      cMap[name] = (cMap[name] ?? 0) + ((r['byte_size'] as num?)?.toInt() ?? 0);
    }
    final allNames = {...bMap.keys, ...cMap.keys}.toList()..sort();
    final deltas = <Map<String, dynamic>>[];
    for (final name in allNames) {
      final bb = bMap[name] ?? 0;
      final cb = cMap[name] ?? 0;
      if (bb != cb) {
        deltas.add({
          'name': name,
          'baseline_bytes': bb,
          'candidate_bytes': cb,
          'delta': cb - bb,
        });
      }
    }
    return deltas;
  }

  return {
    'schema_version': 1,
    'baseline': baseline['capture_path'],
    'candidate': candidate['capture_path'],
    'summary_deltas': summaryDeltas,
    'pass_label_deltas': passLabelDeltas,
    'draw_deltas_by_pass': drawDeltasByPass,
    'draw_deltas_by_marker': drawDeltasByMarker,
    'texture_deltas': diffResources('textures'),
    'buffer_deltas': diffResources('buffers'),
  };
}
