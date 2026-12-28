---
name: debug-impeller-frames
description: >-
  Captures, inspects, and diffs Flutter Impeller GPU frames using a
  backend-agnostic Dart CLI and normalized frame model across headless Linux
  SwiftShader Vulkan, connected Android devices over ADB, and macOS Metal
  (`.gputrace` via `gpudebug`/`gpucapture`). Use when diagnosing single-frame
  Impeller rendering bugs (missing clips, depth/stencil failures, wrong blend
  state, shader uniforms), dumping intermediate render pass textures to PNG, or
  diffing pass counts, draw calls, and GPU buffer/texture allocations across a
  PR or across consecutive frames. Don't use for routine C++ unit test runs
  without frame capture (use validate-engine-pr) or CPU/GPU timing traces (use
  Perfetto).
---

# Debug Impeller GPU Frames

Bridge Flutter Impeller's GPU debug labels with a backend-agnostic Dart CLI (`scripts/frame_debug.dart`) so an agent can capture frames headlessly, inspect render passes, trace pixel history, export intermediate attachments to PNG, and diff frames across PRs or animation sequences.

In the commands below, `{skill_dir}` refers to the directory containing this `SKILL.md`. On headless Linux, `frame_debug.dart` automatically wraps RenderDoc bridge calls in `xvfb-run -a` when `DISPLAY` is unset and prepends `${RENDERDOC_PYTHON_DIR:-$HOME/.renderdoc_python}` to `PYTHONPATH` (or `%RENDERDOC_PYTHON_DIR%` / `%USERPROFILE%\.renderdoc_python` on Windows, where it also registers `renderdoc.dll` directories and locates `python` / `py -3`).

## 1. Prerequisites and Environment Check

Verify RenderDoc Python availability (Linux/Android) or Apple `gpudebug`/`gpucapture` availability (macOS Metal):

```bash
dart {skill_dir}/scripts/frame_debug.dart check
dart {skill_dir}/scripts/frame_debug.dart check --backend metal
```

When `librenderdoc.so` is present alongside `renderdoc.so`, the RenderDoc bridge automatically writes a temporary Vulkan implicit layer manifest and injects `VK_ADD_IMPLICIT_LAYER_PATH` and `ENABLE_VULKAN_RENDERDOC_CAPTURE=1` into the child process so no global Vulkan layer registration is required.

For `impeller_unittests` on headless Linux with SwiftShader Vulkan, compile with `--gn-args="--use-glfw-swiftshader"` so `vk_swiftshader_icd.json` and `vulkan-data/VkLayer_khronos_validation.json` are generated in `engine/src/out/host_debug_unopt` (see `validate-engine-pr` and `flutter-engine-build`).

## 2. Capture Frames Headlessly (Linux, Android, or macOS Metal)

### Linux (`impeller_unittests` SwiftShader Vulkan)

Capture one or more frames from an Impeller playground test. Pass `--enable_playground` in `--args`; the CLI skips initial warmup frames (`--skip-frames 1` by default) and terminates the playground cleanly once capture completes.

```bash
# Single frame for visual bug triage:
dart {skill_dir}/scripts/frame_debug.dart capture \
  --exe engine/src/out/host_debug_unopt/impeller_unittests \
  --args "--gtest_filter=Play/AiksTest.CanRenderClippedBackdropFilterWithSuperellipse/Vulkan --enable_playground" \
  --output-prefix /tmp/impeller_cap \
  --count 1 --skip-frames 1

# Consecutive frames for cross-frame resource growth or temporal glitches:
dart {skill_dir}/scripts/frame_debug.dart capture \
  --exe engine/src/out/host_debug_unopt/impeller_unittests \
  --args "--gtest_filter=Play/AiksTest.MyTest/Vulkan --enable_playground" \
  --output-prefix /tmp/impeller_seq \
  --count 3 --skip-frames 1
```

### Android Device over ADB

Capture a debug-mode Flutter app over ADB and pull the resulting `.rdc` files (see [references/android.md](references/android.md) for manifest pinning, remote replay, and troubleshooting):

```bash
dart {skill_dir}/scripts/frame_debug.dart capture-android \
  --serial <adb-serial> \
  --package com.example.my_app \
  --api vulkan \
  --output-dir /tmp/android_caps \
  --count 1 --skip-frames 1 --delay 4
```

### macOS Metal (`impeller_unittests` via `gpucapture`)

Capture a `.gputrace` bundle on macOS using Apple's `gpucapture` CLI (see [references/macos_metal.md](references/macos_metal.md) for manual capture, device selection, and troubleshooting):

```bash
dart {skill_dir}/scripts/frame_debug.dart capture --backend metal \
  --exe engine/src/out/host_debug_unopt_arm64/impeller_unittests \
  --args "--gtest_filter=Play/AiksTest.CanRenderClippedBackdropFilter/Metal --enable_playground" \
  --output-prefix /tmp/impeller_metal_cap \
  --count 1 --skip-frames 1
```

## 3. Single-Frame Visual Bug Triage

Pass `--icd engine/src/out/host_debug_unopt/vk_swiftshader_icd.json` when replaying Linux SwiftShader Vulkan captures, `--android-serial <adb-serial>` when replaying Android captures directly on the attached device GPU, or pass a `.gputrace` bundle directly on macOS (auto-selects `--backend metal`).

1. **Pass overview**: Emit the canonical Impeller pass tree, draw counts, and live texture/buffer inventory:

   ```bash
   dart {skill_dir}/scripts/frame_debug.dart overview /tmp/impeller_cap_frame1.rdc \
     --icd engine/src/out/host_debug_unopt/vk_swiftshader_icd.json \
     --json-out /tmp/overview.json
   ```

2. **Dump intermediate attachments**: Export color attachments to PNG so you can visually isolate which pass first diverges (use `--eids` for faster targeted dumps on software SwiftShader):

   ```bash
   dart {skill_dir}/scripts/frame_debug.dart dump /tmp/impeller_cap_frame1.rdc \
     --icd engine/src/out/host_debug_unopt/vk_swiftshader_icd.json \
     --all-passes --out-dir /tmp/pass_pngs
   ```

3. **Pixel history**: Trace every draw call touching a broken pixel `(x, y)` to see whether a clip, depth test, stencil test, scissor rect, or blend op rejected or overwrote it:

   ```bash
   dart {skill_dir}/scripts/frame_debug.dart pixel-history /tmp/impeller_cap_frame1.rdc \
     --icd engine/src/out/host_debug_unopt/vk_swiftshader_icd.json \
     --x 45 --y 90
   ```

4. **Inspect offending draw call**: Query viewport, scissor, depth/stencil state, color blend equations, constant buffer uniforms, and optional shader disassembly at the target Event ID:

   ```bash
   dart {skill_dir}/scripts/frame_debug.dart inspect /tmp/impeller_cap_frame1.rdc \
     --icd engine/src/out/host_debug_unopt/vk_swiftshader_icd.json \
     --eid 124 --disasm
   ```

## 4. Cross-Frame and Before/After PR Diffing

Compare any two captures (`.rdc` files or `.gputrace` bundles) or previously saved `overview.json` files to detect changes in render pass count, draw calls per Impeller pass label, texture memory, or buffer allocations:

```bash
dart {skill_dir}/scripts/frame_debug.dart diff \
  /tmp/before_frame1.rdc /tmp/after_frame1.rdc \
  --icd engine/src/out/host_debug_unopt/vk_swiftshader_icd.json \
  --json-out /tmp/frame_diff.json
```

Pair dumped pass PNGs with the [pixel-diff-images](../pixel-diff-images/SKILL.md) skill (`dart {skill_dir}/../pixel-diff-images/scripts/diff_images.dart`) to compute exact channel deltas and visual diff heatmaps for specific regions of interest.

## 5. Self-Contained HTML Visual Reports

Pass `--html-out <file.html>` to `overview`, `dump`, `diff`, or `pixel-history`, or render an offline report from saved `schema_version: 1` JSON and PNG artifacts with `report`. PNG attachments are embedded as base64 data URIs by default so reports stay portable as a single file (pass `--link-images` to reference external file paths instead).

```bash
# Pass filmstrip over checkerboard transparency with click-to-zoom:
dart {skill_dir}/scripts/frame_debug.dart report /tmp/overview.json \
  --dump-dir /tmp/pass_pngs \
  --html-out /tmp/overview_report.html

# Side-by-side / split-slider pass diff with optional pixel-diff-images heatmaps:
dart {skill_dir}/scripts/frame_debug.dart report /tmp/frame_diff.json \
  --baseline-dump /tmp/before_pngs \
  --candidate-dump /tmp/after_pngs \
  --heatmap-dir /tmp/heatmaps \
  --html-out /tmp/diff_report.html

# Pixel-history crosshair overlay on a target attachment PNG:
dart {skill_dir}/scripts/frame_debug.dart report /tmp/pixel_history.json \
  --image /tmp/pass_pngs/final_eid_88.png \
  --html-out /tmp/pixel_history.html
```

## 6. Verification, Cleanup, and Schema Reference

* **Verify non-empty captures**: A real Impeller frame capture is typically tens to hundreds of kilobytes; a ~1.5 KB `.rdc` file indicates an empty warmup frame (increase `--skip-frames`).
* **Run pure-Dart unit tests** (diff engine and Metal adapter parsers):
  ```bash
  dart {skill_dir}/scripts/frame_debug_test.dart
  ```
* **Clean up temporary captures**: Remove `/tmp/*.rdc`, `/tmp/*.gputrace`, and exported PNG directories after triage so large captures do not accumulate on disk.
* **macOS Metal (`gpudebug`/`gpucapture`) guide**: See [references/macos_metal.md](references/macos_metal.md) for `.gputrace` capture, Metal-specific behavior (such as `pixel-history` alternatives and memoryless MSAA attachments), and troubleshooting.
* **Canonical schema and adapter contract**: See [references/schema.md](references/schema.md) for the `schema_version: 1` JSON specification and adapter interface.
* **Stateful MCP server for interactive triage (RenderDoc `.rdc` only)**: See [references/mcp.md](references/mcp.md) to run `scripts/mcp_server.dart` as a local stdio MCP server that keeps a warm replay session open across queries.
