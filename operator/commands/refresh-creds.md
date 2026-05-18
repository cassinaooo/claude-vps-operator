---
description: Re-fetch CLI tokens (vercel/supabase/github) from Secret Manager on the VPS
---

Run `../scripts/ssh-vps.sh refresh-cli-tokens` and report what was loaded vs
skipped. The script pulls the three CLI secrets and writes them to
`~/.config/claude-vps/tokens.env`, sourced by `.bashrc`. Worker `Bash` tool
calls pick up the new values on their next invocation — no worker restart
needed.

Use after the user uploads a new secret version via:

```bash
printf '%s' "$PAT" | gcloud secrets versions add vercel-token          --data-file=-
printf '%s' "$PAT" | gcloud secrets versions add supabase-access-token --data-file=-
printf '%s' "$PAT" | gcloud secrets versions add github-token          --data-file=-
```

Note: Claude.ai authentication is **not** in this flow. It requires interactive
`/login` on the VM. If a worker reports a Claude.ai auth failure, the user
needs to SSH in (`ssh claude-vps`) and re-`/login`.
