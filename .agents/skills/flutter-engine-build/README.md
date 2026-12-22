# Flutter Engine Build & Space Manager Setup Guide

This skill wraps Flutter engine builds (`et build`, `ninja`) and `gclient sync` across parallel Git worktrees so disk usage stays safely above a configurable free-space floor (default `40 GiB` plus `+10 GiB` build headroom or `+25 GiB` sync/rehydration headroom, meaning `50 GiB` effective before builds and `65 GiB` before `gclient sync`) without disrupting active sessions.

## Safety Guarantees

Before deleting anything, `engine_build.dart` enforces two-tier LRU eviction with strict ownership checks:

- **Never deletes worktree state:** In-place dehydration (shrinking a worktree by stripping synced dependencies and build outputs while keeping Git history intact) removes only `engine/src/out`, `.cipd`, `.gclient_entries`, and untracked `.gclient_entries` or Linux prebuilt paths verified via `git ls-files`. It never removes `.gclient`, Git commits, tracked files, or uncommitted edits.
- **Protects active worktrees:** Any worktree with a live build PID or a session heartbeat within the idle window (default 60 minutes) is classified `HARD_ACTIVE` and cannot be evicted or released by another session.
- **Preview before deleting:** Pass `--dry-run` on any command to preview what would be evicted or dehydrated without modifying disk state.

Use `flutter-engine-build` for automated build-time admission, leasing, and dehydration. Use the companion [flutter-disk-cleanup](../flutter-disk-cleanup/SKILL.md) skill for one-off interactive disk audits and global IDE, Xcode, Dart, or Gradle cache cleanup.

## Prerequisites

- Dart SDK 3.5 or newer (`dart` on `PATH`)
- `git` and Chromium `depot_tools` (`gclient`, `ninja`)
- Parallel Flutter Git worktrees stored as siblings under one parent directory (for example `~/worktrees/flutter`, `~/worktrees/flutter-pr-1`, and so on). Do not place a `.gclient` file in the shared parent directory. Each worktree uses its own root `.gclient` (`"name": "."`), which `engine_build.dart` auto-bootstraps if missing when running `gclient sync` or auto-rehydration.

## Quick Start (No Hooks Required)

You can adopt the skill safely with `engine_build.dart` alone before wiring up optional lifecycle hooks.

1. Clone this repository anywhere on your machine and initialize Dart package metadata once:

```sh
git clone https://github.com/andywolff/andywolff_skills.git /path/to/andywolff_skills
(cd /path/to/andywolff_skills/.agents/skills/flutter-engine-build/scripts && dart pub get)
```

2. Register just `flutter-engine-build` (and optionally `flutter-disk-cleanup`) in your global agent `skills.json` (for example `~/.gemini/config/skills.json`) using `include_only`:

```json
{
  "entries": [
    {
      "path": "/path/to/andywolff_skills/.agents/skills",
      "include_only": [
        "flutter-engine-build",
        "flutter-disk-cleanup"
      ]
    }
  ]
}
```

3. If your clone is not a sibling of your Flutter worktrees, export `FLUTTER_WORKTREES_DIR` in your shell profile (or pass `--parent-dir <dir>` on each command):

```sh
export FLUTTER_WORKTREES_DIR="/path/to/your/flutter-worktrees-parent"
```

4. Run a read-only status check and a dry-run build preview (passing your worktree directory name or path to `--workspace`):

```sh
dart /path/to/andywolff_skills/.agents/skills/flutter-engine-build/scripts/engine_build.dart --status

dart /path/to/andywolff_skills/.agents/skills/flutter-engine-build/scripts/engine_build.dart \
  --workspace flutter-pr-1 --dry-run -- et build -c host_debug_unopt
```

## Optional: Standing Rule and Compiled Lifecycle Hook

Once the manual wrapper works as expected, you can enable automatic enforcement and session heartbeats across agent turns.

1. Register [flutter-engine-builds.md](../../../flutter-engine-builds.md) in your global `rules.json` (for example `~/.gemini/config/rules.json`) so agents automatically wrap engine builds with `engine_build.dart` and release their lease when finished:

```json
{
  "entries": [
    {
      "path": "/path/to/andywolff_skills",
      "include_only": [
        "flutter-engine-builds.md"
      ]
    }
  ]
}
```

2. Compile [session_hook.dart](scripts/session_hook.dart) to a native binary once for fast (~10-20 ms) hook execution:

```sh
mkdir -p ~/.cache/flutter_engine_build
dart compile exe \
  /path/to/andywolff_skills/.agents/skills/flutter-engine-build/scripts/session_hook.dart \
  -o ~/.cache/flutter_engine_build/session_hook
```

3. Merge [hooks.json.example](hooks.json.example) into your agent's `hooks.json`. Replace `~` with the absolute path to `~/.cache/flutter_engine_build/session_hook`. The example uses a top-level hook group key (`flutter-engine-session-lease`) and tool matchers for `run_command`, `edit_file`, `write_file`, `replace_file_content`, and `multi_replace_file_content`; adapt the schema and matcher names if your agent harness differs (`session_hook.dart` inspects `CommandLine` and `command` fields to skip read-only shell commands across harnesses).

## Tuning and Troubleshooting

- **Disk floor, headroom, and idle window:** Pass `--min-free-gb <n>` (default `40` GiB), `--headroom-gb <n>` (default `10` GiB for builds, `25` GiB for `gclient sync` and rehydration), and `--idle-minutes <n>` (default `60`) to match smaller laptops or larger workstations.
- **Custom tool locations:** Set `DEPOT_TOOLS_DIR` if `depot_tools` is not on `PATH`, under `~/depot_tools`, or under `~/Projects/depot_tools`.
- **Cross-session notifications:** Set `AGENT_NOTIFY_CMD` (or pass `--notify-cmd <cmd>`) if you want `--request-handoff` and `--notify-waiters` to ping another active agent session. It is invoked as `<cmd> "<target-session-id>" "<message>"`. For `Stop`-hook notifications, `AGENT_NOTIFY_CMD` must be set in the agent harness environment (not only in an interactive shell profile). When unset, requests are logged without calling an external binary.
- **Stale lease recovery (human override):** Agents are blocked from releasing or dehydrating another session's lease. If a crashed session left behind a stale lease, a human can override it explicitly with `--release --workspace <name> --force`.
- **Run the test suite:**

```sh
dart --suppress-analytics analyze \
  /path/to/andywolff_skills/.agents/skills/flutter-engine-build/scripts/ \
  /path/to/andywolff_skills/.agents/skills/flutter-disk-cleanup/scripts/
dart /path/to/andywolff_skills/.agents/skills/flutter-engine-build/scripts/test/flutter_engine_build_test.dart
```
