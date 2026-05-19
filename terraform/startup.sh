#!/usr/bin/env bash
# =============================================================================
# VM startup script — runs as root on first boot
# =============================================================================
# Installs Node.js + Claude Code under the `claude` user. Idempotent: safe to
# re-run if the VM is reimaged or you want to re-bootstrap.
# =============================================================================

set -euo pipefail

SSH_USER="claude"
LOG=/var/log/claude-startup.log
exec > >(tee -a "$LOG") 2>&1

echo ">>> [$(date)] Starting Claude VPS bootstrap..."

# ---------------------------------------------------------------------------
# 1. System packages
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl gpg

# Add GitHub CLI apt repo so `gh` is installable from the main batch.
if [[ ! -f /etc/apt/sources.list.d/github-cli.list ]]; then
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | gpg --dearmor -o /usr/share/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -qq
fi

apt-get install -y -qq git tmux htop jq ripgrep build-essential fail2ban gh lsof

# ---------------------------------------------------------------------------
# 2. Swap (2 GB) — e2-medium has 4 GB RAM; npm + Claude Code can spike
# ---------------------------------------------------------------------------
if [[ ! -f /swapfile ]]; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ---------------------------------------------------------------------------
# 3. Node.js 20.x (system-wide so all users can use it)
# ---------------------------------------------------------------------------
if ! command -v node >/dev/null || [[ "$(node --version)" != v20* ]]; then
  echo ">>> Installing Node.js 20.x..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null
  apt-get install -y -qq nodejs
fi

# ---------------------------------------------------------------------------
# 4. Docker (rootless) + docker compose v2
# ---------------------------------------------------------------------------
# Rootless mode: the docker daemon runs as the `claude` user inside a user
# namespace. Containers see UID 0 internally, but on the host they map to the
# claude user. An escape to "root inside container" no longer means root on
# the host, so agents that break out of compose sandboxes stay contained.
# The per-user installer (`dockerd-rootless-setuptool.sh install`) runs inside
# the section-7 heredoc, since it needs the claude user's systemd.
if ! command -v dockerd >/dev/null; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq \
    docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras \
    uidmap dbus-user-session slirp4netns fuse-overlayfs
fi

# Disable the system-wide rootful daemon. We're running rootless per-user.
systemctl disable --now docker.service docker.socket 2>/dev/null || true

# Shim so legacy `docker-compose` (hyphenated) still resolves to v2.
if [[ ! -f /usr/local/bin/docker-compose ]]; then
  cat > /usr/local/bin/docker-compose <<'COMPOSE'
#!/bin/sh
exec docker compose "$@"
COMPOSE
  chmod +x /usr/local/bin/docker-compose
fi

# ---------------------------------------------------------------------------
# 5. SSH hardening + fail2ban
# ---------------------------------------------------------------------------
# Ubuntu cloud images default to PasswordAuthentication=no, but make it explicit
# so any future config drift can't quietly re-enable password logins.
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
sed -i 's/^#*ChallengeResponseAuthentication.*/ChallengeResponseAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*KbdInteractiveAuthentication.*/KbdInteractiveAuthentication no/' /etc/ssh/sshd_config
systemctl reload ssh || systemctl reload sshd || true

# fail2ban: ban IPs that brute-force sshd. Belt-and-suspenders alongside the
# IAP-only firewall — if the firewall is ever loosened, this is the second
# layer that catches credential stuffing.
mkdir -p /etc/fail2ban/jail.d
cat > /etc/fail2ban/jail.d/sshd.local <<'JAIL'
[sshd]
enabled  = true
port     = ssh
maxretry = 5
findtime = 10m
bantime  = 1h
JAIL
systemctl enable --now fail2ban

# ---------------------------------------------------------------------------
# 5.5. /usr/local/bin/refresh-cli-tokens — pulls all secrets from GCP Secret
# Manager and lays them down on disk. Used at bootstrap AND any time the user
# uploads a new secret version (no reboot needed).
# ---------------------------------------------------------------------------
cat > /usr/local/bin/refresh-cli-tokens <<'SCRIPT'
#!/usr/bin/env bash
# Re-fetch CLI tokens from GCP Secret Manager and write them to tokens.env.
# Runs as the invoking user (uses $HOME). Idempotent. Workers pick up new
# values via .bashrc on the next Bash tool call — no restart needed.
set -euo pipefail

TOKENS_FILE="$HOME/.config/claude-vps/tokens.env"

mkdir -p "$(dirname "$TOKENS_FILE")"
touch "$TOKENS_FILE"
chmod 600 "$TOKENS_FILE"

PROJECT_ID=$(curl -sH "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)
SA_TOKEN=$(curl -sH "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token \
  | jq -r .access_token)

fetch_to_env() {
  local secret="$1" env_var="$2" value
  value=$(curl -sf -H "Authorization: Bearer $SA_TOKEN" \
    "https://secretmanager.googleapis.com/v1/projects/$PROJECT_ID/secrets/$secret/versions/latest:access" \
    2>/dev/null | jq -r '.payload.data // empty' | base64 -d 2>/dev/null || true)
  if [[ -n "$value" ]]; then
    sed -i "/^export $env_var=/d" "$TOKENS_FILE"
    printf 'export %s=%q\n' "$env_var" "$value" >> "$TOKENS_FILE"
    echo ">>> Loaded $env_var"
  else
    echo ">>> $secret: no version, skipped"
  fi
}

fetch_to_env vercel-token          VERCEL_TOKEN
fetch_to_env supabase-access-token SUPABASE_ACCESS_TOKEN
fetch_to_env github-token          GH_TOKEN
SCRIPT
chmod +x /usr/local/bin/refresh-cli-tokens

# ---------------------------------------------------------------------------
# 6. Enable systemd-linger
# ---------------------------------------------------------------------------
# Must happen before the per-user setup so the rootless docker installer can
# register a systemd --user unit and start the daemon. Linger triggers
# systemd-logind to start the user's manager and create /run/user/$UID,
# which is what `systemctl --user` talks to.
loginctl enable-linger "$SSH_USER"

# Wait for /run/user/$UID to materialize before we sudo into the user.
USER_UID=$(id -u "$SSH_USER")
for _ in $(seq 1 15); do
  [[ -d "/run/user/$USER_UID" ]] && break
  sleep 1
done
[[ -d "/run/user/$USER_UID" ]] || echo "WARN: /run/user/$USER_UID not present; rootless docker setup may fail"

# ---------------------------------------------------------------------------
# 7. Per-user setup for the SSH user
# ---------------------------------------------------------------------------
# Run all per-user steps as the SSH user so file ownership is correct.
sudo -u "$SSH_USER" -H \
  XDG_RUNTIME_DIR="/run/user/$USER_UID" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$USER_UID/bus" \
  bash <<'USEREOF'
set -euo pipefail
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"

# npm prefix in home dir (no sudo needed for global installs)
mkdir -p ~/.npm-global
npm config set prefix ~/.npm-global

# PATH — add to both .bashrc (interactive shells) and .profile (login shells,
# including non-interactive SSH commands). .bashrc alone is insufficient because
# it has an early-return guard for non-interactive sessions.
if ! grep -q 'npm-global/bin' ~/.bashrc; then
  echo 'export PATH="$HOME/.npm-global/bin:$PATH"' >> ~/.bashrc
fi
if ! grep -q 'npm-global/bin' ~/.profile; then
  echo 'export PATH="$HOME/.npm-global/bin:$PATH"' >> ~/.profile
fi
export PATH="$HOME/.npm-global/bin:$PATH"

# Install Claude Code (skip if already present and recent enough)
if ! command -v claude >/dev/null; then
  echo ">>> Installing Claude Code..."
  npm install -g @anthropic-ai/claude-code
else
  echo ">>> Claude Code already installed: $(claude --version 2>/dev/null || echo unknown)"
fi

# Install Vercel + Supabase CLIs — used by worker agents for the reader-app
# and similar Next.js + Supabase projects. Auth is interactive (`vercel login`,
# `supabase login`); the user does that once per VM.
for tool in vercel supabase; do
  if ! command -v "$tool" >/dev/null; then
    echo ">>> Installing $tool CLI..."
    npm install -g "$tool"
  fi
done

# Projects directory
mkdir -p ~/projects

# tmux config — sane defaults for remote sessions
cat > ~/.tmux.conf <<'TMUX'
set -g mouse on
set -g history-limit 50000
set -g default-terminal "screen-256color"
unbind C-b
set-option -g prefix C-a
bind-key C-a send-prefix
set -g status-right '#H | %H:%M'
TMUX

# systemd user dir for the worker services
mkdir -p ~/.config/systemd/user

# Rootless docker — registers a systemd --user unit `docker.service` and
# exposes the daemon socket at /run/user/$UID/docker.sock. Containers will
# run inside the claude user's namespace.
if [[ ! -S "$XDG_RUNTIME_DIR/docker.sock" ]]; then
  echo ">>> Setting up rootless docker..."
  dockerd-rootless-setuptool.sh install
fi

# DOCKER_HOST must point to the rootless socket for `docker` to find the daemon.
if ! grep -q 'DOCKER_HOST=' ~/.bashrc; then
  echo 'export DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock' >> ~/.bashrc
fi
export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/docker.sock"

# Fetch CLI tokens from GCP Secret Manager and persist in ~/.config/claude-vps/tokens.env.
# The script is installed at /usr/local/bin/refresh-cli-tokens (see root-level
# section before this heredoc) so it can be re-run any time after the user
# uploads a new secret version, without re-bootstrapping the VM.
refresh-cli-tokens || true

if ! grep -q 'tokens.env' ~/.bashrc; then
  echo '[[ -f ~/.config/claude-vps/tokens.env ]] && source ~/.config/claude-vps/tokens.env' >> ~/.bashrc
fi

# Pre-approve broad tool permissions for all workers. This avoids per-action
# prompts on the phone, which are tedious over Remote Control. Safety relies
# on:
#   - The VM running as a service account with zero project IAM bindings
#   - The user only running agents in docker-compose-managed sandboxes
#   - sudo being explicitly denied below
# Edit ~/.claude/settings.json on the VM to tighten or broaden.
mkdir -p ~/.claude
cat > ~/.claude/settings.json <<'SETTINGS'
{
  "permissions": {
    "allow": [
      "Read",
      "Write",
      "Edit",
      "MultiEdit",
      "NotebookEdit",
      "Glob",
      "Grep",
      "TodoWrite",
      "WebFetch",
      "WebSearch",
      "Bash(git:*)",
      "Bash(gh:*)",
      "Bash(docker:*)",
      "Bash(docker compose:*)",
      "Bash(docker-compose:*)",
      "Bash(npm:*)",
      "Bash(npx:*)",
      "Bash(node:*)",
      "Bash(yarn:*)",
      "Bash(pnpm:*)",
      "Bash(python:*)",
      "Bash(python3:*)",
      "Bash(pip:*)",
      "Bash(pip3:*)",
      "Bash(uv:*)",
      "Bash(make:*)",
      "Bash(cargo:*)",
      "Bash(go:*)",
      "Bash(curl:*)",
      "Bash(wget:*)",
      "Bash(ls:*)",
      "Bash(cat:*)",
      "Bash(head:*)",
      "Bash(tail:*)",
      "Bash(grep:*)",
      "Bash(rg:*)",
      "Bash(find:*)",
      "Bash(echo:*)",
      "Bash(printf:*)",
      "Bash(pwd)",
      "Bash(which:*)",
      "Bash(env)",
      "Bash(printenv:*)",
      "Bash(mkdir:*)",
      "Bash(touch:*)",
      "Bash(cp:*)",
      "Bash(mv:*)",
      "Bash(rm:*)",
      "Bash(tar:*)",
      "Bash(zip:*)",
      "Bash(unzip:*)",
      "Bash(jq:*)",
      "Bash(sed:*)",
      "Bash(awk:*)",
      "Bash(diff:*)",
      "Bash(sort:*)",
      "Bash(uniq:*)",
      "Bash(wc:*)",
      "Bash(cut:*)",
      "Bash(tr:*)",
      "Bash(xargs:*)",
      "Bash(tee:*)",
      "Bash(stat:*)",
      "Bash(file:*)",
      "Bash(realpath:*)",
      "Bash(readlink:*)",
      "Bash(df:*)",
      "Bash(du:*)",
      "Bash(free:*)",
      "Bash(uname:*)",
      "Bash(whoami)",
      "Bash(id:*)",
      "Bash(hostname:*)",
      "Bash(uptime)",
      "Bash(date:*)",
      "Bash(ps:*)",
      "Bash(kill:*)",
      "Bash(pkill:*)",
      "Bash(ss:*)",
      "Bash(lsof:*)",
      "Bash(nohup:*)",
      "Bash(vercel:*)",
      "Bash(supabase:*)"
    ],
    "deny": [
      "Bash(sudo:*)",
      "Bash(su:*)",
      "Bash(systemctl:*)",
      "Bash(shutdown:*)",
      "Bash(reboot:*)"
    ]
  }
}
SETTINGS

echo ">>> Per-user setup complete for $(whoami)."
USEREOF

# ---------------------------------------------------------------------------
# 7.5. Symlink user-installed binaries into /usr/local/bin so every user
# on the VM (including those who log in via GCP Console SSH as their Google
# identity) can run claude, vercel, supabase, etc. without PATH surgery.
# ---------------------------------------------------------------------------
for bin in claude vercel supabase; do
  src="/home/${SSH_USER}/.npm-global/bin/${bin}"
  if [[ -f "$src" ]]; then
    ln -sf "$src" "/usr/local/bin/${bin}"
    echo ">>> Symlinked $bin -> /usr/local/bin/$bin"
  fi
done

# ---------------------------------------------------------------------------
# 8. Disable any ANTHROPIC_API_KEY at the system level
# ---------------------------------------------------------------------------
# Remote Control refuses to start if this is set. Belt-and-suspenders: ensure
# nothing in /etc/environment or system profile sets it.
sed -i '/^ANTHROPIC_API_KEY=/d' /etc/environment 2>/dev/null || true

echo ">>> [$(date)] Bootstrap complete."
echo ">>> Next: ssh in as $SSH_USER and run \`claude\` once to authenticate via /login."
