// Pure-Dart Perfetto textproto (.pbtx) configuration generator for Android and
// Linux Impeller GPU profiling.

enum PerfettoPlatform { android, linux }

class PerfettoCaptureConfig {
  const PerfettoCaptureConfig({
    this.platform = PerfettoPlatform.android,
    this.durationSeconds = 5,
    this.bufferSizeKb = 65536,
    this.packageName,
    this.enableGpuCounters = true,
    this.gpuCounterPeriodNs = 1000000,
    this.atraceCategories = defaultAtraceCategories,
    this.enableFrameTimeline = true,
    this.enableFtrace = true,
  });

  static const List<String> defaultAtraceCategories = <String>[
    'gfx',
    'view',
    'webview',
    'dalvik',
    'input',
    'wm',
    'am',
  ];

  final PerfettoPlatform platform;
  final int durationSeconds;
  final int bufferSizeKb;
  final String? packageName;
  final bool enableGpuCounters;
  final int gpuCounterPeriodNs;
  final List<String> atraceCategories;
  final bool enableFrameTimeline;
  final bool enableFtrace;

  String toPbtx() {
    if (durationSeconds <= 0) {
      throw ArgumentError.value(
        durationSeconds,
        'durationSeconds',
        'must be positive',
      );
    }
    if (bufferSizeKb < 1024) {
      throw ArgumentError.value(
        bufferSizeKb,
        'bufferSizeKb',
        'must be at least 1024 KB',
      );
    }
    if (gpuCounterPeriodNs <= 0) {
      throw ArgumentError.value(
        gpuCounterPeriodNs,
        'gpuCounterPeriodNs',
        'must be positive',
      );
    }

    final durationMs = durationSeconds * 1000;
    final atraceApps = (packageName != null && packageName!.trim().isNotEmpty)
        ? <String>[packageName!.trim()]
        : <String>['*'];

    final buf = StringBuffer();
    buf.writeln('buffers: {');
    buf.writeln('  size_kb: $bufferSizeKb');
    buf.writeln('  fill_policy: RING_BUFFER');
    buf.writeln('}');
    buf.writeln('buffers: {');
    buf.writeln('  size_kb: 4096');
    buf.writeln('  fill_policy: DISCARD');
    buf.writeln('}');
    buf.writeln();

    // Process and thread metadata for mapping `1.raster` and app packages.
    buf.writeln('data_sources: {');
    buf.writeln('  config {');
    buf.writeln('    name: "linux.process_stats"');
    buf.writeln('    target_buffer: 1');
    buf.writeln('    process_stats_config {');
    buf.writeln('      scan_all_processes_on_start: true');
    buf.writeln('    }');
    buf.writeln('  }');
    buf.writeln('}');
    buf.writeln();

    // GPU render stages (binning, render, blit, resolve, preemption).
    buf.writeln('data_sources: {');
    buf.writeln('  config {');
    buf.writeln('    name: "gpu.renderstages"');
    buf.writeln('    target_buffer: 0');
    buf.writeln('  }');
    buf.writeln('}');
    buf.writeln();

    // Optional GPU hardware counters (ignored gracefully if unsupported).
    if (enableGpuCounters) {
      buf.writeln('data_sources: {');
      buf.writeln('  config {');
      buf.writeln('    name: "gpu.counters"');
      buf.writeln('    target_buffer: 0');
      buf.writeln('    gpu_counter_config {');
      buf.writeln('      counter_period_ns: $gpuCounterPeriodNs');
      buf.writeln('    }');
      buf.writeln('  }');
      buf.writeln('}');
      buf.writeln();
    }

    // Android-only SurfaceFlinger FrameTimeline for display pacing correlation.
    if (platform == PerfettoPlatform.android && enableFrameTimeline) {
      buf.writeln('data_sources: {');
      buf.writeln('  config {');
      buf.writeln('    name: "android.surfaceflinger.frametimeline"');
      buf.writeln('    target_buffer: 0');
      buf.writeln('  }');
      buf.writeln('}');
      buf.writeln();
    }

    // Linux track_event captures Perfetto SDK / Flutter timeline slices without
    // requiring Android ATrace.
    if (platform == PerfettoPlatform.linux) {
      buf.writeln('data_sources: {');
      buf.writeln('  config {');
      buf.writeln('    name: "track_event"');
      buf.writeln('    target_buffer: 0');
      buf.writeln('  }');
      buf.writeln('}');
      buf.writeln();
    }

    // Ftrace scheduling, GPU frequency/memory, and (on Android) ATrace slices.
    if (enableFtrace) {
      buf.writeln('data_sources: {');
      buf.writeln('  config {');
      buf.writeln('    name: "linux.ftrace"');
      buf.writeln('    target_buffer: 0');
      buf.writeln('    ftrace_config {');
      buf.writeln('      ftrace_events: "sched/sched_switch"');
      buf.writeln('      ftrace_events: "sched/sched_waking"');
      buf.writeln('      ftrace_events: "power/gpu_frequency"');
      buf.writeln('      ftrace_events: "gpu_mem/gpu_mem_total"');
      if (platform == PerfettoPlatform.android) {
        for (final cat in atraceCategories) {
          final trimmed = cat.trim();
          if (trimmed.isNotEmpty) {
            buf.writeln(
              '      atrace_categories: "${_escapeProtoString(trimmed)}"',
            );
          }
        }
        for (final app in atraceApps) {
          buf.writeln('      atrace_apps: "${_escapeProtoString(app)}"');
        }
      }
      buf.writeln('    }');
      buf.writeln('  }');
      buf.writeln('}');
      buf.writeln();
    }

    buf.writeln('duration_ms: $durationMs');
    return buf.toString();
  }
}

String _escapeProtoString(String value) {
  return value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
}
