#!/usr/bin/env bash
# Usage: ./start-worker.sh <project-name> [<git-repo-url>]
set -euo pipefail

PROJECT="${1:-}"
REPO_URL="${2:-}"

if [[ -z "$PROJECT" ]]; then
  echo "Usage: $0 <project-name> [<git-repo-url>]" >&2
  exit 1
fi

if [[ ! "$PROJECT" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Project name must match ^[a-zA-Z0-9_-]+$ (got: $PROJECT)" >&2
  exit 1
fi

HERE="$(dirname "$0")"

"$HERE/ssh-vps.sh" bash -s -- "$PROJECT" "$REPO_URL" <<'REMOTE'
set -euo pipefail

PROJECT="$1"
REPO_URL="${2:-}"
PROJECT_DIR="$HOME/projects/$PROJECT"
SERVICE_NAME="claude-worker-$PROJECT"
UNIT_PATH="$HOME/.config/systemd/user/$SERVICE_NAME.service"

mkdir -p "$HOME/projects" "$HOME/.config/systemd/user"

if [[ ! -d "$PROJECT_DIR" ]]; then
  if [[ -n "$REPO_URL" ]]; then
    echo ">>> Cloning $REPO_URL into $PROJECT_DIR..."
    git clone -- "$REPO_URL" "$PROJECT_DIR"
  else
    echo ">>> Creating empty project dir $PROJECT_DIR..."
    mkdir -p "$PROJECT_DIR"
    cd "$PROJECT_DIR" && git init -q
  fi
fi

cat > "$UNIT_PATH" <<UNIT
[Unit]
Description=Claude Code Remote Control — $PROJECT
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$PROJECT_DIR
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin
Environment=DOCKER_HOST=unix:///run/user/%U/docker.sock
ExecStart=/usr/local/bin/claude remote-control --name "$PROJECT" --spawn worktree --capacity 8
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
UNIT

systemctl --user daemon-reload
systemctl --user enable "$SERVICE_NAME"
systemctl --user restart "$SERVICE_NAME"

sleep 2
if systemctl --user is-active --quiet "$SERVICE_NAME"; then
  echo ">>> $SERVICE_NAME is active."
else
  echo ">>> $SERVICE_NAME failed to start. Logs:"
  journalctl --user -u "$SERVICE_NAME" -n 50 --no-pager
  exit 1
fi
REMOTE
