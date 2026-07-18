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

# --- Session transcripts (REFERENCE ONLY — never restored) ---
# Worker session JSONLs are archived separately so past prompts/conversations
# can be recovered later. Deliberately NOT part of vm-state-latest.tar.gz:
# startup.sh restores that archive into $HOME, and restored session history
# makes Claude skip the workspace-trust dialog, which breaks remote-control.
# This archive is write-only history; nothing ever restores it to a VM.
# Non-fatal: a failure here must never block the destroy flow.
(
  set +e
  SESS_ARCHIVE=/tmp/session-transcripts-$(date +%Y%m%d-%H%M%S).tar.gz
  SESS_FILES=$(find "$HOME/.claude/projects" -maxdepth 2 -name '*.jsonl' -type f 2>/dev/null)
  if [[ -n "$SESS_FILES" ]]; then
    tar czf "$SESS_ARCHIVE" -C "$HOME" --ignore-failed-read \
      $(echo "$SESS_FILES" | sed "s|^$HOME/||") 2>/dev/null
    gcloud storage cp "$SESS_ARCHIVE" "$BUCKET/$(basename "$SESS_ARCHIVE")" \
      && echo ">>> Session transcripts archived: $BUCKET/$(basename "$SESS_ARCHIVE")" \
      || echo ">>> WARN: session transcript upload failed (non-fatal)"
    rm -f "$SESS_ARCHIVE"
  else
    echo ">>> No session transcripts found to archive."
  fi
) || true
