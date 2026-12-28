#!/usr/bin/env bash
# Sync GCP Secret Manager → GitHub Actions secrets using an explicit ALLOWLIST.
#
# SM is the source of truth. Only secrets explicitly required by GitHub Actions
# workflows are synced — prod billing/runtime/DB secrets read directly by
# Terraform from Secret Manager and VM-only tokens are NEVER mirrored into GH.
#
# Usage:
#   GCP_PROJECT_ID=my-project GITHUB_REPO=owner/repo ./scripts/sync-secrets-sm-to-gh.sh
#   GCP_PROJECT_ID=my-project GITHUB_REPO=owner/repo ./scripts/sync-secrets-sm-to-gh.sh --dry-run

set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
REPO="${GITHUB_REPO:?Set GITHUB_REPO=owner/repo}"
[[ -n "$PROJECT_ID" ]] || { echo "Set GCP_PROJECT_ID or configure gcloud default project" >&2; exit 1; }

# Explicit allowlist of secrets referenced by GitHub Actions workflows.
# Override by passing SYNC_SECRETS="SECRET_A SECRET_B" in the environment.
if [[ -n "${SYNC_SECRETS:-}" ]]; then
  read -r -a ALLOWLIST <<< "$SYNC_SECRETS"
else
  ALLOWLIST=(
    "VERCEL_TOKEN"
    "VERCEL_ORG_ID"
    "VERCEL_PROJECT_ID"
    "VERCEL_PROTECTION_BYPASS"
    "GOOGLE_CREDENTIALS"
    "CLOUDFLARE_CI_TOKEN"
    "SUPABASE_ACCESS_TOKEN"
    "SUPABASE_PROJECT_REF"
    "SUPABASE_DB_PASSWORD"
    "NEXT_PUBLIC_SUPABASE_URL"
    "NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY"
    "SUPABASE_SECRET_KEY"
    "AUTH_SECRET"
    "AUTH_GOOGLE_ID"
    "AUTH_GOOGLE_SECRET"
    "POSTHOG_PROJECT_TOKEN_PROD"
    "POSTHOG_PROJECT_TOKEN_PREVIEW"
    "STRIPE_SANDBOX_SECRET_KEY"
  )
fi

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=true
  echo ">>> DRY RUN — no changes will be made"
fi

mapfile -t GH_SECRETS < <(gh api "repos/${REPO}/actions/secrets" --jq '.secrets[].name' | sort)

pushed=0
skipped=0

for sm in "${ALLOWLIST[@]}"; do
  if ! gcloud secrets describe "$sm" --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "  SKIP (not in SM): $sm"
    skipped=$((skipped + 1))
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

  value=$(gcloud secrets versions access latest --secret="$sm" --project="$PROJECT_ID" 2>/dev/null || true)
  if [[ -z "$value" ]]; then
    echo "  SKIP (empty): $sm"
    skipped=$((skipped + 1))
    continue
  fi
  # Omit --body so gh reads cleanly from stdin (never `--body -`).
  if printf '%s' "$value" | gh secret set "$sm" --repo "$REPO" > /dev/null 2>&1; then
    echo "  ✓ pushed: $sm"
    pushed=$((pushed + 1))
  else
    echo "  ✗ FAILED: $sm" >&2
  fi
done

echo
echo "Summary:"
echo "  pushed:    $pushed"
echo "  skipped:   $skipped"
echo "  allowlist: ${#ALLOWLIST[@]}"
