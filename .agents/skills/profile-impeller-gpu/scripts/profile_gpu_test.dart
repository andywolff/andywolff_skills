#!/usr/bin/env dart
// Zero-dependency unit tests for profile-impeller-gpu (.pbtx config generation,
// CSV parsing, xctrace XML parsing, summary aggregation, and diff logic).

import 'dart:convert';
import 'dart:io';

import 'apple_xctrace.dart';
import 'html_report.dart';
import 'perfetto_config.dart';
import 'profile_gpu.dart' as profile_gpu;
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

void _testXctraceHelpersAndArgs() {
  _expect(
    parseXctraceVersion('xctrace version 27.0 (27A266a)\n') ==
        'xctrace version 27.0 (27A266a)',
    'parseXctraceVersion should extract version line',
  );

  final templates = parseXctraceTemplates('''
== Standard Templates ==
Allocations
Metal System Trace
Time Profiler
''');
  _expect(templates.length == 3, 'expected 3 templates, got ${templates.length}');
  _expect(templates.contains('Metal System Trace'), 'missing Metal System Trace');

  final devices = parseXctraceDevices('''
== Devices ==
dev-mac (00000000-0000-0000-0000-000000000001)
Test iPhone (18.4) (00008120-001234567890001E)

== Simulators ==
iPhone 16 Pro Simulator (18.4) (BE023464-BEEB-4B5C-9CC6-26F955165FFD)
''');
  _expect(devices.length == 3, 'expected 3 devices, got ${devices.length}');
  _expect(devices[0]['name'] == 'dev-mac', 'unexpected host Mac name');
  _expect(devices[0]['is_simulator'] == false, 'host Mac should not be simulator');
  _expect(devices[1]['os_version'] == '18.4', 'expected iPhone OS version 18.4');
  _expect(devices[1]['is_simulator'] == false, 'iPhone should not be simulator');
  _expect(devices[2]['is_simulator'] == true, 'simulator flag should be true');

  final allProcArgs = buildXctraceRecordArgs(
    outputPath: '/tmp/out.trace',
    durationSeconds: 5,
  );
  _expect(allProcArgs.contains('--all-processes'), 'default should use --all-processes');
  _expect(allProcArgs.contains('5s'), 'expected 5s time limit');

  final attachArgs = buildXctraceRecordArgs(
    outputPath: '/tmp/out.trace',
    durationSeconds: 3,
    device: '00008120-001234567890001E',
    attachTarget: 'Runner',
  );
  _expect(attachArgs.contains('--device'), 'expected --device');
  _expect(attachArgs.contains('--attach'), 'expected --attach');
  _expect(!attachArgs.contains('--all-processes'), 'should not include --all-processes');

  final launchArgs = buildXctraceRecordArgs(
    outputPath: '/tmp/out.trace',
    durationSeconds: 4,
    launchTarget: '/tmp/Runner.app',
    launchArgs: const <String>['--enable-impeller'],
  );
  _expect(launchArgs.contains('--launch'), 'expected --launch');
  _expect(launchArgs.last == '--enable-impeller', 'expected forwarded launch args');

  _expectThrows<ArgumentError>(
    () => buildXctraceRecordArgs(
      outputPath: '/tmp/out.trace',
      durationSeconds: 5,
      attachTarget: 'Runner',
      launchTarget: '/tmp/Runner.app',
    ),
    'combining attach and launch should throw ArgumentError',
  );

  _expect(matchesXctraceProcess('Runner (12345)', 'Runner'), 'exact process match');
  _expect(matchesXctraceProcess('Runner (12345)', '12345'), 'PID match');
  _expect(!matchesXctraceProcess('WindowServer (424)', 'Runner'), 'non-matching process');

  _expect(isXctraceBundlePath('/tmp/capture.trace'), '.trace path detection');
  _expect(isXctraceBundlePath('/tmp/capture.trace/'), 'trailing slash .trace detection');
  _expect(!isXctraceBundlePath('/tmp/capture.pftrace'), '.pftrace should not be xctrace');
  _expect(!isXctraceBundlePath(Directory.systemTemp.path), 'plain dir should not be xctrace');

  // Quote-aware tag parsing when attribute values contain literal `>`.
  const quotedGtXml = '''
<trace-query-result><node>
<schema name="test"><col><mnemonic>label</mnemonic></col></schema>
<row><string id="1" fmt="a > b">a &gt; b</string></row>
</node></trace-query-result>
''';
  final quotedTable = parseXctraceTableXml(quotedGtXml);
  _expect(quotedTable.rows.length == 1, 'expected 1 row with > in attribute');
  _expect(quotedTable.rows.first['label']?.fmt == 'a > b', 'expected fmt "a > b"');
}

void _testXctraceXmlParsingAndSummary() {
  const tocXml = '''
<?xml version="1.0"?>
<trace-toc>
  <run number="1">
    <info>
      <target>
        <device platform="macOS" model="MacBook Pro" name="test-mac" os-version="27.2.1"/>
      </target>
      <summary>
        <duration>2.500000</duration>
        <template-name>Metal System Trace</template-name>
      </summary>
    </info>
    <data>
      <table schema="metal-gpu-intervals" target-pid="ALL"/>
      <table schema="metal-application-intervals" target-pid="ALL"/>
      <table schema="display-surface-swap"/>
      <table schema="metal-current-allocated-size" target-pid="ALL"/>
      <table schema="displayed-surfaces-per-second"/>
    </data>
  </run>
</trace-toc>
''';
  final toc = parseXctraceToc(tocXml);
  _expect(toc.durationSeconds == 2.5, 'expected 2.5s TOC duration');
  _expect(toc.templateName == 'Metal System Trace', 'unexpected TOC template');
  _expect(toc.schemas.contains('metal-gpu-intervals'), 'missing gpu schema in TOC');
  _expect(toc.schemas.contains('display-surface-swap'), 'missing swap schema in TOC');

  const gpuXml = '''
<?xml version="1.0"?>
<trace-query-result>
<node xpath='//trace-toc[1]/run[1]/data[1]/table[1]'>
<schema name="metal-gpu-intervals">
  <col><mnemonic>start</mnemonic></col>
  <col><mnemonic>duration</mnemonic></col>
  <col><mnemonic>channel-name</mnemonic></col>
  <col><mnemonic>process</mnemonic></col>
  <col><mnemonic>channel-subtitle</mnemonic></col>
  <col><mnemonic>cmdbuffer-id</mnemonic></col>
  <col><mnemonic>gpu-submission-id</mnemonic></col>
</schema>
<row><start-time id="1" fmt="00:00.100">100000000</start-time><duration id="2" fmt="1.50 ms">1500000</duration><gpu-channel-name id="3" fmt="Vertex">Vertex</gpu-channel-name><process id="4" fmt="Runner (9001)"><pid id="5" fmt="9001">9001</pid></process><metal-object-label id="6" fmt="MainPass">MainPass</metal-object-label><metal-command-buffer-id id="7" fmt="0x10">16</metal-command-buffer-id><uint64 id="8" fmt="101">101</uint64></row>
<row><start-time id="9" fmt="00:00.102">102000000</start-time><duration id="10" fmt="6.00 ms">6000000</duration><gpu-channel-name id="11" fmt="Fragment">Fragment</gpu-channel-name><sentinel/><metal-object-label ref="6"/><metal-command-buffer-id ref="7"/><uint64 id="12" fmt="102">102</uint64></row>
<row><start-time id="13" fmt="00:00.110">110000000</start-time><duration id="14" fmt="2.00 ms">2000000</duration><gpu-channel-name id="15" fmt="Blit">Blit</gpu-channel-name><process id="16" fmt="WindowServer (424)"><pid id="17" fmt="424">424</pid></process><metal-object-label ref="6"/><metal-command-buffer-id id="18" fmt="0x99">153</metal-command-buffer-id><uint64 id="19" fmt="103">103</uint64></row>
</node>
</trace-query-result>
''';

  const appXml = '''
<?xml version="1.0"?>
<trace-query-result>
<node xpath='//trace-toc[1]/run[1]/data[1]/table[2]'>
<schema name="metal-application-intervals">
  <col><mnemonic>start</mnemonic></col>
  <col><mnemonic>duration</mnemonic></col>
  <col><mnemonic>process</mnemonic></col>
  <col><mnemonic>event-label</mnemonic></col>
  <col><mnemonic>thread</mnemonic></col>
  <col><mnemonic>event-type</mnemonic></col>
  <col><mnemonic>cmdbuffer-id</mnemonic></col>
  <col><mnemonic>encoder-id</mnemonic></col>
</schema>
<row><start-time id="1">100000000</start-time><duration id="2">4000000</duration><process id="3" fmt="Runner (9001)"><pid id="4">9001</pid></process><formatted-label id="5" fmt="Command Buffer 0 (Frame 1)"/> <thread id="6" fmt="io.flutter.1.raster (0x123)"><tid id="7">291</tid><process ref="3"/></thread><metal-event-name id="8" fmt="Encoding">Encoding</metal-event-name><metal-command-buffer-id id="9">16</metal-command-buffer-id><metal-command-buffer-id id="10">18446744073709551615</metal-command-buffer-id></row>
<row><start-time id="11">101000000</start-time><duration id="12">1000000</duration><process ref="3"/><formatted-label id="13" fmt="Render Command 0"/><thread ref="6"/><metal-event-name ref="8"/><metal-command-buffer-id ref="9"/><metal-command-buffer-id id="14">17</metal-command-buffer-id></row>
<row><start-time id="15">116000000</start-time><duration id="16">18000000</duration><process ref="3"/><formatted-label id="17" fmt="Command Buffer 0 (Frame 2)"/><thread ref="6"/><metal-event-name ref="8"/><metal-command-buffer-id id="18">18</metal-command-buffer-id><metal-command-buffer-id ref="10"/></row>
</node>
</trace-query-result>
''';

  const swapXml = '''
<?xml version="1.0"?>
<trace-query-result>
<node xpath='//trace-toc[1]/run[1]/data[1]/table[3]'>
<schema name="display-surface-swap">
  <col><mnemonic>timestamp</mnemonic></col>
  <col><mnemonic>delay</mnemonic></col>
  <col><mnemonic>desired-presentation-time</mnemonic></col>
</schema>
<row><start-time id="1">100000000</start-time><start-time id="2">8000000</start-time><start-time id="3">99000000</start-time></row>
<row><start-time id="4">125000000</start-time><start-time id="5">19000000</start-time><start-time id="6">116000000</start-time></row>
</node>
</trace-query-result>
''';

  const memXml = '''
<?xml version="1.0"?>
<trace-query-result>
<node xpath='//trace-toc[1]/run[1]/data[1]/table[4]'>
<schema name="metal-current-allocated-size">
  <col><mnemonic>process</mnemonic></col>
  <col><mnemonic>current-allocated-size</mnemonic></col>
</schema>
<row><process id="1" fmt="Runner (9001)"/><size-in-bytes id="2">67108864</size-in-bytes></row>
<row><process ref="1"/><size-in-bytes id="3">134217728</size-in-bytes></row>
<row><process id="4" fmt="WindowServer (424)"/><size-in-bytes id="5">500000000</size-in-bytes></row>
</node>
</trace-query-result>
''';

  const fpsXml = '''
<?xml version="1.0"?>
<trace-query-result>
<node xpath='//trace-toc[1]/run[1]/data[1]/table[5]'>
<schema name="displayed-surfaces-per-second">
  <col><mnemonic>count</mnemonic></col>
</schema>
<row><uint32 id="1">60</uint32></row>
<row><uint32 id="2">120</uint32></row>
</node>
</trace-query-result>
''';

  final summary = buildXctraceSummary(
    tracePath: '/tmp/sample.trace',
    traceDurationMs: toc.durationSeconds * 1000.0,
    processFilter: 'Runner',
    gpuIntervalsTable: parseXctraceTableXml(gpuXml),
    appIntervalsTable: parseXctraceTableXml(appXml),
    surfaceSwapTable: parseXctraceTableXml(swapXml),
    allocatedSizeTable: parseXctraceTableXml(memXml),
    surfacesPerSecondTable: parseXctraceTableXml(fpsXml),
  );

  _expect(summary['schema_version'] == 1, 'expected schema_version 1');
  _expect(summary['backend'] == 'xctrace', 'expected backend xctrace');
  _expect(summary['package'] == 'Runner', 'expected package Runner');

  final gpu = summary['gpu_render_stages'] as Map<String, dynamic>;
  // Both Vertex (direct process) and Fragment (attributed via cmdbuffer-id=16)
  // belong to Runner; WindowServer Blit should be filtered out.
  _expect(
    gpu['total_stage_count'] == 2,
    'expected 2 Runner GPU stages, got ${gpu['total_stage_count']}',
  );
  _expect(gpu['total_gpu_ms'] == 7.5, 'expected 7.5ms total_gpu_ms, got ${gpu['total_gpu_ms']}');
  final buckets = gpu['buckets'] as Map<String, dynamic>;
  _expect((buckets['binning'] as Map<String, dynamic>)['total_ms'] == 1.5, 'Vertex -> binning 1.5ms');
  _expect((buckets['render'] as Map<String, dynamic>)['total_ms'] == 6.0, 'Fragment -> render 6.0ms');

  final raster = summary['raster_frames'] as Map<String, dynamic>;
  // Only the 2 Command Buffer rows on io.flutter.1.raster (not the nested Render Command).
  _expect(raster['frame_count'] == 2, 'expected 2 raster frames, got ${raster['frame_count']}');
  _expect(raster['jank_16ms_count'] == 1, 'expected 1 jank >16ms raster frame');

  final timeline = summary['frame_timeline'] as Map<String, dynamic>;
  _expect(timeline['total_frames'] == 2, 'expected 2 display swaps');
  _expect(timeline['jank_frames'] == 1, 'expected 1 missed display deadline');

  final counters = (summary['gpu_counters'] as List).cast<Map<String, dynamic>>();
  _expect(counters.length == 2, 'expected 2 counters, got ${counters.length}');
  final memCounter = counters.firstWhere((c) => c['name'] == 'GPU Memory (app)');
  _expect(memCounter['sample_count'] == 2, 'WindowServer memory should be filtered out');
  _expect(memCounter['max'] == 134217728.0, 'expected 128MiB max GPU memory');

  final diff = diffTraceSummaries(summary, summary);
  _expect(diff['backend'] == 'xctrace', 'diff of xctrace summaries should preserve backend');
  _expect((diff['gpu_stage_deltas'] as List).isEmpty, 'identical xctrace diff should be empty');
}

Future<void> _testHtmlReports() async {
  final summary = buildTraceSummary(
    tracePath: '/tmp/<script>alert(1)</script>_before.pftrace',
    traceDurationMs: 5000.0,
    packageFilter: 'com.example."quoted"<app>',
    gpuStageRows: <Map<String, String>>[
      {
        'stage_name': 'Binning',
        'ts_ns': '1000000',
        'dur_ns': '2000000',
        'submission_id': '7',
        'render_target': '0x10',
      },
      {
        'stage_name': 'Render <Pass>',
        'ts_ns': '3000000',
        'dur_ns': '11000000',
        'submission_id': '7',
        'render_target': '0x10',
      },
      {
        'stage_name': 'Blit',
        'ts_ns': '15000000',
        'dur_ns': '1500000',
        'submission_id': '8',
      },
    ],
    rasterSliceRows: <Map<String, String>>[
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '1000000', 'dur_ns': '6000000'},
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '17000000', 'dur_ns': '12000000'},
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '33000000', 'dur_ns': '19000000'},
    ],
    frameTimelineRows: <Map<String, String>>[
      {'dur_ns': '8000000', 'jank_type': 'None', 'jank_tag': 'No Jank'},
      {'dur_ns': '18000000', 'jank_type': 'App Deadline Missed', 'jank_tag': 'Self Jank'},
    ],
    gpuCounterRows: <Map<String, String>>[
      {
        'counter_name': 'gpufreq',
        'unit': 'MHz',
        'sample_count': '50',
        'min_val': '600.0',
        'avg_val': '650.0',
        'max_val': '700.0',
      },
    ],
  );

  final summaryHtml = renderSummaryHtmlReport(summary);
  _expect(summaryHtml.contains('<!DOCTYPE html>'), 'summary HTML should start with doctype');
  _expect(summaryHtml.contains('<svg '), 'summary HTML should contain inline SVG');
  _expect(summaryHtml.contains('120 Hz (8.33 ms)'), 'summary HTML missing 120 Hz budget line');
  _expect(summaryHtml.contains('60 Hz (16.67 ms)'), 'summary HTML missing 60 Hz budget line');
  _expect(summaryHtml.contains('Submission #7'), 'summary HTML missing stacked submission breakdown');
  _expect(summaryHtml.contains('App Deadline Missed'), 'summary HTML missing FrameTimeline jank type');
  _expect(summaryHtml.contains('gpufreq'), 'summary HTML missing gpufreq counter highlight');
  _expect(!summaryHtml.contains('<script>alert(1)</script>'), 'raw script tag must be escaped');
  _expect(summaryHtml.contains('&lt;script&gt;alert(1)&lt;/script&gt;'), 'escaped script tag expected');
  _expect(summaryHtml.contains('Render &lt;Pass&gt;'), 'escaped stage name expected');
  _expect(!summaryHtml.contains('https://'), 'HTML report must be self-contained offline');

  // Diff with large DVFS / gpufreq drop -> critical warning banner.
  final throttledCandidate = buildTraceSummary(
    tracePath: '/tmp/after.pftrace',
    traceDurationMs: 5000.0,
    gpuStageRows: <Map<String, String>>[
      {'stage_name': 'Binning', 'ts_ns': '1000000', 'dur_ns': '2500000'},
      {'stage_name': 'Render <Pass>', 'ts_ns': '4000000', 'dur_ns': '15000000'},
    ],
    rasterSliceRows: <Map<String, String>>[
      {'slice_name': 'GPURasterizer::Draw', 'ts_ns': '1000000', 'dur_ns': '14000000'},
    ],
    gpuCounterRows: <Map<String, String>>[
      {
        'counter_name': 'gpufreq',
        'unit': 'MHz',
        'sample_count': '50',
        'min_val': '450.0',
        'avg_val': '500.0',
        'max_val': '550.0',
      },
    ],
  );
  final dvfsDiff = diffTraceSummaries(summary, throttledCandidate);
  final dvfsStatus = analyzeDvfsStability(dvfsDiff);
  _expect(dvfsStatus['status'] == 'critical', 'expected critical DVFS shift, got $dvfsStatus');

  final diffHtml = renderDiffHtmlReport(dvfsDiff);
  _expect(diffHtml.contains('data-dvfs-status="critical"'), 'diff HTML missing critical DVFS badge');
  _expect(diffHtml.contains('DVFS Warning'), 'diff HTML missing DVFS warning text');
  _expect(diffHtml.contains('<svg '), 'diff HTML missing inline SVG delta charts');
  _expect(!diffHtml.contains('<script>alert(1)</script>'), 'diff HTML must escape trace path');

  // Diff with stable gpufreq (< 5% shift) -> stable badge.
  final stableCandidate = jsonDecode(jsonEncode(summary)) as Map<String, dynamic>;
  ((stableCandidate['gpu_counters'] as List)[0] as Map<String, dynamic>)['mean'] = 660.0;
  final stableDiff = diffTraceSummaries(summary, stableCandidate);
  final stableHtml = renderDiffHtmlReport(stableDiff);
  _expect(stableHtml.contains('data-dvfs-status="stable"'), 'expected stable DVFS badge');

  // Locked identical gpufreq (650 vs 650 MHz) -> still stable even with empty gpu_counter_deltas.
  final lockedDiff = diffTraceSummaries(summary, summary);
  _expect((lockedDiff['gpu_counter_deltas'] as List).isEmpty, 'identical diff should keep empty gpu_counter_deltas');
  final lockedStatus = analyzeDvfsStability(lockedDiff);
  _expect(lockedStatus['status'] == 'stable', 'locked identical clocks must report stable, got $lockedStatus');

  // One-sided missing gpufreq (missing from baseline or missing from candidate) -> unknown.
  final noFreqSummary = jsonDecode(jsonEncode(summary)) as Map<String, dynamic>;
  noFreqSummary['gpu_counters'] = <dynamic>[];
  final missingBaseStatus = analyzeDvfsStability(diffTraceSummaries(noFreqSummary, summary));
  final missingCandStatus = analyzeDvfsStability(diffTraceSummaries(summary, noFreqSummary));
  _expect(missingBaseStatus['status'] == 'unknown', 'missing baseline gpufreq must be unknown, got $missingBaseStatus');
  _expect(missingCandStatus['status'] == 'unknown', 'missing candidate gpufreq must be unknown, got $missingCandStatus');

  // Cycle counters must not trigger DVFS detection.
  _expect(!isGpuFrequencyCounter('GPU Clock Cycles', ''), 'GPU Clock Cycles should not match frequency counter');
  _expect(isGpuFrequencyCounter('gpufreq', 'MHz'), 'gpufreq should match frequency counter');

  // Positive counter delta includes '+' sign.
  final busyBase = buildTraceSummary(
    tracePath: '/tmp/b.pftrace',
    traceDurationMs: 1000.0,
    gpuStageRows: const <Map<String, String>>[],
    rasterSliceRows: const <Map<String, String>>[],
    gpuCounterRows: const <Map<String, String>>[
      {'counter_name': 'GPU Busy', 'unit': '%', 'sample_count': '10', 'min_val': '10', 'avg_val': '30', 'max_val': '50'},
    ],
  );
  final busyCand = buildTraceSummary(
    tracePath: '/tmp/c.pftrace',
    traceDurationMs: 1000.0,
    gpuStageRows: const <Map<String, String>>[],
    rasterSliceRows: const <Map<String, String>>[],
    gpuCounterRows: const <Map<String, String>>[
      {'counter_name': 'GPU Busy', 'unit': '%', 'sample_count': '10', 'min_val': '20', 'avg_val': '45', 'max_val': '65'},
    ],
  );
  final busyDiffHtml = renderDiffHtmlReport(diffTraceSummaries(busyBase, busyCand));
  _expect(busyDiffHtml.contains('+15 %'), 'positive counter delta should include + sign');

  // CLI end-to-end: `diff --html-out`, `report --html-out`, and unrecognized JSON rejection.
  final scriptDir = File.fromUri(Platform.script).parent.path;
  final cliScript = '$scriptDir${Platform.pathSeparator}profile_gpu.dart';
  final tmpDir = Directory.systemTemp.createTempSync('profile_gpu_html_test_');
  try {
    final baseJson = '${tmpDir.path}/base.json';
    final candJson = '${tmpDir.path}/cand.json';
    final badJson = '${tmpDir.path}/bad.json';
    final diffHtmlPath = '${tmpDir.path}/diff.html';
    final summaryHtmlPath = '${tmpDir.path}/summary.html';
    File(baseJson).writeAsStringSync(jsonEncode(summary));
    File(candJson).writeAsStringSync(jsonEncode(throttledCandidate));
    File(badJson).writeAsStringSync('{}');

    final diffProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[cliScript, 'diff', baseJson, candJson, '--html-out', diffHtmlPath],
    );
    _expect(
      diffProc.exitCode == 0 && File(diffHtmlPath).existsSync(),
      'CLI diff --html-out failed: ${diffProc.stderr}',
    );
    _expect(
      File(diffHtmlPath).readAsStringSync().contains('data-dvfs-status="critical"'),
      'CLI diff --html-out missing DVFS warning',
    );

    final reportProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[cliScript, 'report', baseJson, '--html-out', summaryHtmlPath],
    );
    _expect(
      reportProc.exitCode == 0 && File(summaryHtmlPath).existsSync(),
      'CLI report --html-out failed: ${reportProc.stderr}',
    );
    final reportOut = jsonDecode(reportProc.stdout as String) as Map<String, dynamic>;
    _expect(reportOut['report_type'] == 'summarize', 'expected summarize report_type');

    final badProc = await Process.run(
      Platform.resolvedExecutable,
      <String>[cliScript, 'report', badJson, '--html-out', '${tmpDir.path}/bad.html'],
    );
    _expect(badProc.exitCode != 0, 'CLI report must reject unrecognized JSON');
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}

Future<void> _testWorkdirResolutionAndValidation() async {
  final tmpDir = Directory.systemTemp.createTempSync('profile_gpu_workdir_');
  try {
    final exe = File('${tmpDir.path}${Platform.pathSeparator}bin_under_test')
      ..writeAsStringSync('');
    final prevCwd = Directory.current;
    try {
      Directory.current = tmpDir;
      _expect(
        resolveLaunchTargetForWorkdir('bin_under_test') == exe.absolute.path,
        'relative existing launch target should resolve to absolute path',
      );
      _expect(
        resolveLaunchTargetForWorkdir('nonexistent_on_path') ==
            'nonexistent_on_path',
        'bare PATH command should stay unchanged',
      );
    } finally {
      Directory.current = prevCwd;
    }

    final scriptDir = File(Platform.script.toFilePath()).parent.path;
    final cliScript = '$scriptDir${Platform.pathSeparator}profile_gpu.dart';
    final missingWorkdir = await Process.run(
      Platform.resolvedExecutable,
      <String>[
        cliScript,
        'capture',
        '--platform',
        'macos',
        '--output',
        '${tmpDir.path}/out.trace',
        '--workdir',
        '${tmpDir.path}/does_not_exist',
      ],
    );
    _expect(
      missingWorkdir.exitCode != 0 &&
          (missingWorkdir.stderr as String).contains('--workdir directory does not exist'),
      'missing --workdir should fail fast (exit=${missingWorkdir.exitCode}, stderr=${missingWorkdir.stderr})',
    );
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}

void _testWindowsPortabilityHelpers() {
  _expect(
    profile_gpu.resolveUserHome(
          env: const {'HOME': '', 'USERPROFILE': r'C:\Users\dev'},
        ) ==
        r'C:\Users\dev',
    'resolveUserHome falls back to USERPROFILE when HOME is empty',
  );
  final winCandidates = profile_gpu.defaultTraceProcessorCandidates(
    r'C:\Users\dev',
    isWindows: true,
  );
  _expect(
    winCandidates.isNotEmpty &&
        winCandidates.every(
          (p) => p.endsWith('.exe') && !p.contains('/'),
        ),
    'Windows trace_processor candidates use backslash and .exe (got $winCandidates)',
  );
  final posixCandidates = profile_gpu.defaultTraceProcessorCandidates(
    '/home/dev',
    isWindows: false,
  );
  _expect(
    posixCandidates.isNotEmpty &&
        posixCandidates.every((p) => !p.endsWith('.exe') && p.startsWith('/home/dev/')),
    'POSIX trace_processor candidates omit .exe',
  );

  // selectWindowsWhereCandidate skips extensionless Python scripts and prefers .exe.
  _expect(
    profile_gpu.selectWindowsWhereCandidate(
          'C:\\Users\\dev\\trace_processor\r\nC:\\tools\\trace_processor.bat\r\nC:\\tools\\trace_processor_shell.exe\r\n',
        ) ==
        r'C:\tools\trace_processor_shell.exe',
    'selectWindowsWhereCandidate prefers .exe over .bat and skips extensionless scripts',
  );
  _expect(
    profile_gpu.selectWindowsWhereCandidate('C:\\Users\\dev\\trace_processor\r\n') ==
        null,
    'selectWindowsWhereCandidate returns null for extensionless-only where output',
  );

  // findCachedPrebuiltTraceProcessor finds Perfetto's prebuilts/ cached .exe.
  final fakeHome = Directory.systemTemp.createTempSync('perfetto_prebuilts_');
  try {
    final prebuilts = Directory(
      '${fakeHome.path}${Platform.pathSeparator}.local${Platform.pathSeparator}'
      'share${Platform.pathSeparator}perfetto${Platform.pathSeparator}prebuilts',
    )..createSync(recursive: true);
    final cachedExe = File(
      '${prebuilts.path}${Platform.pathSeparator}trace_processor_shell-0123456789abcdef.exe',
    )..writeAsStringSync('stub');
    final found = profile_gpu.findCachedPrebuiltTraceProcessor(
      fakeHome.path,
      isWindows: true,
    );
    _expect(
      found == cachedExe.path,
      'findCachedPrebuiltTraceProcessor locates cached trace_processor_shell-*.exe (got $found)',
    );
  } finally {
    fakeHome.deleteSync(recursive: true);
  }

  _expect(
    isXctraceBundlePath(r'C:\tmp\capture.trace\') &&
        isXctraceBundlePath('/tmp/capture.trace/'),
    'isXctraceBundlePath trims both / and \\ trailing separators',
  );
}

Future<void> main() async {
  _testWindowsPortabilityHelpers();
  _testPbtxGeneration();
  _testCsvParsing();
  _testSummaryAndBucketing();
  _testXctraceHelpersAndArgs();
  _testXctraceXmlParsingAndSummary();
  await _testCliDiff();
  await _testHtmlReports();
  await _testWorkdirResolutionAndValidation();
  stdout.writeln('All profile_gpu_test checks passed.');
}
