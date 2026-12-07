---
name: git-worktree-management
description: >-
  Use this skill when the user wants to create, analyze, clean up, or manage
  Git worktrees (including symlinking skills and bootstrapping gclient).
---

# Git Worktree Management

Use this skill to create, configure, analyze, and safely remove Git worktrees,
including symlinking agent skills and bootstrapping gclient.

## 0. Automated Worktree Analysis

You can execute the built-in Dart script to automatically evaluate all active
worktrees, including their branch names, merge status (detecting both
direct and squash/patch merges), dirty/clean files count, pull request
status (via the `gh` CLI, including detecting comments indicating intent
to return or reopen closed PRs), and active Jetski agent sessions:

```sh
# From central repository:
dart .agents/skills/git-worktree-management/scripts/check_worktrees.dart

# Or from target worktree:
dart .agents/skills/personal-git-worktree-management/scripts/check_worktrees.dart
```

To list only active Jetski conversations and orchestrators across all workspaces:
```sh
# Human-readable table:
dart .agents/skills/git-worktree-management/scripts/get_active_sessions.dart

# JSON output for scripting:
dart .agents/skills/git-worktree-management/scripts/get_active_sessions.dart --json
```

## 1. List Active Worktrees

List all active worktrees to find sibling directories and their associated
branches:
```sh
git worktree list
```

## 2. Check Merged Status

For each non-main branch checked out in a worktree, check if it has been
merged upstream (`upstream/master`):

1. **Direct Merge Check**:
   Check if the branch is a direct ancestor of upstream:
   ```sh
   git merge-base --is-ancestor <branch-name> upstream/master
   ```
   If this exit code is `0`, the branch is fully merged.

2. **Patch-Equivalent (Squash Merge) Check**:
   If the branch is not a direct ancestor, check if the commits have been
   squashed and merged under different commit hashes:
   ```sh
   git cherry upstream/master <branch-name>
   ```
   - Commits prefixed with `-` are already present upstream.
   - Commits prefixed with `+` are not present upstream.
   If all commits are prefixed with `-`, the changes are fully merged.

   > [!NOTE]
   > `git cherry` may report `+` (not merged) even if the changes *are* merged
   > upstream, if the local branch was never rebased to include overlapping/
   > conflicting changes from another parallel branch that has also merged.
   > If this occurs:
   > 1. Search the upstream/master commit log (e.g., using
   >    `git log upstream/master --grep="PR-number-or-title"`) to confirm the
   >    PR was merged.
   > 2. Determine which files were modified on the branch:
   >    `git diff --name-only upstream/master...<branch-name>`.
   > 3. Diff only those files against master:
   >    `git diff upstream/master <branch-name> -- <changed-files>`.
   >    If the diff is empty or only contains changes introduced by other
   >    merged PRs, the branch has been successfully merged.

3. **Identify New/Fresh Branches**:
   If a branch has no commits ahead of upstream
   (`git log upstream/master..<branch-name> --oneline` is empty), it is
   identical to upstream.
   > [!IMPORTANT]
   > A branch identical to `upstream/master` with zero commits ahead may be a
   > newly created branch for upcoming work rather than a merged branch.
   > Always verify with the user or check the branch's reflog before
   > cleaning it up.

## 3. Safe Removal

To clean up a worktree:

1. **Check Active Sessions**:
   Ensure no running Jetski processes or active agent orchestrators are
   attached:
   ```sh
   dart .agents/skills/git-worktree-management/scripts/get_active_sessions.dart
   ```
   Do not delete worktrees hosting active sessions or orchestrators.

2. **Check Closed PR Intent**:
   If a worktree's PR is closed but flagged with `[return later]`, do not
   remove it without confirming with the user, as the author noted plans
   to revisit, pause, or reopen the work.

3. **Check Status**:
   Verify there are no uncommitted or modified tracked files in the worktree:
   ```sh
   git -C <worktree-path> status --short
   ```

4. **Remove the Worktree**:
   ```sh
   git worktree remove <worktree-path>
   ```

5. **Prune Deleted Worktrees**:
   If you manually deleted any worktree directories without using git commands,
   prune their metadata:
   ```sh
   git worktree prune
   ```

6. **Delete the Local Branch**:
   If the branch is fully merged and no longer needed:
   ```sh
   git branch -D <branch-name>
   ```

## 4. Creating a New Worktree & Symlinking Skills

When switching branches or running multiple agents concurrently, use Git
worktrees to prevent concurrent access conflicts. Each active branch/agent runs
in its own dedicated worktree sibling directory.

### Naming and Parent-Directory Springboard Layout
* **Naming**: The checkout worktree directory name should match the Git branch
  name (e.g., branch `my-feature` should be checked out in a directory named
  `my-feature` under the project sibling folder). This makes it easy to
  associate/map directories to active branches.
* **Parent-directory springboard**: When working from a parent folder that
  contains `flutter/` alongside sibling worktrees (rather than inside a Git
  checkout), always pass `-C flutter` when running worktree commands:
  ```sh
  git -C flutter fetch upstream master
  git -C flutter worktree add --no-track -b <branch> <branch> upstream/master
  ```

### Symlinked Skills Setup

When checking out a new git worktree, local untracked symlinks in
`.agents/skills/` (pointing to `andywolff_skills` or `kevmoo_skills`) are
not automatically created in the new worktree directory. 

To resolve this, run the symlinking script from the
`personal-manage-personal-skills` skill:
```sh
.agents/skills/personal-manage-personal-skills/scripts/symlink_all.sh <worktree-path>
```
For more details, see the [manage-personal-skills](../manage-personal-skills/SKILL.md) skill.

### Session Lease Marker Fallback

If the `flutter-engine-build` lifecycle hook (`session_hook.dart`) is not
installed, stamp `<gitdir>/agent_session.json` when creating or claiming a
worktree (and release it with `engine_build.dart --release` when done) so
disk-space eviction never dehydrates an actively used workspace:

```sh
GIT_DIR=$(git -C <worktree-path> rev-parse --absolute-git-dir)
printf '{"sessionId":"%s","branch":"%s","state":"busy","lastHeartbeat":"%s"}\n' \
  "<session-id>" "$(git -C <worktree-path> branch --show-current)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  > "$GIT_DIR/agent_session.json"
```

## 5. Bootstrapping `.gclient` in an Engine Worktree

Every sibling worktree that will sync or compile Flutter engine code **must**
have its own `.gclient` file at the root of the worktree with `"name": "."`
before running `gclient sync`.

> [!CAUTION]
> **Do NOT rely on a parent-directory `.gclient`:** If `<worktree>/.gclient`
> is missing, `gclient` walks up to the parent directory. When the parent
> `.gclient` targets `"name": "flutter"`, `gclient sync` will silently hydrate
> ~27 GB into the parent folder's `engine/src` instead of your worktree.

Create `<worktree>/.gclient` immediately when setting up an engine worktree
(note that `engine_build.dart` also bootstraps this file automatically if
missing):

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

> [!NOTE]
> **gclient sync Execution Time:**
> Running `gclient sync -D` on a new worktree typically takes between 2 to 5 minutes to download all third-party dependencies (such as Dart SDK, Skia, swiftshader, and Vulkan tools) from scratch, as they are not shared directly by git worktree checkout.

