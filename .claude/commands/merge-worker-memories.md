Merge all worker memory dirs into the canonical project memory on the VM, without destroying anything.

Use this when:
- You've been running workers for a while and want their accumulated knowledge to flow back to the canonical memory dir (so new workers spawned later inherit it via `start-worker.sh`'s seeding step)
- Before a manual GCS backup
- After a long parallel-worker session to consolidate insights

The `/destroy-vps` skill already runs this as its first step. Use this skill standalone when you want the merge without the destroy.

## Steps

1. Pipe the local merge script through SSH to run on the VM. The script lives in this repo (not on the VM), and uses `claude -p --permission-mode bypassPermissions` internally to deduplicate same-named files and rewrite `MEMORY.md`.

```bash
cat /home/cassiano/claude-code-vps-operator/scripts/merge-worker-memories.sh \
  | bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh "bash -l -s"
```

2. Show the user the merge output — it lists what was added, kept, or updated.

3. (Optional) If they want to verify, list the canonical memory dir:

```bash
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "ls -la ~/.claude/projects/-home-claude-projects-reader-app/memory/"
```

Report the result clearly. If the merge reports nothing to do, say so — that just means no workers have memory dirs yet (or the canonical is already up to date).
