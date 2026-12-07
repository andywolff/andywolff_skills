---
name: manage-personal-skills
description: >-
  Scaffolds new personal agent skills and symlinks curated skills and standing
  rules globally into agent config (--global) or per Git worktree. Use when
  creating a new personal skill, linking skills and rules globally across
  workspaces, or syncing repo-local skill symlinks. Don't use for managing Git
  worktree branches (use git-worktree-management) or evaluating central catalog
  skills.
---

# Manage Personal Skills

Scaffold new personal skills in your central skills repository and link them (along with standing rules) into your global agent config directory or into individual Git worktrees.

In the commands below, `{skill_dir}` refers to the directory containing this `SKILL.md`.

## 1. Create a New Skill

Scaffold a new kebab-case skill under `.agents/skills/{skill_name}/`:

```bash
dart {skill_dir}/scripts/create_skill.dart \
  --name "{skill_name}" \
  --description "{capability_and_triggers}"
```

## 2. Symlink Globally into Agent Config (Default)

For multi-worktree setups and parent springboard directories, link curated skills and standing rules once into your global agent config directory (default `${AGENT_CONFIG_DIR:-$HOME/.gemini/config}`). Globally linked skills keep their plain `{skill_name}` directory names and work automatically across freshly created worktrees without per-worktree setup:

```bash
# Link a curated subset of skills plus standing rules globally:
{skill_dir}/scripts/symlink_all.sh --global \
  --skills {skill_a},{skill_b}

# Or link every skill in the central repository globally:
{skill_dir}/scripts/symlink_all.sh --global
```

Pass `--config-dir {config_dir}` to target a non-default agent configuration directory.

## 3. Escape Hatch: Per-Worktree Repo-Local Symlinks

If a specific repository or tool does not read global agent config and requires links inside `{target_repo}/.agents/skills/`, run `symlink_all.sh` without `--global`. Per-worktree links add a `personal-` prefix (`personal-{skill_name}`) to avoid colliding with upstream repository skills and add local `.git/info/exclude` entries automatically:

```bash
{skill_dir}/scripts/symlink_all.sh {target_repo_path}
```

To link an external third-party skills repository into a single worktree without copying files:

```bash
ln -s {external_skills_dir}/{skill_name} {target_repo}/.agents/skills/personal-{skill_name}
```
