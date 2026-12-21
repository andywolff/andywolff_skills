#!/usr/bin/env dart
// Zero-dependency unit tests for profile-impeller-gpu (.pbtx config generation,
// CSV parsing, summary aggregation, and diff logic).

import 'dart:convert';
import 'dart:io';

import 'perfetto_config.dart';
import 'trace_summary.dart';

void _expect(bool condition, String message) {
  if (!condition) {
    stderr.writeln('FAIL: $message');
    exit(1);
  }
}

void _expectThrows<T>(void Function() fn, String message) {
  try {
    fn();
  } catch (e) {
    if (e is T) return;
    stderr.writeln('FAIL: $message (got $e instead of $T)');
    exit(1);
  }
  stderr.writeln('FAIL: $message (did not throw)');
  exit(1);
}

void _testPbtxGeneration() {
  const defaultConfig = PerfettoCaptureConfig();
  final pbtx = defaultConfig.toPbtx();
  _expect(pbtx.contains('name: "gpu.renderstages"'), 'missing gpu.renderstages');
  _expect(pbtx.contains('name: "gpu.counters"'), 'missing gpu.counters');
  _expect(pbtx.contains('name: "linux.ftrace"'), 'missing linux.ftrace');
  _expect(pbtx.contains('ftrace_events: "sched/sched_switch"'), 'missing sched_switch');
  _expect(pbtx.contains('atrace_categories: "gfx"'), 'missing gfx atrace');
  _expect(pbtx.contains('atrace_apps: "*"'), 'default should trace all apps');
  _expect(pbtx.contains('duration_ms: 5000'), 'default duration should be 5000ms');

  const scopedConfig = PerfettoCaptureConfig(
    durationSeconds: 10,
    bufferSizeKb: 131072,
    packageName: 'com.example.impeller_bench',
    enableGpuCounters: false,
    atraceCategories: <String>['gfx', 'view'],
  );
  final scopedPbtx = scopedConfig.toPbtx();
  _expect(
    !scopedPbtx.contains('name: "gpu.counters"'),
    'gpu.counters should be omitted when disabled',
  );
  _expect(
    scopedPbtx.contains('atrace_apps: "com.example.impeller_bench"'),
    'missing scoped package name',
  );
  _expect(
    !scopedPbtx.contains('atrace_apps: "*"'),
    'wildcard app should not appear when package is specified',
  );
  _expect(scopedPbtx.contains('duration_ms: 10000'), 'expected 10000ms duration');
  _expect(scopedPbtx.contains('size_kb: 131072'), 'expected 131072 KB buffer');

  const linuxConfig = PerfettoCaptureConfig(
    platform: PerfettoPlatform.linux,
    durationSeconds: 3,
    enableFtrace: false,
  );
  final linuxPbtx = linuxConfig.toPbtx();
  _expect(linuxPbtx.contains('name: "track_event"'), 'Linux config should enable track_event');
  _expect(linuxPbtx.contains('name: "gpu.renderstages"'), 'Linux config should enable gpu.renderstages');
  _expect(
    !linuxPbtx.contains('android.surfaceflinger.frametimeline'),
    'Linux config should omit Android FrameTimeline',
  );
  _expect(
    !linuxPbtx.contains('atrace_categories'),
    'Linux config should omit Android atrace_categories',
  );
  _expect(
    !linuxPbtx.contains('name: "linux.ftrace"'),
    'Linux config should omit linux.ftrace when enableFtrace is false',
  );

  _expectThrows<ArgumentError>(
    () => const PerfettoCaptureConfig(durationSeconds: 0).toPbtx(),
    'zero duration should throw ArgumentError',
  );
  _expectThrows<ArgumentError>(
    () => const PerfettoCaptureConfig(bufferSizeKb: 512).toPbtx(),
    'tiny buffer should throw ArgumentError',
  );
}

void _testCsvParsing() {
  const csv = 'stage_name,dur_ns,render_target\r\n'
      '"Render, Pass ""A""",2500000,0x10\r\n'
      'Binning,1250000,0x10\r\n';
  final rows = parseCsvRows(csv);
  _expect(rows.length == 2, 'expected 2 CSV rows, got ${rows.length}');
  _expect(
    rows[0]['stage_name'] == 'Render, Pass "A"',
    'unexpected quoted CSV value: ${rows[0]['stage_name']}',
  );
  _expect(rows[1]['dur_ns'] == '1250000', 'unexpected second row dur_ns');
  _expect(
    parseCsvRows('stage_name,dur_ns\n').isEmpty,
    'header-only CSV should return empty list',
  );
}

void _testSummaryAndBucketing() {
  _expect(classifyGpuStageBucket('Binning') == 'binning', 'Binning bucket');
  _expect(classifyGpuStageBucket('Tiler') == 'binning', 'Tiler bucket');
  _expect(classifyGpuStageBucket('Render') == 'render', 'Render bucket');
  _expect(classifyGpuStageBucket('Fragment') == 'render', 'Fragment bucket');
  _expect(classifyGpuStageBucket('Blit') == 'blit', 'Blit bucket');
  _expect(classifyGpuStageBucket('Resolve') == 'resolve', 'Resolve bucket');
  _expect(classifyGpuStageBucket('Preempt') == 'other', 'Preempt bucket');

  final summary = buildTraceSummary(
    tracePath: '/tmp/sample.pftrace',
    traceDurationMs: 5000.0,
    packageFilter: 'com.example.app',
    gpuStageRows: <Map<String, String>>[
      {'stage_name': 'Binning', 'ts_ns': '1000000', 'dur_ns': '1500000', 'submission_id': '1'},
      {'stage_name': 'Render', 'ts_ns': '3000000', 'dur_ns': '6000000', 'submission_id': '1'},
      {'stage_name': 'Render', 'ts_ns': '19000000', 'dur_ns': '8000000', 'submission_id': '2'},
      {'stage_name': 'Blit', 'ts_ns': '28000000', 'dur_ns': '500000', 'submission_id': '2'},
    ],
    rasterSliceRows: <Map<String, String>>[
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '1000000', 'dur_ns': '4000000'},
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '17000000', 'dur_ns': '10000000'},
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '33000000', 'dur_ns': '20000000'},
    ],
    renderThreadSliceRows: <Map<String, String>>[
      {'slice_name': 'DrawFrame', 'ts_ns': '2000000', 'dur_ns': '3000000'},
      {'slice_name': 'DrawFrame', 'ts_ns': '18000000', 'dur_ns': '9000000'},
    ],
    frameTimelineRows: <Map<String, String>>[
      {'dur_ns': '7000000', 'jank_type': 'None', 'jank_tag': 'No Jank'},
      {'dur_ns': '19000000', 'jank_type': 'App Deadline Missed', 'jank_tag': 'Self Jank'},
      {'dur_ns': '18000000', 'jank_type': 'SurfaceFlinger GPU Deadline Missed', 'jank_tag': 'Other Jank'},
      {'dur_ns': '21000000', 'jank_type': 'Buffer Stuffing', 'jank_tag': 'Buffer Stuffing'},
    ],
    gpuCounterRows: <Map<String, String>>[
      {
        'counter_name': 'GPU Busy',
        'unit': '%',
        'sample_count': '100',
        'min_val': '5.0',
        'avg_val': '42.5',
        'max_val': '95.0',
      },
    ],
  );

  final gpu = summary['gpu_render_stages'] as Map<String, dynamic>;
  _expect(gpu['total_stage_count'] == 4, 'expected 4 GPU stages');
  _expect(gpu['total_gpu_ms'] == 16.0, 'expected 16.0 total_gpu_ms, got ${gpu['total_gpu_ms']}');

  final slowest = gpu['slowest_slices'] as List<dynamic>;
  _expect((slowest.first as Map<String, dynamic>)['dur_ms'] == 8.0, 'slowest slice should be 8.0ms');

  final raster = summary['raster_frames'] as Map<String, dynamic>;
  _expect(raster['frame_count'] == 3, 'expected 3 raster frames');
  _expect(raster['p50_ms'] == 10.0, 'expected 10.0ms p50');
  _expect(raster['jank_8ms_count'] == 2, 'expected 2 frames > 8.333ms');
  _expect(raster['jank_16ms_count'] == 1, 'expected 1 frame > 16.667ms');

  final renderThread = summary['render_thread_frames'] as Map<String, dynamic>;
  _expect(renderThread['frame_count'] == 2, 'expected 2 RenderThread frames');
  _expect(renderThread['mean_ms'] == 6.0, 'expected 6.0ms RenderThread mean');
  _expect(renderThread['jank_8ms_count'] == 1, 'expected 1 RenderThread frame > 8.333ms');

  final timeline = summary['frame_timeline'] as Map<String, dynamic>;
  _expect(timeline['total_frames'] == 4, 'expected 4 FrameTimeline frames');
  _expect(timeline['jank_frames'] == 3, 'expected 3 jank frames');
  _expect(timeline['app_jank_frames'] == 1, 'expected 1 app jank frame');
  _expect(timeline['sf_jank_frames'] == 1, 'expected 1 SurfaceFlinger jank frame');
  _expect(timeline['buffer_stuffing_frames'] == 1, 'expected 1 buffer stuffing frame');
}

Future<void> _testCliDiff() async {
  final scriptDir = File.fromUri(Platform.script).parent.path;
  final cliScript = '$scriptDir${Platform.pathSeparator}profile_gpu.dart';
  final tmpDir = Directory.systemTemp.createTempSync('profile_gpu_test_');

  try {
    final baseline = buildTraceSummary(
      tracePath: '/tmp/before.pftrace',
      traceDurationMs: 5000.0,
      gpuStageRows: <Map<String, String>>[
        {'stage_name': 'Binning', 'ts_ns': '1000000', 'dur_ns': '2000000'},
        {'stage_name': 'Render', 'ts_ns': '4000000', 'dur_ns': '10000000'},
      ],
      rasterSliceRows: <Map<String, String>>[
        {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '1000000', 'dur_ns': '5000000'},
      ],
      renderThreadSliceRows: <Map<String, String>>[
        {'slice_name': 'DrawFrame', 'ts_ns': '1000000', 'dur_ns': '2000000'},
      ],
      frameTimelineRows: <Map<String, String>>[
        {'dur_ns': '8000000', 'jank_type': 'None', 'jank_tag': 'No Jank'},
      ],
      gpuCounterRows: <Map<String, String>>[
        {
          'counter_name': 'GPU Busy',
          'unit': '%',
          'sample_count': '10',
          'min_val': '10.0',
          'avg_val': '30.0',
          'max_val': '50.0',
        },
      ],
    );

    final candidate = buildTraceSummary(
      tracePath: '/tmp/after.pftrace',
      traceDurationMs: 5000.0,
      gpuStageRows: <Map<String, String>>[
        {'stage_name': 'Binning', 'ts_ns': '1000000', 'dur_ns': '2000000'},
        {'stage_name': 'Render', 'ts_ns': '4000000', 'dur_ns': '15000000'},
        {'stage_name': 'Resolve', 'ts_ns': '20000000', 'dur_ns': '3000000'},
      ],
      rasterSliceRows: <Map<String, String>>[
        {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '1000000', 'dur_ns': '8000000'},
      ],
      renderThreadSliceRows: <Map<String, String>>[
        {'slice_name': 'DrawFrame', 'ts_ns': '1000000', 'dur_ns': '4500000'},
      ],
      frameTimelineRows: <Map<String, String>>[
        {'dur_ns': '18000000', 'jank_type': 'App Deadline Missed', 'jank_tag': 'Self Jank'},
      ],
      gpuCounterRows: <Map<String, String>>[
        {
          'counter_name': 'GPU Busy',
          'unit': '%',
          'sample_count': '10',
          'min_val': '15.0',
          'avg_val': '45.0',
          'max_val': '70.0',
        },
      ],
    );

    final basePath = '${tmpDir.path}/before.json';
    final candPath = '${tmpDir.path}/after.json';
    File(basePath).writeAsStringSync(jsonEncode(baseline));
    File(candPath).writeAsStringSync(jsonEncode(candidate));

    // Identical diff should have empty stage and counter deltas.
    final sameProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[cliScript, 'diff', basePath, basePath],
    );
    _expect(
      sameProc.exitCode == 0,
      'CLI identical diff failed: ${sameProc.stderr}',
    );
    final sameJson = jsonDecode(sameProc.stdout as String) as Map<String, dynamic>;
    _expect((sameJson['gpu_stage_deltas'] as List).isEmpty, 'expected no stage deltas');
    _expect((sameJson['gpu_counter_deltas'] as List).isEmpty, 'expected no counter deltas');

    // Regression diff should report +5.0ms on Render and +3.0ms on Resolve.
    final diffProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[cliScript, 'diff', basePath, candPath],
    );
    _expect(
      diffProc.exitCode == 0,
      'CLI regression diff failed: ${diffProc.stderr}',
    );
    final diffJson = jsonDecode(diffProc.stdout as String) as Map<String, dynamic>;
    final rasterDeltas = diffJson['raster_frame_deltas'] as Map<String, dynamic>;
    final meanDelta = rasterDeltas['mean_ms'] as Map<String, dynamic>;
    _expect(meanDelta['delta'] == 3.0, 'expected +3.0ms raster mean delta, got ${meanDelta['delta']}');
    _expect(meanDelta['pct_change'] == 60.0, 'expected +60.0% raster mean change');

    final rtDeltas = diffJson['render_thread_frame_deltas'] as Map<String, dynamic>;
    _expect((rtDeltas['mean_ms'] as Map<String, dynamic>)['delta'] == 2.5, 'expected +2.5ms RenderThread mean delta');

    final tlDeltas = diffJson['frame_timeline_deltas'] as Map<String, dynamic>;
    _expect((tlDeltas['app_jank_frames'] as Map<String, dynamic>)['delta'] == 1, 'expected +1 app_jank_frames delta');

    final stageDeltas = (diffJson['gpu_stage_deltas'] as List).cast<Map<String, dynamic>>();
    _expect(stageDeltas.length == 2, 'expected 2 changed stages (Render, Resolve), got ${stageDeltas.length}');
    _expect(stageDeltas[0]['name'] == 'Render', 'largest delta should be Render');
    _expect((stageDeltas[0]['total_ms'] as Map<String, dynamic>)['delta'] == 5.0, 'expected +5.0ms Render delta');
    _expect(stageDeltas[1]['name'] == 'Resolve', 'second delta should be Resolve');
    _expect((stageDeltas[1]['total_ms'] as Map<String, dynamic>)['pct_change'] == null, 'new stage pct_change should be null');
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}

Future<void> main() async {
  _testPbtxGeneration();
  _testCsvParsing();
  _testSummaryAndBucketing();
  await _testCliDiff();
  stdout.writeln('All profile_gpu_test checks passed.');
}
