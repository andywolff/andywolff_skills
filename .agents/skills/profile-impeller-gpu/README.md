# Profile Impeller GPU Timing Setup Guide

This skill provides a zero-dependency pure-Dart CLI (`scripts/profile_gpu.dart`) for capturing, summarizing, and diffing Flutter Impeller GPU timing traces across Android and Linux (Perfetto `.pftrace`) and macOS and iOS (`xcrun xctrace` Metal System Trace `.trace`).

## Prerequisites

- Dart SDK 3.5 or newer (`dart` on `PATH`, no `dart pub get` required)
- Platform profiling tools:
  - **macOS / iOS:** Xcode Command Line Tools providing `xcrun xctrace` and the `Metal System Trace` template
  - **Android:** `adb` plus Perfetto `trace_processor`
  - **Linux (real Vulkan hardware):** Perfetto `tracebox` (or `perfetto`) and `trace_processor`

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

No extra installation is needed beyond Xcode. Verify `xctrace` and the `Metal System Trace` template:

```sh
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check --platform macos
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check --platform ios
```

### Android and Linux (Perfetto)

`profile_gpu.dart` looks for `trace_processor_shell` / `trace_processor` and `tracebox` / `perfetto` via `TRACE_PROCESSOR_SHELL`, `PERFETTO_BIN`, `PATH`, `~/.local/share/perfetto/`, `~/.local/bin/`, and `~/bin/`.

1. Install the standalone Perfetto binaries if they are not already on `PATH`:

```sh
mkdir -p ~/.local/share/perfetto
curl -fsSL https://get.perfetto.dev/trace_processor -o ~/.local/share/perfetto/trace_processor
curl -fsSL https://get.perfetto.dev/tracebox -o ~/.local/share/perfetto/tracebox
chmod +x ~/.local/share/perfetto/trace_processor ~/.local/share/perfetto/tracebox
```

2. On Android devices supporting `graphics.gpu.profiler.support=true`, enable the GPU render-stage producer before launching your profile or release build:

```sh
adb -s <adb-serial> shell setprop debug.graphics.gpu.profiler.perfetto 1
```

3. Verify your environment:

```sh
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu.dart check --platform linux
```

## 3. Verification

Run static analysis and the pure-Dart unit test suite:

```sh
dart --suppress-analytics analyze /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/
dart /path/to/andywolff_skills/.agents/skills/profile-impeller-gpu/scripts/profile_gpu_test.dart
```
