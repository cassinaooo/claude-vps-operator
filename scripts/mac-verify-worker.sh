#!/usr/bin/env bash
# Verify a Mac worker tree is actually usable. Runs at the end of every
# mac-worker.sh run (skip with --no-verify).
#
# Usage:  bash scripts/mac-verify-worker.sh <tree-path>
#
# This is the Mac-relevant subset of the VPS battery (scripts/check-env.md),
# rewritten as deterministic bash. The VPS battery is LLM-driven via `claude -p`
# and calls ~/.check-env/check-N.sh installed by terraform/startup.sh — neither
# exists here, and half its checks (rootless docker, systemd units, playwright
# OS packages) have no meaning on a Mac worker.
#
# NEVER prints a secret value: the 403-wall check uses exit codes and a
# PERMISSION_DENIED grep, with all secret output sent to /dev/null.
#
# Exit code is the number of failures, but the caller treats it as advisory —
# a failed check shouldn't stop you getting into a tree that exists.
set -uo pipefail   # deliberately no -e: every check must run

TREE="${1:?usage: mac-verify-worker.sh <tree-path>}"
PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
[[ -n "$PROJECT_ID" ]] || { echo "Set GCP_PROJECT_ID or run: gcloud config set project <id>" >&2; exit 1; }
TOKENS_FILE="$HOME/.config/claude-vps/tokens.env"
SETTINGS="$TREE/.claude/settings.local.json"
FAILS=0

pass() { echo "    PASS  $*" >&2; }
fail() { echo "    FAIL  $*" >&2; FAILS=$((FAILS + 1)); }

echo ">>> Verifying worker environment..." >&2

# 1. Machine-level tokens
# `|| true`, never `|| echo 0`: on a file that exists with zero matches,
# grep -c prints "0" AND exits 1, so an echo fallback appends a second "0"
# and the arithmetic test below chokes on "0\n0". Same trap as create-vps.
N=$(grep -c '^export' "$TOKENS_FILE" 2>/dev/null || true)
N=${N:-0}
[[ "$N" -ge 9 ]] && pass "tokens.env ($N exports)" \
                 || fail "tokens.env has $N exports, expected >= 9 — run mac-refresh-cli-tokens.sh"

# 2. Rendered settings: what EXTENSION sessions read (direnv doesn't reach them)
if [[ -f "$SETTINGS" ]]; then
  MODE=$(stat -f '%Lp' "$SETTINGS" 2>/dev/null)
  [[ "$MODE" == "600" ]] && pass "settings.local.json mode 600" \
                         || fail "settings.local.json mode $MODE, expected 600"
  python3 - "$SETTINGS" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
env, deny = d.get("env", {}), d.get("permissions", {}).get("deny", [])
critical = ["Bash(sudo:*)", "Bash(git push origin main:*)", "Bash(gh pr merge:*)"]
missing = [c for c in critical if c not in deny]
print(f"    {'PASS' if len(env) >= 10 else 'FAIL'}  settings env ({len(env)} vars)")
print(f"    {'PASS' if len(deny) >= 20 and not missing else 'FAIL'}  deny list "
      f"({len(deny)} rules{'' if not missing else ', MISSING: ' + ', '.join(missing)})")
sys.exit(0 if len(env) >= 10 and len(deny) >= 20 and not missing else 1)
PY
  [[ $? -eq 0 ]] || FAILS=$((FAILS + 1))
else
  fail "no settings.local.json — extension sessions would run without worker env"
fi

# 3. Memory points into this tree's in-repo, branch-versioned memory
MANGLED=$(echo "$TREE" | tr '/.' '--')
LINK="$HOME/.claude/projects/$MANGLED/memory"
TARGET=$(readlink "$LINK" 2>/dev/null)
[[ "$TARGET" == "$TREE/.claude/memory" ]] && pass "memory → in-repo .claude/memory" \
                                          || fail "memory link is '${TARGET:-missing}', expected $TREE/.claude/memory"

# 4. direnv reaches human shells in the tree
if command -v direnv >/dev/null; then
  # printf, not `echo -n`: macOS /bin/sh prints the literal "-n", which would
  # make an EMPTY token look non-empty and pass this check falsely.
  V=$(cd "$TREE" && direnv exec . sh -c 'printf %s "${VERCEL_TOKEN:-}"' 2>/dev/null | wc -c | tr -d ' ')
  [[ "$V" -gt 0 ]] && pass "direnv exports tokens inside the tree" \
                   || fail "direnv gave no VERCEL_TOKEN — try 'direnv allow' in $TREE"
else
  echo "    SKIP  direnv not installed" >&2
fi

# 5. The 403 wall — the security-critical invariant. Agents must reach agent
#    tokens and be REFUSED raw prod secrets, even though your owner creds could
#    read them. No secret value is ever printed.
if command -v gcloud >/dev/null; then
  WALL=$(cd "$TREE" && direnv exec . sh -c "
    gcloud secrets versions access latest --secret=STRIPE_AGENT_SANDBOX_TOKEN \
      --project=$PROJECT_ID >/dev/null 2>&1 && printf 'agent-ok ' || printf 'agent-FAIL '
    gcloud secrets versions access latest --secret=STRIPE_PROD_SECRET_KEY \
      --project=$PROJECT_ID 2>&1 >/dev/null | grep -q PERMISSION_DENIED \
      && printf 'wall-ok' || printf 'wall-FAIL'" 2>/dev/null)
  [[ "$WALL" == "agent-ok wall-ok" ]] && pass "403 wall (agent tokens readable, prod secrets denied)" \
                                      || fail "403 wall: $WALL — impersonation may be broken"
else
  echo "    SKIP  gcloud not installed" >&2
fi

# 6. Worker files stay out of git
DIRTY=$(cd "$TREE" && git status --porcelain 2>/dev/null | wc -l | tr -d ' ')
[[ "$DIRTY" == "0" ]] && pass "git status clean (worker files excluded)" \
                      || echo "    WARN  $DIRTY uncommitted change(s) — fine if they're yours" >&2

if [[ "$FAILS" -eq 0 ]]; then
  echo ">>> Verification passed." >&2
else
  echo ">>> Verification: $FAILS check(s) FAILED — see above." >&2
fi
exit "$FAILS"
