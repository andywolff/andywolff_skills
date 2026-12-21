# Stateful RenderDoc MCP Server

`scripts/mcp_server.dart` exposes `debug-impeller-frames` as a stateful stdio MCP server (JSON-RPC 2.0) backed by a warm `renderdoc_bridge.py --daemon` process. Opening a capture once via `open_capture` keeps its `ReplayController` resident in memory so follow-up `get_overview`, `inspect_event`, `pixel_history`, `dump_attachments`, and `diff_captures` queries avoid the 5 to 15 second cold replay startup cost.

## MCP Configuration

Add an entry to your MCP config (for example `~/.gemini/config/mcp_config.json`), replacing `{skill_dir}` with the absolute path to `debug-impeller-frames`:

```json
{
  "mcpServers": {
    "debug-impeller-frames": {
      "command": "dart",
      "args": ["{skill_dir}/scripts/mcp_server.dart"],
      "env": {
        "RENDERDOC_PYTHON_DIR": "/path/to/.renderdoc_python"
      }
    }
  }
}
```

## Tools

* `check_environment`: Verifies RenderDoc Python module, `xvfb-run`, and `adb`.
* `open_capture(capture_path, icd_path?, android_serial?, remote_path?)`: Opens a capture locally (SwiftShader or host GPU) or remotely on an attached Android device, returning `session_id` and the frame `summary`.
* `list_sessions`: Lists currently open warm capture sessions.
* `get_overview(session_id)`: Returns the cached canonical `schema_version: 1` overview JSON.
* `inspect_event(session_id, eid, include_disasm?)`: Queries pipeline state, uniforms, and shaders on the warm controller.
* `pixel_history(session_id, x, y, eid?, texture_id?)`: Runs pixel history on the warm controller.
* `dump_attachments(session_id, output_dir, eids?, all_passes?, all_rts?)`: Exports attachment PNGs from the warm controller.
* `diff_captures(baseline_session_id, candidate_session_id)`: Diffs two open warm sessions using the shared `schema_version: 1` diff engine.
* `close_capture(session_id)`: Shuts down the controller and removes any Android ADB port forward for that session.

## Verification

```bash
dart {skill_dir}/scripts/mcp_server_test.dart
# Optional warm-session latency check against a local .rdc capture:
dart {skill_dir}/scripts/mcp_server_test.dart --rdc /path/to/frame.rdc --icd /path/to/vk_swiftshader_icd.json
```
