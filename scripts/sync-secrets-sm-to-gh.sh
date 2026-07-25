#!/usr/bin/env bash
# Sync GCP Secret Manager → GitHub Actions secrets for the reader-app repo.
#
# SM is the source of truth. Run this after rotating any secret in SM to
# propagate the new value to GitHub Actions. Idempotent — safe to re-run.
#
# Usage:
#   ./scripts/sync-secrets-sm-to-gh.sh           # apply
#   ./scripts/sync-secrets-sm-to-gh.sh --dry-run # show what would change, no writes
#
# Excludes VM-only secrets that don't belong in GH Actions.

set -euo pipefail

PROJECT_ID="reader-app-496702"
REPO="cassinaooo/reader-app"

# Secrets that live in SM but should NOT be mirrored to GH Actions.
# Reasons inline so future-you knows why.
EXCLUDE=(
  "GH_TOKEN"        # GH Actions has built-in GITHUB_TOKEN; this PAT is for VM workers using `gh` CLI
  "GITHUB_SSH_KEY"  # SSH key used by VM workers for git clones over ssh; GH Actions uses HTTPS
  "CLOUDFLARE_OPERATOR_TOKEN"  # broad operator-only token; CI uses CLOUDFLARE_CI_TOKEN, agents CLOUDFLARE_AGENT_TOKEN
  "CLOUDFLARE_EMAIL_ROUTING_TOKEN"  # operator-only (email routing setup); CI has no email concerns
  "OPERATOR_VPS_SSH_KEY"  # private SSH key for the claude user on the VPS (Mac operator bootstrap); never CI's business
)

is_excluded() {
  local name="$1"
  for ex in "${EXCLUDE[@]}"; do
    [[ "$name" == "$ex" ]] && return 0
  done
  return 1
}

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=true
  echo ">>> DRY RUN — no changes will be made"
fi

# Get the current SM secret list
mapfile -t SM_SECRETS < <(gcloud secrets list --project="$PROJECT_ID" --format="value(name.basename())" 2>/dev/null | sort)

# Get the current GH secret list (just names — values are write-only)
mapfile -t GH_SECRETS < <(gh api "repos/${REPO}/actions/secrets" --jq '.secrets[].name' | sort)

pushed=0
skipped=0
excluded=0

for sm in "${SM_SECRETS[@]}"; do
  if is_excluded "$sm"; then
    echo "  SKIP (excluded): $sm"
    excluded=$((excluded + 1))
    continue
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    if printf '%s\n' "${GH_SECRETS[@]}" | grep -qx "$sm"; then
      echo "  WOULD UPDATE: $sm (exists in GH)"
    else
      echo "  WOULD CREATE: $sm (missing in GH)"
    fi
    continue
  fi

  # Fetch from SM, push to GH. gh secret set is idempotent.
  value=$(gcloud secrets versions access latest --secret="$sm" --project="$PROJECT_ID" 2>/dev/null)
  if [[ -z "$value" ]]; then
    echo "  SKIP (empty): $sm"
    skipped=$((skipped + 1))
    continue
  fi
  # gh secret set reads from stdin when --body is omitted. (--body - would set
  # the secret value to the literal string "-".)
  if printf '%s' "$value" | gh secret set "$sm" --repo "$REPO" > /dev/null 2>&1; then
    echo "  ✓ pushed: $sm"
    pushed=$((pushed + 1))
  else
    echo "  ✗ FAILED: $sm" >&2
  fi
done

echo
echo "Summary:"
echo "  pushed:   $pushed"
echo "  skipped:  $skipped (empty values)"
echo "  excluded: $excluded (VM-only, see EXCLUDE list in this script)"
echo "  SM total: ${#SM_SECRETS[@]}"
