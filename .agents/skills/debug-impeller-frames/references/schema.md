# Canonical Impeller Frame Schema (`schema_version: 1`)

Every backend adapter for `debug-impeller-frames` emits `schema_version: 1` JSON documents so `frame_debug.dart` can diff and inspect captures uniformly across RenderDoc (Linux/Android) and macOS Metal (`gpudebug`).

## `overview` Output

```json
{
  "schema_version": 1,
  "backend": "renderdoc",
  "capture_path": "/abs/path/to/frame.rdc",
  "graphics_api": "Vulkan",
  "summary": {
    "render_pass_count": 7,
    "draw_call_count": 22,
    "clear_count": 0,
    "copy_count": 0,
    "resolve_count": 0,
    "texture_count": 13,
    "total_texture_bytes": 89076492,
    "buffer_count": 1,
    "total_buffer_bytes": 1024000
  },
  "render_passes": [
    {
      "index": 0,
      "label": "EntityPass Color Texture (Multisample)",
      "start_eid": 30,
      "end_eid": 88,
      "last_draw_eid": 88,
      "draw_count": 9,
      "clear_count": 0,
      "resolve_count": 0,
      "color_targets": [{"id": "ResourceId::524", "name": "EntityPass Color Texture (Multisample)"}],
      "depth_target": {"id": "ResourceId::532", "name": "EntityPass Depth+Stencil Texture"},
      "draws": [
        {"eid": 39, "name": "vkCmdDraw()", "markers": ["Clip stencil preparation (Increment)"]}
      ]
    }
  ],
  "textures": [
    {
      "id": "ResourceId::524",
      "name": "EntityPass Color Texture (Multisample)",
      "width": 1024,
      "height": 768,
      "depth": 1,
      "mips": 1,
      "ms_samp": 4,
      "format": "B8G8R8A8_UNORM",
      "byte_size": 12582912
    }
  ],
  "buffers": [
    {"id": "ResourceId::221", "name": "Buffer 221", "byte_size": 1024000}
  ]
}
```

## `diff` Output

`frame_debug.dart diff` accepts two captures (`.rdc` or `.gputrace`) or precomputed `overview` JSON files and emits:

* `summary_deltas`: `baseline`, `candidate`, and `delta` for every numeric summary field.
* `pass_label_deltas`: render passes grouped by target label whose pass count changed.
* `draw_deltas_by_pass`: draw count changes grouped by render pass label.
* `draw_deltas_by_marker`: draw count changes grouped by Impeller debug marker label.
* `texture_deltas` and `buffer_deltas`: byte-size changes per resource name. Unnamed `Buffer <id>` entries (and `MTLBuffer <id>` entries on Metal captures) are normalized to `<unnamed buffer>` so swapchain ring-buffer ID rotation does not mask real allocation growth.

## Adapter Contract

Backend adapters implement five operations returning `schema_version: 1` JSON objects:

1. `check`: Verify host tooling and library availability.
2. `capture`: Launch or attach to an Impeller target and write `count` frame captures after discarding `skip_frames` warmup frames.
3. `overview`: Emit the canonical pass, draw, texture, and buffer inventory.
4. `inspect`: Emit viewport, scissor, depth/stencil state, color blends, shader names, uniform buffer values, and optional disassembly at `eid`.
5. `pixel-history` and `dump`: Trace draw calls affecting `(x, y)` and export color attachments to PNG.
