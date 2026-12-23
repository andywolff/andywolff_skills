// Pure-Dart Perfetto Trace Processor CSV parsing, timing statistics,
// GPU render stage bucketing, and trace summary diffing.

import 'dart:math' as math;

/// Categorizes vendor-specific GPU render stage names into normalized buckets.
String classifyGpuStageBucket(String stageName) {
  final lower = stageName.toLowerCase();
  if (lower.contains('binning') ||
      lower.contains('tiler') ||
      lower.contains('vertex') ||
      lower.contains('geometry')) {
    return 'binning';
  }
  if (lower.contains('blit') ||
      lower.contains('copy') ||
      lower.contains('transfer') ||
      lower.contains('clear')) {
    return 'blit';
  }
  if (lower.contains('resolve') ||
      lower.contains('store') ||
      lower.contains('load') ||
      lower.contains('gmem')) {
    return 'resolve';
  }
  if (lower.contains('render') ||
      lower.contains('fragment') ||
      lower.contains('shader') ||
      lower.contains('compute') ||
      lower.contains('draw')) {
    return 'render';
  }
  return 'other';
}

/// Rounds a double to [decimals] fractional digits for deterministic JSON output.
double roundMs(double value, [int decimals = 3]) {
  final factor = math.pow(10, decimals);
  return (value * factor).round() / factor;
}

/// Computes linear-interpolated percentile [p] in [0, 100] from sorted values.
double percentile(List<double> sortedValues, double p) {
  if (sortedValues.isEmpty) return 0.0;
  if (sortedValues.length == 1) return sortedValues.first;
  final rank = (p / 100.0) * (sortedValues.length - 1);
  final low = rank.floor();
  final high = rank.ceil();
  if (low == high) return sortedValues[low];
  final frac = rank - low;
  return sortedValues[low] + (sortedValues[high] - sortedValues[low]) * frac;
}

Map<String, dynamic> computeDurationStatsMs(List<double> durationsMs) {
  if (durationsMs.isEmpty) {
    return <String, dynamic>{
      'count': 0,
      'total_ms': 0.0,
      'mean_ms': 0.0,
      'p50_ms': 0.0,
      'p90_ms': 0.0,
      'p99_ms': 0.0,
      'max_ms': 0.0,
    };
  }
  final sorted = List<double>.from(durationsMs)..sort();
  final total = sorted.fold<double>(0.0, (a, b) => a + b);
  return <String, dynamic>{
    'count': sorted.length,
    'total_ms': roundMs(total),
    'mean_ms': roundMs(total / sorted.length),
    'p50_ms': roundMs(percentile(sorted, 50)),
    'p90_ms': roundMs(percentile(sorted, 90)),
    'p99_ms': roundMs(percentile(sorted, 99)),
    'max_ms': roundMs(sorted.last),
  };
}

/// Parses RFC-4180 CSV output from `trace_processor_shell` into row maps.
List<Map<String, String>> parseCsvRows(String csvText) {
  final records = _parseCsvRecords(csvText);
  if (records.length <= 1) return const <Map<String, String>>[];

  final headers = records.first;
  final rows = <Map<String, String>>[];
  for (final record in records.skip(1)) {
    if (record.isEmpty || (record.length == 1 && record.first.isEmpty)) {
      continue;
    }
    final row = <String, String>{};
    for (var i = 0; i < headers.length; i++) {
      row[headers[i]] = i < record.length ? record[i] : '';
    }
    rows.add(row);
  }
  return rows;
}

List<List<String>> _parseCsvRecords(String input) {
  final records = <List<String>>[];
  var currentRow = <String>[];
  final field = StringBuffer();
  var inQuotes = false;

  void flushRow() {
    currentRow.add(field.toString());
    field.clear();
    if (currentRow.any((cell) => cell.isNotEmpty) || currentRow.length > 1) {
      records.add(currentRow);
    }
    currentRow = <String>[];
  }

  var i = 0;
  while (i < input.length) {
    final ch = input[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < input.length && input[i + 1] == '"') {
          field.write('"');
          i += 2;
        } else {
          inQuotes = false;
          i++;
        }
      } else {
        field.write(ch);
        i++;
      }
      continue;
    }

    if (ch == '"') {
      inQuotes = true;
      i++;
    } else if (ch == ',') {
      currentRow.add(field.toString());
      field.clear();
      i++;
    } else if (ch == '\r' || ch == '\n') {
      flushRow();
      i += (ch == '\r' && i + 1 < input.length && input[i + 1] == '\n') ? 2 : 1;
    } else {
      field.write(ch);
      i++;
    }
  }

  if (field.isNotEmpty || currentRow.isNotEmpty) {
    flushRow();
  }
  return records;
}

/// Builds the canonical `schema_version: 1` GPU timing summary document from
/// parsed Trace Processor query rows.
Map<String, dynamic> buildTraceSummary({
  required String tracePath,
  required double traceDurationMs,
  String backend = 'perfetto',
  String? packageFilter,
  required List<Map<String, String>> gpuStageRows,
  required List<Map<String, String>> rasterSliceRows,
  required List<Map<String, String>> gpuCounterRows,
  List<Map<String, String>> renderThreadSliceRows = const <Map<String, String>>[],
  List<Map<String, String>> frameTimelineRows = const <Map<String, String>>[],
  int topSlowestCount = 10,
}) {
  return <String, dynamic>{
    'schema_version': 1,
    'backend': backend,
    'trace_path': tracePath,
    'trace_duration_ms': roundMs(traceDurationMs),
    if (packageFilter != null && packageFilter.isNotEmpty)
      'package': packageFilter,
    'gpu_render_stages': _summarizeGpuStages(gpuStageRows, topSlowestCount),
    'raster_frames': _summarizeThreadFrames(rasterSliceRows),
    'render_thread_frames': _summarizeThreadFrames(renderThreadSliceRows),
    'frame_timeline': _summarizeFrameTimeline(frameTimelineRows),
    'gpu_counters': _summarizeGpuCounters(gpuCounterRows),
  };
}

List<Map<String, dynamic>> _buildSlowestSubmissions(
  Map<String, Map<String, double>> bySubmission,
  Map<String, double> submissionTotals,
  int topSlowestCount,
) {
  final sortedSubs = submissionTotals.keys.toList()
    ..sort((a, b) => submissionTotals[b]!.compareTo(submissionTotals[a]!));
  return <Map<String, dynamic>>[
    for (final subId in sortedSubs.take(topSlowestCount))
      <String, dynamic>{
        'submission_id': int.tryParse(subId) ?? subId,
        'total_ms': roundMs(submissionTotals[subId]!),
        'buckets': <String, double>{
          for (final entry in bySubmission[subId]!.entries)
            entry.key: roundMs(entry.value),
        },
      },
  ];
}

void _recordSubmissionSlice(
  Map<String, Map<String, double>> bySubmission,
  Map<String, double> submissionTotals,
  String rawSub,
  String bucket,
  double durMs,
) {
  if (rawSub.isEmpty) return;
  final subBuckets = bySubmission.putIfAbsent(rawSub, () => <String, double>{});
  subBuckets[bucket] = (subBuckets[bucket] ?? 0.0) + durMs;
  submissionTotals[rawSub] = (submissionTotals[rawSub] ?? 0.0) + durMs;
}

Map<String, dynamic> _summarizeGpuStages(
  List<Map<String, String>> gpuStageRows,
  int topSlowestCount,
) {
  final byStage = <String, List<double>>{};
  final byBucket = <String, List<double>>{
    'binning': <double>[],
    'render': <double>[],
    'blit': <double>[],
    'resolve': <double>[],
    'other': <double>[],
  };
  final allStageSlices = <Map<String, dynamic>>[];
  final bySubmission = <String, Map<String, double>>{};
  final submissionTotals = <String, double>{};

  for (final row in gpuStageRows) {
    final name = (row['stage_name'] ?? '').trim();
    final durNs = double.tryParse(row['dur_ns'] ?? '') ?? 0.0;
    if (name.isEmpty || durNs <= 0) continue;
    final durMs = durNs / 1e6;
    final tsNs = double.tryParse(row['ts_ns'] ?? '') ?? 0.0;
    final bucket = classifyGpuStageBucket(name);
    final rawSub = (row['submission_id'] ?? '').trim();
    final renderTarget = row['render_target'] ?? '';

    byStage.putIfAbsent(name, () => <double>[]).add(durMs);
    byBucket[bucket]!.add(durMs);
    _recordSubmissionSlice(bySubmission, submissionTotals, rawSub, bucket, durMs);
    allStageSlices.add(<String, dynamic>{
      'name': name,
      'bucket': bucket,
      'ts_ms': roundMs(tsNs / 1e6),
      'dur_ms': roundMs(durMs),
      if (rawSub.isNotEmpty) 'submission_id': int.tryParse(rawSub) ?? rawSub,
      if (renderTarget.isNotEmpty) 'render_target': renderTarget,
    });
  }

  final stagesList = <Map<String, dynamic>>[];
  var totalGpuMs = 0.0;
  var totalStageCount = 0;

  for (final name in byStage.keys.toList()..sort()) {
    final stats = computeDurationStatsMs(byStage[name]!);
    totalGpuMs += (stats['total_ms'] as num).toDouble();
    totalStageCount += stats['count'] as int;
    stagesList.add(<String, dynamic>{
      'name': name,
      'bucket': classifyGpuStageBucket(name),
      ...stats,
    });
  }
  stagesList.sort((a, b) {
    final cmp = (b['total_ms'] as num).compareTo(a['total_ms'] as num);
    return cmp != 0 ? cmp : (a['name'] as String).compareTo(b['name'] as String);
  });

  final bucketSummary = <String, dynamic>{
    for (final entry in byBucket.entries)
      entry.key: computeDurationStatsMs(entry.value),
  };

  allStageSlices.sort(
    (a, b) => (b['dur_ms'] as num).compareTo(a['dur_ms'] as num),
  );
  final slowestSubmissions = _buildSlowestSubmissions(
    bySubmission,
    submissionTotals,
    topSlowestCount,
  );

  return <String, dynamic>{
    'total_stage_count': totalStageCount,
    'total_gpu_ms': roundMs(totalGpuMs),
    'buckets': bucketSummary,
    'stages': stagesList,
    'slowest_slices': allStageSlices.take(topSlowestCount).toList(),
    if (slowestSubmissions.isNotEmpty) 'slowest_submissions': slowestSubmissions,
  };
}

List<Map<String, dynamic>> _summarizeGpuCounters(
  List<Map<String, String>> gpuCounterRows,
) {
  final counters = <Map<String, dynamic>>[];
  for (final row in gpuCounterRows) {
    final name = (row['counter_name'] ?? '').trim();
    if (name.isEmpty) continue;
    final sampleCount = int.tryParse(row['sample_count'] ?? '') ?? 0;
    if (sampleCount <= 0) continue;
    counters.add(<String, dynamic>{
      'name': name,
      if ((row['unit'] ?? '').isNotEmpty) 'unit': row['unit'],
      'sample_count': sampleCount,
      'min': roundMs(double.tryParse(row['min_val'] ?? '') ?? 0.0),
      'mean': roundMs(double.tryParse(row['avg_val'] ?? '') ?? 0.0),
      'max': roundMs(double.tryParse(row['max_val'] ?? '') ?? 0.0),
    });
  }
  counters.sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
  return counters;
}

Map<String, dynamic> _summarizeThreadFrames(
  List<Map<String, String>> sliceRows,
) {
  final dursMs = <double>[];
  final sliceNames = <String>{};
  var jank16msCount = 0;
  var jank8msCount = 0;

  for (final row in sliceRows) {
    final durNs = double.tryParse(row['dur_ns'] ?? '') ?? 0.0;
    if (durNs <= 0) continue;
    final durMs = durNs / 1e6;
    dursMs.add(durMs);
    if (durMs > 16.667) jank16msCount++;
    if (durMs > 8.333) jank8msCount++;
    final sliceName = (row['slice_name'] ?? '').trim();
    if (sliceName.isNotEmpty) sliceNames.add(sliceName);
  }

  final stats = computeDurationStatsMs(dursMs);
  return <String, dynamic>{
    'frame_count': stats['count'],
    'total_ms': stats['total_ms'],
    'mean_ms': stats['mean_ms'],
    'p50_ms': stats['p50_ms'],
    'p90_ms': stats['p90_ms'],
    'p99_ms': stats['p99_ms'],
    'max_ms': stats['max_ms'],
    'jank_16ms_count': jank16msCount,
    'jank_8ms_count': jank8msCount,
    'matched_slice_names': sliceNames.toList()..sort(),
  };
}

Map<String, dynamic> _summarizeFrameTimeline(
  List<Map<String, String>> timelineRows,
) {
  final dursMs = <double>[];
  var jankFrames = 0;
  var appJankFrames = 0;
  var sfJankFrames = 0;
  var bufferStuffingFrames = 0;
  final jankTypeCounts = <String, int>{};

  for (final row in timelineRows) {
    final durNs = double.tryParse(row['dur_ns'] ?? '') ?? 0.0;
    if (durNs <= 0) continue;
    dursMs.add(durNs / 1e6);

    final rawType = (row['jank_type'] ?? '').trim();
    final rawTag = (row['jank_tag'] ?? '').trim();
    final isNone = rawType.isEmpty ||
        rawType.toLowerCase() == 'none' ||
        rawType == '[NULL]';
    if (!isNone) {
      jankFrames++;
      jankTypeCounts[rawType] = (jankTypeCounts[rawType] ?? 0) + 1;
      final lowerType = rawType.toLowerCase();
      final lowerTag = rawTag.toLowerCase();
      if (lowerType.contains('app') || lowerTag == 'self jank') {
        appJankFrames++;
      }
      if (lowerType.contains('surfaceflinger') ||
          lowerTag.contains('surfaceflinger') ||
          lowerTag == 'other jank') {
        sfJankFrames++;
      }
      if (lowerType.contains('buffer stuffing')) {
        bufferStuffingFrames++;
      }
    }
  }

  final stats = computeDurationStatsMs(dursMs);
  final sortedJankTypes = <String, int>{};
  for (final key in jankTypeCounts.keys.toList()..sort()) {
    sortedJankTypes[key] = jankTypeCounts[key]!;
  }

  return <String, dynamic>{
    'total_frames': stats['count'],
    'jank_frames': jankFrames,
    'app_jank_frames': appJankFrames,
    'sf_jank_frames': sfJankFrames,
    'buffer_stuffing_frames': bufferStuffingFrames,
    'mean_ms': stats['mean_ms'],
    'p50_ms': stats['p50_ms'],
    'p90_ms': stats['p90_ms'],
    'p99_ms': stats['p99_ms'],
    'max_ms': stats['max_ms'],
    'jank_type_counts': sortedJankTypes,
  };
}

Map<String, dynamic> _numericDelta(num baseline, num candidate) {
  final delta = candidate - baseline;
  final double? pctChange = baseline == 0
      ? (candidate == 0 ? 0.0 : null)
      : roundMs((delta / baseline) * 100.0, 2);
  return <String, dynamic>{
    'baseline': baseline is double ? roundMs(baseline) : baseline,
    'candidate': candidate is double ? roundMs(candidate) : candidate,
    'delta': delta is double ? roundMs(delta) : delta,
    'pct_change': pctChange,
  };
}

double _asDouble(Object? value) => value is num ? value.toDouble() : 0.0;
int _asInt(Object? value) => value is num ? value.toInt() : 0;

Map<String, dynamic> _diffThreadFrames(
  Map<String, dynamic> baseFrames,
  Map<String, dynamic> candFrames,
) {
  return <String, dynamic>{
    'frame_count': _numericDelta(
      _asInt(baseFrames['frame_count']),
      _asInt(candFrames['frame_count']),
    ),
    'mean_ms': _numericDelta(
      _asDouble(baseFrames['mean_ms']),
      _asDouble(candFrames['mean_ms']),
    ),
    'p50_ms': _numericDelta(
      _asDouble(baseFrames['p50_ms']),
      _asDouble(candFrames['p50_ms']),
    ),
    'p90_ms': _numericDelta(
      _asDouble(baseFrames['p90_ms']),
      _asDouble(candFrames['p90_ms']),
    ),
    'p99_ms': _numericDelta(
      _asDouble(baseFrames['p99_ms']),
      _asDouble(candFrames['p99_ms']),
    ),
    'max_ms': _numericDelta(
      _asDouble(baseFrames['max_ms']),
      _asDouble(candFrames['max_ms']),
    ),
    'jank_16ms_count': _numericDelta(
      _asInt(baseFrames['jank_16ms_count']),
      _asInt(candFrames['jank_16ms_count']),
    ),
    'jank_8ms_count': _numericDelta(
      _asInt(baseFrames['jank_8ms_count']),
      _asInt(candFrames['jank_8ms_count']),
    ),
  };
}

Map<String, Map<String, dynamic>> _indexByName(Object? items) {
  final indexed = <String, Map<String, dynamic>>{};
  for (final raw in (items as List<dynamic>?) ?? const <dynamic>[]) {
    final map = raw as Map<String, dynamic>;
    indexed[map['name'] as String] = map;
  }
  return indexed;
}

Map<String, dynamic> _asMap(Object? value) =>
    (value as Map<String, dynamic>?) ?? const <String, dynamic>{};

Map<String, dynamic> _diffFrameTimeline(
  Map<String, dynamic> baseTl,
  Map<String, dynamic> candTl,
) {
  return <String, dynamic>{
    'total_frames': _numericDelta(
      _asInt(baseTl['total_frames']),
      _asInt(candTl['total_frames']),
    ),
    'jank_frames': _numericDelta(
      _asInt(baseTl['jank_frames']),
      _asInt(candTl['jank_frames']),
    ),
    'app_jank_frames': _numericDelta(
      _asInt(baseTl['app_jank_frames']),
      _asInt(candTl['app_jank_frames']),
    ),
    'sf_jank_frames': _numericDelta(
      _asInt(baseTl['sf_jank_frames']),
      _asInt(candTl['sf_jank_frames']),
    ),
    'buffer_stuffing_frames': _numericDelta(
      _asInt(baseTl['buffer_stuffing_frames']),
      _asInt(candTl['buffer_stuffing_frames']),
    ),
    'mean_ms': _numericDelta(
      _asDouble(baseTl['mean_ms']),
      _asDouble(candTl['mean_ms']),
    ),
    'p90_ms': _numericDelta(
      _asDouble(baseTl['p90_ms']),
      _asDouble(candTl['p90_ms']),
    ),
    'p99_ms': _numericDelta(
      _asDouble(baseTl['p99_ms']),
      _asDouble(candTl['p99_ms']),
    ),
    'max_ms': _numericDelta(
      _asDouble(baseTl['max_ms']),
      _asDouble(candTl['max_ms']),
    ),
  };
}

Map<String, dynamic> _diffGpuStageSummary(
  Map<String, dynamic> baseGpu,
  Map<String, dynamic> candGpu,
) {
  final baseBuckets = _asMap(baseGpu['buckets']);
  final candBuckets = _asMap(candGpu['buckets']);
  final bucketDeltas = <String, dynamic>{};
  for (final bucket in const ['binning', 'render', 'blit', 'resolve', 'other']) {
    final bb = _asMap(baseBuckets[bucket]);
    final cb = _asMap(candBuckets[bucket]);
    bucketDeltas[bucket] = <String, dynamic>{
      'count': _numericDelta(_asInt(bb['count']), _asInt(cb['count'])),
      'total_ms':
          _numericDelta(_asDouble(bb['total_ms']), _asDouble(cb['total_ms'])),
      'mean_ms':
          _numericDelta(_asDouble(bb['mean_ms']), _asDouble(cb['mean_ms'])),
      'p90_ms': _numericDelta(_asDouble(bb['p90_ms']), _asDouble(cb['p90_ms'])),
    };
  }
  return <String, dynamic>{
    'total_stage_count': _numericDelta(
      _asInt(baseGpu['total_stage_count']),
      _asInt(candGpu['total_stage_count']),
    ),
    'total_gpu_ms': _numericDelta(
      _asDouble(baseGpu['total_gpu_ms']),
      _asDouble(candGpu['total_gpu_ms']),
    ),
    'buckets': bucketDeltas,
  };
}

List<Map<String, dynamic>> _diffGpuStages(
  Object? baseStages,
  Object? candStages,
) {
  final baseMap = _indexByName(baseStages);
  final candMap = _indexByName(candStages);
  final allNames = <String>{...baseMap.keys, ...candMap.keys}.toList()..sort();

  final deltas = <Map<String, dynamic>>[];
  for (final name in allNames) {
    final bs = baseMap[name] ?? const <String, dynamic>{};
    final cs = candMap[name] ?? const <String, dynamic>{};
    final totalDelta =
        _numericDelta(_asDouble(bs['total_ms']), _asDouble(cs['total_ms']));
    final meanDelta =
        _numericDelta(_asDouble(bs['mean_ms']), _asDouble(cs['mean_ms']));
    final countDelta = _numericDelta(_asInt(bs['count']), _asInt(cs['count']));
    if (totalDelta['delta'] == 0.0 &&
        meanDelta['delta'] == 0.0 &&
        countDelta['delta'] == 0) {
      continue;
    }
    deltas.add(<String, dynamic>{
      'name': name,
      'bucket': (cs['bucket'] ?? bs['bucket'] ?? classifyGpuStageBucket(name)),
      'count': countDelta,
      'total_ms': totalDelta,
      'mean_ms': meanDelta,
      'p90_ms': _numericDelta(_asDouble(bs['p90_ms']), _asDouble(cs['p90_ms'])),
      'p99_ms': _numericDelta(_asDouble(bs['p99_ms']), _asDouble(cs['p99_ms'])),
    });
  }
  deltas.sort((a, b) {
    final ad = ((a['total_ms'] as Map<String, dynamic>)['delta'] as num).abs();
    final bd = ((b['total_ms'] as Map<String, dynamic>)['delta'] as num).abs();
    final cmp = bd.compareTo(ad);
    return cmp != 0 ? cmp : (a['name'] as String).compareTo(b['name'] as String);
  });
  return deltas;
}

List<Map<String, dynamic>> _diffGpuCounters(
  Object? baseCounters,
  Object? candCounters,
) {
  final baseMap = _indexByName(baseCounters);
  final candMap = _indexByName(candCounters);
  final allNames = <String>{...baseMap.keys, ...candMap.keys}.toList()..sort();

  final deltas = <Map<String, dynamic>>[];
  for (final name in allNames) {
    final bc = baseMap[name] ?? const <String, dynamic>{};
    final cc = candMap[name] ?? const <String, dynamic>{};
    final meanDelta = _numericDelta(_asDouble(bc['mean']), _asDouble(cc['mean']));
    final maxDelta = _numericDelta(_asDouble(bc['max']), _asDouble(cc['max']));
    if (meanDelta['delta'] == 0.0 && maxDelta['delta'] == 0.0) continue;
    deltas.add(<String, dynamic>{
      'name': name,
      if ((cc['unit'] ?? bc['unit']) != null) 'unit': cc['unit'] ?? bc['unit'],
      'mean': meanDelta,
      'max': maxDelta,
    });
  }
  return deltas;
}

/// Returns true when a counter name/unit represents GPU clock frequency rather
/// than cycle counts, busy percentages, or event counters.
bool isGpuFrequencyCounter(String name, [String unit = '']) {
  final lower = name.toLowerCase();
  const excludedTokens = <String>[
    'cycle',
    'tick',
    'active',
    'count',
    'change',
    'busy',
    'util',
    'memory',
    'mem',
    'temp',
    'power',
  ];
  for (final tok in excludedTokens) {
    if (lower.contains(tok)) return false;
  }
  final lowerUnit = unit.trim().toLowerCase();
  final hasFreqUnit = lowerUnit == 'hz' ||
      lowerUnit == 'khz' ||
      lowerUnit == 'mhz' ||
      lowerUnit == 'ghz';
  if (lower.contains('gpufreq') ||
      lower.contains('gpu_freq') ||
      lower.contains('gpu freq') ||
      (lower.contains('gpu') && lower.contains('freq'))) {
    return true;
  }
  if (lower.contains('gpu clock') || lower.contains('gpu_clock')) {
    return hasFreqUnit || lower.endsWith('clock') || lower.contains('clock rate');
  }
  return lower.contains('gpu') && hasFreqUnit;
}

Map<String, dynamic>? _diffDvfsSummary(
  Object? baseCounters,
  Object? candCounters,
) {
  final baseMap = _indexByName(baseCounters);
  final candMap = _indexByName(candCounters);
  final freqNames = <String>{...baseMap.keys, ...candMap.keys}.where((name) {
    final unit = ((candMap[name]?['unit'] ?? baseMap[name]?['unit']) as String?) ?? '';
    return isGpuFrequencyCounter(name, unit);
  }).toList()
    ..sort((a, b) {
      final aExact = a.toLowerCase().contains('gpufreq') ? 0 : 1;
      final bExact = b.toLowerCase().contains('gpufreq') ? 0 : 1;
      if (aExact != bExact) return aExact.compareTo(bExact);
      return a.compareTo(b);
    });
  if (freqNames.isEmpty) return null;

  final chosen = freqNames.first;
  final bc = baseMap[chosen];
  final cc = candMap[chosen];
  final basePresent = bc != null;
  final candPresent = cc != null;
  final baseMean = basePresent ? _asDouble(bc['mean']) : 0.0;
  final candMean = candPresent ? _asDouble(cc['mean']) : 0.0;
  final unit = ((cc?['unit'] ?? bc?['unit']) as String?) ?? '';
  return <String, dynamic>{
    'name': chosen,
    if (unit.isNotEmpty) 'unit': unit,
    'baseline_present': basePresent,
    'candidate_present': candPresent,
    'mean': _numericDelta(baseMean, candMean),
  };
}

/// Diffs two `schema_version: 1` GPU timing summaries.
Map<String, dynamic> diffTraceSummaries(
  Map<String, dynamic> baseline,
  Map<String, dynamic> candidate,
) {
  final baseGpu = _asMap(baseline['gpu_render_stages']);
  final candGpu = _asMap(candidate['gpu_render_stages']);
  final baseBackend = (baseline['backend'] as String?) ?? 'perfetto';
  final candBackend = (candidate['backend'] as String?) ?? baseBackend;
  final backend = baseBackend == candBackend
      ? baseBackend
      : '${baseBackend}_vs_$candBackend';
  final dvfs = _diffDvfsSummary(
    baseline['gpu_counters'],
    candidate['gpu_counters'],
  );

  return <String, dynamic>{
    'schema_version': 1,
    'backend': backend,
    'baseline_trace': baseline['trace_path'],
    'candidate_trace': candidate['trace_path'],
    if (dvfs != null) 'dvfs': dvfs,
    'raster_frame_deltas': _diffThreadFrames(
      _asMap(baseline['raster_frames']),
      _asMap(candidate['raster_frames']),
    ),
    'render_thread_frame_deltas': _diffThreadFrames(
      _asMap(baseline['render_thread_frames']),
      _asMap(candidate['render_thread_frames']),
    ),
    'frame_timeline_deltas': _diffFrameTimeline(
      _asMap(baseline['frame_timeline']),
      _asMap(candidate['frame_timeline']),
    ),
    'gpu_stage_summary_deltas': _diffGpuStageSummary(baseGpu, candGpu),
    'gpu_stage_deltas': _diffGpuStages(baseGpu['stages'], candGpu['stages']),
    'gpu_counter_deltas': _diffGpuCounters(
      baseline['gpu_counters'],
      candidate['gpu_counters'],
    ),
  };
}
