#!/usr/bin/env bash
# VM startup script — runs as root on first boot.
# Idempotent: safe to re-run on reimaged or re-bootstrapped VMs.

set -euo pipefail

SSH_USER="claude"
LOG=/var/log/claude-startup.log
exec > >(tee -a "$LOG") 2>&1

echo ">>> [$(date)] Starting Claude VPS bootstrap..."

# --- System packages ---

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl gpg

if [[ ! -f /etc/apt/sources.list.d/github-cli.list ]]; then
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | gpg --dearmor -o /usr/share/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -qq
fi

apt-get install -y -qq git tmux htop jq ripgrep build-essential fail2ban gh lsof

# --- Swap (2 GB) ---
# Provides headroom during npm installs and build spikes.

if [[ ! -f /swapfile ]]; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# --- Node.js 20.x ---

if ! command -v node >/dev/null || [[ "$(node --version)" != v20* ]]; then
  echo ">>> Installing Node.js 20.x..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null
  apt-get install -y -qq nodejs
fi

# --- CLI tools (system-wide) ---
# Install to /usr/local so all users on the VM (including those who connect
# via GCP Console SSH as their Google identity) have them in PATH.
# --userconfig /dev/null ensures no per-user .npmrc overrides the prefix.

npm --userconfig /dev/null install -g --prefix /usr/local \
  @anthropic-ai/claude-code vercel supabase

# numpy for gcloud's bundled Python — suppresses the IAP tunnel bandwidth warning.
# Uses the stable `current` symlink so this survives snap updates without hardcoding
# a revision number (/snap/google-cloud-cli/current/ always points to the active rev).
GCPY=/snap/google-cloud-cli/current/platform/bundledpythonunix/bin/python3
if [[ -x "$GCPY" ]]; then
  "$GCPY" -m pip install numpy --quiet --break-system-packages 2>/dev/null || true
fi

# Playwright system dependencies — installed globally so workers can run
# Playwright tests without needing sudo. Workers still run `npx playwright install`
# per-project to get the browser binaries, but the OS libraries are pre-installed.
npm --userconfig /dev/null install -g --prefix /usr/local @playwright/test
playwright install-deps chromium 2>/dev/null || true

# gcloud ships via snap, whose wrapper scripts need snap's runtime environment
# and don't work inside systemd units with a restricted PATH. Symlink the real
# binary from the snap package into /usr/local/bin so workers can call it directly.
if command -v snap >/dev/null && snap list google-cloud-cli >/dev/null 2>&1; then
  ln -sf /snap/google-cloud-cli/current/bin/gcloud /usr/local/bin/gcloud
  ln -sf /snap/google-cloud-cli/current/bin/gsutil /usr/local/bin/gsutil
elif command -v gcloud >/dev/null; then
  ln -sf "$(command -v gcloud)" /usr/local/bin/gcloud
fi

# --- Docker (rootless) ---
# The daemon runs inside the claude user's namespace. A container breakout
# reaches the claude user on the host, not root.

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

# Use rootless per-user daemon; disable the system-wide one.
systemctl disable --now docker.service docker.socket 2>/dev/null || true

# Compatibility shim: docker-compose (hyphenated) → docker compose v2.
if [[ ! -f /usr/local/bin/docker-compose ]]; then
  printf '#!/bin/sh\nexec docker compose "$@"\n' > /usr/local/bin/docker-compose
  chmod +x /usr/local/bin/docker-compose
fi

# --- SSH hardening + fail2ban ---

sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
sed -i 's/^#*ChallengeResponseAuthentication.*/ChallengeResponseAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*KbdInteractiveAuthentication.*/KbdInteractiveAuthentication no/' /etc/ssh/sshd_config
systemctl reload ssh || systemctl reload sshd || true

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

# --- refresh-cli-tokens script ---
# Pulls vercel/supabase/github tokens from GCP Secret Manager into
# ~/.config/claude-vps/tokens.env. Run at bootstrap and after uploading
# a new secret version — workers pick up changes on their next Bash call.

cat > /usr/local/bin/refresh-cli-tokens <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail

TOKENS_FILE="$HOME/.config/claude-vps/tokens.env"
# Systemd-compatible version of the same file (KEY=value, no export keyword).
# Loaded by worker units via EnvironmentFile= so tokens are in the process
# environment without needing to source anything.
TOKENS_FILE_SYSTEMD="$HOME/.config/claude-vps/tokens.systemd.env"

mkdir -p "$(dirname "$TOKENS_FILE")"
touch "$TOKENS_FILE" "$TOKENS_FILE_SYSTEMD"
chmod 600 "$TOKENS_FILE" "$TOKENS_FILE_SYSTEMD"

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
    sed -i "/^$env_var=/d" "$TOKENS_FILE_SYSTEMD"
    printf 'export %s=%q\n' "$env_var" "$value" >> "$TOKENS_FILE"
    printf '%s=%s\n' "$env_var" "$value" >> "$TOKENS_FILE_SYSTEMD"
    echo ">>> Loaded $env_var"
  else
    echo ">>> $secret: no version, skipped"
  fi
}

fetch_to_env vercel-token          VERCEL_TOKEN
fetch_to_env supabase-access-token SUPABASE_ACCESS_TOKEN
fetch_to_env github-token          GH_TOKEN

# SSH key for GitHub — stored as raw PEM in Secret Manager, not a token env var.
key_data=$(curl -sf -H "Authorization: Bearer $SA_TOKEN" \
  "https://secretmanager.googleapis.com/v1/projects/$PROJECT_ID/secrets/github-ssh-key/versions/latest:access" \
  2>/dev/null | jq -r '.payload.data // empty' | base64 -d 2>/dev/null || true)
if [[ -n "$key_data" ]]; then
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  printf '%s\n' "$key_data" > "$HOME/.ssh/id_ed25519"
  chmod 600 "$HOME/.ssh/id_ed25519"
  ssh-keygen -y -f "$HOME/.ssh/id_ed25519" > "$HOME/.ssh/id_ed25519.pub" 2>/dev/null || true
  if ! grep -q github.com "$HOME/.ssh/known_hosts" 2>/dev/null; then
    ssh-keyscan -H github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
  fi
  echo ">>> Loaded github-ssh-key"
else
  echo ">>> github-ssh-key: no version, skipped"
fi

# Claude OAuth credentials — restoring these avoids the manual /login step
# after each VM recreation. Upload a fresh version after every /login via
# scripts/upload-claude-credentials.sh on the operator machine.
creds=$(curl -sf -H "Authorization: Bearer $SA_TOKEN" \
  "https://secretmanager.googleapis.com/v1/projects/$PROJECT_ID/secrets/claude-credentials/versions/latest:access" \
  2>/dev/null | jq -r '.payload.data // empty' | base64 -d 2>/dev/null || true)
if [[ -n "$creds" ]]; then
  mkdir -p "$HOME/.claude"
  printf '%s' "$creds" > "$HOME/.claude/.credentials.json"
  chmod 600 "$HOME/.claude/.credentials.json"
  echo ">>> Loaded claude-credentials"
else
  echo ">>> claude-credentials: no version, skipped"
fi
SCRIPT
chmod +x /usr/local/bin/refresh-cli-tokens

# --- Enable systemd-linger for the claude user ---
# Required so systemd --user starts on boot and rootless docker can register
# its unit before anyone logs in.

loginctl enable-linger "$SSH_USER"

USER_UID=$(id -u "$SSH_USER")
for _ in $(seq 1 15); do
  [[ -d "/run/user/$USER_UID" ]] && break
  sleep 1
done
[[ -d "/run/user/$USER_UID" ]] || echo "WARN: /run/user/$USER_UID not present; rootless docker setup may fail"

# --- Per-user setup (runs as claude) ---

sudo -u "$SSH_USER" -H \
  XDG_RUNTIME_DIR="/run/user/$USER_UID" \
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$USER_UID/bus" \
  bash <<'USEREOF'
set -euo pipefail
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"

# User-local npm prefix for any packages this user installs without sudo.
mkdir -p ~/.npm-global
npm config set prefix ~/.npm-global

# Add to both .bashrc (interactive) and .profile (login shells including
# non-interactive SSH). .bashrc has an early-return guard for non-interactive
# sessions so .profile is the reliable path for tools like ssh-vps.sh.
if ! grep -q 'npm-global/bin' ~/.bashrc; then
  echo 'export PATH="$HOME/.npm-global/bin:$PATH"' >> ~/.bashrc
fi
if ! grep -q 'npm-global/bin' ~/.profile; then
  echo 'export PATH="$HOME/.npm-global/bin:$PATH"' >> ~/.profile
fi
export PATH="$HOME/.npm-global/bin:$PATH"

mkdir -p ~/projects ~/.config/systemd/user

cat > ~/.tmux.conf <<'TMUX'
set -g mouse on
set -g history-limit 50000
set -g default-terminal "screen-256color"
unbind C-b
set-option -g prefix C-a
bind-key C-a send-prefix
set -g status-right '#H | %H:%M'
TMUX

# Rootless docker daemon — socket at /run/user/$UID/docker.sock.
if [[ ! -S "$XDG_RUNTIME_DIR/docker.sock" ]]; then
  echo ">>> Setting up rootless docker..."
  dockerd-rootless-setuptool.sh install
fi

if ! grep -q 'DOCKER_HOST=' ~/.bashrc; then
  echo 'export DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock' >> ~/.bashrc
fi
export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/docker.sock"

refresh-cli-tokens || true

if ! grep -q 'tokens.env' ~/.bashrc; then
  echo '[[ -f ~/.config/claude-vps/tokens.env ]] && source ~/.config/claude-vps/tokens.env' >> ~/.bashrc
fi
if ! grep -q 'tokens.env' ~/.profile; then
  echo '[[ -f ~/.config/claude-vps/tokens.env ]] && source ~/.config/claude-vps/tokens.env' >> ~/.profile
fi

# Worker permissions — two-list model:
#
#   allow  Pre-approved for routine build/test/debug/GCS work. No prompt.
#   deny   Always requires manual approval, even when the allow prefix would
#          otherwise match. Covers irreversible or production-mutating ops:
#            sudo/su/systemctl/shutdown/reboot — privilege escalation / host control
#            git push --force/-f               — rewrites remote history
#            git push origin main              — direct push to main (use PRs)
#            git reset --hard                  — irreversible local discard
#            git branch -D                     — force branch deletion
#            gh pr merge                       — merges to main from a remote session
#            gcloud storage rm/rb              — deletes objects or entire buckets
#            gcloud iam                        — any IAM mutation
#            vercel / vercel deploy            — preview deploys (use --prod explicitly)
#
# Edit ~/.claude/settings.json on the VM to adjust without reprovisioning.
mkdir -p ~/.claude
cat > ~/.claude/settings.json <<'SETTINGS'
{
  "hasCompletedOnboarding": true,
  "permissions": {
    "allow": [
      "Read",
      "Write",
      "Edit",
      "Skill(*)",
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
      "Bash(vercel --version)",
      "Bash(vercel -v)",
      "Bash(vercel dev:*)",
      "Bash(vercel cache:*)",
      "Bash(vercel ls:*)",
      "Bash(vercel list:*)",
      "Bash(vercel logs:*)",
      "Bash(vercel env:*)",
      "Bash(vercel link:*)",
      "Bash(vercel projects:*)",
      "Bash(vercel whoami:*)",
      "Bash(vercel inspect:*)",
      "Bash(vercel build:*)",
      "Bash(vercel pull:*)",
      "Bash(vercel git:*)",
      "Bash(vercel domains:*)",
      "Bash(supabase:*)",
      "Bash(gcloud:*)",
      "Bash(gsutil:*)",
      "Bash(pgrep:*)",
      "Bash(chmod:*)",
      "Bash(base64:*)",
      "Bash(rmdir:*)",
      "Bash(disown:*)",
      "Bash(export:*)",
      "Bash(bash:*)",
      "Bash(sh:*)",
      "Bash(openssl:*)",
      "Bash(strings:*)",
      "Bash(xxd:*)",
      "Bash(ssh:*)",
      "Bash(claude:*)",
      "Bash(/snap/google-cloud-cli:*)",
      "Bash(timeout:*)",
      "Bash(.claude/skills:*)",
      "Bash(sleep:*)",
      "Bash(dpkg:*)",
      "Bash(ldd:*)",
      "Bash(xvfb-run:*)",
      "Bash(npx playwright:*)",
      "Bash(NODE_ENV=*)",
      "Bash(BASE_URL=*)",
      "Bash(DISABLE_AUTH=*)",
      "Bash(PORT=*)"
    ],
    "deny": [
      "Bash(sudo:*)",
      "Bash(su:*)",
      "Bash(systemctl:*)",
      "Bash(shutdown:*)",
      "Bash(reboot:*)",
      "Bash(git push --force:*)",
      "Bash(git push -f:*)",
      "Bash(git reset --hard:*)",
      "Bash(git branch -D:*)",
      "Bash(gh pr merge:*)",
      "Bash(gcloud storage rm:*)",
      "Bash(gcloud storage rb:*)",
      "Bash(gcloud iam:*)",
      "Bash(git push origin main:*)",
      "Bash(vercel deploy:*)",
      "Bash(vercel --prod:*)",
      "Bash(vercel promote:*)",
      "Bash(vercel redeploy:*)",
      "Bash(vercel rollback:*)",
      "Bash(vercel rm:*)",
      "Bash(vercel remove:*)",
      "Bash(vercel alias:*)"
    ]
  }
}
SETTINGS

# --- Restore state from GCS backup ---
# Runs after all fresh setup so credentials and memory land on top of the
# clean install. On first boot of a fresh VM this restores the OAuth token
# (skipping /login) and project memory. Falls back silently if no backup exists.
PROJECT_ID=$(curl -sH "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || true)
BACKUP="gs://${PROJECT_ID}-vps-backups/vm-state-latest.tar.gz"

if [[ -n "$PROJECT_ID" ]] && gcloud storage ls "$BACKUP" >/dev/null 2>&1; then
  echo ">>> Restoring VM state from $BACKUP..."
  gcloud storage cp "$BACKUP" /tmp/vm-state-latest.tar.gz
  tar xzf /tmp/vm-state-latest.tar.gz -C "$HOME" 2>/dev/null || true
  rm -f /tmp/vm-state-latest.tar.gz
  chmod 600 ~/.ssh/id_ed25519 2>/dev/null || true
  echo ">>> VM state restored (project memory + SSH key)."
else
  echo ">>> No backup found at $BACKUP."
fi

# check-env scripts + check-env.md — health check infrastructure for workers.
# Pre-installed scripts at ~/.check-env/ ensure each check is a single
# bash invocation that matches Bash(bash:*) without needing per-command
# permission approvals (which break when agents unwrap multi-line blocks).
mkdir -p ~/.check-env

cat > ~/.check-env/check-1.sh <<'EOFCHECK'
#!/bin/bash
claude --version
vercel --version
supabase --version
gh --version
gcloud --version
docker version --format '{{.Server.Version}}'
node --version
git --version
jq --version
EOFCHECK

cat > ~/.check-env/check-2.sh <<'EOFCHECK'
#!/bin/bash
gh auth status
gcloud auth print-access-token
EOFCHECK

cat > ~/.check-env/check-3.sh <<'EOFCHECK'
#!/bin/bash
echo "GH_TOKEN=${GH_TOKEN:+set}"
echo "VERCEL_TOKEN=${VERCEL_TOKEN:+set}"
echo "SUPABASE_ACCESS_TOKEN=${SUPABASE_ACCESS_TOKEN:+set}"
EOFCHECK

cat > ~/.check-env/check-4.sh <<'EOFCHECK'
#!/bin/bash
docker ps
docker run --rm hello-world 2>&1 | grep "Hello from Docker"
EOFCHECK

cat > ~/.check-env/check-5.sh <<'EOFCHECK'
#!/bin/bash
ssh -T git@github.com 2>&1 || true
EOFCHECK

cat > ~/.check-env/check-6.sh <<'EOFCHECK'
#!/bin/bash
SA="claude-vps@$(gcloud config get-value project 2>/dev/null).iam.gserviceaccount.com"
echo "check-env-$(date +%s)" | gcloud storage cp - gs://vps-transfer-area/check-env-test.txt
URL=$(gcloud storage sign-url gs://vps-transfer-area/check-env-test.txt --duration=5m --region=us-central1 --impersonate-service-account="$SA" --format="value(signed_url)" 2>/dev/null)
curl -s -o /dev/null -w "%{http_code}\n" "$URL"
gsutil rm gs://vps-transfer-area/check-env-test.txt
EOFCHECK

cat > ~/.check-env/check-7.sh <<'EOFCHECK'
#!/bin/bash
TOKEN=$(gcloud auth print-access-token)
PROJECT=$(gcloud config get-value project 2>/dev/null)
curl -sf -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" "https://us-central1-aiplatform.googleapis.com/v1/projects/${PROJECT}/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent" -d '{"contents":[{"role":"user","parts":[{"text":"Reply with the single word pong"}]}]}' | jq -r '.candidates[0].content.parts[0].text'
EOFCHECK

cat > ~/.check-env/check-8.sh <<'EOFCHECK'
#!/bin/bash
/snap/google-cloud-cli/current/platform/bundledpythonunix/bin/python3 -c "import numpy; print(numpy.__version__)" 2>&1
EOFCHECK

cat > ~/.check-env/check-9.sh <<'EOFCHECK'
#!/bin/bash
dpkg -l libatk1.0-0 libatk-bridge2.0-0 libcups2 libxkbcommon0 libgbm1 2>/dev/null | awk '/^ii/{print $2, "installed"}' | sort
playwright --version 2>/dev/null || echo "WARN: playwright not in PATH"
EOFCHECK

cat > ~/.check-env/check-10.sh <<'EOFCHECK'
#!/bin/bash
ls ~/.claude/projects/
EOFCHECK

cat > ~/.check-env/check-11.sh <<'EOFCHECK'
#!/bin/bash
python3 <<'PY'
import json
s = json.load(open('/home/claude/.claude/settings.json'))
p = s.get('permissions', {})
allow = p.get('allow', [])
deny  = p.get('deny',  [])
print('Allow entries:', len(allow))
print('Deny entries:', len(deny))
checks = [
    ('Skill(*) in allow',               'Skill(*)' in allow),
    ('Bash(sleep:*) in allow',          'Bash(sleep:*)' in allow),
    ('Bash(timeout:*) in allow',        'Bash(timeout:*)' in allow),
    ('Bash(.claude/skills:*) in allow', 'Bash(.claude/skills:*)' in allow),
    ('Bash(DISABLE_AUTH=*) in allow',   'Bash(DISABLE_AUTH=*)' in allow),
    ('Bash(NODE_ENV=*) in allow',       'Bash(NODE_ENV=*)' in allow),
    ('vercel deploy denied',            'Bash(vercel deploy:*)' in deny),
    ('vercel --prod denied',            'Bash(vercel --prod:*)' in deny),
    ('vercel promote denied',           'Bash(vercel promote:*)' in deny),
    ('git push origin main denied',     'Bash(git push origin main:*)' in deny),
    ('npm install NOT denied',          'Bash(npm install:*)' not in deny),
]
for name, ok in checks:
    print(('  PASS' if ok else '  FAIL') + ': ' + name)
PY
EOFCHECK

cat > ~/.check-env/check-12.sh <<'EOFCHECK'
#!/bin/bash
if [[ -d "$PWD/.claude/skills/run-with-logs" ]]; then
  WORKER="$PWD"
else
  WORKER=$(find ~/projects -maxdepth 1 -type d -not -path ~/projects 2>/dev/null | \
    while read d; do [[ -d "$d/.claude/skills/run-with-logs" ]] && echo "$d" && break; done)
fi
if [[ -z "$WORKER" ]]; then
  echo "SKIP: no worker projects with .claude/skills found"
  exit 0
fi
echo "Checking skills in: $WORKER"
RWL="$WORKER/.claude/skills/run-with-logs/scripts/run-with-logs.sh"
SS="$WORKER/.claude/skills/start-supabase/scripts/start-supabase.sh"
grep -q 'python3' "$RWL" 2>/dev/null && echo "PASS: run-with-logs uses python3 random port" || echo "FAIL: run-with-logs missing random-port logic"
grep -q 'PID_FILE' "$RWL" 2>/dev/null && echo "PASS: run-with-logs uses project-scoped PID file" || echo "FAIL: run-with-logs may use global pkill"
test -f "$SS" && echo "PASS: start-supabase skill present" || echo "FAIL: start-supabase skill missing"
grep -q 'md5' "$SS" 2>/dev/null && echo "PASS: start-supabase uses hash-based port isolation" || echo "FAIL: start-supabase missing hash isolation"
grep -q 'assume-unchanged' "$SS" 2>/dev/null && echo "PASS: start-supabase marks config.toml assume-unchanged" || echo "FAIL: start-supabase may leave config.toml dirty"
EOFCHECK

cat > ~/.check-env/check-13.sh <<'EOFCHECK'
#!/bin/bash
CANONICAL=~/.claude/projects/-home-claude-projects-reader-app/memory
CANONICAL_COUNT=$(ls "$CANONICAL"/*.md 2>/dev/null | wc -l)
PROJECT_ID=$(curl -sf -H "Metadata-Flavor: Google" http://metadata.google.internal/computeMetadata/v1/project/project-id)
BACKUP_EXISTS=$(gcloud storage ls "gs://${PROJECT_ID}-vps-backups/vm-state-latest.tar.gz" 2>/dev/null && echo yes || echo no)
if [[ $CANONICAL_COUNT -eq 0 ]]; then
  if [[ "$BACKUP_EXISTS" == "no" ]]; then echo "SKIP: no GCS backup exists yet"; else echo "FAIL: GCS backup exists but canonical memory is empty"; fi
else
  echo "PASS: canonical memory has $CANONICAL_COUNT files"
  UNSEEDED=0
  for d in ~/.claude/projects/-home-claude-projects-reader-*/memory; do
    [[ "$d" == "$CANONICAL" ]] && continue
    [[ -d "$d" ]] || continue
    worker=$(basename "$(dirname "$d")" | sed 's/-home-claude-projects-//')
    [[ -d ~/projects/"$worker" ]] || { echo "SKIP: $worker has no live clone"; continue; }
    count=$(ls "$d"/*.md 2>/dev/null | wc -l)
    if [[ $count -ge $CANONICAL_COUNT ]]; then
      echo "PASS: $worker seeded ($count files)"
    else
      echo "FAIL: $worker has only $count/$CANONICAL_COUNT files"
      UNSEEDED=$((UNSEEDED + 1))
    fi
  done
  [[ $UNSEEDED -eq 0 ]] && echo "PASS: all live worker memory dirs properly seeded"
fi
EOFCHECK

chmod +x ~/.check-env/*.sh

cat > ~/check-env.md <<'CHECKENV'
# Environment Health Check

Run each check below and report PASS/FAIL/SKIP based on its output.
Each check is a single pre-installed script — invoke it exactly as shown,
do NOT inline or unwrap the script content. Run nothing else.

After all checks, write a fenced code block with one line per check:
`[PASS/FAIL/SKIP] <name> -- <notes>`
Then a one-paragraph summary.

## 1. CLI tools
```bash
bash ~/.check-env/check-1.sh
```
Expected: all 9 tools print a version string.

## 2. Authentication
```bash
bash ~/.check-env/check-2.sh
```
Expected: gh shows account; gcloud prints a token.

## 3. CLI token env vars
```bash
bash ~/.check-env/check-3.sh
```
Expected: GH_TOKEN, VERCEL_TOKEN, SUPABASE_ACCESS_TOKEN each print `set`.

## 4. Docker (rootless)
```bash
bash ~/.check-env/check-4.sh
```
Expected: docker ps exits 0; hello-world greeting printed.

## 5. GitHub SSH
```bash
bash ~/.check-env/check-5.sh
```
Expected: "Hi <username>! You have successfully authenticated..."

## 6. GCS transfer bucket
```bash
bash ~/.check-env/check-6.sh
```
Expected: signed URL returns HTTP 200; object removed.

## 7. Gemini API
```bash
bash ~/.check-env/check-7.sh
```
Expected: prints `pong`.

## 8. gcloud IAP numpy
```bash
bash ~/.check-env/check-8.sh
```
Expected: prints a numpy version string.

## 9. Playwright infrastructure
```bash
bash ~/.check-env/check-9.sh
```
Expected: 5 OS packages installed; playwright version printed.

## 10. Project memory
```bash
bash ~/.check-env/check-10.sh
```
Expected: directories present for each active project.

## 11. Permissions
```bash
bash ~/.check-env/check-11.sh
```
Expected: allow >= 120, deny >= 20, all 11 spot-checks PASS.

## 12. Worker skill integrity
```bash
bash ~/.check-env/check-12.sh
```
Expected: PASS for all skill checks, or SKIP if no clones with .claude/skills.

## 13. Memory propagation
```bash
bash ~/.check-env/check-13.sh
```
Expected: PASS for canonical memory + worker seeding, or SKIP if first boot.
CHECKENV

echo ">>> Per-user setup complete for $(whoami)."
USEREOF

# --- Strip ANTHROPIC_API_KEY from system environment ---
# Remote Control uses OAuth. An API key in the environment prevents it from starting.
sed -i '/^ANTHROPIC_API_KEY=/d' /etc/environment 2>/dev/null || true

echo ">>> [$(date)] Bootstrap complete."
echo ">>> Next: SSH into the VM and run 'claude /login' to authenticate with claude.ai."
