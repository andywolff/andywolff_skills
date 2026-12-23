---
name: pixel-diff-images
description: >-
  Compares two PNG images pixel by pixel, crops regions of interest (ROI),
  computes RGBA channel deltas and mismatch bounding boxes, and generates
  magenta-on-grayscale visual diff heatmaps. Use when verifying rendering fixes,
  investigating golden mismatches locally, or diffing exported GPU pass PNGs.
  Don't use for capturing GPU frames (use debug-impeller-frames), downloading CI
  goldens (use download-goldens), or running CI test suites.
---

# Pixel Differential Image Analysis Guide

Use this skill when you need to programmatically compare two PNG images (such as test goldens, screenshots, or exported render pass attachments), crop specific regions of interest (ROI), measure pixel error percentages, and output a visual diff heatmap.

In the commands below, `{skill_dir}` refers to the directory containing this `SKILL.md`.

---

## When to Use

* Verifying rendering fixes across Flutter/engine builds.
* Investigating golden file test failures without manual visual inspection.
* Isolating subtle rendering artifacts (such as edge antialiasing, clipping curves,
  or color shift) by cropping a specific sub-region.
* Note: This is a developer-facing diagnostics tool for local verification,
  investigation, and PR visual proof artifacts; it is not part of CI test runners.

---

## Running Differential Comparison

### Option A: Standalone Dart CLI Runner (Recommended)

Zero-dependency pure-Dart runner supporting 8-bit non-interlaced PNGs (grayscale, RGB, RGBA, grayscale-alpha, and indexed) with no Pillow, macOS `sips`, or Flutter test harness overhead across Linux, macOS, and Windows:

```bash
dart {skill_dir}/scripts/diff_images.dart \
  --baseline /path/to/baseline.png \
  --candidate /path/to/candidate.png \
  --diff /path/to/diff_heatmap.png \
  --crop 0,0,100,100
```

### Option B: Flutter Test Runner

Run via `flutter test` within a Flutter package repository context (also supports non-PNG formats such as JPEG and WebP via Flutter's image codec):

```bash
flutter test \
  --dart-define=BASELINE_PNG=/path/to/baseline.png \
  --dart-define=CANDIDATE_PNG=/path/to/candidate.png \
  --dart-define=DIFF_PNG=/path/to/diff_heatmap.png \
  --dart-define=CROP_LTRB=0,0,100,100 \
  {skill_dir}/scripts/compare_images.dart
```

### Parameters:
* **`--baseline` / `BASELINE_PNG`** *(required)*: Absolute or relative path to the baseline reference image.
* **`--candidate` / `CANDIDATE_PNG`** *(required)*: Absolute or relative path to the candidate/new image to compare.
* **`--diff` / `DIFF_PNG`** *(optional)*: Output path to save the visual diff heatmap PNG.
* **`--crop` / `CROP_LTRB`** *(optional)*: Comma-separated Left, Top, Right, Bottom integer coordinates to crop a specific Region of Interest (e.g. `0,0,50,50`). If omitted, compares the full image. When crop coordinates and diff path are provided, the script automatically exports `${DIFF_PNG}_baseline_crop.png` and `${DIFF_PNG}_candidate_crop.png` alongside the diff heatmap.
* **`--threshold`** *(optional, CLI runner only)*: Maximum channel delta tolerance before marking a diff (default: 0).

### Option C: Batch Directory Diff & HTML Visual Gallery

Compare two directories of golden PNGs (for example `before_goldens/` vs. `after_goldens/` from `impeller_unittests`) recursively, generate magenta heatmaps for changed images, and emit a self-contained offline HTML gallery with checkerboard backgrounds and click-to-zoom:

```bash
dart {skill_dir}/scripts/batch_diff.dart \
  --baseline-dir /tmp/before_goldens \
  --candidate-dir /tmp/after_goldens \
  --out-dir /tmp/golden_diff \
  --json-out /tmp/golden_diff/summary.json
```

Pass `--html-out <file>` to override the default `<out-dir>/report.html`, `--threshold <delta>` to allow minor channel deltas, or `--include-unchanged` to include identical PNGs in the gallery. Exits `0` when all PNGs match and `1` when any PNG is changed, added, or removed.

---

## Output Metrics & Interpretation

The tool outputs the following structured diagnostics to stdout and exits `0` when all pixels are within threshold or `1` when pixels differ:

```text
------------------------------------------------------------
Visual Differential Results:
  Region Size:       50x50 (2500 px)
  Mismatched Pixels: 0 / 2500 (0.00%)
  Max Channel Delta: 0
------------------------------------------------------------
```

* **Mismatched Pixels**: Count and percentage of pixels where any RGBA channel differs beyond `--threshold`.
* **Max Channel Delta**: The largest color/alpha delta (`0..255`) across all evaluated pixels.
* **Diff Bounding Box**: Tightest rectangular bounding box enclosing all differing pixels.
* **Diff Heatmap (`DIFF_PNG`)**:
  * **Magenta (`#FF0080`)**: Highlighted pixels that differ between baseline and candidate.
  * **Dimmed Grayscale**: Matching background context for instant visual orientation.
* **Cropped Images**: When `CROP_LTRB` is set, isolated baseline and candidate crop PNGs are saved automatically for visual inspection.

## Verification

Run the standalone self-test to verify PNG encoding, decoding, cropping, and threshold behavior:

```bash
dart {skill_dir}/scripts/diff_images_test.dart
dart {skill_dir}/scripts/batch_diff_test.dart
```
