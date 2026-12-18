# Android ADB Capture and Remote Replay

`frame_debug.dart` orchestrates Android RenderDoc capture and remote replay over standard `adb` without modifying the host system's global Vulkan configuration.

## Prerequisites

* Target device must be `arm64-v8a` or `armeabi-v7a` and visible in `adb devices`.
* Target Flutter app must be built in `debug` mode (`android:debuggable="true"`).
* RenderDoc Android APK (`org.renderdoc.renderdoccmd.arm64.apk` or `arm32`) is auto-installed from `${RENDERDOC_PYTHON_DIR:-$HOME/.renderdoc_python}/plugins/android/` or passed via `--apk`.
* Because RenderDoc relaunches the app via `am start`, `--enable-impeller` flags passed to `flutter run` are not preserved. Pin Impeller Vulkan or OpenGL ES explicitly in `AndroidManifest.xml` (see `manage-android-impeller-backend`).

## Capturing Frames on Android

```bash
dart {skill_dir}/scripts/frame_debug.dart capture-android \
  --serial <adb-serial> \
  --package com.example.my_app \
  --api vulkan \
  --output-dir /tmp/android_caps \
  --count 1 --skip-frames 1 --delay 4
```

What `capture-android` handles automatically:

1. Detects device ABI and installs `org.renderdoc.renderdoccmd.arm64` with `--force-queryable` if missing (required on Android 11+ so `GraphicsEnvironment` can resolve the layer package without modifying the target app's manifest).
2. Configures Android global GPU debug layer settings (`enable_gpu_debug_layers`, `gpu_debug_app`, `gpu_debug_layer_app`, and `gpu_debug_layers` for Vulkan or `gpu_debug_layers_gles` for GLES).
3. Force-stops and launches the app's main activity, waits `--delay` seconds for GPU initialization, discovers the abstract `@renderdoc_3892x` target control socket, and forwards a free local TCP port.
4. Triggers capture, pulls the `.rdc` files into `--output-dir`, removes the port forward, and clears all `gpu_debug_*` settings in a `finally` block.

## Remote Replay on the Android Device

Android Vulkan captures frequently use hardware-specific extensions (such as Adreno or Mali extensions and `AHardwareBuffer` imports) that cannot replay on a Linux SwiftShader host. Pass `--android-serial <adb-serial>` to `overview`, `inspect`, `pixel-history`, `dump`, or `diff` to replay directly on the attached Android GPU:

```bash
dart {skill_dir}/scripts/frame_debug.dart overview /tmp/android_caps/frame1.rdc \
  --android-serial <adb-serial> \
  --json-out /tmp/android_overview.json

dart {skill_dir}/scripts/frame_debug.dart dump /tmp/android_caps/frame1.rdc \
  --android-serial <adb-serial> \
  --all-passes --out-dir /tmp/android_pngs
```

`frame_debug.dart` starts the RenderDoc remote server activity on the device if not already running, pushes the `.rdc` file, forwards `localabstract:renderdoc_39920` to a free local TCP port, runs the query over the remote replay connection, and removes the port forward afterward.

## Troubleshooting

* **Static UI produces no frames**: Flutter only renders frames when dirty. For a static screen, trigger a tap or scroll (`adb -s <serial> shell input tap ...`) or use an animated widget while capturing.
* **Play Protect blocks RenderDoc APK install**: Disable ADB package verification on test devices with `adb -s <serial> shell settings put global verifier_verify_adb_installs 0` before retrying.
* **App restarts EGL context on startup**: Increase `--delay` (for example `--delay 6`) so RenderDoc attaches after the final context is created.
* **Remote server busy**: RenderDoc's Android remote server serves one replay connection at a time. Run `--android-serial` queries sequentially rather than in parallel against the same device.
