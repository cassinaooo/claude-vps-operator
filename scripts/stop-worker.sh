#!/usr/bin/env bash
# Stop and disable a Claude Code worker systemd unit on the VPS.
# Does NOT delete the project directory.
#
# Usage:
#   ./stop-worker.sh <project-name>
set -euo pipefail

PROJECT="${1:-}"
if [[ -z "$PROJECT" ]]; then
  echo "Usage: $0 <project-name>" >&2
  exit 1
fi

if [[ ! "$PROJECT" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Project name must match ^[a-zA-Z0-9_-]+$ (got: $PROJECT)" >&2
  exit 1
fi

HERE="$(dirname "$0")"
"$HERE/ssh-vps.sh" bash -s -- "$PROJECT" <<'REMOTE'
set -euo pipefail
SERVICE_NAME="claude-worker-$1"
systemctl --user disable --now "$SERVICE_NAME" 2>/dev/null || true
echo ">>> $SERVICE_NAME stopped and disabled."
REMOTE
