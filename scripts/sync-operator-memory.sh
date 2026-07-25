#!/usr/bin/env bash
# Push any changes in operator memory to the private remote
# (cassinaooo/claude-operator-memory).
#
# Wired as a PostToolUse hook on Edit|Write in the REPO's .claude/settings.json
# (project scope — portable across hosts; paths via $CLAUDE_PROJECT_DIR).
# Runs async (non-blocking) — Claude doesn't wait for the push to finish.
#
# Multi-host aware (WSL + Mac both run operators): pull --rebase before
# pushing so the two hosts' memory clones converge through the remote. On a
# rebase conflict we abort and leave the local changes uncommitted — the next
# operator session sees the dirty state and resolves by hand. A memory hook
# must never block or destroy local edits.
#
# Idempotent: skips when there's nothing to commit. Cheap if memory untouched.

set -euo pipefail

# Derive the memory dir from the project dir Claude Code exposes to hooks
# (fallback: cwd, which hooks run in). Mangling mirrors Claude Code:
# absolute path, '/' and '.' → '-', leading '-'.
PROJ="${CLAUDE_PROJECT_DIR:-$PWD}"
MANGLED=$(echo "$PROJ" | tr '/.' '--')
MEMDIR="$HOME/.claude/projects/$MANGLED/memory"

[[ -d "$MEMDIR/.git" ]] || exit 0  # not initialized; nothing to back up

cd "$MEMDIR"

# Anything staged or working-tree dirty?
if [[ -z "$(git status --porcelain)" ]]; then
  # Still fetch remote updates written by the other host so this session
  # reads fresh memory next time.
  git pull --rebase -q 2>/dev/null || true
  exit 0
fi

git add -A
git -c user.email="willianscfa@gmail.com" -c user.name="Cassiano" \
  commit -q -m "memory: $(hostname -s) $(date -Iseconds)"
git pull --rebase -q 2>/dev/null || { git rebase --abort 2>/dev/null || true; }
git push -q 2>/dev/null || echo "WARN: memory push failed (offline or diverged) — will retry on next edit" >&2
