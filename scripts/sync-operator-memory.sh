#!/usr/bin/env bash
# Push any changes in operator memory to the private remote.
#
# Wired as a PostToolUse hook on Edit|Write in ~/.claude/settings.json.
# Runs async (non-blocking) — Claude doesn't wait for the push to finish.
#
# Idempotent: skips when there's nothing to commit. Safe to call after any
# tool use; cheap if the memory dir wasn't touched.

set -euo pipefail

MEMDIR="$HOME/.claude/projects/-home-cassiano-claude-code-vps-operator/memory"

[[ -d "$MEMDIR/.git" ]] || exit 0  # not initialized; nothing to back up

cd "$MEMDIR"

# Anything staged or working-tree dirty?
if [[ -z "$(git status --porcelain)" ]]; then
  exit 0
fi

git add -A
git -c user.email="willianscfa@gmail.com" -c user.name="Cassiano" \
  commit -q -m "memory: $(date -Iseconds)"
git push -q
