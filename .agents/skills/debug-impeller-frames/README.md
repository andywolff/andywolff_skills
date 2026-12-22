# Debug Impeller GPU Frames Setup Guide

This skill provides a zero-dependency pure-Dart CLI (`scripts/frame_debug.dart`) for capturing, inspecting, dumping, and diffing Flutter Impeller GPU frames across headless Linux SwiftShader Vulkan, connected Android devices over ADB, and macOS Metal.

## Prerequisites

- Dart SDK 3.5 or newer (`dart` on `PATH`, no `dart pub get` required)
- One or more capture backends depending on your platform:
  - **macOS Metal:** Xcode Command Line Tools providing `gpucapture` and `gpudebug` (no Python or RenderDoc required)
  - **Linux SwiftShader Vulkan:** Python 3, `xvfb-run`, and RenderDoc Python bindings (`renderdoc.so` and `librenderdoc.so`)
  - **Android over ADB:** `adb`, RenderDoc Python bindings, and the RenderDoc Android APK (`org.renderdoc.renderdoccmd.arm64.apk`)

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

No extra installation is needed beyond Xcode. Verify tool availability:

```sh
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart check --backend metal
```

See [references/macos_metal.md](references/macos_metal.md) for `.gputrace` capture examples and Metal-specific notes.

### Linux SwiftShader Vulkan and Android (RenderDoc Python)

`frame_debug.dart` looks for RenderDoc's Python module (`renderdoc.so`) and shared library (`librenderdoc.so`) in `${RENDERDOC_PYTHON_DIR:-$HOME/.renderdoc_python}` and automatically wraps headless calls in `xvfb-run -a` when `DISPLAY` is unset.

1. Place your RenderDoc Python build artifacts (`renderdoc.so` and `librenderdoc.so`) in `~/.renderdoc_python/` (or point `RENDERDOC_PYTHON_DIR` to your build directory). When `librenderdoc.so` sits alongside `renderdoc.so`, the bridge injects a temporary Vulkan implicit layer manifest automatically, so no global Vulkan layer registration is required.
2. For Android device captures, place `org.renderdoc.renderdoccmd.arm64.apk` under `~/.renderdoc_python/plugins/android/` (or pass `--apk /path/to/apk` at capture time). See [references/android.md](references/android.md) for manifest pinning and remote replay troubleshooting.
3. For Linux `impeller_unittests`, build with `--gn-args="--use-glfw-swiftshader"` so `vk_swiftshader_icd.json` is generated in `engine/src/out/host_debug_unopt`.
4. Verify your environment:

```sh
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug.dart check
```

## 3. Optional: Stateful RenderDoc MCP Server

For interactive Linux or Android `.rdc` triage without paying cold replay startup costs on every query, you can wire `scripts/mcp_server.dart` as a local stdio MCP server. See [references/mcp.md](references/mcp.md) for the `mcp_config.json` snippet and tool list.

## 4. Verification

Run static analysis and the pure-Dart unit test suites:

```sh
dart --suppress-analytics analyze /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/frame_debug_test.dart
dart /path/to/andywolff_skills/.agents/skills/debug-impeller-frames/scripts/mcp_server_test.dart
```
