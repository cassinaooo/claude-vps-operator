#!/usr/bin/env bash
# Install + enable + start a Claude Code worker systemd unit on the VPS for a
# given project. The project directory must already exist on the VPS at
# ~/projects/<project-name>.
#
# Usage:
#   ./start-worker.sh <project-name> [<git-repo-url>]
set -euo pipefail

PROJECT="${1:-}"
REPO_URL="${2:-}"

if [[ -z "$PROJECT" ]]; then
  echo "Usage: $0 <project-name> [<git-repo-url>]" >&2
  exit 1
fi

# Project name is interpolated into systemd unit content and filesystem paths.
# Restrict to a safe charset to prevent unit-file directive injection (newlines)
# and path traversal (slashes, ..).
if [[ ! "$PROJECT" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Project name must match ^[a-zA-Z0-9_-]+$ (got: $PROJECT)" >&2
  exit 1
fi

HERE="$(dirname "$0")"

"$HERE/ssh-vps.sh" bash -s -- "$PROJECT" "$REPO_URL" <<'REMOTE'
set -euo pipefail

PROJECT="$1"
REPO_URL="$2"
PROJECT_DIR="$HOME/projects/$PROJECT"
SERVICE_NAME="claude-worker-$PROJECT"
UNIT_PATH="$HOME/.config/systemd/user/$SERVICE_NAME.service"

mkdir -p "$HOME/projects" "$HOME/.config/systemd/user"

# 1. Clone repo if URL given and dir doesn't exist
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

# 2. Write systemd unit
cat > "$UNIT_PATH" <<UNIT
[Unit]
Description=Claude Code Remote Control — $PROJECT
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$PROJECT_DIR
Environment=PATH=$HOME/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=DOCKER_HOST=unix:///run/user/%U/docker.sock
ExecStart=$HOME/.npm-global/bin/claude remote-control --name "$PROJECT" --spawn worktree --capacity 8
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
UNIT

# 3. Reload + enable + start
systemctl --user daemon-reload
systemctl --user enable "$SERVICE_NAME"
systemctl --user restart "$SERVICE_NAME"

# 4. Verify
sleep 2
if systemctl --user is-active --quiet "$SERVICE_NAME"; then
  echo ">>> $SERVICE_NAME is active."
else
  echo ">>> WARNING: $SERVICE_NAME failed to become active. Check logs:"
  echo ">>>   journalctl --user -u $SERVICE_NAME -n 50"
  exit 1
fi
REMOTE
