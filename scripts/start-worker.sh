#!/usr/bin/env bash
# Usage: ./start-worker.sh <project-name> [<git-repo-url>]
#
# Sets up a systemd --user worker for the given project. Handles two one-time
# interactive prompts that Claude Code requires before it will run headlessly:
#   1. Workspace trust dialog (per directory)
#   2. "Enable Remote Control?" confirmation (per installation)
# Both are accepted via a tmux session and stored in ~/.claude/ so systemd
# restarts skip them automatically.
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

# Source CLI tokens and configure gh as git credential helper so HTTPS
# clones work without a separate SSH key on the VM.
# shellcheck source=/dev/null
source "$HOME/.config/claude-vps/tokens.env" 2>/dev/null || true
gh auth setup-git 2>/dev/null || true

# 1. Clone or create project directory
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

# 1b. Symlink this worker's Claude memory path to the canonical project memory.
# Workers derive their default memory dir from their cwd (which differs per worker:
# -home-claude-projects-<workername>), while the canonical lives at
# -home-claude-projects-<reponame>. Without this symlink, each worker reads/writes
# its own copy and the memory drifts across workers, requiring a merge step at
# backup time. With the symlink, all workers on the same repo share one memory
# directory at the filesystem level — single source of truth, no merge needed.
if [[ -n "$REPO_URL" ]]; then
  REPO_NAME=$(basename "${REPO_URL%.git}")
  CANONICAL_MEM="$HOME/.claude/projects/-home-claude-projects-${REPO_NAME}/memory"
  # Match Claude Code's actual path derivation: full absolute path with `/`
  # converted to `-`, prefixed with `-`. For PROJECT_DIR=/home/claude/projects/foo
  # this yields ~/.claude/projects/-home-claude-projects-foo/memory.
  # Earlier versions stripped $HOME, which produced -projects-foo and missed
  # where Claude Code actually reads/writes.
  WORKER_MEM_DIR=$(echo "$PROJECT_DIR" | sed 's|^/||' | sed 's|/|-|g')
  WORKER_MEM="$HOME/.claude/projects/-${WORKER_MEM_DIR}/memory"
  if [[ "$CANONICAL_MEM" != "$WORKER_MEM" ]]; then
    mkdir -p "$CANONICAL_MEM"             # ensure symlink target exists
    mkdir -p "$(dirname "$WORKER_MEM")"   # ensure parent of symlink exists
    # If a real directory is occupying WORKER_MEM (older spawns left one), clear
    # it so the symlink can take its place. Existing symlinks get refreshed by
    # `ln -sfn`.
    if [[ -d "$WORKER_MEM" && ! -L "$WORKER_MEM" ]]; then
      rm -rf "$WORKER_MEM"
    fi
    ln -sfn "$CANONICAL_MEM" "$WORKER_MEM"
    echo ">>> Memory linked: $WORKER_MEM → $CANONICAL_MEM"
  fi
fi

# 2. Accept workspace trust dialog (one-time per directory).
# Claude Code requires an interactive confirmation before running in a new
# directory. We use tmux to drive the TUI: the trust dialog pre-selects
# "Yes, I trust this folder", so Enter accepts it. If trust is already
# accepted, claude opens the normal REPL and /exit closes it cleanly.
echo ">>> Accepting workspace trust..."
tmux new-session -d -s "trust-$PROJECT" -x 200 -y 50 2>/dev/null || true
tmux send-keys -t "trust-$PROJECT" "cd '$PROJECT_DIR' && claude" Enter
sleep 8
tmux send-keys -t "trust-$PROJECT" "" Enter
sleep 3
tmux send-keys -t "trust-$PROJECT" "/exit" Enter
sleep 3
tmux kill-session -t "trust-$PROJECT" 2>/dev/null || true
echo ">>> Workspace trust done."

# 3. Accept the "Enable Remote Control?" prompt (one-time per installation).
# remote-control may show a trust dialog before the RC prompt on a fresh
# directory, so we send Enter first (accepts trust, harmless if not shown)
# then 'y' (enables Remote Control). Stored in ~/.claude/ so systemd
# restarts skip both prompts automatically.
echo ">>> Enabling Remote Control..."
tmux new-session -d -s "rc-accept-$PROJECT" -x 200 -y 50 2>/dev/null || true
tmux send-keys -t "rc-accept-$PROJECT" "cd '$PROJECT_DIR' && claude remote-control --name '$PROJECT' --spawn worktree --capacity 8" Enter
sleep 10
tmux send-keys -t "rc-accept-$PROJECT" "" Enter
sleep 3
tmux send-keys -t "rc-accept-$PROJECT" "y" Enter
sleep 5
tmux kill-session -t "rc-accept-$PROJECT" 2>/dev/null || true
echo ">>> Remote Control enabled."

# 4. Write systemd unit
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
EnvironmentFile=-%h/.config/claude-vps/tokens.systemd.env
ExecStart=/usr/local/bin/claude remote-control --name "$PROJECT" --spawn same-dir --capacity 8 --permission-mode bypassPermissions
Restart=on-failure
RestartSec=15
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
UNIT

# 5. Enable and start
systemctl --user daemon-reload
systemctl --user enable "$SERVICE_NAME"
systemctl --user restart "$SERVICE_NAME"

sleep 5
if systemctl --user is-active --quiet "$SERVICE_NAME"; then
  echo ">>> $SERVICE_NAME is active."
else
  echo ">>> $SERVICE_NAME failed to start. Logs:"
  journalctl --user -u "$SERVICE_NAME" -n 50 --no-pager
  exit 1
fi
REMOTE
