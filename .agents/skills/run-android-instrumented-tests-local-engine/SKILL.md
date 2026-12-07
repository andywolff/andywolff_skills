---
name: run-android-instrumented-tests-local-engine
description: >-
  Compiles and runs Android Gradle instrumented tests against a local Flutter
  Engine build on a connected Android device or emulator. Use when building
  assembleDebugAndroidTest or running connectedDebugAndroidTest with local
  engine Maven artifacts or resolving Gradle JDK version errors. Don't use for
  host C++ or Dart engine unit tests (use validate-engine-pr) or Flutter Driver
  tests (use run-flutter-driver-test).
---

# Run Android Instrumented Tests with Local Engine

Compile, resolve, and execute Android instrumented tests (such as `android_hardware_smoke_test`) against a local Flutter Engine build on a connected Android device or emulator. Because invoking `./gradlew` directly bypasses the `flutter` CLI, you must wire the local engine Maven repository and ABI arguments explicitly.

## Prerequisites

1. A compiled Android local engine matching the device architecture (for example, `android_debug_unopt_arm64` for `arm64-v8a`), built via `flutter-engine-build` (`et build -c android_debug_unopt_arm64`).
2. A connected Android device or emulator matching that architecture.

## 1. Set Up Local Maven Repository Layout

Gradle resolves engine dependencies dynamically, so populate a local Maven directory (such as `local_maven_repo/`) containing the engine's `.jar`, `.pom`, and `maven-metadata.xml` matching the engine version (`1.0.0-{sha}`).

Add the directory to local `.gitignore` if needed so compiled binaries stay untracked:

```bash
echo "/local_maven_repo/" >> android/.gitignore
```

## 2. Run Gradle Test Runner with Local Engine Arguments

Execute `./gradlew` from the target project's `android/` subdirectory, passing the local Maven repository, engine output paths, and exact target ABI:

```bash
./gradlew :app:connectedDebugAndroidTest \
  -Plocal-engine-repo={local_maven_repo_abs_path} \
  -Plocal-engine-out={android_engine_out_path} \
  -Plocal-engine-host-out={host_engine_out_path} \
  -Plocal-engine-build-mode=debug \
  -Ptarget-platform=android-arm64
```

> [!IMPORTANT]
> **ABI restriction:** Specify `-Ptarget-platform=android-arm64` (matching your local engine build). Without it, Gradle tries to resolve engine artifacts for other ABIs (such as `armeabi-v7a` or `x86_64`) that are absent from the local Maven repository.

> [!NOTE]
> **Gradle JDK compatibility:** If `./gradlew` fails during Groovy compilation due to an unsupported system default JDK version, set `JAVA_HOME` explicitly to a Gradle-supported JDK (such as Android Studio's bundled JBR) before invoking `./gradlew`.

## 3. Fast Local Iterations (Offline Mode)

Split build and execution to avoid repeated remote Maven resolution:

```bash
# Pre-compile the test APK online once:
./gradlew :app:assembleDebugAndroidTest \
  -Plocal-engine-repo={local_maven_repo_abs_path} \
  -Plocal-engine-out={android_engine_out_path} \
  -Plocal-engine-host-out={host_engine_out_path} \
  -Plocal-engine-build-mode=debug \
  -Ptarget-platform=android-arm64

# Re-run tests offline:
./gradlew :app:connectedDebugAndroidTest --offline \
  -Plocal-engine-repo={local_maven_repo_abs_path} \
  -Plocal-engine-out={android_engine_out_path} \
  -Plocal-engine-host-out={host_engine_out_path} \
  -Plocal-engine-build-mode=debug \
  -Ptarget-platform=android-arm64
```
