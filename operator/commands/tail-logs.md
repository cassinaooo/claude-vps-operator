---
description: Tail recent logs for a worker
argument-hint: <project-name>
---

Tail the last 100 lines of logs for `claude-worker-$ARGUMENTS` on the VPS:

```bash
ssh claude-vps "journalctl --user -u claude-worker-$ARGUMENTS -n 100 --no-pager"
```

Summarize: any errors, the current state, recent activity. Don't dump all 100
lines unless asked — the user is reading on a phone.
