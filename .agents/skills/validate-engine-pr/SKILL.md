---
name: validate-engine-pr
description: >-
  Use this skill to check out, compile, and validate Flutter Engine PRs
  and C++/Dart engine tests locally on macOS/Linux across Metal and OpenGLES backends.
---

# Flutter Engine Autonomous PR & Test Validation Guide

When validating a Flutter Engine PR or running local C++/Dart engine tests,
you must navigate specific mono-repo build dependencies, graphics backend
translation layers (ANGLE), and headless execution flags. 

Follow this definitive, chronological protocol to ensure completely hermetic, non-skipped test execution.

---

## Step 1: Upstream Checkout & Dependency Sync
Always check out the PR explicitly targeting the official upstream repository (`flutter/flutter`) to prevent fork remote mismatches. Immediately fetch dependencies to update `DEPS` and toolchains.

```bash
# 1. Check out the PR branch:
gh pr checkout <PR_NUMBER> -R flutter/flutter

# 2. Sync dependencies using the modern Engine Tool (et):
et fetch
# (Classic GN fallback: gclient sync -D)
```

> [!CAUTION]
> **Authentication Errors (`gcert` / CIPD):**
> If `et fetch` or `gclient sync` fails with an authentication error (e.g., requesting `gcert`, SSO, or Google internal credentials), **STOP IMMEDIATELY**.
> * Prompt the user to authenticate (`gcert`).
> * **NEVER** switch to another branch, worktree, or pre-existing build to bypass missing authentication.

> [!IMPORTANT]
> If shader compilation fails on macOS with `cannot execute tool 'metal' due to missing Metal Toolchain`, proactively run `xcodebuild -downloadComponent MetalToolchain` to install the required command-line Metal compiler.

---

## Step 2: CI Shard Check & Staging Runs (User Confirmation Required)
If the PR modifies `.ci.yaml` (framework) or `engine/src/flutter/.ci.yaml` (engine), it is likely adding or modifying a CI shard.
Since staging runs can be slow and expensive, **do not trigger a staging run automatically**. Instead, analyze the changes, present them to the user, and ask for explicit confirmation before using the `led-staging-run` skill to launch a staging run on LUCI.

---

## Step 3: GN Build Preparation
Generate Ninja build files for the host architecture. On Apple Silicon Macs (`arm64`), explicitly request unoptimized builds and include software/ANGLE OpenGL ES translation layers.

```bash
python3 flutter/tools/gn --unoptimized --mac-cpu=arm64 --use-glfw-swiftshader
```

> [!NOTE]
> **Build Directories and Working Directory Context:**
> Build artifacts and output files reside under `engine/src/out/` when running commands from the repository root (e.g. `flutter` package root).
> * Root directory references: `engine/src/out/host_debug_unopt_arm64/...`
> * Engine directory references (if commands run in `engine/src`): `out/host_debug_unopt_arm64/...`

---

## Step 4: Compiling C++ and Dart Test Targets
Do not rely on automated scripts (`run_tests.py`) to compile C++ or specialized OpenGLES targets. Use `et build` (or Ninja) to explicitly compile precisely what is needed. When working across parallel worktrees, wrap `et build`, `ninja`, and `gclient sync` through `engine_build.dart` (from the `flutter-engine-build` skill) to enforce disk-space hygiene and session leases.

> [!TIP]
> **GN Target Types (Source Sets vs. Executables):**
> GN targets defined with `impeller_component` (such as `compiler_unittests`) are compiled as `source_set` targets. To compile and run them, build and execute the parent executable target (e.g., `//flutter/impeller:impeller_unittests` compiles to `impeller_unittests`).


```bash
# Compile C++ unittests, headless UI testers, ANGLE layers, and UI shader fixtures:
et build -c host_debug_unopt_arm64 --target impeller_dart_unittests --target flutter_tester --target flutter_tester_opengles --target libGLESv2.dylib --target libEGL.dylib

# Compile Dart test kernel files (.dill) and copy shader fixtures:
ninja -C out/host_debug_unopt_arm64 flutter/testing/dart flutter/lib/ui/fixtures/shaders:fixtures
```

---

## Step 5: Hermetic C++ Unittest Execution (Impeller)
When executing C++ engine unittests on macOS against OpenGL ES and Vulkan:
1. You **must** inject `DYLD_LIBRARY_PATH` so `dlopen` can locate the compiled ANGLE translation dynamic libraries (`libGLESv2.dylib`).
2. If Vulkan SDK is installed (typically in `~/Library/VulkanSDK/<version>/macOS`), configure the Vulkan environment variables (`VULKAN_SDK`, `VK_ICD_FILENAMES`, `VK_DRIVER_FILES`, `VK_ADD_LAYER_PATH`, and include `VULKAN_SDK/lib` in `DYLD_LIBRARY_PATH`).

```bash
# Run all C++ unittests across Metal, OpenGLES, and Vulkan backends:
# (Dynamically resolve installed Vulkan SDK or export VULKAN_SDK in ~/.zshenv)
VULKAN_SDK="${VULKAN_SDK:-$(ls -d ~/Library/VulkanSDK/*/macOS 2>/dev/null | sort -V | tail -n 1)}" \
DYLD_LIBRARY_PATH="${VULKAN_SDK}/lib:./out/host_debug_unopt_arm64" \
VK_ADD_LAYER_PATH="${VULKAN_SDK}/share/vulkan/explicit_layer.d" \
VK_ICD_FILENAMES="${VULKAN_SDK}/share/vulkan/icd.d/MoltenVK_icd.json" \
VK_DRIVER_FILES="${VULKAN_SDK}/share/vulkan/icd.d/MoltenVK_icd.json" \
./out/host_debug_unopt_arm64/impeller_unittests

# (Optional) Restrict to Metal only to bypass GL/Vulkan translation errors:
./out/host_debug_unopt_arm64/impeller_unittests --gtest_filter="*Metal*"
```

### Linux Headless Execution (SwiftShader + Xvfb + Vulkan Validation Layers)
On headless Linux workstations, running `./out/host_debug_unopt/impeller_unittests` directly without SwiftShader ICD, Vulkan layer paths, and an Xvfb display aborts with `SIGABRT` (exit code 134). Build the `host_debug_unopt` target and run from the output directory with SwiftShader and `xvfb-run`:

```bash
# Build host unittests (via engine_build.dart if using parallel worktrees):
et build -c host_debug_unopt //flutter/impeller:impeller_unittests

# Run Vulkan and OpenGLES tests headlessly with Vulkan Validation Layers:
(
  cd engine/src/out/host_debug_unopt
  VK_ICD_FILENAMES="$PWD/vk_swiftshader_icd.json" \
  VK_LAYER_PATH="$PWD/vulkan-data" \
  xvfb-run -a ./impeller_unittests --gtest_filter="*Vulkan*:*OpenGLES*"
)
```

> [!NOTE]
> **Android Gradle Builds on Linux:** If `./gradlew` fails in Groovy compilation because the system default `java` is JDK 27 or newer, set `JAVA_HOME` explicitly to a Gradle-supported JDK (such as Android Studio's bundled JBR or JDK 25) before invoking `./gradlew`.

---

## Step 6: Hermetic Dart GPU Test Execution (`flutter_tester`)
Dart API tests (like `gpu_test.dart`) will **silently skip** all test cases if specific feature flags are omitted. You must invoke the headless runner manually with explicit feature enablement and pre-compiled fixture paths:

### Metal Backend Execution:
```bash
./out/host_debug_unopt_arm64/flutter_tester \
  --disable-vm-service \
  --enable-impeller \
  --impeller-backend=metal \
  --enable-flutter-gpu \
  --use-test-fonts \
  --icu-data-file-path=./out/host_debug_unopt_arm64/icudtl.dat \
  --flutter-assets-dir=./out/host_debug_unopt_arm64/gen/flutter/lib/ui/assets \
  --disable-asset-fonts \
  ./out/host_debug_unopt_arm64/gen/gpu_test.dart.dill
```

### OpenGL ES Backend Execution (via ANGLE):
```bash
DYLD_LIBRARY_PATH=./out/host_debug_unopt_arm64 ./out/host_debug_unopt_arm64/flutter_tester_opengles \
  --disable-vm-service \
  --enable-impeller \
  --impeller-backend=opengles \
  --enable-flutter-gpu \
  --use-test-fonts \
  --icu-data-file-path=./out/host_debug_unopt_arm64/icudtl.dat \
  --flutter-assets-dir=./out/host_debug_unopt_arm64/gen/flutter/lib/ui/assets \
  --disable-asset-fonts \
  ./out/host_debug_unopt_arm64/gen/gpu_test.dart.dill
```

> [!WARNING]
> Always verify that the Dart test output prints actual numerical results (e.g., `00:00 +70: All tests passed!`). If it prints `~66` or similar tildes, the tests were skipped due to missing `--enable-flutter-gpu` or `--enable-impeller` flags.

---

## Step 7: C++ Formatting and Linting Checks
If you have modified C++, Objective-C, or GN files, verify they adhere to style guidelines using the engine tools:

```bash
# Check formatting of all modified files:
engine/src/flutter/bin/et format --dry-run

# Run clang-tidy lints:
engine/src/flutter/bin/et lint
```

> [!IMPORTANT]
> If `et lint` fails with `runtime_stage_types_flatbuffers.h file not found`, compile the default configuration targets first to generate the missing header files:
> `engine/src/flutter/bin/et build -c host_debug`

---

## Summary of Modern Tooling (`et`)
* **Use `et fetch`** and **`et build`** as your primary, ergonomic build management tools. They automatically handle GN flag generation and take full advantage of Remote Build Execution (RBE) caching.
* **Avoid `et test`** when you need to pass custom runtime flags (like `--gtest_filter` or `DYLD_LIBRARY_PATH`), as its argument parser treats unflagged trailing arguments as target patterns.

