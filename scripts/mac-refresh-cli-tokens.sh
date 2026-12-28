#!/usr/bin/env bash
# macOS port of the VPS refresh-cli-tokens (terraform/startup.sh). Pulls the
# same agent-scoped tokens from GCP Secret Manager into
# ~/.config/claude-vps/tokens.env — but authenticates by IMPERSONATING the
# claude-vps service account instead of reading the GCE metadata server.
#
# Impersonation is the point, not a workaround: your user creds can read
# every secret in the project (including raw prod keys the VPS SA is denied),
# so fetching as yourself would silently widen what workers on this machine
# can reach. Impersonating claude-vps@ preserves the exact 403/200 matrix the
# VPS workers live under. One-time grant (bootstrap attempts it):
#   gcloud iam service-accounts add-iam-policy-binding \
#     claude-vps@<your-gcp-project-id>.iam.gserviceaccount.com \
#     --member="user:<you>" --role=roles/iam.serviceAccountTokenCreator
#
# Re-run after rotating any secret. Then re-run mac-link-worker.sh on each
# clone to re-render its .claude/settings.local.json env block.
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
[[ -n "$PROJECT_ID" ]] || { echo "Set GCP_PROJECT_ID or run: gcloud config set project <id>" >&2; exit 1; }
SA="claude-vps@${PROJECT_ID}.iam.gserviceaccount.com"
TOKENS_FILE="$HOME/.config/claude-vps/tokens.env"

mkdir -p "$(dirname "$TOKENS_FILE")"
touch "$TOKENS_FILE"
chmod 600 "$TOKENS_FILE"

fetch_to_env() {
  local secret="$1" env_var="$2" value
  value=$(gcloud secrets versions access latest --secret="$secret" \
    --project="$PROJECT_ID" --impersonate-service-account="$SA" 2>/dev/null || true)
  if [[ -n "$value" ]]; then
    # BSD sed needs -i '' ; write to temp instead for portability.
    grep -v "^export $env_var=" "$TOKENS_FILE" > "$TOKENS_FILE.tmp" || true
    printf 'export %s=%q\n' "$env_var" "$value" >> "$TOKENS_FILE.tmp"
    mv "$TOKENS_FILE.tmp" "$TOKENS_FILE"
    chmod 600 "$TOKENS_FILE"
    echo ">>> Loaded $env_var"
  else
    echo ">>> $secret: not readable (no version, or impersonation not granted) — skipped"
  fi
}

# Keep this list in lockstep with terraform/startup.sh fetch_to_env calls.
fetch_to_env VERCEL_TOKEN VERCEL_TOKEN
fetch_to_env SUPABASE_ACCESS_TOKEN SUPABASE_ACCESS_TOKEN
fetch_to_env GH_TOKEN GH_TOKEN
fetch_to_env SENTRY_DEBUG_TOKEN SENTRY_DEBUG_TOKEN
fetch_to_env STRIPE_AGENT_SANDBOX_TOKEN STRIPE_AGENT_SANDBOX_TOKEN
fetch_to_env STRIPE_AGENT_PROD_TOKEN STRIPE_AGENT_PROD_TOKEN
fetch_to_env POSTHOG_AGENT_DEV_PREVIEW_TOKEN POSTHOG_AGENT_DEV_PREVIEW_TOKEN
fetch_to_env POSTHOG_AGENT_PROD_TOKEN POSTHOG_AGENT_PROD_TOKEN
fetch_to_env CLOUDFLARE_AGENT_TOKEN CLOUDFLARE_AGENT_TOKEN

# GitHub SSH key → a DEDICATED file. The VPS writes ~/.ssh/id_ed25519, but on
# a personal Mac that path may hold the user's own key — never clobber it.
# Linked clones use this via GIT_SSH_COMMAND (see mac-link-worker.sh).
WORKER_KEY="$HOME/.ssh/id_worker_ed25519"
key_data=$(gcloud secrets versions access latest --secret=GITHUB_SSH_KEY \
  --project="$PROJECT_ID" --impersonate-service-account="$SA" 2>/dev/null || true)
if [[ -n "$key_data" ]]; then
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  printf '%s\n' "$key_data" > "$WORKER_KEY"
  chmod 600 "$WORKER_KEY"
  ssh-keygen -y -f "$WORKER_KEY" > "$WORKER_KEY.pub" 2>/dev/null || true
  echo ">>> Loaded GITHUB_SSH_KEY → $WORKER_KEY"
else
  echo ">>> GITHUB_SSH_KEY: not readable — skipped"
fi

echo ">>> Done. Tokens: $TOKENS_FILE"
