<p align="center">
  <img src="https://raw.githubusercontent.com/dart-lang/site-shared/master/src/_assets/image/flutter/icon/64.png" alt="Banner" width="100">
  <br>
  <a href="https://dart.dev"><img src="https://img.shields.io/badge/Language-Dart-0175C2.svg" alt="Dart"></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Framework-Flutter-02569B.svg" alt="Flutter"></a>
  <a href="https://agentskills.io"><img src="https://img.shields.io/badge/Compliance-Standard%20Agent%20Skills-brightgreen.svg" alt="Standard Agent Skills"></a>
</p>

# andywolff_skills

This is my personal repository for specialized **Agent Skills**. These skills provide procedural, actionable instructions to AI assistants for specific domains or tasks.

## Skills Inventory

| Skill | Description | Key Features |
| --- | --- | --- |
| **[author-flutter-pr](.agents/skills/author-flutter-pr/SKILL.md)** | Structured workflow for authoring, testing, simplifying, self-reviewing, and opening draft pull requests in `flutter/*` repositories. | Framing checks, negative verification, multi-model self-review, draft PR hygiene |
| **[author-flutter-rfc](.agents/skills/author-flutter-rfc/SKILL.md)** | Structured workflow for drafting, refining, diagramming, and cold-read verifying Flutter RFCs and RFC-shaped PR descriptions. | RFC structure, Mermaid diagrams, terminology checks, cold-read review |
| **[debug-impeller-frames](.agents/skills/debug-impeller-frames/SKILL.md)** ([setup](.agents/skills/debug-impeller-frames/README.md)) | Captures, inspects, dumps, and diffs Flutter Impeller GPU frames using a backend-agnostic Dart CLI and normalized frame model. | Headless Linux Vulkan, Android ADB, and macOS Metal (`.gputrace`) capture, pass PNG dumps, cross-frame diffing |
| **[diagnose-android-device](.agents/skills/diagnose-android-device/SKILL.md)** | Checks the connected Android device model, GPU rendering driver, and graphics version compatibility. | ADB diagnostics, GPU driver inspection, Vulkan and GLES capability checks |
| **[download-goldens](.agents/skills/download-goldens/SKILL.md)** | Downloads master-approved golden files for `android_hardware_smoke_test` directly from Skia Gold's public REST APIs. | Skia Gold API fetch, baseline golden sync |
| **[flutter-disk-cleanup](.agents/skills/flutter-disk-cleanup/SKILL.md)** | Audits and cleans up Flutter engine builds, framework integration test builds, snapshot variants, and developer caches across worktrees. | Disk audit, build artifact cleanup, cache pruning |
| **[flutter-engine-build](.agents/skills/flutter-engine-build/SKILL.md)** ([setup](.agents/skills/flutter-engine-build/README.md)) | Wraps Flutter engine builds (`et build`, `ninja`) and `gclient sync` across parallel worktrees with a 40 GB disk-space floor. | Two-tier LRU eviction, session leases, automatic rehydration |
| **[git-worktree-management](.agents/skills/git-worktree-management/SKILL.md)** | Creates, inspects, isolates, and safely removes Git worktrees across parallel branches and parent springboard directories. | Worktree creation, merge-status checks, active-session safety guards |
| **[ktlint-runner](.agents/skills/ktlint-runner/SKILL.md)** | Runs Kotlin code style analysis and formatting (`ktlint`) with automatic version resolution and setup. | Kotlin style analysis, auto-formatting, version setup |
| **[led-staging-run](.agents/skills/led-staging-run/SKILL.md)** | Triggers and monitors LUCI Swarming staging test runs for Flutter PR shards via `depot_tools` `led` and `bb collect`. | Staging shard runs, Android emulator contexts, prebuilt engine artifacts |
| **[manage-android-impeller-backend](.agents/skills/manage-android-impeller-backend/SKILL.md)** | Detects, configures, and restores Android Impeller graphics rendering backend settings on test devices. | Vulkan and OpenGL ES toggling, state restoration |
| **[manage-local-engine-variants](.agents/skills/manage-local-engine-variants/SKILL.md)** | Builds, snapshots, organizes, and runs Flutter apps across multiple local engine build variants without slow recompilation. | Engine variant snapshots, fast switching |
| **[manage-personal-skills](.agents/skills/manage-personal-skills/SKILL.md)** | Scaffolds new personal agent skills, registers curated skills in global `skills.json` alongside standing rules, or symlinks skills per worktree. | Skill scaffolding, global `skills.json` registration, rule symlinks |
| **[measure-process-footprint](.agents/skills/measure-process-footprint/SKILL.md)** | Captures, samples, and compares live native and VM memory footprints for Flutter apps across macOS, iOS Simulator, and Android. | `phys_footprint` and dirty memory sampling, before/after comparison |
| **[pixel-diff-images](.agents/skills/pixel-diff-images/SKILL.md)** | Compares two image files, crops regions of interest, calculates channel deltas, and generates visual difference heatmaps. | ROI cropping, channel deltas, diff heatmaps |
| **[profile-impeller-gpu](.agents/skills/profile-impeller-gpu/SKILL.md)** ([setup](.agents/skills/profile-impeller-gpu/README.md)) | Captures, summarizes, and diffs GPU timing traces for Flutter Impeller workloads across Android/Linux (Perfetto) and macOS/iOS (`xcrun xctrace` Metal System Trace) using pure Dart. | GPU render stages, `1.raster` and `RenderThread` timing, display pacing/FrameTimeline jank, trace diffing |
| **[pull-dashboard-logs](.agents/skills/pull-dashboard-logs/SKILL.md)** | Inspects, pulls, and diagnoses failing presubmit checks and dashboard logs for a Flutter PR or commit. | Presubmit log fetching, failure triage |
| **[query-luci-build-history](.agents/skills/query-luci-build-history/SKILL.md)** | Queries LUCI build history and checks builder stability using the Buildbucket CLI (`bb`). | Builder history queries, flake rate inspection |
| **[run-android-instrumented-tests-local-engine](.agents/skills/run-android-instrumented-tests-local-engine/SKILL.md)** | Compiles and runs Android Gradle instrumented tests against a local Flutter Engine build on a connected device or emulator. | Local engine Maven artifacts, Gradle JDK setup, `connectedDebugAndroidTest` |
| **[run-flutter-driver-test](.agents/skills/run-flutter-driver-test/SKILL.md)** | Runs host-driven Flutter Driver integration tests with dynamic backend configuration, target paths, and baseline management. | Driver test execution, backend switching, baselines |
| **[validate-engine-pr](.agents/skills/validate-engine-pr/SKILL.md)** | Checks out, builds, lints, and runs C++ and Dart Flutter Engine tests locally on macOS and headless Linux. | Metal, GLES, and Vulkan SwiftShader testing, `et format` and `et lint` |
