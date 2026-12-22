# GPU Timing Summary Schema (`schema_version: 1`)

`profile_gpu.dart` emits backend-agnostic `schema_version: 1` JSON documents so `summarize` and `diff` outputs remain stable across Android GPUs (Adreno, Mali, PowerVR via `"backend": "perfetto"`), Linux Vulkan hosts (`"backend": "perfetto"`), Apple Silicon / iOS Metal GPUs (`"backend": "xctrace"`), and Flutter engine revisions.

## `summarize` Output

`"backend"` is `"perfetto"` for `.pftrace` inputs and `"xctrace"` for Apple `.trace` bundles.

```json
{
  "schema_version": 1,
  "backend": "perfetto",
  "trace_path": "/abs/path/to/trace.pftrace",
  "trace_duration_ms": 5002.418,
  "package": "com.example.my_app",
  "gpu_render_stages": {
    "total_stage_count": 412,
    "total_gpu_ms": 1482.315,
    "buckets": {
      "binning": {
        "count": 120,
        "total_ms": 214.5,
        "mean_ms": 1.788,
        "p50_ms": 1.71,
        "p90_ms": 2.34,
        "p99_ms": 3.12,
        "max_ms": 3.45
      },
      "render": { "...": "..." },
      "blit": { "...": "..." },
      "resolve": { "...": "..." },
      "other": { "...": "..." }
    },
    "stages": [
      {
        "name": "Render",
        "bucket": "render",
        "count": 120,
        "total_ms": 980.12,
        "mean_ms": 8.168,
        "p50_ms": 8.02,
        "p90_ms": 9.45,
        "p99_ms": 11.2,
        "max_ms": 12.1
      }
    ],
    "slowest_slices": [
      {
        "name": "Render",
        "bucket": "render",
        "ts_ms": 123456.789,
        "dur_ms": 12.1,
        "submission_id": 42,
        "render_target": "0x7f001234"
      }
    ]
  },
  "raster_frames": {
    "frame_count": 120,
    "total_ms": 620.4,
    "mean_ms": 5.17,
    "p50_ms": 4.95,
    "p90_ms": 6.8,
    "p99_ms": 9.1,
    "max_ms": 10.4,
    "jank_16ms_count": 0,
    "jank_8ms_count": 6,
    "matched_slice_names": ["GPURasterizer::Draw"]
  },
  "render_thread_frames": {
    "frame_count": 120,
    "total_ms": 310.2,
    "mean_ms": 2.585,
    "p50_ms": 2.4,
    "p90_ms": 3.5,
    "p99_ms": 4.8,
    "max_ms": 5.1,
    "jank_16ms_count": 0,
    "jank_8ms_count": 0,
    "matched_slice_names": ["DrawFrame"]
  },
  "frame_timeline": {
    "total_frames": 120,
    "jank_frames": 2,
    "app_jank_frames": 1,
    "sf_jank_frames": 1,
    "buffer_stuffing_frames": 0,
    "mean_ms": 8.42,
    "p50_ms": 8.1,
    "p90_ms": 10.2,
    "p99_ms": 17.1,
    "max_ms": 18.4,
    "jank_type_counts": {
      "App Deadline Missed": 1,
      "SurfaceFlinger GPU Deadline Missed": 1
    }
  },
  "gpu_counters": [
    {
      "name": "GPU Memory (app)",
      "unit": "bytes",
      "sample_count": 120,
      "min": 67108864.0,
      "mean": 75497472.0,
      "max": 83886080.0
    },
    {
      "name": "GPU Busy",
      "unit": "%",
      "sample_count": 5000,
      "min": 0.0,
      "mean": 31.42,
      "max": 88.5
    }
  ]
}
```

## Stage Buckets

Vendor GPU render stage names are grouped into five normalized buckets:

* `binning`: `Binning`, `Tiler`, `Vertex`, `Geometry`
* `render`: `Render`, `Fragment`, `Shader`, `Compute`, `Draw`
* `blit`: `Blit`, `Copy`, `Transfer`, `Clear`
* `resolve`: `Resolve`, `Store`, `Load`, `GMEM`
* `other`: All remaining stages (for example `Preempt`)

## Apple `xctrace` Table Mapping (`"backend": "xctrace"`)

When summarizing an Apple `Metal System Trace` `.trace` bundle:

* `gpu_render_stages`: Extracted from `metal-gpu-intervals` (`channel-name` such as `Vertex`, `Fragment`, `Compute`, `Blit`), with `cmdbuffer-id` fallback attribution via `metal-application-intervals`.
* `raster_frames`: Extracted from top-level command buffer encoding intervals in `metal-application-intervals`, preferring Flutter `*.raster` threads when present.
* `frame_timeline`: Extracted from `display-surface-swap` presentation delays and desired presentation deadlines (falling back to `display-compositor-interval`).
* `gpu_counters`: Aggregated from `metal-current-allocated-size` (`GPU Memory (app)` when filtered by `--process`, otherwise `Metal Allocated Memory`), `displayed-surfaces-per-second` (`Displayed Surfaces/sec`), and `gpu-counter-value` when hardware counters are recorded.

## `diff` Output

`profile_gpu.dart diff` accepts any combination of `.trace` bundles, `.pftrace` files, or precomputed `summarize` JSON files and emits:

* `raster_frame_deltas`: `baseline`, `candidate`, `delta`, and `pct_change` for `frame_count`, `mean_ms`, `p50_ms`, `p90_ms`, `p99_ms`, `max_ms`, `jank_16ms_count`, and `jank_8ms_count`.
* `render_thread_frame_deltas`: Same delta fields for Android HWUI `RenderThread` `DrawFrame` slices.
* `frame_timeline_deltas`: `total_frames`, `jank_frames`, `app_jank_frames`, `sf_jank_frames`, `buffer_stuffing_frames`, `mean_ms`, `p90_ms`, `p99_ms`, and `max_ms` deltas from `actual_frame_timeline_slice`.
* `gpu_stage_summary_deltas`: `total_stage_count`, `total_gpu_ms`, and per-bucket (`binning`, `render`, `blit`, `resolve`, `other`) deltas.
* `gpu_stage_deltas`: Per-stage-name `count`, `total_ms`, `mean_ms`, `p90_ms`, and `p99_ms` deltas sorted by absolute `total_ms` delta descending.
* `gpu_counter_deltas`: Per-counter-name `mean` and `max` deltas.
