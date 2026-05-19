---
description: Stop the Claude VPS to save billing
---

Stop the VPS to save on billing while idle.

Before stopping:
1. Run `../scripts/list-workers.sh` and report any active workers.
2. Ask the user to confirm they want to stop (active worker sessions will disconnect).
3. Use the GCE MCP to stop `claude-code-vps`.

Confirm the instance reaches TERMINATED state.
