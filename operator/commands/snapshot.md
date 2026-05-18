---
description: Snapshot the VPS boot disk before risky changes
argument-hint: <reason>
---

Create a snapshot of the VPS boot disk. The user-provided reason should describe
why (e.g., "before-upgrade-node", "before-experiment-foo").

Steps:
1. Use the GCE MCP to create a snapshot named `claude-vps-$(date +%Y%m%d-%H%M)-$ARGUMENTS`.
2. Wait for it to complete (status READY).
3. Report the snapshot ID, size, and creation timestamp.
4. Remind the user how to restore: `gcloud compute disks create claude-code-vps-restored --source-snapshot=<id>`.
