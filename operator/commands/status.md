---
description: Quick status snapshot of the VPS and all workers
---

Give a compact status report:

1. Via GCE MCP: instance state (RUNNING/TERMINATED), external IP, machine type.
2. If running, via SSH: disk usage (`df -h /`), memory (`free -h`), load avg (`uptime`).
3. Workers: run `../scripts/list-workers.sh`.

Format as a short bullet list. Phone-readable.
