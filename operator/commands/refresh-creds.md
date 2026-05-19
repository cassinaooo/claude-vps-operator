---
description: Re-fetch CLI tokens (vercel/supabase/github) from Secret Manager on the VPS
---

Run `../scripts/ssh-vps.sh refresh-cli-tokens` and report what was loaded vs skipped.

The script pulls the three CLI secrets from GCP Secret Manager and writes them to
`~/.config/claude-vps/tokens.env`, which `.bashrc` sources. Worker `Bash` tool
calls pick up the new values on their next invocation — no worker restart needed.

Upload a new secret version from WSL with:

```bash
printf '%s' "$PAT" | gcloud secrets versions add vercel-token          --data-file=-
printf '%s' "$PAT" | gcloud secrets versions add supabase-access-token --data-file=-
printf '%s' "$PAT" | gcloud secrets versions add github-token          --data-file=-
```

Claude.ai authentication uses a separate flow: if a worker reports a claude.ai auth error,
tell the user to SSH into the VM and run `/login` interactively.
