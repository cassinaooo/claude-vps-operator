#!/usr/bin/env bash
# One-shot setup for running reader-app workers NATIVELY on a Mac, driven
# interactively (VS Code + Claude Code extension / terminal). No systemd, no
# remote-control — this is "worker mode" for closely-driven local sessions
# with the SAME dependencies, credentials, and memory the VPS workers get.
#
# Usage:  bash scripts/mac-bootstrap.sh
# Idempotent — re-run any time (also refreshes the memory snapshot).
#
# After bootstrap, per-clone:  bash scripts/mac-link-worker.sh <clone-path>
set -euo pipefail

[[ "$(uname)" == "Darwin" ]] || { echo "This script is for macOS."; exit 1; }

PROJECT_ID="reader-app-496702"
SA="claude-vps@${PROJECT_ID}.iam.gserviceaccount.com"
BUCKET="gs://${PROJECT_ID}-vps-backups"
CANON_MEM="$HOME/.claude-worker-memory/reader-app"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- 1. Dependencies (brew + npm) -------------------------------------------
command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh"; exit 1; }
command -v gcloud >/dev/null || { echo "Install + configure gcloud first (project ${PROJECT_ID}, zone us-east1-c)."; exit 1; }

echo ">>> Installing dependencies..."
brew list node >/dev/null 2>&1 || brew install node
brew list gh >/dev/null 2>&1 || brew install gh
brew list jq >/dev/null 2>&1 || brew install jq
brew list direnv >/dev/null 2>&1 || brew install direnv
brew list tmux >/dev/null 2>&1 || brew install tmux
brew list stripe-cli >/dev/null 2>&1 || brew install stripe/stripe-cli/stripe
brew list supabase >/dev/null 2>&1 || brew install supabase/tap/supabase
command -v claude >/dev/null || npm install -g @anthropic-ai/claude-code
command -v docker >/dev/null || echo ">>> NOTE: no docker CLI — install OrbStack (or Docker Desktop) for 'supabase start' stacks."

if ! grep -q 'direnv hook' "$HOME/.zshrc" 2>/dev/null; then
  echo 'eval "$(direnv hook zsh)"' >> "$HOME/.zshrc"
  echo ">>> Added direnv hook to ~/.zshrc (restart your shell)."
fi

# --- 2. Impersonation grant (one-time, idempotent) ---------------------------
# Lets your user creds mint tokens AS the claude-vps SA so token fetches see
# exactly what VPS workers see (agent tokens 200, raw prod secrets 403).
ME=$(gcloud config get-value account 2>/dev/null)
echo ">>> Ensuring $ME can impersonate $SA..."
gcloud iam service-accounts add-iam-policy-binding "$SA" \
  --project="$PROJECT_ID" \
  --member="user:$ME" \
  --role="roles/iam.serviceAccountTokenCreator" >/dev/null 2>&1 \
  || echo ">>> WARN: could not add tokenCreator binding (already present, or insufficient perms)."

# --- 3. Secrets → tokens.env (same path/format as the VPS) -------------------
bash "$SCRIPT_DIR/mac-refresh-cli-tokens.sh"

# --- 4. Worker memory snapshot (READ-MOSTLY) ---------------------------------
# Pulls the canonical reader-app worker memory out of the VPS backup archive.
# The Mac copy is a read-mostly mirror: re-run bootstrap to refresh it, and
# NEVER push it back — backup-vm-state.sh on the VPS owns vm-state-latest.tar.gz
# and two writers would clobber each other.
echo ">>> Pulling worker memory snapshot..."
TMPD=$(mktemp -d)
gcloud storage cp "$BUCKET/vm-state-latest.tar.gz" "$TMPD/" \
  --impersonate-service-account="$SA"
tar -xzf "$TMPD/vm-state-latest.tar.gz" -C "$TMPD" \
  ".claude/projects/-home-claude-projects-reader-app/memory" 2>/dev/null \
  || echo ">>> WARN: no reader-app memory dir in archive."
if [[ -d "$TMPD/.claude/projects/-home-claude-projects-reader-app/memory" ]]; then
  mkdir -p "$CANON_MEM"
  rsync -a --delete "$TMPD/.claude/projects/-home-claude-projects-reader-app/memory/" "$CANON_MEM/"
  echo ">>> Memory: $CANON_MEM ($(ls "$CANON_MEM" | wc -l | tr -d ' ') files)"
fi
rm -rf "$TMPD"

# --- 5. Post-push cleanup hook (same content as the VPS) ---------------------
HOOK_DIR="$HOME/.local/share/claude-hooks"
mkdir -p "$HOOK_DIR"
cat > "$HOOK_DIR/post-push-cleanup.sh" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
INPUT=$(cat)
CMD=$(echo "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
if ! echo "$CMD" | grep -qE '(^[[:space:]]*git[[:space:]]+push([[:space:]]|$))|([;&|]+[[:space:]]*git[[:space:]]+push([[:space:]]|$))'; then
  exit 0
fi
cat >&2 <<'REMIND'
You just pushed. Before declaring this work done, run the cleanup sweep:

1. **Wait for CI green.** `gh pr checks --watch` until every required check
   passes. If anything fails, fix and push again. The work is not "done"
   until green.

2. **Memory sweep.** If this work surfaced a new convention, gotcha, or
   design decision future workers should know, add or extend the relevant
   `project-*.md` or `feedback-*.md` in the linked memory dir for this repo.
   Don't duplicate; only add what is genuinely new.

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
chmod +x "$HOOK_DIR/post-push-cleanup.sh"

echo ""
echo ">>> Bootstrap complete. Next steps:"
echo "    1. claude   # /login once — persists on this machine"
echo "    2. git clone git@github.com:cassinaooo/reader-app.git ~/code/reader-app"
echo "    3. bash $SCRIPT_DIR/mac-link-worker.sh ~/code/reader-app"
