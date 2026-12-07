---
name: led-staging-run
description: >-
  Triggers and monitors LUCI Swarming staging test runs for existing or new
  Flutter PR shards via depot_tools led and bb collect, including Android
  emulator contexts and prebuilt engine artifacts. Use when launching staging
  or postsubmit-only Flutter CI shards for a PR. Don't use for local engine
  builds or tests (use validate-engine-pr) or reading already-finished build
  logs without launching a run.
---

# LUCI Staging Run (`led`)

Trigger and monitor LUCI staging runs for Flutter PR test shards using Chromium's `led` and `bb` tools from `depot_tools`.

## Prerequisites

1. Ensure Chromium's `led` (from `depot_tools`) is on `PATH`. If `led auth-info` fails with an unrecognized-flag or missing-argument error, a different `led` binary is shadowing `depot_tools/led` on `PATH`; invoke `{depot_tools}/led` directly or place `depot_tools` earlier in `PATH`.
2. Ensure any required SSO credentials for restricted builders are active, then verify `led` authentication:
   ```bash
   led auth-info
   # If not authenticated, ask the user to run: led auth-login
   ```

## 1. Launch a Staging Run

Check `.ci.yaml` for the target builder's `shard` and `contexts` properties before launching. `luci.flutter.staging` definitions frequently omit `shard` (causing `dev/bots/test.dart` to run the wrong default shard) and omit `contexts` (causing Android emulator shards to fail with `adb` not found).

Base pipeline (append conditional `led edit` flags from the table below before `led launch`):

```bash
led get-builder 'luci.flutter.staging:{builder_name}' \
  | led edit -pa git_ref='refs/pull/{pr_number}/head' \
  | led edit -pa git_url='https://github.com/flutter/flutter' \
  | led edit -pa shard='{shard_name}' \
  | led launch
```

| Scenario | Extra `led edit` Flag(s) | Why |
| :--- | :--- | :--- |
| Android emulator or instrumented shard | `led edit -p 'contexts=["android_virtual_device"]'` | Staging builder definitions often omit the AVD context required for `adb` and emulator startup. |
| Brand-new shard only in PR's `.ci.yaml` | `led edit -pa task_name='{new_task_name}'` (cloning an existing builder of the same recipe) | The new builder does not yet exist on `main`. |
| PR modifies files under `engine/` | `led edit -pa flutter_prebuilt_engine_version='{commit_sha}'` and `led edit -pa flutter_realm='flutter_archives_v2'` | Prevents 404 errors from content-aware engine hashes by pointing to prebuilt presubmit engine artifacts. |

> [!NOTE]
> Omit `led edit-recipe-bundle` unless you are actively testing local edits inside a checkout of the Flutter `recipes` repository.

## 2. Wait for Prebuilt Engine Artifacts (Engine PRs Only)

When a PR modifies `engine/`, wait for the matching host engine builder (such as `Linux linux_host_engine` or `Mac mac_host_engine`, not test-runner builders like `mac_unopt`) to finish archiving artifacts to `flutter_archives_v2` before launching framework staging shards:

```bash
bb ls -t "buildset:sha/git/{commit_sha}"
bb collect {host_engine_build_id}
```

## 3. Monitor and Report Results

`led launch` outputs JSON containing the Buildbucket build ID and task URL. Watch the build in a background task and present the clickable CI URL (`https://ci.chromium.org/b/{build_id}`) to the user:

```bash
bb collect {build_id}
```

## References

- [Running DeviceLab tests for a PR](https://github.com/flutter/flutter/blob/main/docs/infra/Running-Devicelab-Tests-For-PR.md)
