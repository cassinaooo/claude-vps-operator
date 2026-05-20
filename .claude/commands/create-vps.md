Create the VPS VM and wait for bootstrap to complete, then verify credentials.

Steps (run terraform commands from /home/cassiano/claude-code-vps-operator/terraform/):

1. Apply terraform:
```bash
terraform apply -auto-approve
```

2. Clear stale host key:
```bash
ssh-keygen -f ~/.ssh/known_hosts -R claude-code-vps 2>/dev/null || true
```

3. Poll until bootstrap is complete (check every 15s, up to 10 minutes):
```bash
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "grep -c 'Bootstrap complete' /var/log/claude-startup.log 2>/dev/null || echo 0"
```
Keep polling until the count is ≥ 1. If it fails after 10 minutes, check the log tail for errors and report.

4. Test whether Claude credentials were restored automatically:
```bash
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "bash -l -c 'claude -p \"Reply with the single word: ready\" --output-format text 2>&1'"
```

- If the response is "ready" (or any valid reply): credentials restored for -p/API mode.
- If the response contains "Not logged in": tell the user they must SSH in as the claude user and run `/login`, then run `bash scripts/upload-claude-credentials.sh` from the operator to persist the new credentials.

Note: even when credentials are restored, **`/login` is still required before starting workers** (`start-worker.sh`). The restored credentials only cover non-interactive (`-p`) use. Workers need a fresh interactive OAuth session so the workspace trust dialog can appear. Remind the user of this after reporting credential status.

Report the final state clearly.
