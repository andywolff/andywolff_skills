---
name: git-worktree-management
description: >-
  Creates, inspects, isolates, and safely removes Git worktrees across parallel
  branches and parent springboard directories, including merge-status detection
  and active-session safety checks. Use when creating a sibling worktree,
  checking whether branches are merged, or cleaning up stale worktrees. Don't
  use for engine compilation or disk eviction (use flutter-engine-build) or
  broad cache cleanup (use flutter-disk-cleanup).
---

# Git Worktree Management

Create, analyze, and safely remove Git worktrees across parallel agent sessions without colliding on branches, breaking active sessions, or leaking `gclient` syncs into a parent directory.

In the script commands below, `{skill_dir}` refers to the directory containing this `SKILL.md`.

## 1. Automated Worktree Analysis

Run the bundled Dart scripts to inspect all sibling worktrees for branch names, direct or squash-merge status, base-commit age (`[SOON]` at 5–6 days and `[STALE]` at 7+ days behind upstream on unmerged branches for `@auto-submit` hygiene; override via `--max-base-age-days <n>`), dirty files, PR status (including `[return later]` comments on closed PRs), `engine/src/out` disk usage, and active agent sessions:

```bash
dart {skill_dir}/scripts/check_worktrees.dart
# Or from a parent springboard directory:
dart {skill_dir}/scripts/check_worktrees.dart --repo {primary_repo}

# List active agent sessions across all workspaces (human-readable or JSON):
dart {skill_dir}/scripts/get_active_sessions.dart
dart {skill_dir}/scripts/get_active_sessions.dart --json
```

## 2. Creating a New Sibling Worktree

Name the sibling worktree directory after the Git branch (`{branch_name}`) so directories map cleanly to branches. When working from a parent springboard directory that contains `{primary_repo}/` (such as `flutter/`) alongside sibling worktrees rather than inside a Git repo, pass `-C {primary_repo}`:

```bash
git -C {primary_repo} fetch upstream master
git -C {primary_repo} worktree add --no-track -b {branch_name} {branch_name} upstream/master
```

When skills are linked globally via `manage-personal-skills --global`, new worktrees discover them automatically with no per-worktree symlinking needed. Use per-worktree symlinking only if a repository specifically requires repo-local `.agents/skills/` links.

In lightweight framework or docs-only worktrees (without a full engine `gclient sync`):
- Run `dart pub get --enforce-lockfile` to populate `.dart_tool/package_config.json` without dirtying tracked `pubspec.lock`, and reuse a sibling worktree's cached `bin/cache/dart-sdk/bin/dart` binary for analysis and tests.
- Pass `--no-verify` to `git push` if the engine `pre-push` hook fails due to a missing synced `dart` binary or a stale `origin/master` merge-base (or update `origin/master` to match `upstream/master`).

## 3. Isolating `.gclient` in Engine Worktrees

Every sibling worktree that syncs or builds Flutter engine code must have its own root `.gclient` targeting `"name": "."` before running `gclient sync`. If `{worktree_path}/.gclient` is missing, `gclient` walks up to the parent directory and can hydrate ~27 GB into a parent `engine/src` tree instead of the worktree.

`flutter-engine-build` (`engine_build.dart`) bootstraps this file automatically when missing. If initializing a worktree manually before building, write `{worktree_path}/.gclient`:

```python
solutions = [
  {
    "managed": False,
    "name": ".",
    "url": "https://github.com/flutter/flutter.git",
    "custom_deps": {},
    "deps_file": "DEPS",
    "safesync_url": "",
  },
]
```

Track and release engine build leases using `flutter-engine-build` (always passing `--session-id {session_id}` when releasing your own lease).

## 4. Checking Merged Status Manually

When inspecting a branch manually against `upstream/master`:

1. **Direct merge check:** `git merge-base --is-ancestor {branch_name} upstream/master` (exit code `0` means fully merged).
2. **Squash-merge check:** `git cherry upstream/master {branch_name}` (all commits prefixed with `-` means merged). If parallel merges cause a false `+`, confirm the PR in `git log upstream/master --grep="{pr_or_title}"` and verify `git diff upstream/master {branch_name} -- {changed_files}` shows no unmerged changes.
3. **Fresh-branch guard:** If `git log upstream/master..{branch_name} --oneline` is empty, the branch may be newly created rather than merged. Check reflog or confirm with the user before deleting it.

## 5. Safe Removal

Before removing any worktree:

1. Check active sessions with `dart {skill_dir}/scripts/get_active_sessions.dart` and never delete a worktree hosting an active session.
2. Check closed PR intent and do not delete worktrees flagged `[return later]` without confirmation.
3. Confirm a clean working tree with `git -C {worktree_path} status --short`.
4. Remove the worktree, prune stale metadata, and delete the merged local branch:
   ```bash
   git -C {primary_repo} worktree remove {worktree_path}
   git -C {primary_repo} worktree prune
   git -C {primary_repo} branch -D {branch_name}
   ```
   > [!NOTE]
   > When removing the active session's own worktree, run `cd {primary_repo}`, `git worktree remove --force {worktree_path}`, `git worktree prune`, and `git branch -D {branch_name}` together in a single script so deleting the current working directory does not break subsequent command spawns.
