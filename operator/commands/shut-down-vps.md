---
description: Stop the Claude VPS to save billing
---

Stop the VPS to save on billing while idle.

Before stopping:
1. Run `../scripts/list-workers.sh` and report any active workers.
2. Ask the user to confirm they want to stop (active worker sessions will disconnect).
3. Only after explicit confirmation, use the GCE MCP to stop `claude-code-vps`.

After stopping:
- Confirm the instance is in TERMINATED state.
- Remind the user the reserved static IP is preserved, so SSH config still works on restart.
