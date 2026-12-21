# macOS Metal Capture and Inspection (`gpudebug` / `gpucapture`)

On macOS, `frame_debug.dart` uses Apple's built-in `gpucapture` and `gpudebug` command-line tools through the pure-Dart Metal adapter (`scripts/adapters/metal_gpudebug.dart`) with no Python or RenderDoc dependency. Any `.gputrace` path passed to `overview`, `inspect`, `dump`, `diff`, `pixel-history`, or `capture --output-prefix` automatically selects `--backend metal`.

## Prerequisites

* macOS with Xcode and Xcode Command Line Tools installed (`xcrun --find gpudebug` and `xcrun --find gpucapture` should resolve to `/usr/bin/gpudebug` and `/usr/bin/gpucapture`).
* Verify availability and replay devices:

```bash
dart {skill_dir}/scripts/frame_debug.dart check --backend metal
```

## Capturing a `.gputrace` from `impeller_unittests`

`frame_debug.dart capture --backend metal` launches the target executable with `MTL_CAPTURE_ENABLED=1`, waits for `gpucapture` to detect Metal capture boundaries, and writes one or more `.gputrace` bundles:

```bash
dart {skill_dir}/scripts/frame_debug.dart capture --backend metal \
  --exe engine/src/out/host_debug_unopt_arm64/impeller_unittests \
  --args "--gtest_filter=Play/AiksTest.CanRenderClippedBackdropFilter/Metal --enable_playground" \
  --output-prefix /tmp/impeller_metal_cap \
  --count 1 --skip-frames 1
```

You can also capture manually from any running Metal process (including a macOS Flutter app) launched with `MTL_CAPTURE_ENABLED=1`:

```bash
# Discover capturable PIDs and boundaries (Device, Queue, Layer, or Impeller's
# built-in "Impeller Frame" MTLCaptureScope):
gpucapture list
gpucapture boundaries --pid <PID>

# Capture 1 drawable frame to a .gputrace bundle:
gpucapture start --pid <PID> --count 1 --output /tmp/frame.gputrace
```

## Inspecting, Dumping, and Diffing Metal Captures

Pass a `.gputrace` directory directly to `frame_debug.dart` (trailing slashes are handled automatically):

```bash
# Canonical schema_version: 1 overview (passes, draws, Impeller debug markers,
# textures, and buffers):
dart {skill_dir}/scripts/frame_debug.dart overview /tmp/impeller_metal_cap.gputrace \
  --json-out /tmp/metal_overview.json

# Inspect pipeline, color blends, depth/stencil state, and shader bindings at an EID:
dart {skill_dir}/scripts/frame_debug.dart inspect /tmp/impeller_metal_cap.gputrace \
  --eid 22 --disasm

# Export color attachments to PNG for every render pass or specific EIDs:
dart {skill_dir}/scripts/frame_debug.dart dump /tmp/impeller_metal_cap.gputrace \
  --all-passes --out-dir /tmp/metal_pngs

dart {skill_dir}/scripts/frame_debug.dart dump /tmp/impeller_metal_cap.gputrace \
  --eids 22,33 --out-dir /tmp/metal_draw_pngs

# Diff two Metal captures (or saved overview JSON files):
dart {skill_dir}/scripts/frame_debug.dart diff \
  /tmp/before.gputrace /tmp/after.gputrace \
  --json-out /tmp/metal_diff.json
```

Pass `--device <id-or-name>` (from `gpudebug --list-devices`) if you need to replay a trace on a specific local or remote Apple device.

## Limitations and Differences from RenderDoc

* **`pixel-history` is unsupported**: Apple's `gpudebug` (v1.0) does not expose a per-pixel draw history query. Running `pixel-history` on a `.gputrace` exits with a clear `UnsupportedError`. To isolate which draw call diverges at a region of interest, use `dump --all-passes` or `dump --eids <list>` and compare the exported PNGs with `pixel-diff-images`.
* **`viewport` and `scissor` in `inspect`**: `gpudebug` (v1.0) does not expose numeric viewport or scissor rectangles on draw `info`, so `inspect` emits `"viewport": null` and `"scissor": null` alongside `"attachment_dimensions"` rather than fabricating full-attachment rectangles.
* **Warmup and multi-frame capture**: On Metal, `--skip-frames` applies a brief time-based warmup delay (`skipFrames * 200 ms`, clamped to `100..3000 ms`) and `--count > 1` triggers separate `gpucapture start --count 1` captures rather than guaranteed consecutive frames.
* **Memoryless MSAA attachments**: On Apple Silicon, transient MSAA attachments (`StorageMode::Memoryless`) report `byte_size: 0` in `overview`, which reflects zero backing RAM allocation. `gpudebug` replays these passes on demand when `dump` exports `color0` to PNG.
* **Shader source export**: `inspect --disasm` lists the Metal shader entry points and bound buffer/texture slots. To download full `.metal` shader source files, list them and run `fetch` with `-o`:
  ```bash
  gpudebug --oneshot -t <trace.gputrace> -o /tmp/metal_sources \
    -c "go <draw_path>/fragment/sources" -c "list --all" -c "fetch <shader_file.metal>"
  ```
* **MCP server**: `scripts/mcp_server.dart` currently targets RenderDoc `.rdc` captures only and does not support `.gputrace` bundles.

## Troubleshooting

* **`Cannot connect to gputoolsserviced`**: `gpucapture` and `gpudebug` communicate with macOS's `gputoolsserviced` XPC service. Ensure you are running in a normal macOS login session (not inside a restricted sandbox that blocks Mach/XPC services) and that Xcode Command Line Tools are installed.
* **`Target process did not expose capturable Metal boundaries`**: Verify the target actually renders a Metal frame (for `impeller_unittests`, pass `--enable_playground` and a `/Metal` gtest filter) and increase `--timeout` if initial shader compilation is slow.
* **Stale `gpudebug` sessions**: `frame_debug.dart` sets a 300-second idle timeout and terminates its temporary `gpudebug` session automatically in a `finally` block. If an interrupted run leaves a session behind, list sessions with `gpudebug -l` and terminate the specific ID with `gpudebug --terminate <id>`.
