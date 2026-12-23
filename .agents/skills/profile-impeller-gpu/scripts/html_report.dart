// Zero-dependency self-contained HTML/SVG visual report generator for
// profile-impeller-gpu `schema_version: 1` summarize and diff JSON outputs.
//
// Uses plain inline SVG, CSS, and Dart stdlib only (no external CDN links or
// packages) so reports open offline in any browser and screenshot cleanly.

import 'dart:math' as math;

import 'trace_summary.dart' show isGpuFrequencyCounter;

const double _budget60HzMs = 16.67;
const double _budget120HzMs = 8.33;

const Map<String, String> _bucketColors = <String, String>{
  'binning': '#3b82f6',
  'render': '#ef4444',
  'blit': '#f59e0b',
  'resolve': '#8b5cf6',
  'other': '#6b7280',
};

const List<String> _bucketOrder = <String>[
  'binning',
  'render',
  'blit',
  'resolve',
  'other',
];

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

double _asDouble(Object? value) => value is num ? value.toDouble() : 0.0;
int _asInt(Object? value) => value is num ? value.toInt() : 0;

Map<String, dynamic> _asMap(Object? value) =>
    value is Map<String, dynamic> ? value : const <String, dynamic>{};

List<dynamic> _asList(Object? value) =>
    value is List<dynamic> ? value : const <dynamic>[];

String _fmtMs(double value) => '${value.toStringAsFixed(2)} ms';

String _fmtSignedMs(double value) {
  final sign = value > 0 ? '+' : '';
  return '$sign${value.toStringAsFixed(2)} ms';
}

String _fmtSignedPct(double? pct) {
  if (pct == null) return 'n/a';
  final sign = pct > 0 ? '+' : '';
  return '$sign${pct.toStringAsFixed(1)}%';
}

String _fmtCounterValue(double value, String unit) {
  final lowerUnit = unit.toLowerCase();
  if (lowerUnit == 'bytes' || lowerUnit == 'b') {
    if (value.abs() >= 1024 * 1024) {
      return '${(value / (1024 * 1024)).toStringAsFixed(2)} MiB';
    }
    if (value.abs() >= 1024) {
      return '${(value / 1024).toStringAsFixed(1)} KiB';
    }
    return '${value.toStringAsFixed(0)} B';
  }
  if (lowerUnit == 'hz' && value.abs() >= 1e6) {
    return '${(value / 1e6).toStringAsFixed(1)} MHz';
  }
  if (lowerUnit == 'khz' && value.abs() >= 1e3) {
    return '${(value / 1e3).toStringAsFixed(1)} MHz';
  }
  final formatted = value == value.roundToDouble() && value.abs() < 1e9
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(2);
  return unit.isEmpty ? formatted : '$formatted $unit';
}

String _fmtSignedCounterValue(double value, String unit) {
  final sign = value > 0 ? '+' : '';
  return '$sign${_fmtCounterValue(value, unit)}';
}

String _basename(String path) {
  if (path.isEmpty) return '(unknown)';
  final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? path : parts.last;
}

/// Detects whether [payload] is a `summarize` or `diff` `schema_version: 1`
/// profile document, or returns `null` for unrecognized JSON shapes.
String? detectProfileReportType(Map<String, dynamic> payload) {
  if (payload.containsKey('raster_frame_deltas') ||
      payload.containsKey('gpu_stage_summary_deltas')) {
    return 'diff';
  }
  if (payload.containsKey('gpu_render_stages') ||
      payload.containsKey('raster_frames')) {
    return 'summarize';
  }
  return null;
}

String _dvfsStatusForPct(double pct) {
  final absPct = pct.abs();
  if (absPct >= 15.0) return 'critical';
  if (absPct >= 5.0) return 'warning';
  return 'stable';
}

Map<String, dynamic> _buildDvfsResult({
  required String name,
  required String unit,
  required double baseVal,
  required double candVal,
  required double deltaVal,
}) {
  final pct = ((candVal - baseVal) / baseVal) * 100.0;
  return <String, dynamic>{
    'status': _dvfsStatusForPct(pct),
    'name': name,
    'unit': unit,
    'baseline': baseVal,
    'candidate': candVal,
    'delta': deltaVal,
    'pct_change': pct,
  };
}

Map<String, dynamic> _analyzeLegacyDvfsDeltas(List<dynamic> deltas) {
  Map<String, dynamic>? worst;
  double worstAbsPct = -1.0;

  for (final raw in deltas) {
    final item = _asMap(raw);
    final name = (item['name'] as String?) ?? '';
    final unit = (item['unit'] as String?) ?? '';
    if (!isGpuFrequencyCounter(name, unit)) continue;
    final mean = _asMap(item['mean']);
    final baseVal = _asDouble(mean['baseline']);
    final candVal = _asDouble(mean['candidate']);
    if (baseVal <= 0 || candVal <= 0) continue;
    final pct = ((candVal - baseVal) / baseVal) * 100.0;
    if (pct.abs() <= worstAbsPct) continue;
    worstAbsPct = pct.abs();
    worst = _buildDvfsResult(
      name: name,
      unit: unit,
      baseVal: baseVal,
      candVal: candVal,
      deltaVal: _asDouble(mean['delta']),
    );
  }
  return worst ?? const <String, dynamic>{'status': 'unknown'};
}

/// Evaluates GPU clock stability from a `diff` document's `dvfs` summary or
/// `gpu_counter_deltas`.
///
/// Returns a map with `status` (`'warning'`, `'critical'`, `'stable'`, or
/// `'unknown'`) and frequency shift metadata when both sides have positive
/// frequency readings.
Map<String, dynamic> analyzeDvfsStability(Map<String, dynamic> diff) {
  final dvfsBlock = _asMap(diff['dvfs']);
  if (dvfsBlock.isEmpty) {
    return _analyzeLegacyDvfsDeltas(_asList(diff['gpu_counter_deltas']));
  }
  final basePresent = dvfsBlock['baseline_present'] == true;
  final candPresent = dvfsBlock['candidate_present'] == true;
  final mean = _asMap(dvfsBlock['mean']);
  final baseVal = _asDouble(mean['baseline']);
  final candVal = _asDouble(mean['candidate']);
  final name = (dvfsBlock['name'] as String?) ?? 'gpufreq';
  final unit = (dvfsBlock['unit'] as String?) ?? '';
  if (!basePresent || !candPresent || baseVal <= 0 || candVal <= 0) {
    return <String, dynamic>{
      'status': 'unknown',
      'name': name,
      'unit': unit,
      'baseline_present': basePresent,
      'candidate_present': candPresent,
    };
  }
  return _buildDvfsResult(
    name: name,
    unit: unit,
    baseVal: baseVal,
    candVal: candVal,
    deltaVal: _asDouble(mean['delta']),
  );
}

/// Auto-detects whether [payload] is a `summarize` or `diff` document and
/// renders the matching self-contained HTML report.
String renderProfileHtmlReport(
  Map<String, dynamic> payload, {
  String? title,
}) {
  final reportType = detectProfileReportType(payload);
  if (reportType == 'diff') {
    return renderDiffHtmlReport(payload, title: title);
  }
  if (reportType == 'summarize') {
    return renderSummaryHtmlReport(payload, title: title);
  }
  throw FormatException(
    'Unrecognized profile JSON: expected summarize (gpu_render_stages/raster_frames) '
    'or diff (raster_frame_deltas/gpu_stage_summary_deltas) fields.',
  );
}

String _overrunAccent(int frameCount, int jank16, int jank8) {
  if (frameCount == 0) return 'neutral';
  if (jank16 > 0) return 'bad';
  if (jank8 > 0) return 'warn';
  return 'good';
}

String _renderFreqCounterKpiCard(Map<String, dynamic>? freqCounter) {
  if (freqCounter == null) return '';
  final unit = (freqCounter['unit'] as String?) ?? '';
  final meanF = _asDouble(freqCounter['mean']);
  final minF = _asDouble(freqCounter['min']);
  final maxF = _asDouble(freqCounter['max']);
  final spreadPct = meanF > 0 ? ((maxF - minF) / meanF) * 100.0 : 0.0;
  return _kpiCard(
    'GPU Clock (${freqCounter['name']})',
    _fmtCounterValue(meanF, unit),
    'min ${_fmtCounterValue(minF, unit)} / max ${_fmtCounterValue(maxF, unit)} (${spreadPct.toStringAsFixed(0)}% spread)',
    accent: spreadPct > 25.0 ? 'warn' : 'neutral',
  );
}

String _renderSummaryKpiGrid({
  required Map<String, dynamic> gpu,
  required Map<String, dynamic> raster,
  required Map<String, dynamic> timeline,
  required Map<String, dynamic>? freqCounter,
}) {
  final totalGpuMs = _asDouble(gpu['total_gpu_ms']);
  final totalStages = _asInt(gpu['total_stage_count']);
  final rasterCount = _asInt(raster['frame_count']);
  final rasterP50 = _asDouble(raster['p50_ms']);
  final rasterP90 = _asDouble(raster['p90_ms']);
  final rasterP99 = _asDouble(raster['p99_ms']);
  final jank16 = _asInt(raster['jank_16ms_count']);
  final jank8 = _asInt(raster['jank_8ms_count']);
  final tlTotal = _asInt(timeline['total_frames']);
  final tlJank = _asInt(timeline['jank_frames']);

  final overrunDetail = rasterCount > 0
      ? '${((jank16 / rasterCount) * 100).toStringAsFixed(1)}% at 60 Hz'
      : 'no raster frames';
  final tlAccent = tlTotal == 0 ? 'neutral' : (tlJank > 0 ? 'bad' : 'good');
  final tlDetail = tlTotal > 0
      ? '${((tlJank / tlTotal) * 100).toStringAsFixed(1)}% janky'
      : 'no FrameTimeline data';

  final sb = StringBuffer()
    ..writeln('<section class="kpi-grid">')
    ..writeln(_kpiCard('Total GPU Time', _fmtMs(totalGpuMs), '$totalStages stage slices'))
    ..writeln(_kpiCard(
      '1.raster p50 / p90 / p99',
      '${rasterP50.toStringAsFixed(2)} / ${rasterP90.toStringAsFixed(2)} / ${rasterP99.toStringAsFixed(2)} ms',
      '$rasterCount frames',
      accent: _budgetAccent(rasterP90),
    ))
    ..writeln(_kpiCard(
      'Raster Budget Overruns',
      '$jank16 (>16.7ms) / $jank8 (>8.3ms)',
      overrunDetail,
      accent: _overrunAccent(rasterCount, jank16, jank8),
    ))
    ..writeln(_kpiCard(
      'FrameTimeline Jank',
      tlTotal > 0 ? '$tlJank / $tlTotal' : 'n/a',
      tlDetail,
      accent: tlAccent,
    ))
    ..writeln(_renderFreqCounterKpiCard(freqCounter))
    ..writeln('</section>');
  return sb.toString();
}

/// Renders a self-contained HTML visual report for a `summarize` JSON document.
String renderSummaryHtmlReport(
  Map<String, dynamic> summary, {
  String? title,
}) {
  final backend = (summary['backend'] as String?) ?? 'perfetto';
  final tracePath = (summary['trace_path'] as String?) ?? '';
  final traceDurationMs = _asDouble(summary['trace_duration_ms']);
  final packageName = (summary['package'] as String?) ?? '';
  final gpu = _asMap(summary['gpu_render_stages']);
  final raster = _asMap(summary['raster_frames']);
  final renderThread = _asMap(summary['render_thread_frames']);
  final timeline = _asMap(summary['frame_timeline']);
  final counters = _asList(summary['gpu_counters']);

  final pageTitle = title ?? 'GPU Profile Summary - ${_basename(tracePath)}';
  final totalGpuMs = _asDouble(gpu['total_gpu_ms']);
  final tlTotal = _asInt(timeline['total_frames']);

  final body = StringBuffer()
    ..writeln('<header class="hero">')
    ..writeln('  <div class="hero-top">')
    ..writeln('    <h1>${escapeHtml(pageTitle)}</h1>')
    ..writeln('    <span class="badge badge-backend">${escapeHtml(backend)}</span>')
    ..writeln('  </div>')
    ..writeln('  <div class="meta-row">')
    ..writeln('    <span><strong>Trace:</strong> <code title="${escapeHtml(tracePath)}">${escapeHtml(_basename(tracePath))}</code></span>')
    ..writeln('    <span><strong>Duration:</strong> ${escapeHtml(_fmtMs(traceDurationMs))}</span>');
  if (packageName.isNotEmpty) {
    body.writeln('    <span><strong>Target:</strong> <code>${escapeHtml(packageName)}</code></span>');
  }
  body
    ..writeln('  </div>')
    ..writeln('</header>')
    ..writeln(_renderSummaryKpiGrid(
      gpu: gpu,
      raster: raster,
      timeline: timeline,
      freqCounter: _findFreqCounter(counters),
    ));

  // Frame percentiles SVG chart
  body
    ..writeln('<section class="card">')
    ..writeln('  <h2>Frame &amp; Raster Percentiles vs. Refresh Budgets</h2>')
    ..writeln('  <p class="subtitle">Vertical dashed lines mark the 120 Hz (8.33 ms) and 60 Hz (16.67 ms) frame budgets.</p>')
    ..writeln(_renderPercentileSvg(raster, renderThread, timeline))
    ..writeln('</section>');

  // GPU Render Stages section
  body
    ..writeln('<section class="card">')
    ..writeln('  <h2>GPU Render Stages</h2>')
    ..writeln(_renderBucketProportionBar(_asMap(gpu['buckets']), totalGpuMs))
    ..writeln(_renderStageBarsSvg(_asList(gpu['stages'])))
    ..writeln('</section>');

  // Slowest slices / per-submission stacked breakdown
  final slowest = _asList(gpu['slowest_slices']);
  final slowestSubs = _asList(gpu['slowest_submissions']);
  if (slowest.isNotEmpty || slowestSubs.isNotEmpty) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>Top-Slowest GPU Work Breakdown</h2>')
      ..writeln(_renderSlowestBreakdown(slowest, slowestSubs))
      ..writeln('</section>');
  }

  // FrameTimeline jank breakdown
  if (tlTotal > 0) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>Display Pacing &amp; FrameTimeline Jank</h2>')
      ..writeln(_renderFrameTimelineSection(timeline))
      ..writeln('</section>');
  }

  // GPU counters
  if (counters.isNotEmpty) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>GPU Hardware &amp; Memory Counters</h2>')
      ..writeln(_renderCountersTable(counters))
      ..writeln('</section>');
  }

  return _wrapHtmlDocument(pageTitle, body.toString());
}

/// Renders a self-contained HTML visual report for a `diff` JSON document.
String renderDiffHtmlReport(
  Map<String, dynamic> diff, {
  String? title,
}) {
  final backend = (diff['backend'] as String?) ?? 'perfetto';
  final basePath = (diff['baseline_trace'] as String?) ?? '';
  final candPath = (diff['candidate_trace'] as String?) ?? '';
  final pageTitle = title ??
      'GPU Profile Diff - ${_basename(basePath)} vs ${_basename(candPath)}';

  final rasterDeltas = _asMap(diff['raster_frame_deltas']);
  final rtDeltas = _asMap(diff['render_thread_frame_deltas']);
  final tlDeltas = _asMap(diff['frame_timeline_deltas']);
  final stageSummary = _asMap(diff['gpu_stage_summary_deltas']);
  final stageDeltas = _asList(diff['gpu_stage_deltas']);
  final counterDeltas = _asList(diff['gpu_counter_deltas']);
  final dvfs = analyzeDvfsStability(diff);

  final body = StringBuffer()
    ..writeln('<header class="hero">')
    ..writeln('  <div class="hero-top">')
    ..writeln('    <h1>${escapeHtml(pageTitle)}</h1>')
    ..writeln('    <span class="badge badge-backend">${escapeHtml(backend)}</span>')
    ..writeln('  </div>')
    ..writeln('  <div class="meta-row">')
    ..writeln('    <span><strong>Baseline:</strong> <code title="${escapeHtml(basePath)}">${escapeHtml(_basename(basePath))}</code></span>')
    ..writeln('    <span><strong>Candidate:</strong> <code title="${escapeHtml(candPath)}">${escapeHtml(_basename(candPath))}</code></span>')
    ..writeln('  </div>')
    ..writeln('</header>');

  // DVFS / gpufreq stability banner
  body.writeln(_renderDvfsBanner(dvfs));

  // KPI strip
  final totalGpuDelta = _asMap(stageSummary['total_gpu_ms']);
  final rasterFramesDelta = _asMap(rasterDeltas['frame_count']);
  final rasterP50 = _asMap(rasterDeltas['p50_ms']);
  final rasterP90 = _asMap(rasterDeltas['p90_ms']);
  final rasterP99 = _asMap(rasterDeltas['p99_ms']);
  final jankDelta = _asMap(tlDeltas['jank_frames']);
  final hasRaster = _asInt(rasterFramesDelta['baseline']) > 0 ||
      _asInt(rasterFramesDelta['candidate']) > 0;

  body
    ..writeln('<section class="kpi-grid">')
    ..writeln(_deltaKpiCard('Total GPU Time', totalGpuDelta, unit: 'ms'))
    ..writeln(_deltaKpiCard('1.raster Frames', rasterFramesDelta, unit: 'frames', neutralAccent: true))
    ..writeln(_deltaKpiCard('1.raster p50', rasterP50, unit: 'ms'))
    ..writeln(_deltaKpiCard('1.raster p90', rasterP90, unit: 'ms'))
    ..writeln(_deltaKpiCard('1.raster p99', rasterP99, unit: 'ms'))
    ..writeln(_deltaKpiCard('FrameTimeline Jank', jankDelta, unit: 'frames'))
    ..writeln('</section>');

  // Raster percentiles before/after SVG
  body
    ..writeln('<section class="card">')
    ..writeln('  <h2>1.raster Frame Timing Deltas</h2>');
  if (hasRaster) {
    body
      ..writeln('  <p class="subtitle">Baseline (slate) vs. Candidate (green = faster, red = slower). Dashed lines show 120 Hz and 60 Hz budgets.</p>')
      ..writeln(_renderPairedDeltaSvg(<Map<String, dynamic>>[
        {'label': 'mean', 'delta': _asMap(rasterDeltas['mean_ms'])},
        {'label': 'p50', 'delta': rasterP50},
        {'label': 'p90', 'delta': rasterP90},
        {'label': 'p99', 'delta': rasterP99},
        {'label': 'max', 'delta': _asMap(rasterDeltas['max_ms'])},
      ]));
  } else {
    body.writeln('  <p class="empty">No 1.raster frame slices recorded in baseline or candidate.</p>');
  }
  body.writeln('</section>');

  // GPU Render Stage bucket deltas
  final bucketDeltas = _asMap(stageSummary['buckets']);
  final bucketRows = <Map<String, dynamic>>[];
  for (final bucket in _bucketOrder) {
    final b = _asMap(bucketDeltas[bucket]);
    final totalD = _asMap(b['total_ms']);
    if (_asDouble(totalD['baseline']) == 0 &&
        _asDouble(totalD['candidate']) == 0) {
      continue;
    }
    bucketRows.add(<String, dynamic>{
      'label': bucket,
      'bucket': bucket,
      'delta': totalD,
      'mean_delta': _asMap(b['mean_ms']),
      'p90_delta': _asMap(b['p90_ms']),
    });
  }
  body
    ..writeln('<section class="card">')
    ..writeln('  <h2>GPU Render Stage Deltas</h2>');
  if (bucketRows.isNotEmpty) {
    body
      ..writeln('  <h3>Total GPU Time by Bucket</h3>')
      ..writeln(_renderDivergingDeltaSvg(bucketRows));
  }
  if (stageDeltas.isNotEmpty) {
    body
      ..writeln('  <h3>Per-Stage Breakdown</h3>')
      ..writeln(_renderStageDeltaTable(stageDeltas));
  } else if (bucketRows.isEmpty) {
    body.writeln('  <p class="empty">No GPU render stage deltas recorded.</p>');
  }
  body.writeln('</section>');

  // RenderThread & FrameTimeline deltas (if present)
  final hasRt = _asInt(_asMap(rtDeltas['frame_count'])['baseline']) > 0 ||
      _asInt(_asMap(rtDeltas['frame_count'])['candidate']) > 0;
  final hasTl = _asInt(_asMap(tlDeltas['total_frames'])['baseline']) > 0 ||
      _asInt(_asMap(tlDeltas['total_frames'])['candidate']) > 0;
  if (hasRt || hasTl) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>RenderThread &amp; FrameTimeline Deltas</h2>')
      ..writeln(_renderTimelineAndRtDeltaTable(rtDeltas, tlDeltas, hasRt, hasTl))
      ..writeln('</section>');
  }

  // GPU counter deltas
  if (counterDeltas.isNotEmpty) {
    body
      ..writeln('<section class="card">')
      ..writeln('  <h2>GPU Counter Deltas</h2>')
      ..writeln(_renderCounterDeltaTable(counterDeltas))
      ..writeln('</section>');
  }

  return _wrapHtmlDocument(pageTitle, body.toString());
}

Map<String, dynamic>? _findFreqCounter(List<dynamic> counters) {
  Map<String, dynamic>? fallback;
  for (final raw in counters) {
    final c = _asMap(raw);
    final name = (c['name'] as String?) ?? '';
    final unit = (c['unit'] as String?) ?? '';
    if (!isGpuFrequencyCounter(name, unit)) continue;
    if (name.toLowerCase().contains('gpufreq')) return c;
    fallback ??= c;
  }
  return fallback;
}

String _budgetAccent(double ms) {
  if (ms <= 0) return 'neutral';
  if (ms <= _budget120HzMs) return 'good';
  if (ms <= _budget60HzMs) return 'warn';
  return 'bad';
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

String _deltaKpiCard(
  String label,
  Map<String, dynamic> deltaMap, {
  required String unit,
  bool neutralAccent = false,
}) {
  final baseVal = _asDouble(deltaMap['baseline']);
  final candVal = _asDouble(deltaMap['candidate']);
  final deltaVal = _asDouble(deltaMap['delta']);
  final rawPct = deltaMap['pct_change'];
  final pct = rawPct is num ? rawPct.toDouble() : null;
  final missingSide = (baseVal == 0 && candVal > 0) || (candVal == 0 && baseVal > 0);
  final accent = (neutralAccent || deltaVal == 0 || (unit == 'ms' && missingSide))
      ? 'neutral'
      : (deltaVal < 0 ? 'good' : 'bad');

  final deltaStr = unit == 'ms'
      ? '${_fmtSignedMs(deltaVal)} (${_fmtSignedPct(pct)})'
      : '${deltaVal > 0 ? '+' : ''}${deltaVal.round()} $unit (${_fmtSignedPct(pct)})';
  final detail = unit == 'ms'
      ? '${baseVal.toStringAsFixed(2)} -> ${candVal.toStringAsFixed(2)} ms'
      : '${baseVal.round()} -> ${candVal.round()} $unit';
  return _kpiCard(label, deltaStr, detail, accent: accent);
}

String _renderDvfsBanner(Map<String, dynamic> dvfs) {
  final status = (dvfs['status'] as String?) ?? 'unknown';
  if (status == 'unknown') {
    final hasOneSide = dvfs.containsKey('baseline_present') ||
        dvfs.containsKey('candidate_present');
    final msg = hasOneSide
        ? '<code>${escapeHtml(dvfs['name'] ?? 'gpufreq')}</code> was only recorded on one side of this diff, so GPU clock stability could not be verified.'
        : 'No <code>gpufreq</code> counter was recorded in this diff. Lock GPU clocks or enable GPU frequency counters for high-confidence A/B comparisons.';
    return '''
<div class="banner banner-neutral" data-dvfs-status="unknown">
  <strong>DVFS / GPU Clock Stability:</strong> $msg
</div>''';
  }

  final name = (dvfs['name'] as String?) ?? 'gpufreq';
  final unit = (dvfs['unit'] as String?) ?? '';
  final baseStr = _fmtCounterValue(_asDouble(dvfs['baseline']), unit);
  final candStr = _fmtCounterValue(_asDouble(dvfs['candidate']), unit);
  final pct = _asDouble(dvfs['pct_change']);
  final pctStr = _fmtSignedPct(pct);

  if (status == 'stable') {
    return '''
<div class="banner banner-good" data-dvfs-status="stable">
  <strong>DVFS Stable (${escapeHtml(name)}):</strong> ${escapeHtml(baseStr)} &rarr; ${escapeHtml(candStr)} (${escapeHtml(pctStr)}). GPU clock speed remained within 5% between runs.
</div>''';
  }

  final bannerClass = status == 'critical' ? 'banner-bad' : 'banner-warn';
  final label = status == 'critical'
      ? 'DVFS Warning — Large GPU Clock Shift'
      : 'DVFS Warning — GPU Clock Shifted';
  return '''
<div class="banner $bannerClass" data-dvfs-status="${escapeHtml(status)}">
  <strong>${escapeHtml(label)} (${escapeHtml(name)}):</strong> ${escapeHtml(baseStr)} &rarr; ${escapeHtml(candStr)} (${escapeHtml(pctStr)}). Render-stage timing deltas may reflect thermal throttling or frequency scaling rather than workload changes.
</div>''';
}

List<Map<String, dynamic>> _collectPercentileRows(
  String prefix,
  Map<String, dynamic> data,
  String countKey,
) {
  if (_asInt(data[countKey]) <= 0) return const <Map<String, dynamic>>[];
  return <Map<String, dynamic>>[
    for (final metric in const <String>['p50_ms', 'p90_ms', 'p99_ms', 'max_ms'])
      <String, dynamic>{
        'label': '$prefix ${metric.replaceAll('_ms', '')}',
        'value': _asDouble(data[metric]),
      },
  ];
}

String _renderPercentileSvg(
  Map<String, dynamic> raster,
  Map<String, dynamic> renderThread,
  Map<String, dynamic> timeline,
) {
  final rows = <Map<String, dynamic>>[
    ..._collectPercentileRows('1.raster', raster, 'frame_count'),
    ..._collectPercentileRows('RenderThread', renderThread, 'frame_count'),
    ..._collectPercentileRows('FrameTimeline', timeline, 'total_frames'),
  ];
  if (rows.isEmpty) {
    return '<p class="empty">No frame timing slices were found in this trace.</p>';
  }

  var maxData = _budget60HzMs;
  for (final r in rows) {
    final v = r['value'] as double;
    if (v > maxData) maxData = v;
  }
  final maxVal = maxData * 1.15;

  const width = 760.0;
  const labelW = 160.0;
  const valueW = 84.0;
  const chartW = width - labelW - valueW;
  const rowH = 26.0;
  const topPad = 32.0;
  const bottomPad = 18.0;
  final height = topPad + rows.length * rowH + bottomPad;

  double xOf(double ms) => labelW + (ms / maxVal) * chartW;

  final sb = StringBuffer()
    ..writeln(
      '<svg class="chart-svg" viewBox="0 0 ${width.toInt()} ${height.toInt()}" '
      'role="img" aria-label="Frame percentile durations compared to 120 Hz and 60 Hz budgets">',
    );

  // Reference budget lines (stagger labels vertically when close)
  final x8 = xOf(_budget120HzMs);
  final x16 = xOf(_budget60HzMs);
  final tightBudgetLabels = (x16 - x8) < 95.0;
  final y120Text = tightBudgetLabels ? 12 : 16;
  final y60Text = tightBudgetLabels ? 24 : 16;
  sb
    ..writeln('  <line x1="${x8.toStringAsFixed(1)}" y1="$topPad" x2="${x8.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-120"/>')
    ..writeln('  <text x="${x8.toStringAsFixed(1)}" y="$y120Text" text-anchor="middle" class="ref-label ref-120-text">120 Hz (8.33 ms)</text>')
    ..writeln('  <line x1="${x16.toStringAsFixed(1)}" y1="$topPad" x2="${x16.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-60"/>')
    ..writeln('  <text x="${x16.toStringAsFixed(1)}" y="$y60Text" text-anchor="middle" class="ref-label ref-60-text">60 Hz (16.67 ms)</text>');

  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    final val = row['value'] as double;
    final y = topPad + i * rowH;
    final barW = math.max(2.0, (val / maxVal) * chartW);
    final fill = val <= _budget120HzMs
        ? '#22c55e'
        : (val <= _budget60HzMs ? '#f59e0b' : '#ef4444');
    sb
      ..writeln('  <text x="${(labelW - 10).toStringAsFixed(1)}" y="${(y + 17).toStringAsFixed(1)}" text-anchor="end" class="axis-label">${escapeHtml(row['label'])}</text>')
      ..writeln('  <rect x="${labelW.toStringAsFixed(1)}" y="${(y + 4).toStringAsFixed(1)}" width="${barW.toStringAsFixed(1)}" height="16" rx="3" fill="$fill"/>')
      ..writeln('  <text x="${(labelW + barW + 6).toStringAsFixed(1)}" y="${(y + 17).toStringAsFixed(1)}" class="val-label">${escapeHtml(_fmtMs(val))}</text>');
  }

  sb.writeln('</svg>');
  return sb.toString();
}

String _renderBucketProportionBar(
  Map<String, dynamic> buckets,
  double totalGpuMs,
) {
  if (totalGpuMs <= 0) {
    return '<p class="empty">No GPU render stage slices recorded.</p>';
  }
  final sb = StringBuffer()
    ..writeln('<div class="stacked-wrap">')
    ..writeln('  <div class="stacked-bar" aria-label="GPU time proportion by stage bucket">');
  final legend = StringBuffer()..writeln('  <div class="legend">');
  for (final bucket in _bucketOrder) {
    final b = _asMap(buckets[bucket]);
    final ms = _asDouble(b['total_ms']);
    if (ms <= 0) continue;
    final pct = (ms / totalGpuMs) * 100.0;
    final color = _bucketColors[bucket] ?? '#6b7280';
    sb.writeln(
      '    <div class="stacked-seg" style="width:${pct.toStringAsFixed(2)}%;background:$color" '
      'title="${escapeHtml(bucket)}: ${escapeHtml(_fmtMs(ms))} (${pct.toStringAsFixed(1)}%)"></div>',
    );
    legend.writeln(
      '    <span class="legend-item"><i class="swatch" style="background:$color"></i>'
      '${escapeHtml(bucket)} ${escapeHtml(_fmtMs(ms))} (${pct.toStringAsFixed(1)}%)</span>',
    );
  }
  sb
    ..writeln('  </div>')
    ..writeln(legend.toString())
    ..writeln('  </div>')
    ..writeln('</div>');
  return sb.toString();
}

String _renderStageBarsSvg(List<dynamic> stages) {
  if (stages.isEmpty) return '';

  var maxData = _budget60HzMs;
  for (final raw in stages) {
    final s = _asMap(raw);
    maxData = math.max(maxData, _asDouble(s['p99_ms']));
    maxData = math.max(maxData, _asDouble(s['mean_ms']));
  }
  final maxVal = maxData * 1.12;

  const width = 760.0;
  const labelW = 190.0;
  const valueW = 140.0;
  const chartW = width - labelW - valueW;
  const rowH = 30.0;
  const topPad = 32.0;
  const bottomPad = 14.0;
  final height = topPad + stages.length * rowH + bottomPad;

  double xOf(double ms) => labelW + (ms / maxVal) * chartW;

  final sb = StringBuffer()
    ..writeln(
      '<svg class="chart-svg" viewBox="0 0 ${width.toInt()} ${height.toInt()}" '
      'role="img" aria-label="Per-stage mean and p99 GPU durations">',
    );

  final x8 = xOf(_budget120HzMs);
  final x16 = xOf(_budget60HzMs);
  final tight = (x16 - x8) < 60.0;
  sb
    ..writeln('  <line x1="${x8.toStringAsFixed(1)}" y1="$topPad" x2="${x8.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-120"/>')
    ..writeln('  <text x="${x8.toStringAsFixed(1)}" y="${tight ? 12 : 16}" text-anchor="middle" class="ref-label ref-120-text">8.33 ms</text>')
    ..writeln('  <line x1="${x16.toStringAsFixed(1)}" y1="$topPad" x2="${x16.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-60"/>')
    ..writeln('  <text x="${x16.toStringAsFixed(1)}" y="${tight ? 24 : 16}" text-anchor="middle" class="ref-label ref-60-text">16.67 ms</text>');

  for (var i = 0; i < stages.length; i++) {
    final s = _asMap(stages[i]);
    final name = (s['name'] as String?) ?? '';
    final bucket = (s['bucket'] as String?) ?? 'other';
    final meanMs = _asDouble(s['mean_ms']);
    final p99Ms = _asDouble(s['p99_ms']);
    final count = _asInt(s['count']);
    final color = _bucketColors[bucket] ?? '#6b7280';

    final y = topPad + i * rowH;
    final meanW = math.max(2.0, (meanMs / maxVal) * chartW);
    final p99W = math.max(2.0, (p99Ms / maxVal) * chartW);
    final fullLabel = '$name (n=$count)';
    final shortLabel = fullLabel.length > 26
        ? '${fullLabel.substring(0, 23)}...'
        : fullLabel;

    sb
      ..writeln('  <text x="${(labelW - 10).toStringAsFixed(1)}" y="${(y + 18).toStringAsFixed(1)}" text-anchor="end" class="axis-label"><title>${escapeHtml(fullLabel)}</title>${escapeHtml(shortLabel)}</text>')
      ..writeln('  <rect x="${labelW.toStringAsFixed(1)}" y="${(y + 6).toStringAsFixed(1)}" width="${p99W.toStringAsFixed(1)}" height="14" rx="3" fill="$color" opacity="0.28"/>')
      ..writeln('  <rect x="${labelW.toStringAsFixed(1)}" y="${(y + 6).toStringAsFixed(1)}" width="${meanW.toStringAsFixed(1)}" height="14" rx="3" fill="$color"/>')
      ..writeln('  <text x="${(labelW + math.max(meanW, p99W) + 6).toStringAsFixed(1)}" y="${(y + 18).toStringAsFixed(1)}" class="val-label">avg ${meanMs.toStringAsFixed(2)} / p99 ${p99Ms.toStringAsFixed(2)} ms</text>');
  }

  sb.writeln('</svg>');
  return sb.toString();
}

({
  Map<String, Map<String, double>> bySub,
  Map<String, double> totals,
  bool fromSubsetOnly,
}) _collectSubmissionBuckets(
  List<dynamic> slowest,
  List<dynamic> slowestSubmissions,
) {
  final bySub = <String, Map<String, double>>{};
  final totals = <String, double>{};
  if (slowestSubmissions.isNotEmpty) {
    for (final raw in slowestSubmissions) {
      final sub = _asMap(raw);
      final subId = sub['submission_id'];
      if (subId == null || subId.toString().isEmpty) continue;
      final key = 'Submission #$subId';
      final bMap = _asMap(sub['buckets']);
      bySub[key] = <String, double>{
        for (final entry in bMap.entries) entry.key: _asDouble(entry.value),
      };
      totals[key] = _asDouble(sub['total_ms']);
    }
    return (bySub: bySub, totals: totals, fromSubsetOnly: false);
  }

  for (final raw in slowest) {
    final s = _asMap(raw);
    final subId = s['submission_id'];
    if (subId == null || subId.toString().isEmpty) continue;
    final key = 'Submission #$subId';
    final bucket = (s['bucket'] as String?) ?? 'other';
    final dur = _asDouble(s['dur_ms']);
    bySub.putIfAbsent(key, () => <String, double>{});
    bySub[key]![bucket] = (bySub[key]![bucket] ?? 0.0) + dur;
    totals[key] = (totals[key] ?? 0.0) + dur;
  }
  return (bySub: bySub, totals: totals, fromSubsetOnly: true);
}

String _renderStackedSubmissionsSvg(
  Map<String, Map<String, double>> bySub,
  Map<String, double> subTotals, {
  required bool fromSubsetOnly,
}) {
  final sortedSubs = subTotals.keys.toList()
    ..sort((a, b) => subTotals[b]!.compareTo(subTotals[a]!));
  final maxSub = math.max(_budget60HzMs, subTotals[sortedSubs.first]!) * 1.12;
  const width = 760.0;
  const labelW = 140.0;
  const valueW = 90.0;
  const chartW = width - labelW - valueW;
  const rowH = 26.0;
  const topPad = 32.0;
  const bottomPad = 12.0;
  final height = topPad + sortedSubs.length * rowH + bottomPad;

  double xOf(double ms) => labelW + (ms / maxSub) * chartW;
  final x8 = xOf(_budget120HzMs);
  final x16 = xOf(_budget60HzMs);
  final tight = (x16 - x8) < 60.0;

  final sb = StringBuffer()
    ..writeln('  <h3>Stacked Stage Durations by Submission</h3>');
  if (fromSubsetOnly) {
    sb.writeln(
      '  <p class="subtitle">Aggregated from the top slowest_slices subset only; shorter slices in the same submission may not appear.</p>',
    );
  }
  sb
    ..writeln(
      '  <svg class="chart-svg" viewBox="0 0 ${width.toInt()} ${height.toInt()}" '
      'role="img" aria-label="Stacked GPU stage durations per submission">',
    )
    ..writeln('    <line x1="${x8.toStringAsFixed(1)}" y1="$topPad" x2="${x8.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-120"/>')
    ..writeln('    <text x="${x8.toStringAsFixed(1)}" y="${tight ? 12 : 16}" text-anchor="middle" class="ref-label ref-120-text">8.33 ms</text>')
    ..writeln('    <line x1="${x16.toStringAsFixed(1)}" y1="$topPad" x2="${x16.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-60"/>')
    ..writeln('    <text x="${x16.toStringAsFixed(1)}" y="${tight ? 24 : 16}" text-anchor="middle" class="ref-label ref-60-text">16.67 ms</text>');

  for (var i = 0; i < sortedSubs.length; i++) {
    final sub = sortedSubs[i];
    final y = topPad + i * rowH;
    var cursorX = labelW;
    sb.writeln(
      '    <text x="${(labelW - 10).toStringAsFixed(1)}" y="${(y + 17).toStringAsFixed(1)}" text-anchor="end" class="axis-label">${escapeHtml(sub)}</text>',
    );
    for (final bucket in _bucketOrder) {
      final dur = bySub[sub]![bucket] ?? 0.0;
      if (dur <= 0) continue;
      final segW = math.max(1.5, (dur / maxSub) * chartW);
      final color = _bucketColors[bucket] ?? '#6b7280';
      sb.writeln(
        '    <rect x="${cursorX.toStringAsFixed(1)}" y="${(y + 4).toStringAsFixed(1)}" width="${segW.toStringAsFixed(1)}" height="16" fill="$color">'
        '<title>${escapeHtml('$bucket: ${_fmtMs(dur)}')}</title></rect>',
      );
      cursorX += segW;
    }
    sb.writeln(
      '    <text x="${(cursorX + 6).toStringAsFixed(1)}" y="${(y + 17).toStringAsFixed(1)}" class="val-label">${escapeHtml(_fmtMs(subTotals[sub]!))}</text>',
    );
  }
  sb.writeln('  </svg>');
  return sb.toString();
}

String _renderSlowestSlicesTable(List<dynamic> slowest) {
  final sb = StringBuffer()
    ..writeln('  <h3>Slowest Individual Slices</h3>')
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Stage</th><th>Bucket</th><th class="num">Duration</th><th class="num">Timestamp</th><th>Submission</th><th>Render Target</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in slowest) {
    final s = _asMap(raw);
    final bucket = (s['bucket'] as String?) ?? 'other';
    final color = _bucketColors[bucket] ?? '#6b7280';
    sb.writeln(
      '      <tr>'
      '<td>${escapeHtml(s['name'])}</td>'
      '<td><span class="pill" style="background:$color">${escapeHtml(bucket)}</span></td>'
      '<td class="num">${escapeHtml(_fmtMs(_asDouble(s['dur_ms'])))}</td>'
      '<td class="num">${escapeHtml(_fmtMs(_asDouble(s['ts_ms'])))}</td>'
      '<td>${escapeHtml(s['submission_id'] ?? '-')}</td>'
      '<td><code>${escapeHtml(s['render_target'] ?? '-')}</code></td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _renderSlowestBreakdown(
  List<dynamic> slowest,
  List<dynamic> slowestSubmissions,
) {
  final sb = StringBuffer();
  final collected = _collectSubmissionBuckets(slowest, slowestSubmissions);
  if (collected.bySub.isNotEmpty) {
    sb.write(_renderStackedSubmissionsSvg(
      collected.bySub,
      collected.totals,
      fromSubsetOnly: collected.fromSubsetOnly,
    ));
  }
  if (slowest.isNotEmpty) {
    sb.write(_renderSlowestSlicesTable(slowest));
  }
  return sb.toString();
}

String _renderFrameTimelineSection(Map<String, dynamic> timeline) {
  final total = _asInt(timeline['total_frames']);
  final jank = _asInt(timeline['jank_frames']);
  final appJank = _asInt(timeline['app_jank_frames']);
  final sfJank = _asInt(timeline['sf_jank_frames']);
  final stuffing = _asInt(timeline['buffer_stuffing_frames']);
  final jankTypes = _asMap(timeline['jank_type_counts']);

  final sb = StringBuffer()
    ..writeln('  <div class="stat-pills">')
    ..writeln('    <span class="stat-pill">Total: <strong>$total</strong></span>')
    ..writeln('    <span class="stat-pill">Jank: <strong>$jank</strong></span>')
    ..writeln('    <span class="stat-pill">App Jank: <strong>$appJank</strong></span>')
    ..writeln('    <span class="stat-pill">SurfaceFlinger Jank: <strong>$sfJank</strong></span>')
    ..writeln('    <span class="stat-pill">Buffer Stuffing: <strong>$stuffing</strong></span>')
    ..writeln('  </div>');

  if (jankTypes.isNotEmpty) {
    sb
      ..writeln('  <table class="data-table">')
      ..writeln('    <thead><tr><th>Jank Type</th><th class="num">Frames</th></tr></thead>')
      ..writeln('    <tbody>');
    for (final entry in jankTypes.entries) {
      sb.writeln(
        '      <tr><td>${escapeHtml(entry.key)}</td><td class="num">${escapeHtml(entry.value)}</td></tr>',
      );
    }
    sb
      ..writeln('    </tbody>')
      ..writeln('  </table>');
  }
  return sb.toString();
}

String _renderCountersTable(List<dynamic> counters) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Counter</th><th class="num">Samples</th><th class="num">Min</th><th class="num">Mean</th><th class="num">Max</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in counters) {
    final c = _asMap(raw);
    final name = (c['name'] as String?) ?? '';
    final unit = (c['unit'] as String?) ?? '';
    final rowClass = isGpuFrequencyCounter(name, unit) ? ' class="highlight-row"' : '';
    sb.writeln(
      '      <tr$rowClass>'
      '<td>${escapeHtml(name)}</td>'
      '<td class="num">${_asInt(c['sample_count'])}</td>'
      '<td class="num">${escapeHtml(_fmtCounterValue(_asDouble(c['min']), unit))}</td>'
      '<td class="num">${escapeHtml(_fmtCounterValue(_asDouble(c['mean']), unit))}</td>'
      '<td class="num">${escapeHtml(_fmtCounterValue(_asDouble(c['max']), unit))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _renderPairedDeltaSvg(List<Map<String, dynamic>> items) {
  var maxData = _budget60HzMs;
  for (final item in items) {
    final d = _asMap(item['delta']);
    maxData = math.max(maxData, _asDouble(d['baseline']));
    maxData = math.max(maxData, _asDouble(d['candidate']));
  }
  final maxVal = maxData * 1.12;

  const width = 760.0;
  const labelW = 90.0;
  const valueW = 165.0;
  const chartW = width - labelW - valueW;
  const rowH = 38.0;
  const topPad = 24.0;
  const bottomPad = 14.0;
  final height = topPad + items.length * rowH + bottomPad;

  double xOf(double ms) => labelW + (ms / maxVal) * chartW;
  final x8 = xOf(_budget120HzMs);
  final x16 = xOf(_budget60HzMs);

  final sb = StringBuffer()
    ..writeln(
      '<svg class="chart-svg" viewBox="0 0 ${width.toInt()} ${height.toInt()}" '
      'role="img" aria-label="Before and after raster percentile timing comparison">',
    )
    ..writeln('  <line x1="${x8.toStringAsFixed(1)}" y1="$topPad" x2="${x8.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-120"/>')
    ..writeln('  <text x="${x8.toStringAsFixed(1)}" y="14" text-anchor="middle" class="ref-label ref-120-text">8.33 ms</text>')
    ..writeln('  <line x1="${x16.toStringAsFixed(1)}" y1="$topPad" x2="${x16.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="ref-line ref-60"/>')
    ..writeln('  <text x="${x16.toStringAsFixed(1)}" y="14" text-anchor="middle" class="ref-label ref-60-text">16.67 ms</text>');

  for (var i = 0; i < items.length; i++) {
    final label = items[i]['label'] as String;
    final d = _asMap(items[i]['delta']);
    final baseV = _asDouble(d['baseline']);
    final candV = _asDouble(d['candidate']);
    final deltaV = _asDouble(d['delta']);
    final rawPct = d['pct_change'];
    final pct = rawPct is num ? rawPct.toDouble() : null;

    final y = topPad + i * rowH;
    final baseW = math.max(2.0, (baseV / maxVal) * chartW);
    final candW = math.max(2.0, (candV / maxVal) * chartW);
    final candColor = deltaV < 0
        ? '#22c55e'
        : (deltaV > 0 ? '#ef4444' : '#3b82f6');
    final maxBarEnd = labelW + math.max(baseW, candW);

    sb
      ..writeln('  <text x="${(labelW - 10).toStringAsFixed(1)}" y="${(y + 22).toStringAsFixed(1)}" text-anchor="end" class="axis-label">${escapeHtml(label)}</text>')
      ..writeln('  <rect x="${labelW.toStringAsFixed(1)}" y="${(y + 4).toStringAsFixed(1)}" width="${baseW.toStringAsFixed(1)}" height="11" rx="2" fill="#94a3b8"/>')
      ..writeln('  <rect x="${labelW.toStringAsFixed(1)}" y="${(y + 18).toStringAsFixed(1)}" width="${candW.toStringAsFixed(1)}" height="11" rx="2" fill="$candColor"/>')
      ..writeln('  <text x="${(maxBarEnd + 8).toStringAsFixed(1)}" y="${(y + 21).toStringAsFixed(1)}" class="val-label">${escapeHtml('${_fmtSignedMs(deltaV)} (${_fmtSignedPct(pct)})')}</text>');
  }

  sb.writeln('</svg>');
  return sb.toString();
}

String _renderDivergingDeltaSvg(List<Map<String, dynamic>> rows) {
  var maxAbs = 1.0;
  for (final row in rows) {
    final deltaV = _asDouble(_asMap(row['delta'])['delta']).abs();
    if (deltaV > maxAbs) maxAbs = deltaV;
  }

  const width = 760.0;
  const labelW = 120.0;
  const valueW = 160.0;
  const chartW = width - labelW - valueW;
  const midX = labelW + chartW / 2.0;
  const halfW = chartW / 2.0 - 12.0;
  const rowH = 28.0;
  const topPad = 16.0;
  const bottomPad = 14.0;
  final height = topPad + rows.length * rowH + bottomPad;

  final sb = StringBuffer()
    ..writeln(
      '<svg class="chart-svg" viewBox="0 0 ${width.toInt()} ${height.toInt()}" '
      'role="img" aria-label="GPU render stage bucket deltas">',
    )
    ..writeln('  <line x1="${midX.toStringAsFixed(1)}" y1="$topPad" x2="${midX.toStringAsFixed(1)}" y2="${(height - bottomPad).toStringAsFixed(1)}" class="zero-line"/>');

  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    final label = row['label'] as String;
    final d = _asMap(row['delta']);
    final deltaV = _asDouble(d['delta']);
    final rawPct = d['pct_change'];
    final pct = rawPct is num ? rawPct.toDouble() : null;
    final y = topPad + i * rowH;

    final barLen = (deltaV.abs() / maxAbs) * halfW;
    final barX = deltaV >= 0 ? midX : midX - barLen;
    final fill = deltaV < 0
        ? '#22c55e'
        : (deltaV > 0 ? '#ef4444' : '#94a3b8');

    sb
      ..writeln('  <text x="${(labelW - 10).toStringAsFixed(1)}" y="${(y + 18).toStringAsFixed(1)}" text-anchor="end" class="axis-label">${escapeHtml(label)}</text>')
      ..writeln('  <rect x="${barX.toStringAsFixed(1)}" y="${(y + 5).toStringAsFixed(1)}" width="${math.max(2.0, barLen).toStringAsFixed(1)}" height="16" rx="3" fill="$fill"/>')
      ..writeln('  <text x="${(labelW + chartW + 8).toStringAsFixed(1)}" y="${(y + 18).toStringAsFixed(1)}" class="val-label">${escapeHtml('${_fmtSignedMs(deltaV)} (${_fmtSignedPct(pct)})')}</text>');
  }

  sb.writeln('</svg>');
  return sb.toString();
}

String _renderStageDeltaTable(List<dynamic> stageDeltas) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Stage</th><th>Bucket</th><th class="num">Base Total</th><th class="num">Cand Total</th><th class="num">Total Delta</th><th class="num">Mean Delta</th><th class="num">p90 Delta</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in stageDeltas) {
    final s = _asMap(raw);
    final bucket = (s['bucket'] as String?) ?? 'other';
    final color = _bucketColors[bucket] ?? '#6b7280';
    final totalD = _asMap(s['total_ms']);
    final meanD = _asMap(s['mean_ms']);
    final p90D = _asMap(s['p90_ms']);
    final tdVal = _asDouble(totalD['delta']);
    final cls = tdVal < 0 ? 'delta-good' : (tdVal > 0 ? 'delta-bad' : '');
    sb.writeln(
      '      <tr>'
      '<td>${escapeHtml(s['name'])}</td>'
      '<td><span class="pill" style="background:$color">${escapeHtml(bucket)}</span></td>'
      '<td class="num">${escapeHtml(_fmtMs(_asDouble(totalD['baseline'])))}</td>'
      '<td class="num">${escapeHtml(_fmtMs(_asDouble(totalD['candidate'])))}</td>'
      '<td class="num $cls">${escapeHtml('${_fmtSignedMs(tdVal)} (${_fmtSignedPct(totalD['pct_change'] is num ? (totalD['pct_change'] as num).toDouble() : null)})')}</td>'
      '<td class="num">${escapeHtml(_fmtSignedMs(_asDouble(meanD['delta'])))}</td>'
      '<td class="num">${escapeHtml(_fmtSignedMs(_asDouble(p90D['delta'])))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _renderMetricDeltaRow(
  String label,
  Map<String, dynamic> d, {
  bool isMs = true,
}) {
  final bv = _asDouble(d['baseline']);
  final cv = _asDouble(d['candidate']);
  final dv = _asDouble(d['delta']);
  final cls = dv < 0 ? 'delta-good' : (dv > 0 ? 'delta-bad' : '');
  final baseText = isMs ? _fmtMs(bv) : '${bv.round()}';
  final candText = isMs ? _fmtMs(cv) : '${cv.round()}';
  final deltaText = isMs
      ? _fmtSignedMs(dv)
      : '${dv > 0 ? '+' : ''}${dv.round()}';
  return '      <tr>'
      '<td>${escapeHtml(label)}</td>'
      '<td class="num">${escapeHtml(baseText)}</td>'
      '<td class="num">${escapeHtml(candText)}</td>'
      '<td class="num $cls">${escapeHtml(deltaText)}</td>'
      '</tr>';
}

String _renderTimelineAndRtDeltaTable(
  Map<String, dynamic> rtDeltas,
  Map<String, dynamic> tlDeltas,
  bool hasRt,
  bool hasTl,
) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Metric</th><th class="num">Baseline</th><th class="num">Candidate</th><th class="num">Delta</th></tr></thead>')
    ..writeln('    <tbody>');

  if (hasRt) {
    sb
      ..writeln(_renderMetricDeltaRow('RenderThread mean', _asMap(rtDeltas['mean_ms'])))
      ..writeln(_renderMetricDeltaRow('RenderThread p90', _asMap(rtDeltas['p90_ms'])))
      ..writeln(_renderMetricDeltaRow('RenderThread p99', _asMap(rtDeltas['p99_ms'])));
  }
  if (hasTl) {
    sb
      ..writeln(_renderMetricDeltaRow('FrameTimeline jank frames', _asMap(tlDeltas['jank_frames']), isMs: false))
      ..writeln(_renderMetricDeltaRow('FrameTimeline app jank', _asMap(tlDeltas['app_jank_frames']), isMs: false))
      ..writeln(_renderMetricDeltaRow('FrameTimeline SF jank', _asMap(tlDeltas['sf_jank_frames']), isMs: false))
      ..writeln(_renderMetricDeltaRow('FrameTimeline p90', _asMap(tlDeltas['p90_ms'])))
      ..writeln(_renderMetricDeltaRow('FrameTimeline p99', _asMap(tlDeltas['p99_ms'])));
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _renderCounterDeltaTable(List<dynamic> counterDeltas) {
  final sb = StringBuffer()
    ..writeln('  <table class="data-table">')
    ..writeln('    <thead><tr><th>Counter</th><th class="num">Base Mean</th><th class="num">Cand Mean</th><th class="num">Mean Delta</th><th class="num">Max Delta</th></tr></thead>')
    ..writeln('    <tbody>');
  for (final raw in counterDeltas) {
    final c = _asMap(raw);
    final name = (c['name'] as String?) ?? '';
    final unit = (c['unit'] as String?) ?? '';
    final meanD = _asMap(c['mean']);
    final maxD = _asMap(c['max']);
    final pct = meanD['pct_change'] is num
        ? (meanD['pct_change'] as num).toDouble()
        : null;
    final rowClass = isGpuFrequencyCounter(name, unit) ? ' class="highlight-row"' : '';
    sb.writeln(
      '      <tr$rowClass>'
      '<td>${escapeHtml(name)}</td>'
      '<td class="num">${escapeHtml(_fmtCounterValue(_asDouble(meanD['baseline']), unit))}</td>'
      '<td class="num">${escapeHtml(_fmtCounterValue(_asDouble(meanD['candidate']), unit))}</td>'
      '<td class="num">${escapeHtml('${_fmtSignedCounterValue(_asDouble(meanD['delta']), unit)} (${_fmtSignedPct(pct)})')}</td>'
      '<td class="num">${escapeHtml(_fmtSignedCounterValue(_asDouble(maxD['delta']), unit))}</td>'
      '</tr>',
    );
  }
  sb
    ..writeln('    </tbody>')
    ..writeln('  </table>');
  return sb.toString();
}

String _wrapHtmlDocument(String title, String bodyHtml) {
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
.container { max-width: 1080px; margin: 0 auto; }
.hero { margin-bottom: 20px; }
.hero-top { display: flex; align-items: center; gap: 12px; flex-wrap: wrap; }
h1 { font-size: 1.5rem; margin: 0; }
h2 { font-size: 1.15rem; margin: 0 0 8px; }
h3 { font-size: 0.95rem; margin: 16px 0 8px; color: var(--muted); }
.subtitle { margin: 0 0 12px; font-size: 0.875rem; color: var(--muted); }
.meta-row { display: flex; gap: 18px; flex-wrap: wrap; margin-top: 8px; font-size: 0.875rem; color: var(--muted); }
code { background: var(--code-bg); padding: 2px 6px; border-radius: 4px; font-size: 0.85em; }
.badge { padding: 3px 10px; border-radius: 999px; font-size: 0.75rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; }
.badge-backend { background: var(--accent); color: #fff; }
.banner { padding: 12px 16px; border-radius: 8px; margin-bottom: 18px; font-size: 0.9rem; border: 1px solid var(--border); }
.banner-good { background: rgba(34,197,94,0.12); border-color: rgba(34,197,94,0.4); }
.banner-warn { background: rgba(245,158,11,0.16); border-color: rgba(245,158,11,0.55); }
.banner-bad { background: rgba(239,68,68,0.16); border-color: rgba(239,68,68,0.55); }
.banner-neutral { background: var(--surface); }
.kpi-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); gap: 12px; margin-bottom: 18px; }
.kpi { background: var(--surface); border: 1px solid var(--border); border-radius: 10px; padding: 14px; border-top: 3px solid var(--border); }
.kpi-good { border-top-color: var(--good); }
.kpi-warn { border-top-color: var(--warn); }
.kpi-bad { border-top-color: var(--bad); }
.kpi-label { font-size: 0.78rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
.kpi-value { font-size: 1.15rem; font-weight: 700; margin-top: 4px; }
.kpi-detail { font-size: 0.8rem; color: var(--muted); margin-top: 4px; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: 10px; padding: 18px; margin-bottom: 18px; }
.chart-svg { width: 100%; height: auto; display: block; }
.axis-label { font-size: 12px; fill: var(--text); }
.val-label { font-size: 11px; fill: var(--muted); }
.ref-line { stroke-width: 1.25; stroke-dasharray: 4 3; }
.ref-120 { stroke: #f59e0b; }
.ref-60 { stroke: #ef4444; }
.ref-label { font-size: 10.5px; font-weight: 600; }
.ref-120-text { fill: #d97706; }
.ref-60-text { fill: #dc2626; }
.zero-line { stroke: var(--muted); stroke-width: 1; }
.stacked-wrap { margin-bottom: 14px; }
.stacked-bar { display: flex; height: 18px; border-radius: 6px; overflow: hidden; background: var(--code-bg); }
.stacked-seg { height: 100%; }
.legend { display: flex; flex-wrap: wrap; gap: 12px; margin-top: 8px; font-size: 0.82rem; color: var(--muted); }
.legend-item { display: inline-flex; align-items: center; gap: 6px; }
.swatch { display: inline-block; width: 10px; height: 10px; border-radius: 2px; }
.pill { display: inline-block; color: #fff; font-size: 0.72rem; font-weight: 600; padding: 2px 8px; border-radius: 999px; }
.stat-pills { display: flex; flex-wrap: wrap; gap: 10px; margin-bottom: 12px; }
.stat-pill { background: var(--code-bg); padding: 4px 10px; border-radius: 6px; font-size: 0.85rem; }
.data-table { width: 100%; border-collapse: collapse; font-size: 0.86rem; margin-top: 8px; }
.data-table th, .data-table td { padding: 8px 10px; border-bottom: 1px solid var(--border); text-align: left; }
.data-table th { color: var(--muted); font-weight: 600; font-size: 0.78rem; text-transform: uppercase; letter-spacing: 0.03em; }
.data-table .num { text-align: right; font-variant-numeric: tabular-nums; }
.delta-good { color: var(--good); font-weight: 600; }
.delta-bad { color: var(--bad); font-weight: 600; }
.highlight-row { background: rgba(245,158,11,0.10); }
.empty { color: var(--muted); font-size: 0.9rem; margin: 6px 0; }
</style>
</head>
<body>
<div class="container">
$bodyHtml
</div>
</body>
</html>
''';
}
