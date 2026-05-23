#!/usr/bin/env bash
# Snapshot critical VM state to GCS so a recreated VM can restore it at boot.
#
# Backs up:
#   ~/.claude/projects/*/memory/  — project memory files
#   ~/.ssh/id_ed25519{,.pub}      — GitHub SSH key
#
# Claude OAuth credentials are NOT persisted — the user must /login after
# each VM recreation. Workers need a fresh interactive OAuth session anyway
# for the workspace trust dialog.
#
# Session JSONLs are also excluded — their presence makes Claude skip the
# trust dialog on fresh VMs, which breaks remote-control.
set -euo pipefail

PROJECT_ID=$(curl -sH "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)
BUCKET="gs://${PROJECT_ID}-vps-backups"
ARCHIVE=/tmp/vm-state-$(date +%Y%m%d-%H%M%S).tar.gz

echo ">>> Creating backup archive..."
# Only back up project memory/ subdirectories — not session JSONLs or session
# dirs. Session history causes claude to skip the workspace-trust dialog on
# fresh VMs, which breaks remote-control (trust is only recorded via the dialog).
MEMORY_DIRS=()
for d in "$HOME"/.claude/projects/*/memory; do
  [[ -d "$d" ]] && MEMORY_DIRS+=("${d#"$HOME/"}")
done

tar czf "$ARCHIVE" \
  -C "$HOME" \
  --ignore-failed-read \
  "${MEMORY_DIRS[@]+"${MEMORY_DIRS[@]}"}" \
  .ssh/id_ed25519 \
  .ssh/id_ed25519.pub \
  2>/dev/null

echo ">>> Uploading to $BUCKET..."
gcloud storage cp "$ARCHIVE" "$BUCKET/vm-state-latest.tar.gz"
gcloud storage cp "$ARCHIVE" "$BUCKET/$(basename "$ARCHIVE")"

rm -f "$ARCHIVE"
echo ">>> Backup complete: $BUCKET/vm-state-latest.tar.gz"
