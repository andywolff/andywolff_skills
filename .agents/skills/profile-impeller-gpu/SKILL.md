---
name: profile-impeller-gpu
description: >-
  Captures, summarizes, and diffs GPU timing traces for Flutter Impeller
  workloads across Android and Linux (Perfetto) and macOS/iOS (xcrun xctrace
  Metal System Trace) using a zero-dependency pure-Dart CLI. Use when
  diagnosing frame pacing regressions, expensive GPU render stages (binning,
  render, blit, resolve), GPU hardware counter trends, or Flutter 1.raster CPU
  frame durations. Don't use for single-frame RenderDoc or Metal debugger pixel
  or shader inspection (use debug-impeller-frames), pixel diffing PNGs (use
  pixel-diff-images), or memory footprint sampling (use
  measure-process-footprint).
---

# Profile Impeller GPU Timing (Perfetto & Metal System Trace)

Capture GPU traces on Android or Linux (via Perfetto `.pftrace`) or macOS and iOS (via `xcrun xctrace` "Metal System Trace" `.trace`), normalize them into a canonical `schema_version: 1` JSON timing summary, and diff two traces before and after an engine change.

In the commands below, `{skill_dir}` refers to the directory containing this `SKILL.md`.

## 1. Prerequisites and Environment Check

Verify `adb` (Android), `tracebox` or `perfetto` (Linux), `trace_processor_shell` (Perfetto), or `xcrun xctrace` and the `Metal System Trace` template (macOS/iOS):

```bash
# Android (default):
dart {skill_dir}/scripts/profile_gpu.dart check

# Linux local host:
dart {skill_dir}/scripts/profile_gpu.dart check --platform linux

# macOS host (Metal System Trace):
dart {skill_dir}/scripts/profile_gpu.dart check --platform macos

# iOS device / simulator (Metal System Trace):
dart {skill_dir}/scripts/profile_gpu.dart check --platform ios
```

`profile_gpu.dart` searches `TRACE_PROCESSOR_SHELL` / `PERFETTO_BIN`, `PATH`, `~/.local/share/perfetto/`, `~/.local/bin/`, and `~/bin/` (plus `%USERPROFILE%\.local\share\perfetto\prebuilts\` on Windows for offline `summarize`/`diff`) for `trace_processor_shell` / `trace_processor` and `tracebox` / `perfetto`. If missing on Linux or macOS, download the standalone Perfetto binaries:

```bash
mkdir -p ~/.local/share/perfetto
curl -fsSL https://get.perfetto.dev/trace_processor -o ~/.local/share/perfetto/trace_processor
curl -fsSL https://get.perfetto.dev/tracebox -o ~/.local/share/perfetto/tracebox
chmod +x ~/.local/share/perfetto/trace_processor ~/.local/share/perfetto/tracebox
```

## 2. Capture a GPU Trace (Android, Linux, macOS, or iOS)

Always use **profile** or **release** builds (never debug builds) when measuring GPU or raster timing regressions, and watch `gpufreq` in `gpu_counters` when diffing two runs so DVFS or thermal throttling is not mistaken for an engine regression.

### macOS & iOS (`xcrun xctrace` Metal System Trace)

Record a `.trace` bundle using Apple's `Metal System Trace` template. Target a running Flutter Impeller app with `--attach <pid-or-name>`, launch one with `--launch <app>`, or omit both to record `--all-processes`:

```bash
# macOS (attach to running app by name or PID):
dart {skill_dir}/scripts/profile_gpu.dart capture \
  --platform macos \
  --attach my_flutter_app \
  --duration 5 \
  --output /tmp/impeller_macos_before.trace

# iOS (connected physical device or simulator):
dart {skill_dir}/scripts/profile_gpu.dart capture \
  --platform ios \
  --device <udid-or-name> \
  --attach Runner \
  --duration 5 \
  --output /tmp/impeller_ios_before.trace
```

Useful Apple `xctrace` options:

* `--attach <pid-or-name>` (or `--process <name>`): Attach to a running process.
* `--launch <app-path> [-- <args...>]`: Launch an app/binary under Instruments.
* `--workdir <dir>`: Set the working directory for `xcrun xctrace record --launch` (useful for binaries linking relative `./libEGL.dylib` or `./libGLESv2.dylib` in `engine/src/out/<config>`); relative `--launch` paths are resolved against the caller's working directory first.
* `--device <udid-or-name>`: Target a specific connected iOS device or simulator.
* `--template <name>`: Override the default `"Metal System Trace"` template.

### Android Device over ADB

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

### Linux Local Host

On Linux hosts with real Vulkan hardware (Mesa `pps-producer` or vendor Perfetto producers), capture a local trace with `tracebox` (pass `--ftrace` if `/sys/kernel/tracing` is readable by your user):

```bash
dart {skill_dir}/scripts/profile_gpu.dart capture \
  --platform linux \
  --process my_flutter_app \
  --duration 5 \
  --output /tmp/impeller_linux_before.pftrace
```

Note that headless Linux SwiftShader uses CPU software rasterization and does not emit hardware `gpu.renderstages`.

Useful options:

* `--config-out /tmp/config.pbtx`: Save the generated Perfetto textproto config for inspection.
* `--no-gpu-counters`: Disable `gpu.counters` if you only need `gpu.renderstages` and `1.raster` slices.
* `--buffer-kb 131072`: Increase the main ring buffer size for longer or high-frequency captures.
* `--atrace-categories gfx,view,webview,dalvik`: Override default ATrace categories.

## 3. Summarize GPU Render Stages, Raster Frames, and FrameTimeline

`summarize` auto-detects `.trace` bundles (exported via `xcrun xctrace export`) vs. `.pftrace` files (queried via Perfetto Trace Processor SQL) and emits the same `schema_version: 1` JSON format:

```bash
# Perfetto (.pftrace):
dart {skill_dir}/scripts/profile_gpu.dart summarize /tmp/impeller_before.pftrace \
  --package com.example.my_app \
  --json-out /tmp/before_summary.json

# Apple Metal System Trace (.trace):
dart {skill_dir}/scripts/profile_gpu.dart summarize /tmp/impeller_macos_before.trace \
  --process my_flutter_app \
  --json-out /tmp/before_summary.json
```

## 4. Diff Before and After an Engine Change

Compare any two `.trace` bundles, `.pftrace` files, or precomputed `summarize` JSON files to surface frame-time and GPU render-stage regressions:

```bash
dart {skill_dir}/scripts/profile_gpu.dart diff \
  /tmp/impeller_before.trace /tmp/impeller_after.trace \
  --process my_flutter_app \
  --json-out /tmp/gpu_diff.json \
  --html-out /tmp/gpu_diff.html
```

## 5. Self-Contained HTML Visual Reports

Pass `--html-out <file.html>` directly to `summarize` or `diff`, or render an offline HTML report later from any saved `schema_version: 1` summary or diff JSON file with `report`:

```bash
dart {skill_dir}/scripts/profile_gpu.dart report /tmp/before_summary.json \
  --html-out /tmp/before_summary.html

dart {skill_dir}/scripts/profile_gpu.dart report /tmp/gpu_diff.json \
  --html-out /tmp/gpu_diff.html
```

Generated reports use inline SVG and CSS with zero external dependencies so they open offline in any browser and screenshot cleanly for PRs or issues. Summary reports chart `1.raster` percentiles and GPU stages against 60 Hz (`16.67 ms`) and 120 Hz (`8.33 ms`) budgets alongside stacked per-submission breakdowns and FrameTimeline jank. Diff reports render before/after delta bars and a prominent DVFS / `gpufreq` stability badge when GPU clock speeds shifted between runs.

## 6. Verification, Cleanup, and Schema Reference

* **Run pure-Dart unit tests**:
  ```bash
  dart {skill_dir}/scripts/profile_gpu_test.dart
  ```
* **Verify populated GPU render stages**: Confirm `gpu_render_stages.total_stage_count > 0` in the summary output. If it is `0`, verify the workload is actively rendering frames during the capture window and (on Android/Linux) that the device GPU driver exposes the `gpu.renderstages` Perfetto producer.
* **Clean up temporary traces**: Remove `/tmp/*.pftrace`, `/tmp/*.trace`, and temporary summary JSON files once analysis is complete.
* **Canonical schema reference**: See [references/schema.md](references/schema.md) for the full `schema_version: 1` JSON specification.
