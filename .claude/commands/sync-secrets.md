Sync GCP Secret Manager → GitHub Actions secrets for the reader-app repo.

SM is the source of truth. Run this after any secret rotation in SM (or after adding a new secret to SM that the GH Actions workflows need) to propagate the new value to GitHub.

## When to use
- After uploading a new secret version to SM (token rotation, new env var)
- After adding a brand-new secret name to SM
- Any time you suspect SM and GH have drifted

## Steps

1. Optional dry-run first to see what will change:

```bash
bash /home/cassiano/claude-code-vps-operator/scripts/sync-secrets-sm-to-gh.sh --dry-run
```

2. Apply:

```bash
bash /home/cassiano/claude-code-vps-operator/scripts/sync-secrets-sm-to-gh.sh
```

3. Report the summary to the user (pushed count, skipped, excluded).

## Notes
- The script excludes `GH_TOKEN` and `GITHUB_SSH_KEY` — those are VM-side only and not needed in GH Actions. See the `EXCLUDE` array at the top of the script if you need to add or remove entries.
- The sync is one-way: SM → GH. Values you set manually in GH (without uploading to SM first) will get overwritten on the next sync. To preserve them, upload to SM first.
- Idempotent. Safe to re-run anytime.
