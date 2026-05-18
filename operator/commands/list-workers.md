---
description: List all Claude Code workers running on the VPS
---

Run `../scripts/list-workers.sh` and present the results clearly:

For each worker:
- Worker name
- systemd status (active/failed/inactive)
- Project directory
- Uptime
- Recent log tail if status is anything other than active

If no workers are running, say so and suggest `/start-worker` to launch one.
