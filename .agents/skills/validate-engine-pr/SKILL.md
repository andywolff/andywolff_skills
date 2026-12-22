---
name: validate-engine-pr
description: >-
  Checks out, builds, lints, and runs C++ and Dart Flutter Engine tests locally
  on macOS and headless Linux across Metal, OpenGL ES, and Vulkan (SwiftShader)
  backends. Use when compiling impeller_unittests, running flutter_tester Dart
  GPU tests, or running et format and et lint on a Flutter Engine PR. Don't use
  for Android Gradle instrumented tests (use
  run-android-instrumented-tests-local-engine), framework-only flutter test
  runs, or LUCI staging runs (use led-staging-run).
---

# Validate Flutter Engine PR

Compile, lint, and run hermetic C++ and Dart Flutter Engine tests locally on macOS or headless Linux without silently skipped tests or backend loader crashes.

## 1. Upstream Checkout and Dependency Sync

Check out the PR explicitly from `flutter/flutter` to prevent fork remote mismatches, then sync dependencies. When working across parallel worktrees, wrap `et build`, `ninja`, and `gclient sync` through `flutter-engine-build` to enforce disk-space hygiene and session leases.

```bash
gh pr checkout {pr_number} -R flutter/flutter
et fetch
```

> [!CAUTION]
> **Authentication errors (CIPD / SSO):** If `et fetch` or `gclient sync` fails due to missing or expired credentials, stop immediately and ask the user to re-authenticate. Never switch to another branch, worktree, or pre-existing build to bypass an authentication failure.

> [!IMPORTANT]
> On macOS, if shader compilation fails with `cannot execute tool 'metal' due to missing Metal Toolchain`, run `xcodebuild -downloadComponent MetalToolchain`.

## 2. CI Shard Check (Confirmation Required)

If the PR modifies `.ci.yaml` or `engine/src/flutter/.ci.yaml`, analyze the shard changes and ask the user for explicit confirmation before launching any staging run via `led-staging-run`, because staging runs are slow and consume shared bot capacity.

## 3. Compiling C++ and Dart Test Targets

Use `et build` as the default because it handles GN flag generation and RBE caching automatically. Avoid `run_tests.py` for targeted C++ or OpenGL ES builds, and avoid `et test` when passing custom runtime flags such as `--gtest_filter` or library-path environment variables (its parser treats unflagged trailing arguments as target patterns).

> [!TIP]
> GN targets defined with `impeller_component` (such as `compiler_unittests`) are `source_set` targets. Build and execute the parent executable target (for example, `//flutter/impeller:impeller_unittests`).

### Linux (`host_debug_unopt`)

Pass `--gn-args="--use-glfw-swiftshader"` so `impeller/BUILD.gn` builds `vk_swiftshader_icd.json` and `vulkan-data/` (or use `-c ci/host_debug_unopt_impeller_tests`):

```bash
et build -c host_debug_unopt --gn-args="--use-glfw-swiftshader" //flutter/impeller:impeller_unittests
```

### macOS Apple Silicon (`host_debug_unopt_arm64`)

```bash
et build -c host_debug_unopt_arm64 --target impeller_dart_unittests --target flutter_tester --target flutter_tester_opengles --target libGLESv2.dylib --target libEGL.dylib
ninja -C engine/src/out/host_debug_unopt_arm64 flutter/testing/dart flutter/lib/ui/fixtures/shaders:fixtures
```

Boolean GN flags such as `--use-glfw-swiftshader` can be passed directly via `et build --gn-args="--use-glfw-swiftshader"`. If you need non-boolean or custom GN flags that `et build` does not accept (such as `key=value` options or a custom `--target-dir`), generate Ninja files manually as an escape hatch:

```bash
python3 engine/src/flutter/tools/gn --unoptimized --mac-cpu=arm64 --use-glfw-swiftshader
```

## 4. Hermetic C++ Unittest Execution (`impeller_unittests`)

### Headless Linux (SwiftShader, Xvfb, and Vulkan Validation Layers)

Running `./impeller_unittests` directly on headless Linux without SwiftShader ICD, Vulkan layer paths, and an Xvfb display aborts with `SIGABRT` (exit code 134). Run from the output directory with all three configured:

```bash
(
  cd engine/src/out/host_debug_unopt
  VK_ICD_FILENAMES="$PWD/vk_swiftshader_icd.json" \
  VK_LAYER_PATH="$PWD/vulkan-data" \
  VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation \
  xvfb-run -a ./impeller_unittests --gtest_filter="*Vulkan*:*VK*:*GLES*"
)
```

### macOS (Metal, ANGLE OpenGL ES, and MoltenVK)

Inject `DYLD_LIBRARY_PATH` so `dlopen` finds compiled ANGLE libraries (`libGLESv2.dylib`), and pass the Vulkan SDK paths when testing Vulkan:

```bash
VULKAN_SDK="${VULKAN_SDK:-$(ls -d ~/Library/VulkanSDK/*/macOS 2>/dev/null | sort -V | tail -n 1)}" \
DYLD_LIBRARY_PATH="${VULKAN_SDK}/lib:./engine/src/out/host_debug_unopt_arm64" \
VK_ADD_LAYER_PATH="${VULKAN_SDK}/share/vulkan/explicit_layer.d" \
VK_ICD_FILENAMES="${VULKAN_SDK}/share/vulkan/icd.d/MoltenVK_icd.json" \
VK_DRIVER_FILES="${VULKAN_SDK}/share/vulkan/icd.d/MoltenVK_icd.json" \
./engine/src/out/host_debug_unopt_arm64/impeller_unittests
```

To run Metal tests only without GL or Vulkan setup:

```bash
./engine/src/out/host_debug_unopt_arm64/impeller_unittests --gtest_filter="*Metal*"
```

## 5. Hermetic Dart GPU Test Execution (`flutter_tester`)

Dart GPU tests (such as `gpu_test.dart`) silently skip test cases when feature flags are omitted. Run `flutter_tester` directly with explicit flags and precompiled assets (replace `{out_dir}` with `engine/src/out/host_debug_unopt_arm64` on macOS or `engine/src/out/host_debug_unopt` on Linux):

```bash
# Metal (macOS):
./{out_dir}/flutter_tester \
  --disable-vm-service \
  --enable-impeller \
  --impeller-backend=metal \
  --enable-flutter-gpu \
  --use-test-fonts \
  --icu-data-file-path=./{out_dir}/icudtl.dat \
  --flutter-assets-dir=./{out_dir}/gen/flutter/lib/ui/assets \
  --disable-asset-fonts \
  ./{out_dir}/gen/gpu_test.dart.dill

# OpenGL ES (macOS via ANGLE; omit DYLD_LIBRARY_PATH on Linux):
DYLD_LIBRARY_PATH=./{out_dir} ./{out_dir}/flutter_tester_opengles \
  --disable-vm-service \
  --enable-impeller \
  --impeller-backend=opengles \
  --enable-flutter-gpu \
  --use-test-fonts \
  --icu-data-file-path=./{out_dir}/icudtl.dat \
  --flutter-assets-dir=./{out_dir}/gen/flutter/lib/ui/assets \
  --disable-asset-fonts \
  ./{out_dir}/gen/gpu_test.dart.dill
```

> [!WARNING]
> Confirm the runner prints concrete pass counts (for example, `00:00 +70: All tests passed!`). Output with leading tildes such as `~66` means tests were skipped due to missing `--enable-impeller` or `--enable-flutter-gpu` flags.

## 6. C++ Formatting and Linting Checks

Before pushing C++, Objective-C, or GN changes, verify formatting and `clang-tidy`:

```bash
engine/src/flutter/bin/et format --dry-run
engine/src/flutter/bin/et lint
```

If `et lint` fails with `runtime_stage_types_flatbuffers.h file not found`, compile the Impeller test target in `host_debug` first to generate flatbuffers headers without building the entire engine:

```bash
engine/src/flutter/bin/et build -c host_debug //flutter/impeller:impeller_unittests
```

When running `dart analyze` inside a read-only sandbox, pass `dart --suppress-analytics analyze` to avoid telemetry file write errors.
