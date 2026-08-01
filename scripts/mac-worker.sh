#!/usr/bin/env bash
# Create a ready-to-work Mac worker from scratch, in one step.
#
# Usage:  bash scripts/mac-worker.sh <name> [<repo-url>]
#
# Gives worker <name> its own git WORKTREE (not a clone) at ~/code/<name> on
# branch feature/<name>, installs dependencies, and puts it in worker mode via
# mac-link-worker.sh. Idempotent: re-running on an existing worker re-links it
# (picking up rotated tokens) and leaves the tree alone.
#
# CONTRACT: every human-facing line goes to stderr; the worker path is the ONLY
# thing on stdout. That's what lets the `worker` zsh function cd into it:
#   worker() { local d; d="$(bash .../mac-worker.sh "$@")" && cd "$d"; }
# A script cannot change its parent shell's directory, so the function must.
#
# Worktrees over clones: one canonical clone holds the object store, so a new
# worker costs seconds instead of a full history download, and `git worktree
# list` shows the whole fleet. Each tree still gets its own node_modules.
set -euo pipefail

log() { echo "$@" >&2; }
die() { echo "ERROR: $*" >&2; exit 1; }

NAME="${1:-}"
REPO_URL="${2:-git@github.com:cassinaooo/reader-app.git}"

[[ -n "$NAME" ]] || die "usage: mac-worker.sh <name> [<repo-url>]"
# Same charset as start-worker.sh on the VPS. Also keeps the name safe as both
# a directory and a branch component.
[[ "$NAME" =~ ^[a-zA-Z0-9_-]+$ ]] || die "name must match ^[a-zA-Z0-9_-]+\$ (got: $NAME)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODE_DIR="$HOME/code"
REPO_NAME="$(basename "$REPO_URL" .git)"
CANON="$CODE_DIR/$REPO_NAME"     # canonical clone: holds the objects
TREE="$CODE_DIR/$NAME"           # this worker's working tree
BRANCH="feature/$NAME"

[[ "$TREE" != "$CANON" ]] || die "worker name '$NAME' collides with the canonical clone at $CANON"

# --- 1. Canonical clone (only downloaded once, ever) --------------------------
if [[ ! -e "$CANON" ]]; then
  log ">>> Cloning $REPO_URL → $CANON (first time only)"
  mkdir -p "$CODE_DIR"
  git clone -q "$REPO_URL" "$CANON"
else
  (cd "$CANON" && git rev-parse --is-inside-work-tree >/dev/null 2>&1) \
    || die "$CANON exists but is not a git repo"
fi

log ">>> Fetching origin"
git -C "$CANON" fetch -q --prune origin

# --- 2. Worktree --------------------------------------------------------------
# Reuse an existing worktree rather than failing — re-running is how you pick up
# rotated tokens (step 4 re-renders settings.local.json).
if [[ -e "$TREE" ]]; then
  git -C "$CANON" worktree list --porcelain | grep -qx "worktree $TREE" \
    || die "$TREE exists but is not a worktree of $CANON — move it or pick another name"
  log ">>> Reusing existing worktree $TREE ($(git -C "$TREE" branch --show-current))"
else
  # Branch may already exist (locally or on origin) if this worker is being
  # rebuilt; check that out instead of erroring on a duplicate branch.
  if git -C "$CANON" show-ref --verify -q "refs/heads/$BRANCH"; then
    log ">>> Adding worktree $TREE on existing branch $BRANCH"
    git -C "$CANON" worktree add -q "$TREE" "$BRANCH"
  elif git -C "$CANON" show-ref --verify -q "refs/remotes/origin/$BRANCH"; then
    log ">>> Adding worktree $TREE tracking origin/$BRANCH"
    git -C "$CANON" worktree add -q --track -b "$BRANCH" "$TREE" "origin/$BRANCH"
  else
    log ">>> Adding worktree $TREE on new branch $BRANCH (off origin/main)"
    git -C "$CANON" worktree add -q -b "$BRANCH" "$TREE" origin/main
  fi
fi

# --- 3. Dependencies ----------------------------------------------------------
# Each worktree needs its own node_modules (not shared with the canonical clone).
if [[ -f "$TREE/package.json" ]]; then
  if [[ -d "$TREE/node_modules" ]]; then
    log ">>> node_modules present — skipping install (delete it to force a reinstall)"
  else
    log ">>> Installing dependencies (this is the slow part)..."
    # npm ci is reproducible and faster from a lockfile; fall back for repos
    # whose lockfile is out of sync, where ci refuses to run at all.
    (cd "$TREE" && { npm ci >&2 2>/dev/null || npm install >&2; })
  fi
else
  log ">>> No package.json — skipping dependency install"
fi

# --- 4. Worker mode -----------------------------------------------------------
# Memory symlink, .envrc, settings.local.json (worker env + deny list + hook).
bash "$SCRIPT_DIR/mac-link-worker.sh" "$TREE" >&2

log ""
log ">>> Worker '$NAME' ready — $TREE on $BRANCH"
log "    open a session here, or: code \"$TREE\""

# The one line on stdout: the shell function cds to this.
echo "$TREE"
