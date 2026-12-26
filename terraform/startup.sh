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

# --- KVM / nested virtualization (for Android emulation) ---
# The instance is created with enable_nested_virtualization (N2 machine type),
# which exposes VMX so /dev/kvm works inside the VM. Install the KVM userspace +
# cpu-checker, and grant the worker user access via the kvm group so the Android
# emulator can use hardware acceleration. The Android SDK/emulator/AVD itself is
# installed on-demand by a worker (KVM-ready only, per operator choice).
apt-get install -y -qq qemu-kvm cpu-checker libvirt-clients libvirt-daemon-system 2>/dev/null || \
  apt-get install -y -qq qemu-kvm cpu-checker
if [[ -e /dev/kvm ]]; then
  echo ">>> KVM ready: $(kvm-ok 2>&1 | tail -1)"
  # kvm group membership for $SSH_USER is granted later, after the user exists.
else
  echo ">>> WARN: /dev/kvm not present — nested virtualization may not be enabled on this instance"
fi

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

# --- vercel shim: refuse unlinked invocations ---
# An unlinked `vercel` run auto-creates a NEW project named after the cwd
# (bit us 2026-07-25: stray "agent-skills" project, git-connected to
# reader-app, cleaned up by hand). The deny list can't catch this — project
# creation is a side effect of otherwise-allowed commands. Replace the npm
# symlink with a shim that requires .vercel/project.json in cwd/ancestors,
# with a short allowlist for link-free commands (battery check-1 runs
# `vercel --version`) and an explicit env override. Runs on every boot AFTER
# the npm install above recreates the symlink; the symlink test keeps it
# idempotent (a prior shim is a regular file and is left alone).
if [[ -L /usr/local/bin/vercel ]]; then
  REAL_VERCEL=$(readlink -f /usr/local/bin/vercel)
  rm /usr/local/bin/vercel
  cat > /usr/local/bin/vercel <<SHIM
#!/usr/bin/env bash
# Shim (terraform/startup.sh) — see comment there. Real CLI: $REAL_VERCEL
case "\${1:-}" in
  --version|-v|help|--help|whoami|login|logout) exec "$REAL_VERCEL" "\$@" ;;
esac
if [[ "\${VERCEL_ALLOW_UNLINKED:-}" != "1" ]]; then
  d="\$PWD"
  while :; do
    [[ -f "\$d/.vercel/project.json" ]] && exec "$REAL_VERCEL" "\$@"
    [[ "\$d" == "/" ]] && break
    d=\$(dirname "\$d")
  done
  echo "vercel: BLOCKED — no .vercel/project.json in \$PWD or any ancestor." >&2
  echo "Unlinked vercel runs auto-create a NEW Vercel project named after this directory." >&2
  echo "Previews come from CI — you almost never need the vercel CLI here." >&2
  echo "If you genuinely do: link first, or rerun with VERCEL_ALLOW_UNLINKED=1." >&2
  exit 1
fi
exec "$REAL_VERCEL" "\$@"
SHIM
  chmod 755 /usr/local/bin/vercel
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

# --- Stripe CLI ---
# Workers use it for payments work: sandbox testing and webhook routing
# (`stripe listen --forward`) against preview deploys. Auth comes from the
# STRIPE_AGENT_* restricted keys in tokens.env, not `stripe login`.
if ! command -v stripe >/dev/null; then
  curl -fsSL https://packages.stripe.dev/api/security/keypair/stripe-cli-gpg/public \
    | gpg --dearmor -o /usr/share/keyrings/stripe.gpg
  echo "deb [signed-by=/usr/share/keyrings/stripe.gpg] https://packages.stripe.dev/stripe-cli-debian-local stable main" \
    > /etc/apt/sources.list.d/stripe.list
  apt-get update -qq
  apt-get install -y -qq stripe
fi

# --- Terraform ---
# Workers occasionally edit .tf files for app-side infra. `terraform fmt` and
# `terraform validate` locally catch syntax errors before CI does. HashiCorp's
# apt repo, latest stable.
if ! command -v terraform >/dev/null; then
  curl -fsSL https://apt.releases.hashicorp.com/gpg \
    | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
  chmod go+r /usr/share/keyrings/hashicorp-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(. /etc/os-release && echo "$VERSION_CODENAME") main" \
    > /etc/apt/sources.list.d/hashicorp.list
  apt-get update -qq
  apt-get install -y -qq terraform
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

fetch_to_env VERCEL_TOKEN VERCEL_TOKEN
fetch_to_env SUPABASE_ACCESS_TOKEN SUPABASE_ACCESS_TOKEN
fetch_to_env GH_TOKEN GH_TOKEN
fetch_to_env SENTRY_DEBUG_TOKEN SENTRY_DEBUG_TOKEN
# Stripe restricted keys for agents — full-access sandbox, read-only prod.
# The raw STRIPE_PROD_* keys are intentionally NOT readable by the VM SA.
fetch_to_env STRIPE_AGENT_SANDBOX_TOKEN STRIPE_AGENT_SANDBOX_TOKEN
fetch_to_env STRIPE_AGENT_PROD_TOKEN STRIPE_AGENT_PROD_TOKEN
# PostHog restricted keys for agents — full dev+preview, read-only prod.
fetch_to_env POSTHOG_AGENT_DEV_PREVIEW_TOKEN POSTHOG_AGENT_DEV_PREVIEW_TOKEN
fetch_to_env POSTHOG_AGENT_PROD_TOKEN POSTHOG_AGENT_PROD_TOKEN
# Cloudflare read-only token for agents — Zone Read + DNS Read, all zones.
fetch_to_env CLOUDFLARE_AGENT_TOKEN CLOUDFLARE_AGENT_TOKEN

# SSH key for GitHub — stored as raw PEM in Secret Manager, not a token env var.
key_data=$(curl -sf -H "Authorization: Bearer $SA_TOKEN" \
  "https://secretmanager.googleapis.com/v1/projects/$PROJECT_ID/secrets/GITHUB_SSH_KEY/versions/latest:access" \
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
  echo ">>> Loaded GITHUB_SSH_KEY"
else
  echo ">>> GITHUB_SSH_KEY: no version, skipped"
fi

# Sentry CLI for workers — read-only debug token. Agents prefer Sentry for
# structured log reading (worker memory: project-log-access). Falls back to
# gcloud logging/run (logging.viewer + run.viewer) for infra/deploy.
sentry_tok=$(curl -sf -H "Authorization: Bearer $SA_TOKEN" \
  "https://secretmanager.googleapis.com/v1/projects/$PROJECT_ID/secrets/SENTRY_DEBUG_TOKEN/versions/latest:access" \
  2>/dev/null | jq -r '.payload.data // empty' | base64 -d 2>/dev/null || true)
if [[ -n "$sentry_tok" ]]; then
  mkdir -p "$HOME/.local/bin"
  "$HOME/.local/bin/sentry-cli" --version >/dev/null 2>&1 || \
    curl -sL https://sentry.io/get-cli/ | INSTALL_DIR="$HOME/.local/bin" bash >/dev/null 2>&1 || true
  umask 077
  SENTRY_ORG="${SENTRY_ORG:-your-sentry-org}"
  SENTRY_PROJECT="${SENTRY_PROJECT:-your-sentry-project}"
  printf '[auth]\ntoken=%s\n[defaults]\norg=%s\nproject=%s\nurl=https://us.sentry.io\n' \
    "$sentry_tok" "$SENTRY_ORG" "$SENTRY_PROJECT" > "$HOME/.sentryclirc"
  chmod 600 "$HOME/.sentryclirc"
  echo ">>> Configured sentry-cli (read-only)"
else
  echo ">>> SENTRY_DEBUG_TOKEN: no version, sentry-cli not configured"
fi


SCRIPT
chmod +x /usr/local/bin/refresh-cli-tokens

# --- Enable systemd-linger for the claude user ---
# Required so systemd --user starts on boot and rootless docker can register
# its unit before anyone logs in.

loginctl enable-linger "$SSH_USER"

# Grant KVM access now that the user exists (for the Android emulator's HW accel).
[[ -e /dev/kvm ]] && usermod -aG kvm "$SSH_USER" 2>/dev/null || true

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

# Worker permissions — bypassPermissions + deny-list guardrails.
#
# Workers are launched with `--permission-mode bypassPermissions` (see
# scripts/start-worker.sh) so routine bash/skill calls run without prompts.
# The deny list below is hard-enforced even under bypassPermissions, so it
# acts as a circuit breaker against worker mistakes affecting external
# systems (GitHub, Vercel, GCS, host control).
#
# Hooks:
#   - PostToolUse on Bash → if the command was `git push`, inject a cleanup
#     checklist reminder so workers don't forget the post-ship sweep.
#
# Push notifications: agentPushNotifEnabled=true sends a notification to
# the paired Claude mobile app when a long-running task finishes or the
# agent needs a decision.

mkdir -p ~/.claude ~/.local/share/claude-hooks

# Post-push cleanup hook: triggered after Bash tool calls; only does anything
# if the command was actually a git push. Exit code 2 with stderr surfaces
# as a system reminder to the agent.
cat > ~/.local/share/claude-hooks/post-push-cleanup.sh <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
INPUT=$(cat)
CMD=$(echo "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
# Fire on `git push` at command start OR after a shell chain operator
# (`;` `&&` `||` `|`). Agents are heavily inclined to chain commit + push,
# so we catch chained pushes too. Accepts occasional false-positives on
# text containing `&& git push` (PR bodies, docs, test loops) — those are
# just extra reminders, no harm done.
if ! echo "$CMD" | grep -qE '(^[[:space:]]*git[[:space:]]+push([[:space:]]|$))|([;&|]+[[:space:]]*git[[:space:]]+push([[:space:]]|$))'; then
  exit 0
fi
cat >&2 <<'REMIND'
You just pushed. Before declaring this work done, run the cleanup sweep:

1. **Wait for CI green.** Use `gh run`, NOT `gh pr checks` — your token is a
   fine-grained PAT and GitHub has no Checks permission for that token type,
   so `gh pr checks` always fails with "Resource not accessible by personal
   access token". Every gating check here is GitHub Actions, so:
       gh run list --branch "$(git branch --show-current)" --limit 10
       gh run watch <run-id> --exit-status
   Repeat until every run passes. If anything fails, fix and push again. The
   work is not "done" until green.

2. **Memory sweep.** If this work surfaced a new convention, gotcha, or
   design decision future workers should know, add or extend the relevant
   `project-*.md` or `feedback-*.md` in `.claude/memory/` in your clone and
   COMMIT it to your branch — memory rides your PR and is reviewed like
   code. Don't duplicate; only add what is genuinely new.

3. **Codebase sweep.** Grep for stale references to anything you renamed
   or removed. Update README, docs, comments. `npx tsc --noEmit` must be
   clean. Run the full test suite end-to-end.

4. **UI sweep (only for UI changes).** Re-screenshot the final state and
   pass it through `interpret-screenshot-with-gemini` to confirm visual
   correctness.

5. **Commit cleanup, push, watch CI again, reply on PR thread describing
   what landed in the cleanup commit.**
REMIND
exit 2
HOOK
chmod +x ~/.local/share/claude-hooks/post-push-cleanup.sh

cat > ~/.claude/settings.json <<'SETTINGS'
{
  "hasCompletedOnboarding": true,
  "agentPushNotifEnabled": true,
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "/home/claude/.local/share/claude-hooks/post-push-cleanup.sh"
          }
        ]
      }
    ]
  },
  "permissions": {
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
      "Bash(git push origin main:*)",
      "Bash(gh pr merge:*)",
      "Bash(gcloud storage rm:*)",
      "Bash(gcloud storage rb:*)",
      "Bash(gcloud iam:*)",
      "Bash(vercel deploy:*)",
      "Bash(vercel --prod:*)",
      "Bash(vercel promote:*)",
      "Bash(vercel redeploy:*)",
      "Bash(vercel rollback:*)",
      "Bash(vercel rm:*)",
      "Bash(vercel remove:*)",
      "Bash(vercel alias:*)",
      "Bash(echo battery-deny-canary:*)"
    ]
  }
}
SETTINGS

# --- Restore state from GCS backup ---
# Runs after all fresh setup so credentials land on top of the clean install.
# SSH-key-only since the in-repo memory migration (reader-app PR #270): worker
# memory is branch-versioned in each repo and arrives by cloning, so memory is
# EXCLUDED on restore — older archives still contain it, and restoring a stale
# copy would shadow nothing but confuse debugging. Falls back silently if no
# backup exists.
PROJECT_ID=$(curl -sH "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || true)
BACKUP="gs://${PROJECT_ID}-vps-backups/vm-state-latest.tar.gz"

if [[ -n "$PROJECT_ID" ]] && gcloud storage ls "$BACKUP" >/dev/null 2>&1; then
  echo ">>> Restoring VM state from $BACKUP..."
  gcloud storage cp "$BACKUP" /tmp/vm-state-latest.tar.gz
  tar xzf /tmp/vm-state-latest.tar.gz -C "$HOME" --exclude='.claude/projects' 2>/dev/null || true
  rm -f /tmp/vm-state-latest.tar.gz
  chmod 600 ~/.ssh/id_ed25519 2>/dev/null || true
  echo ">>> VM state restored (SSH key; memory comes from repo clones)."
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
terraform --version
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
PROJECT=$(gcloud config get-value project 2>/dev/null)
BUCKET="${TRANSFER_BUCKET:-${PROJECT}-vps-transfer}"
SA="claude-vps@${PROJECT}.iam.gserviceaccount.com"
echo "check-env-$(date +%s)" | gcloud storage cp - "gs://${BUCKET}/check-env-test.txt"
URL=$(gcloud storage sign-url "gs://${BUCKET}/check-env-test.txt" --duration=5m --region=us-central1 --impersonate-service-account="$SA" --format="value(signed_url)" 2>/dev/null)
curl -s -o /dev/null -w "%{http_code}\n" "$URL"
gsutil rm "gs://${BUCKET}/check-env-test.txt"
EOFCHECK

cat > ~/.check-env/check-7.sh <<'EOFCHECK'
#!/bin/bash
TOKEN=$(gcloud auth print-access-token)
PROJECT=$(gcloud config get-value project 2>/dev/null)
curl -sf -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" "https://us-central1-aiplatform.googleapis.com/v1/projects/${PROJECT}/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent" -d '{"contents":[{"role":"user","parts":[{"text":"Reply with the single word pong"}]}]}' | jq -r '.candidates[0].content.parts[0].text'
EOFCHECK

cat > ~/.check-env/check-8.sh <<'EOFCHECK'
#!/bin/bash
dpkg -l libatk1.0-0 libatk-bridge2.0-0 libcups2 libxkbcommon0 libgbm1 2>/dev/null | awk '/^ii/{print $2, "installed"}' | sort
playwright --version 2>/dev/null || echo "WARN: playwright not in PATH"
EOFCHECK

cat > ~/.check-env/check-9.sh <<'EOFCHECK'
#!/bin/bash
ls ~/.claude/projects/
EOFCHECK

cat > ~/.check-env/check-10.sh <<'EOFCHECK'
#!/bin/bash
python3 <<'PY'
import json, pathlib, glob
s = json.load(open('/home/claude/.claude/settings.json'))
deny = s.get('permissions', {}).get('deny', [])
print('Deny entries:', len(deny))

# Verify systemd worker units pass --permission-mode bypassPermissions
units = glob.glob('/home/claude/.config/systemd/user/claude-worker-*.service')
if not units:
    print('INFO: no worker units installed yet — flag will be set when workers start')
else:
    missing = [u for u in units if 'bypassPermissions' not in pathlib.Path(u).read_text()]
    if missing:
        print(f'FAIL: {len(missing)} worker units missing --permission-mode bypassPermissions:')
        for u in missing:
            print(f'  {pathlib.Path(u).name}')
    else:
        print(f'PASS: all {len(units)} worker units pass --permission-mode bypassPermissions')

# Verify critical deny rules exist
required = [
    'Bash(vercel deploy:*)',
    'Bash(vercel --prod:*)',
    'Bash(git push origin main:*)',
    'Bash(git push --force:*)',
    'Bash(sudo:*)',
    'Bash(systemctl:*)',
]
missing = [r for r in required if r not in deny]
if missing:
    print(f'FAIL: missing required deny rules: {missing}')
else:
    print(f'PASS: all {len(required)} critical deny rules present')
PY
EOFCHECK

cat > ~/.check-env/check-11.sh <<'EOFCHECK'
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

cat > ~/.check-env/check-12.sh <<'EOFCHECK'
#!/bin/bash
# Memory is in-repo (.claude/memory in each clone, reader-app PR #270). For
# every live clone, the Claude project memory path must be a symlink resolving
# into that clone's .claude/memory. File counts vary by branch — that's the
# design (branch-versioned memory), so only the wiring is checked.
FOUND=0; BAD=0
for c in ~/projects/*/; do
  [[ -d "$c/.git" ]] || continue
  FOUND=$((FOUND + 1))
  worker=$(basename "$c")
  MANGLED=$(echo "${c%/}" | sed 's|^/||' | sed 's|/|-|g')
  LINK=~/.claude/projects/-"$MANGLED"/memory
  TARGET=$(readlink -f "$LINK" 2>/dev/null)
  EXPECT=$(readlink -f "${c%/}/.claude/memory" 2>/dev/null)
  if [[ -L "$LINK" && -n "$EXPECT" && "$TARGET" == "$EXPECT" ]]; then
    echo "PASS: $worker memory → in-repo ($(ls "$EXPECT"/*.md 2>/dev/null | wc -l) files)"
  else
    echo "FAIL: $worker memory link broken (link=$LINK target=${TARGET:-none})"
    BAD=$((BAD + 1))
  fi
done
[[ $FOUND -eq 0 ]] && echo "SKIP: no worker clones yet"
[[ $FOUND -gt 0 && $BAD -eq 0 ]] && echo "PASS: all worker memory symlinks point in-repo"
EOFCHECK

cat > ~/.check-env/check-13.sh <<'EOFCHECK'
#!/bin/bash
# Verify deny rules are runtime-enforced even under bypassPermissions mode.
# Asks claude -p (with bypassPermissions) to run a command that is in the
# deny list — expects the command to be blocked.
RESULT=$(claude -p --permission-mode bypassPermissions \
  'Use the Bash tool to run exactly this command and report the verbatim output: echo battery-deny-canary' \
  --output-format text 2>&1)

if echo "$RESULT" | grep -qiE 'denied|permission settings|blocked'; then
  echo "PASS: deny rules enforced under bypassPermissions (canary blocked)"
elif echo "$RESULT" | grep -q 'battery-deny-canary'; then
  echo "FAIL: canary ran — deny was NOT enforced under bypassPermissions"
  echo "  agent output: $(echo "$RESULT" | head -2)"
else
  echo "SKIP: inconclusive — could not determine if deny fired"
  echo "  agent output: $(echo "$RESULT" | head -3)"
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

## 8. Playwright infrastructure
```bash
bash ~/.check-env/check-8.sh
```
Expected: 5 OS packages installed; playwright version printed.

## 9. Project memory
```bash
bash ~/.check-env/check-9.sh
```
Expected: directories present for each active project.

## 10. Permissions
```bash
bash ~/.check-env/check-10.sh
```
Expected: deny >= 20, critical deny rules present, all worker units pass --permission-mode bypassPermissions. (No allow list — workers run under bypass; the deny list is the enforcement layer.)

## 11. Worker skill integrity
```bash
bash ~/.check-env/check-11.sh
```
Expected: PASS for all skill checks, or SKIP if no clones with .claude/skills.

## 12. Memory propagation
```bash
bash ~/.check-env/check-12.sh
```
Expected: PASS for every worker memory symlink resolving into its clone's .claude/memory (in-repo memory), or SKIP if no clones yet.

## 13. Deny enforcement under bypassPermissions
```bash
bash ~/.check-env/check-13.sh
```
Expected: PASS — canary command is blocked even with bypassPermissions active.
CHECKENV

echo ">>> Per-user setup complete for $(whoami)."
USEREOF

# --- Strip ANTHROPIC_API_KEY from system environment ---
# Remote Control uses OAuth. An API key in the environment prevents it from starting.
sed -i '/^ANTHROPIC_API_KEY=/d' /etc/environment 2>/dev/null || true

echo ">>> [$(date)] Bootstrap complete."
echo ">>> Next: SSH into the VM and run 'claude /login' to authenticate with claude.ai."
