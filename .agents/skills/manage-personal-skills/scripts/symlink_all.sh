#!/bin/bash

# Exit on error
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DEFAULT_SKILLS_REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd -P)"
DEFAULT_PARENT_DIR="$(cd "$DEFAULT_SKILLS_REPO_ROOT/.." && pwd -P)"

SKILLS_REPO_ROOT="${SKILLS_REPO_ROOT:-$DEFAULT_SKILLS_REPO_ROOT}"
PARENT_DIR="${PARENT_DIR:-$DEFAULT_PARENT_DIR}"

# Support `--global [--config-dir <dir>] [--skills <a,b,c>]` to register curated
# skills in `skills.json` and standing rules in `rules.json` inside a global
# agent config directory (default: ${AGENT_CONFIG_DIR:-$HOME/.gemini/config})
# without per-worktree setup.
if [ "$1" = "--global" ]; then
  shift
  CONFIG_DIR="${AGENT_CONFIG_DIR:-$HOME/.gemini/config}"
  SELECTED_SKILLS=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --config-dir)
        CONFIG_DIR="$2"
        shift 2
        ;;
      --skills)
        SELECTED_SKILLS="$2"
        shift 2
        ;;
      *)
        echo "Error: Unknown --global argument: $1" >&2
        exit 1
        ;;
    esac
  done

  SKILLS_SOURCE="$SKILLS_REPO_ROOT/.agents/skills"
  SKILLS_JSON="$CONFIG_DIR/skills.json"
  SKILLS_DIR="$CONFIG_DIR/skills"
  RULES_JSON="$CONFIG_DIR/rules.json"
  RULES_DIR="$CONFIG_DIR/rules"
  mkdir -p "$CONFIG_DIR"

  echo "Registering personal skills in $SKILLS_JSON..."
  python3 - "$SKILLS_JSON" "$SKILLS_SOURCE" "$SELECTED_SKILLS" "$SKILLS_DIR" <<'PY'
import json
import os
import sys
from pathlib import Path

skills_json = Path(sys.argv[1])
skills_source = os.path.normpath(sys.argv[2])
selected_raw = sys.argv[3]
skills_dir = Path(sys.argv[4])

if skills_json.exists():
    data = json.loads(skills_json.read_text(encoding="utf-8"))
else:
    data = {}

entries = data.get("entries")
if not isinstance(entries, list):
    entries = []

new_entry = {"path": skills_source}
if selected_raw:
    include_only = []
    for skill_name in selected_raw.split(","):
        skill_name = skill_name.strip()
        if not skill_name:
            continue
        skill_path = Path(skills_source) / skill_name
        if skill_path.is_dir():
            print(f"  - {skill_name}")
            include_only.append(skill_name)
        else:
            print(f"Warning: Skill not found: {skill_path}", file=sys.stderr)
    new_entry["include_only"] = include_only
else:
    for child in sorted(Path(skills_source).iterdir()):
        if child.is_dir():
            print(f"  - {child.name}")

replaced = False
for idx, entry in enumerate(entries):
    if isinstance(entry, dict) and os.path.normpath(entry.get("path", "")) == skills_source:
        entries[idx] = new_entry
        replaced = True
        break
if not replaced:
    entries.append(new_entry)

data["entries"] = entries
skills_json.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

# Remove any legacy symlinks under config/skills/ pointing into this repo.
if skills_dir.is_dir():
    source_prefix = os.path.realpath(skills_source) + os.sep
    for item in sorted(skills_dir.iterdir()):
        if item.is_symlink() and os.path.realpath(item).startswith(source_prefix):
            print(f"  - Removing legacy symlink: {item}")
            item.unlink()
PY

  echo "Registering standing rules in $RULES_JSON..."
  python3 - "$RULES_JSON" "$SKILLS_REPO_ROOT" "$RULES_DIR" <<'PY'
import json
import os
import sys
from pathlib import Path

rules_json = Path(sys.argv[1])
repo_root = os.path.normpath(sys.argv[2])
rules_dir = Path(sys.argv[3])

candidate_rules = [
    "communication.md",
    "flutter-engine-builds.md",
    "writing-style.md",
]
include_only = []
for rule_file in candidate_rules:
    if (Path(repo_root) / rule_file).is_file():
        print(f"  - {rule_file}")
        include_only.append(rule_file)

if rules_json.exists():
    data = json.loads(rules_json.read_text(encoding="utf-8"))
else:
    data = {}

entries = data.get("entries")
if not isinstance(entries, list):
    entries = []

if include_only:
    new_entry = {"path": repo_root, "include_only": include_only}
    replaced = False
    for idx, entry in enumerate(entries):
        if isinstance(entry, dict) and os.path.normpath(entry.get("path", "")) == repo_root:
            entries[idx] = new_entry
            replaced = True
            break
    if not replaced:
        entries.append(new_entry)

data["entries"] = entries
rules_json.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

# Remove any legacy symlinks under config/rules/ pointing into this repo.
if rules_dir.is_dir():
    repo_prefix = os.path.realpath(repo_root) + os.sep
    for item in sorted(rules_dir.iterdir()):
        if item.is_symlink() and os.path.realpath(item).startswith(repo_prefix):
            print(f"  - Removing legacy symlink: {item}")
            item.unlink()
PY

  echo "Done registering global skills and rules in $CONFIG_DIR."
  exit 0
fi

# Parse optional parameter or auto-detect all worktrees
TARGET_REPOS=()
if [ -n "$1" ]; then
  TARGET_REPOS+=("$1")
else
  for d in "$PARENT_DIR"/flutter*; do
    if [ -d "$d" ]; then
      TARGET_REPOS+=("$d")
    fi
  done
fi

# Resolve list of source directories containing skills
SOURCES=()
if [ -f "$SKILLS_REPO_ROOT/skills_sources.txt" ]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Skip empty lines and comments
    if [[ -n "$line" && ! "$line" =~ ^# ]]; then
      trimmed=$(echo "$line" | xargs)
      # Resolve relative paths against SKILLS_REPO_ROOT, expand tilde if present
      if [[ "$trimmed" =~ ^~ ]]; then
        trimmed="${trimmed/#\~/$HOME}"
      elif [[ "$trimmed" != /* ]]; then
        trimmed="$SKILLS_REPO_ROOT/$trimmed"
      fi
      if [ -d "$trimmed" ]; then
        SOURCES+=("$trimmed")
      else
        echo "Warning: Configured source directory not found: $trimmed"
      fi
    fi
  done < "$SKILLS_REPO_ROOT/skills_sources.txt"
else
  DEFAULT_DIR="$SKILLS_REPO_ROOT/.agents/skills"
  if [ -d "$DEFAULT_DIR" ]; then
    SOURCES+=("$DEFAULT_DIR")
  fi
fi

if [ ${#SOURCES[@]} -eq 0 ]; then
  echo "Error: No valid source directories found."
  exit 1
fi

for TARGET_REPO in "${TARGET_REPOS[@]}"; do
  # Resolve absolute path of TARGET_REPO
  TARGET_REPO_ABS=$(cd "$TARGET_REPO" && pwd -P)
  SKILLS_REPO_ROOT_ABS=$(cd "$SKILLS_REPO_ROOT" && pwd -P)

  if [ "$TARGET_REPO_ABS" = "$SKILLS_REPO_ROOT_ABS" ]; then
    echo "Skipping $TARGET_REPO (cannot symlink skills to the central skills repository itself)"
    continue
  fi

  FLUTTER_DIR="$TARGET_REPO/.agents/skills"
  
  # Check if target repository has .agents/skills directory
  if [ ! -d "$FLUTTER_DIR" ]; then
    echo "Skipping $TARGET_REPO (no .agents/skills folder)"
    continue
  fi
  
  for SOURCE_DIR in "${SOURCES[@]}"; do
    # Skip if source directory is identical to target directory or inside target repo
    SOURCE_DIR_ABS=$(cd "$SOURCE_DIR" && pwd -P)
    FLUTTER_DIR_ABS=$(cd "$FLUTTER_DIR" && pwd -P)
    if [ "$SOURCE_DIR_ABS" = "$FLUTTER_DIR_ABS" ] || [[ "$SOURCE_DIR_ABS" == "$TARGET_REPO_ABS"* ]]; then
      echo "Skipping source directory $SOURCE_DIR (source matches or is inside target repository)"
      continue
    fi
    echo ""
    echo "🔗 Symlinking skills from $SOURCE_DIR to $FLUTTER_DIR..."
    
    # Loop through each directory in SOURCE_DIR
    for skill_path in "$SOURCE_DIR"/*; do
      if [ -d "$skill_path" ]; then
        skill_name=$(basename "$skill_path")
        symlink_path="$FLUTTER_DIR/personal-$skill_name"
        
        echo "  - Creating symlink for: personal-$skill_name"
        ln -sfn "$skill_path" "$symlink_path"
      fi
    done
  done
  
  echo "🔗 Symlinking worklog.md, AGENTS.md, and rules to $TARGET_REPO..."
  
  # Symlink worklog.md
  if [ -f "$SKILLS_REPO_ROOT/worklog.md" ]; then
    echo "  - Creating symlink for: worklog.md"
    ln -sfn "$SKILLS_REPO_ROOT/worklog.md" "$TARGET_REPO/worklog.md"
  fi
  
  # Symlink .agents/AGENTS.md
  if [ -f "$SKILLS_REPO_ROOT/.agents/AGENTS.md" ]; then
    echo "  - Creating symlink for: .agents/AGENTS.md"
    mkdir -p "$TARGET_REPO/.agents"
    ln -sfn "$SKILLS_REPO_ROOT/.agents/AGENTS.md" "$TARGET_REPO/.agents/AGENTS.md"
  fi

  # Symlink communication.md rule
  if [ -f "$SKILLS_REPO_ROOT/communication.md" ]; then
    echo "  - Creating symlink for: .agents/rules/communication.md"
    mkdir -p "$TARGET_REPO/.agents/rules"
    ln -sfn "$SKILLS_REPO_ROOT/communication.md" "$TARGET_REPO/.agents/rules/communication.md"
  fi
  
  # Configure Git local exclusions
  if [ -e "$TARGET_REPO/.git" ]; then
    GIT_COMMON_RELATIVE=$(git -C "$TARGET_REPO" rev-parse --git-common-dir)
    if [[ "$GIT_COMMON_RELATIVE" != /* ]]; then
      GIT_COMMON_DIR="$TARGET_REPO/$GIT_COMMON_RELATIVE"
    else
      GIT_COMMON_DIR="$GIT_COMMON_RELATIVE"
    fi
    EXCLUDE_FILE="$GIT_COMMON_DIR/info/exclude"
    
    echo "⚙️ Configuring local Git exclusions in $EXCLUDE_FILE..."
    mkdir -p "$(dirname "$EXCLUDE_FILE")"
    
    if ! grep -q "/worklog.md" "$EXCLUDE_FILE"; then
      echo "/worklog.md" >> "$EXCLUDE_FILE"
    fi
    
    if ! grep -q "/.agents/AGENTS.md" "$EXCLUDE_FILE"; then
      echo "/.agents/AGENTS.md" >> "$EXCLUDE_FILE"
    fi

    if ! grep -q "/.agents/rules/communication.md" "$EXCLUDE_FILE"; then
      echo "/.agents/rules/communication.md" >> "$EXCLUDE_FILE"
    fi
  fi
done

echo ""
echo "✨ Done setting up worklogs, skills, and rules across all repositories!"

