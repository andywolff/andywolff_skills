# Debug Impeller GPU Frames Setup Guide

This skill provides a zero-dependency pure-Dart CLI (`scripts/frame_debug.dart`) for capturing, inspecting, dumping, and diffing Flutter Impeller GPU frames across headless Linux SwiftShader Vulkan, connected Android devices over ADB, and macOS Metal.

## Prerequisites

- Dart SDK 3.5 or newer (`dart` on `PATH`, no `dart pub get` required)
- One or more capture backends depending on your platform:
  - **macOS Metal:** Full Xcode and Xcode Command Line Tools providing `gpucapture` and `gpudebug` (no Python or RenderDoc required)
  - **Linux SwiftShader Vulkan:** Python 3, `xvfb-run`, and RenderDoc Python bindings (`renderdoc.so` and `librenderdoc.so`)
  - **Android over ADB:** `adb`, RenderDoc Python bindings, and the RenderDoc Android APK (`org.renderdoc.renderdoccmd.arm64.apk` or `arm32`)

## 1. Install and Register the Skill

1. Clone this repository anywhere on your machine:

```sh
git clone https://github.com/andywolff/andywolff_skills.git /path/to/andywolff_skills
```

2. Register `debug-impeller-frames` (and optionally `pixel-diff-images` for PNG heatmap diffs) in your global agent `skills.json` (for example `~/.gemini/config/skills.json`) using `include_only`:

```json
{
  "entries": [
    {
      "path": "/path/to/andywolff_skills/.agents/skills",
      "include_only": [
        "debug-impeller-frames",
        "pixel-diff-images"
      ]
    }
  ]
}
```

## 2. Backend Setup

### macOS Metal (`gpucapture` / `gpudebug`)

No extra installation is needed beyond full Xcode and Xcode Command Line Tools. Verify tool availability:

```sh
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart check --backend metal
```

See [references/macos_metal.md](references/macos_metal.md) for `.gputrace` capture examples and Metal-specific notes.

### Linux SwiftShader Vulkan and Android (RenderDoc Python)

`frame_debug.dart` looks for RenderDoc's Python module (`renderdoc.so`) and shared library (`librenderdoc.so`) in `${RENDERDOC_PYTHON_DIR:-$HOME/.renderdoc_python}` and automatically wraps headless calls in `xvfb-run -a` when `DISPLAY` is unset.

1. **Install RenderDoc Python bindings:** Official RenderDoc binary tarballs and most distro packages do not ship `renderdoc.so`. Build RenderDoc from source with Python bindings enabled (`-DENABLE_PYRENDERDOC=ON`, matching your host `python3` minor version) and copy the resulting `renderdoc.so` and `librenderdoc.so` into `~/.renderdoc_python/` (or point `RENDERDOC_PYTHON_DIR` to the build directory). When `librenderdoc.so` sits alongside `renderdoc.so`, the bridge injects a temporary Vulkan implicit layer manifest automatically, so no global Vulkan layer registration is required.
2. **Android APK (optional):** Extract `org.renderdoc.renderdoccmd.arm64.apk` (or `arm32` for `armeabi-v7a`) from an official RenderDoc release tarball (`share/renderdoc/plugins/android/`) and place it under `~/.renderdoc_python/plugins/android/`. You can also pass `--apk /path/to/apk` to `capture-android` (note that `--android-serial` remote replay commands look in `~/.renderdoc_python/plugins/android/` automatically and do not accept `--apk`). See [references/android.md](references/android.md) for manifest pinning and remote replay troubleshooting.
3. **Linux SwiftShader Vulkan builds:** Compile `impeller_unittests` with SwiftShader enabled so `vk_swiftshader_icd.json` is generated in `engine/src/out/host_debug_unopt`:

```sh
et build -c host_debug_unopt --gn-args="--use-glfw-swiftshader" //flutter/impeller:impeller_unittests
```

4. **Verify your environment:** Run `check` and inspect the JSON output to confirm `librenderdoc` (plus `xvfb_run` on headless Linux or `adb` on Android) are non-null, since `check` exits `0` whenever `renderdoc.so` imports cleanly:

```sh
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart check
```

## 3. Optional: Stateful RenderDoc MCP Server

For interactive Linux or Android `.rdc` triage without paying cold replay startup costs on every query, you can wire `scripts/mcp_server.dart` as a local stdio MCP server. See [references/mcp.md](references/mcp.md) for the `mcp_config.json` snippet and tool list.

## 4. HTML Visual Reports

Generate offline HTML visual reports directly via `--html-out <file.html>` on `overview`, `dump`, `diff`, or `pixel-history`, or render from saved JSON and PNG artifacts with `report` (embeds PNGs as base64 data URIs by default; pass `--link-images` to link file paths instead):

```sh
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart report /tmp/overview.json --dump-dir /tmp/pass_pngs --html-out /tmp/overview.html
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart report /tmp/frame_diff.json --baseline-dump /tmp/before_pngs --candidate-dump /tmp/after_pngs --html-out /tmp/diff.html
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart report /tmp/pixel_history.json --image /tmp/final.png --html-out /tmp/pixel_history.html
```

## 5. Verification

Run static analysis and the pure-Dart unit test suites:

```sh
dart --suppress-analytics analyze /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug_test.dart
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/mcp_server_test.dart
```
