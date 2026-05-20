#!/usr/bin/env bash
# Snapshot critical VM state to GCS so a recreated VM can restore it at boot.
#
# Backs up:
#   ~/.claude/projects/      — project memory files (most valuable)
#   ~/.ssh/id_ed25519{,.pub} — GitHub SSH key
#
# Note: ~/.claude/.credentials.json is NOT in this backup — it is persisted
# separately via Secret Manager (scripts/upload-claude-credentials.sh) and
# restored automatically at boot by refresh-cli-tokens.
#
# Skips cache, plugins, sessions, history — all large and easily regenerated.
set -euo pipefail

PROJECT_ID=$(curl -sH "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)
BUCKET="gs://${PROJECT_ID}-vps-backups"
ARCHIVE=/tmp/vm-state-$(date +%Y%m%d-%H%M%S).tar.gz

echo ">>> Creating backup archive..."
tar czf "$ARCHIVE" \
  -C "$HOME" \
  --ignore-failed-read \
  .claude/projects \
  .ssh/id_ed25519 \
  .ssh/id_ed25519.pub \
  2>/dev/null

echo ">>> Uploading to $BUCKET..."
gcloud storage cp "$ARCHIVE" "$BUCKET/vm-state-latest.tar.gz"
gcloud storage cp "$ARCHIVE" "$BUCKET/$(basename "$ARCHIVE")"

rm -f "$ARCHIVE"
echo ">>> Backup complete: $BUCKET/vm-state-latest.tar.gz"
