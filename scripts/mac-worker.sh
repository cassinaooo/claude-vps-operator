#!/usr/bin/env bash
# Create a ready-to-work Mac worker from scratch, in one step.
#
# Usage:  bash scripts/mac-worker.sh [--remote] [--no-verify] <name> [<repo-url>]
#
#   --remote     create the worker ON THE VPS (systemd unit, driven from
#                claude.ai/code) instead of locally. Nothing lands on the Mac,
#                so stdout stays empty and the `worker` function won't cd.
#   --no-verify  skip the post-setup environment checks.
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

REMOTE=0
VERIFY=1
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --remote)    REMOTE=1 ;;
    --no-verify) VERIFY=0 ;;
    *)           die "unknown flag: $1 (want --remote, --no-verify)" ;;
  esac
  shift
done

NAME="${1:-}"
REPO_URL="${2:-git@github.com:cassinaooo/reader-app.git}"

[[ -n "$NAME" ]] || die "usage: mac-worker.sh [--remote] [--no-verify] <name> [<repo-url>]"
# Same charset as start-worker.sh on the VPS. Also keeps the name safe as both
# a directory and a branch component.
[[ "$NAME" =~ ^[a-zA-Z0-9_-]+$ ]] || die "name must match ^[a-zA-Z0-9_-]+\$ (got: $NAME)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- --remote: hand off to the VPS -------------------------------------------
# A remote worker is a systemd unit + clone ON THE BOX, driven from
# claude.ai/code — nothing lands on this Mac, so there is no directory to cd
# into and stdout stays EMPTY (that's how the `worker` function knows).
# This needs OPERATOR credentials (the VPS SSH key), not worker credentials.
if [[ "$REMOTE" == 1 ]]; then
  [[ -f "$HOME/.ssh/claude_gcp" ]] \
    || die "no ~/.ssh/claude_gcp — remote workers need operator mode: bash scripts/mac-operator-bootstrap.sh"
  [[ -x "$SCRIPT_DIR/start-worker.sh" || -f "$SCRIPT_DIR/start-worker.sh" ]] \
    || die "missing $SCRIPT_DIR/start-worker.sh"

  log ">>> Starting REMOTE worker '$NAME' on the VPS..."
  bash "$SCRIPT_DIR/start-worker.sh" "$NAME" "$REPO_URL" >&2
  log ""
  log ">>> Remote worker '$NAME' started on claude-code-vps."
  log "    Connect from claude.ai/code — use '+ New session' to avoid stale routing."
  log "    Nothing was created on this Mac; there's no local directory to open."
  log "    NOTE: after a VM recreate, the box needs /login before workers run."
  exit 0
fi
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

# --- 5. Verify ----------------------------------------------------------------
# Advisory: a failed check must not stop you entering a tree that exists, so the
# exit code is swallowed. Wiring credentials without checking them is how a
# broken 403 wall goes unnoticed until an agent reads something it shouldn't.
if [[ "$VERIFY" == 1 ]]; then
  bash "$SCRIPT_DIR/mac-verify-worker.sh" "$TREE" || true
fi

log ""
log ">>> Worker '$NAME' ready — $TREE on $BRANCH"
log "    open a session here, or: code \"$TREE\""

# The one line on stdout: the shell function cds to this.
echo "$TREE"
