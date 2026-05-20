#!/usr/bin/env bash
# Upload ~/.claude/.credentials.json from the VM to Secret Manager so it can
# be restored automatically on the next VM recreation (no manual /login needed).
# Run this from the operator machine after the user does /login on the VM.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ID="reader-app-496702"

creds=$(bash "$SCRIPT_DIR/ssh-vps.sh" "cat ~/.claude/.credentials.json 2>/dev/null" 2>/dev/null)

if [[ -z "$creds" ]]; then
  echo "ERROR: ~/.claude/.credentials.json not found on VM — has /login been run?" >&2
  exit 1
fi

printf '%s' "$creds" | gcloud secrets versions add claude-credentials \
  --data-file=- --project="$PROJECT_ID"

echo ">>> Claude credentials uploaded to Secret Manager (version created)."
echo ">>> Next VM recreation will restore them automatically."
