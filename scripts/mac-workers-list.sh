#!/usr/bin/env bash
# List Mac worker trees. With --remote, lists VPS workers instead (delegates to
# list-workers.sh, which needs operator credentials and a live box).
#
# Usage:  bash scripts/mac-workers-list.sh [--remote] [<canonical-clone>]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${1:-}" == "--remote" ]]; then
  [[ -f "$HOME/.ssh/claude_gcp" ]] \
    || { echo "no ~/.ssh/claude_gcp — listing VPS workers needs operator mode." >&2; exit 1; }
  # Not exec: a destroyed/stopped box surfaces as a raw gcloud IAP stack trace,
  # which reads like a bug. Add the likely cause.
  if ! bash "$SCRIPT_DIR/list-workers.sh"; then
    echo "" >&2
    echo "Could not reach the VPS — it may be stopped or destroyed. Check with:" >&2
    echo "  gcloud compute instances list --project=<your-gcp-project-id>" >&2
    exit 1
  fi
  exit 0
fi

CANON="${1:-$HOME/code/reader-app}"

if [[ ! -d "$CANON" ]]; then
  echo "No canonical clone at $CANON — run 'workers new <name>' to create the first worker." >&2
  exit 0
fi

# Skip the first entry: that's the canonical clone itself, not a worker.
MAIN=$(git -C "$CANON" rev-parse --show-toplevel 2>/dev/null)
LINES=$(git -C "$CANON" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2}' | grep -vx "$MAIN")

if [[ -z "$LINES" ]]; then
  echo "No workers yet. Create one: workers new <name>" >&2
  exit 0
fi

printf "%-22s %-26s %-7s %-6s %s\n" "WORKER" "BRANCH" "LINKED" "DEPS" "PATH"
printf "%-22s %-26s %-7s %-6s %s\n" "------" "------" "------" "----" "----"
while IFS= read -r wt; do
  [[ -n "$wt" ]] || continue
  name=$(basename "$wt")
  # Fresh workers are detached on purpose — they name their own branch later.
  branch=$(git -C "$wt" branch --show-current 2>/dev/null)
  [[ -n "$branch" ]] || branch="(detached $(git -C "$wt" rev-parse --short HEAD 2>/dev/null))"
  # LINKED = worker mode wired (this is what extension sessions read).
  [[ -f "$wt/.claude/settings.local.json" ]] && linked="yes" || linked="NO"
  [[ -d "$wt/node_modules" ]] && deps="yes" || deps="NO"
  # Truncate: worker-chosen branch names are arbitrary and long ones would
  # shove every following column out of alignment.
  [[ ${#branch} -le 26 ]] || branch="${branch:0:25}…"
  printf "%-22s %-26s %-7s %-6s %s\n" "$name" "$branch" "$linked" "$deps" "$wt"
done <<< "$LINES"
