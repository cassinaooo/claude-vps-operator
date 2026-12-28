#!/usr/bin/env bash
# One-shot setup to run the OPERATOR on a Mac — the counterpart to
# mac-bootstrap.sh (which sets up worker mode). The operator drives the VPS:
# terraform, worker spawning, secret management, backups.
#
# Usage:  bash scripts/mac-operator-bootstrap.sh
# Run from inside a clone of the operator repo. Idempotent.
#
# Credential model: the operator runs with YOUR owner gcloud identity (full
# access by design — unlike workers, which get impersonated agent creds).
# Hooks are project-scoped (.claude/settings.json in this repo, paths via
# $CLAUDE_PROJECT_DIR), so no user-scope settings changes are needed.
#
# NOTE — one operator at a time: WSL and Mac operators share memory through
# the git remote (the sync hook pull-rebases), but they don't share session
# context. Don't drive conflicting VPS operations from both concurrently.
set -euo pipefail

[[ "$(uname)" == "Darwin" ]] || { echo "This script is for macOS."; exit 1; }

PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
ZONE="${GCP_ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || echo us-central1-a)}"
[[ -n "$PROJECT_ID" ]] || { echo "Set GCP_PROJECT_ID or run: gcloud config set project <id>" >&2; exit 1; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
MEM_REPO="${OPERATOR_MEMORY_REPO:-}"

# --- 1. Dependencies ----------------------------------------------------------
command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh"; exit 1; }
command -v gcloud >/dev/null || { echo "Install + configure gcloud first (project ${PROJECT_ID}, zone ${ZONE})."; exit 1; }

echo ">>> Installing dependencies..."
brew list node >/dev/null 2>&1 || brew install node
brew list gh >/dev/null 2>&1 || brew install gh
brew list jq >/dev/null 2>&1 || brew install jq
# terraform is not in homebrew-core (removed when HashiCorp relicensed to
# BUSL) — it only ships from the hashicorp/tap tap.
command -v terraform >/dev/null 2>&1 || {
  brew tap hashicorp/tap
  brew install hashicorp/tap/terraform
}
command -v claude >/dev/null || npm install -g @anthropic-ai/claude-code
gh auth status >/dev/null 2>&1 || echo ">>> NOTE: run 'gh auth login' before operating."

# Terraform's GCS backend authenticates with Application Default Credentials,
# which are SEPARATE from `gcloud auth login`. Without them, `terraform init`
# dies on "could not find default credentials".
if [[ ! -f "$HOME/.config/gcloud/application_default_credentials.json" ]]; then
  echo ">>> NOTE: no Application Default Credentials. Terraform needs them:"
  echo "    gcloud auth application-default login"
fi

# --- 2. VPS SSH key + host alias ----------------------------------------------
# The claude user on the VM trusts ~/.ssh/claude_gcp.pub (injected via
# instance metadata at terraform apply). Both hosts must hold the SAME
# keypair — whichever machine applies terraform injects its key, and we
# don't want that to matter. Sources, in order:
#   1. GCP Secret Manager OPERATOR_VPS_SSH_KEY (preferred; owner-only)
#   2. ~/.claude-share/claude_gcp (Syncthing handoff)
KEY="$HOME/.ssh/claude_gcp"
if [[ ! -f "$KEY" ]]; then
  mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
  if gcloud secrets versions access latest --secret=OPERATOR_VPS_SSH_KEY \
       --project="$PROJECT_ID" > "$KEY" 2>/dev/null && [[ -s "$KEY" ]]; then
    chmod 600 "$KEY"
    echo ">>> VPS SSH key fetched from Secret Manager."
  elif [[ -f "$HOME/.claude-share/claude_gcp" ]]; then
    cp "$HOME/.claude-share/claude_gcp" "$KEY"; chmod 600 "$KEY"
    echo ">>> VPS SSH key copied from Syncthing share."
  else
    rm -f "$KEY"
    echo ">>> WARN: no VPS SSH key found (SM secret OPERATOR_VPS_SSH_KEY or ~/.claude-share/claude_gcp)."
    echo "    ssh-vps.sh will not work until the key exists here."
  fi
fi
[[ -f "$KEY" && ! -f "$KEY.pub" ]] && ssh-keygen -y -f "$KEY" > "$KEY.pub" 2>/dev/null || true

if ! grep -q "^Host claude-vps" "$HOME/.ssh/config" 2>/dev/null; then
  cat >> "$HOME/.ssh/config" <<'SSHCFG'

Host claude-vps
  HostName claude-code-vps
  User claude
  IdentityFile ~/.ssh/claude_gcp
  ProxyCommand gcloud compute start-iap-tunnel %h %p --listen-on-stdin --project=${PROJECT_ID} --zone=${ZONE}
  ServerAliveInterval 60
  ServerAliveCountMax 10
SSHCFG
  echo ">>> Added claude-vps host to ~/.ssh/config (zone ${ZONE} — keep in sync with terraform.tfvars)."
fi

# --- 3. Operator memory (git-backed, multi-host) --------------------------------
# Clone the private memory repo and symlink this clone's Claude project
# memory path at it. The Edit|Write hook pull-rebases + pushes on every
# memory change, so WSL and Mac converge through the remote.
MANGLED=$(echo "$REPO_DIR" | tr '/.' '--')
PROJ_DIR="$HOME/.claude/projects/$MANGLED"
MEM_CLONE="$HOME/.claude-operator-memory"
if [[ ! -d "$MEM_CLONE/.git" ]]; then
  git clone -q "$MEM_REPO" "$MEM_CLONE"
  echo ">>> Cloned operator memory repo."
else
  git -C "$MEM_CLONE" pull -q --rebase || true
fi
mkdir -p "$PROJ_DIR"
if [[ -d "$PROJ_DIR/memory" && ! -L "$PROJ_DIR/memory" ]]; then
  # An empty dir is just Claude Code having pre-created the path — safe to
  # swap for the symlink. A non-empty one holds unpushed local memories.
  if rmdir "$PROJ_DIR/memory" 2>/dev/null; then
    ln -sfn "$MEM_CLONE" "$PROJ_DIR/memory"
    echo ">>> Memory linked: $PROJ_DIR/memory → $MEM_CLONE (replaced empty dir)"
  else
    echo ">>> WARN: $PROJ_DIR/memory exists as a non-empty real dir — leaving it"
    echo "    alone. Move its files into $MEM_CLONE, then re-run this script."
  fi
else
  ln -sfn "$MEM_CLONE" "$PROJ_DIR/memory"
  echo ">>> Memory linked: $PROJ_DIR/memory → $MEM_CLONE"
fi

# --- 4. terraform.tfvars reminder -----------------------------------------------
# terraform.tfvars is gitignored (pins zone/machine_type/disk). Terraform
# applies from this Mac need it locally.
if [[ ! -f "$REPO_DIR/terraform/terraform.tfvars" ]]; then
  echo ">>> NOTE: terraform/terraform.tfvars is missing (gitignored). Copy it from"
  echo "    the WSL box or Syncthing before running terraform here — it pins"
  echo "    zone=${ZONE} and the machine shape. Without it, defaults apply."
fi

echo ""
echo ">>> Operator bootstrap complete. Open Claude Code in $REPO_DIR — the"
echo ">>> repo's .claude/settings.json wires the memory-sync and push-sweep hooks."
