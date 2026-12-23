# Profile Impeller GPU Timing Setup Guide

This skill provides a zero-dependency pure-Dart CLI (`scripts/profile_gpu.dart`) for capturing, summarizing, and diffing Flutter Impeller GPU timing traces across Android and Linux (Perfetto `.pftrace`) and macOS and iOS (`xcrun xctrace` Metal System Trace `.trace`).

## Prerequisites

- Dart SDK 3.5 or newer (`dart` on `PATH`, no `dart pub get` required)
- Platform profiling tools:
  - **macOS / iOS:** Full `Xcode.app` installed and selected with `xcode-select -s /Applications/Xcode.app/Contents/Developer` (standalone Xcode Command Line Tools do not include `xctrace` or the `Metal System Trace` template)
  - **Android:** `adb`, `python3` (if using the `get.perfetto.dev` launcher script below), and Perfetto `trace_processor`
  - **Linux (real Vulkan hardware):** `python3` (if using the `get.perfetto.dev` launcher scripts), Perfetto `tracebox` (or `perfetto`) and `trace_processor`, plus a GPU driver Perfetto producer (such as Mesa `pps-producer`) and a `/dev/dri/renderD*` device node. Headless SwiftShader software Vulkan does not emit hardware `gpu.renderstages`.

## 1. Install and Register the Skill

1. Clone this repository anywhere on your machine:

```sh
git clone https://github.com/andywolff/andywolff_skills.git /path/to/andywolff_skills
```

2. Register `profile-impeller-gpu` in your global agent `skills.json` (for example `~/.gemini/config/skills.json`) using `include_only`:

```json
{
  "entries": [
    {
      "path": "/path/to/andywolff_skills/.agents/skills",
      "include_only": [
        "profile-impeller-gpu"
      ]
    }
  ]
}
```

## 2. Platform Setup

### macOS and iOS (`xcrun xctrace`)

Ensure full Xcode is active via `xcode-select`, then verify `xctrace` and the `Metal System Trace` template:

```sh
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check --platform macos
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check --platform ios
```

### Android and Linux (Perfetto)

`profile_gpu.dart` looks for `trace_processor_shell` / `trace_processor` and `tracebox` / `perfetto` via `TRACE_PROCESSOR_SHELL`, `PERFETTO_BIN`, `PATH`, `~/.local/share/perfetto/`, `~/.local/bin/`, and `~/bin/` (or explicit `--trace-processor` / `--perfetto-bin` flags).

1. Install the `get.perfetto.dev` launcher scripts if Perfetto tools are not already on `PATH` (these are Python 3 wrappers that download the native Perfetto binaries on first run and require network access on that first invocation):

```sh
mkdir -p ~/.local/share/perfetto
curl -fsSL https://get.perfetto.dev/trace_processor -o ~/.local/share/perfetto/trace_processor
curl -fsSL https://get.perfetto.dev/tracebox -o ~/.local/share/perfetto/tracebox
chmod +x ~/.local/share/perfetto/trace_processor ~/.local/share/perfetto/tracebox
```

2. Verify your environment for the target platform (on Android, `check` also reports `gpu_profiler_support` and `gpu_profiler_perfetto` for each connected device):

```sh
# Android (requires adb):
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check

# Linux local host:
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check --platform linux
```

3. On Android devices where `check` reports `gpu_profiler_support: true`, enable the GPU render-stage producer before launching your profile or release build:

```sh
adb -s <adb-serial> shell setprop debug.graphics.gpu.profiler.perfetto 1
```

## 3. HTML Visual Reports

Generate offline, single-file HTML/SVG visual reports from `summarize` or `diff` by passing `--html-out <file.html>`, or render from a saved `schema_version: 1` JSON file with `report`:

```sh
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart report /tmp/before_summary.json --html-out /tmp/before_summary.html
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart diff /tmp/before_summary.json /tmp/after_summary.json --html-out /tmp/gpu_diff.html
```

## 4. Verification

Run static analysis and the pure-Dart unit test suite:

```sh
dart --suppress-analytics analyze /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu_test.dart
```
