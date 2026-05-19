---
description: Start the Claude VPS and confirm workers are running
---

Start the VPS via the Google Compute Engine MCP. The instance is `claude-code-vps`
in the zone specified in `../terraform/variables.tf` (default `us-central1-a`).

After starting:
1. Wait until SSH is reachable: try `ssh -o ConnectTimeout=5 -o BatchMode=yes claude-vps echo ok` every 10 seconds, up to 5 attempts.
2. Run `../scripts/list-workers.sh` to confirm worker services started.
3. Report:
   - VM state and external IP
   - Each worker: name, status, project directory
   - Tell the user how to reach the sessions (visible at claude.ai/code)
