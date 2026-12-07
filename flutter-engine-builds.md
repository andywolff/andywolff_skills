---
trigger: always_on
---

# Flutter Engine Builds & Disk Space

Whenever running Flutter engine builds (`et build`, `ninja`) or `gclient sync` inside a Flutter worktree, load and follow the `flutter-engine-build` skill and wrap the command with `engine_build.dart` so the 40 GB free-space floor, automatic rehydration, and session leases stay synchronized.

After engine builds and tests finish or a PR is pushed for review, release your own worktree lease with `engine_build.dart --release --workspace <name> --session-id <session-id> --notify-waiters` so the worktree becomes immediately evictable if another session needs disk space.
