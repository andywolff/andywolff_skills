---
name: profile-impeller-gpu
description: >-
  Captures, summarizes, and diffs Android Perfetto GPU traces for Flutter
  Impeller workloads using a zero-dependency pure-Dart CLI and Perfetto Trace
  Processor SQL. Use when diagnosing frame pacing regressions, expensive GPU
  render stages (binning, render, blit, resolve), GPU hardware counter trends,
  or Flutter 1.raster CPU frame durations on Android devices. Don't use for
  single-frame RenderDoc pixel or shader debugging (use debug-impeller-frames),
  pixel diffing PNGs (use pixel-diff-images), or memory footprint sampling
  (use measure-process-footprint).
---

# Profile Impeller GPU Timing (Perfetto)

Capture Android Perfetto traces with GPU render stages, GPU hardware counters, and Flutter `1.raster` ATrace slices enabled, query them through Perfetto Trace Processor SQL, emit a normalized `schema_version: 1` JSON timing summary, and diff two traces before and after an engine change.

In the commands below, `{skill_dir}` refers to the directory containing this `SKILL.md`.

## 1. Prerequisites and Environment Check

Verify `adb`, `trace_processor_shell`, and connected Android device `perfetto` availability:

```bash
dart {skill_dir}/scripts/profile_gpu.dart check
```

`profile_gpu.dart` searches `TRACE_PROCESSOR_SHELL`, `PATH`, `~/.local/share/perfetto/`, `~/.local/bin/`, and `~/bin/` for `trace_processor_shell` or `trace_processor`, or accepts `--trace-processor <path>`. If missing on Linux or macOS, download the standalone binary from Perfetto:

```bash
mkdir -p ~/.local/share/perfetto
curl -fsSL https://get.perfetto.dev/trace_processor -o ~/.local/share/perfetto/trace_processor
chmod +x ~/.local/share/perfetto/trace_processor
```

## 2. Capture an Android Perfetto GPU Trace

Always use **profile** or **release** builds (never debug builds) when measuring GPU or raster timing regressions, and watch `gpufreq` in `gpu_counters` when diffing two runs so DVFS or thermal throttling is not mistaken for an engine regression.

On Android devices with `graphics.gpu.profiler.support=true`, enable the driver Perfetto render-stage producer before launching the target app:

```bash
adb -s <adb-serial> shell setprop debug.graphics.gpu.profiler.perfetto 1
```

Ensure the target Flutter Impeller app is running in profile or release mode (or actively rendering frames) on the connected Android device, then capture a `.pftrace` file:

```bash
dart {skill_dir}/scripts/profile_gpu.dart capture \
  --serial <adb-serial> \
  --package com.example.my_app \
  --duration 5 \
  --output /tmp/impeller_before.pftrace
```

Useful options:

* `--config-out /tmp/config.pbtx`: Save the generated Perfetto textproto config for inspection.
* `--no-gpu-counters`: Disable `gpu.counters` if you only need `gpu.renderstages` and `1.raster` slices.
* `--buffer-kb 131072`: Increase the main ring buffer size for longer or high-frequency captures.
* `--atrace-categories gfx,view,webview,dalvik`: Override default ATrace categories.

## 3. Summarize GPU Render Stages, Raster Frames, and FrameTimeline

Extract per-stage GPU durations (`binning`, `render`, `blit`, `resolve`, `other`), slowest GPU stage slices, Flutter `1.raster` p50/p90/p99/max frame times, Android HWUI `RenderThread` `DrawFrame` durations (for Hybrid Composition and Texture Layer Hybrid Composition platform views), SurfaceFlinger `FrameTimeline` app vs. SurfaceFlinger jank counts (for HCPP and display pacing), and GPU counter averages including per-app `GPU Memory (app)` when `--package` is set:

```bash
dart {skill_dir}/scripts/profile_gpu.dart summarize /tmp/impeller_before.pftrace \
  --package com.example.my_app \
  --json-out /tmp/before_summary.json
```

## 4. Diff Before and After an Engine Change

Compare two `.pftrace` files or two precomputed `summarize` JSON files to surface frame-time and GPU render-stage regressions:

```bash
dart {skill_dir}/scripts/profile_gpu.dart diff \
  /tmp/impeller_before.pftrace /tmp/impeller_after.pftrace \
  --package com.example.my_app \
  --json-out /tmp/gpu_diff.json
```

## 5. Verification, Cleanup, and Schema Reference

* **Run pure-Dart unit tests**:
  ```bash
  dart {skill_dir}/scripts/profile_gpu_test.dart
  ```
* **Verify populated GPU render stages**: Confirm `gpu_render_stages.total_stage_count > 0` in the summary output. If it is `0`, verify the workload is actively rendering frames during the capture window and that the device GPU driver exposes the `gpu.renderstages` Perfetto producer.
* **Clean up temporary traces**: Remove `/tmp/*.pftrace` and temporary summary JSON files once analysis is complete.
* **Canonical schema reference**: See [references/schema.md](references/schema.md) for the full `schema_version: 1` JSON specification.
