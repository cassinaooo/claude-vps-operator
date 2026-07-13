Run the VPS environment health battery and report results.

Execute this exact command and show the full output to the user:

```bash
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "bash -l -c \"claude -p --permission-mode bypassPermissions 'Read ~/check-env.md and run every check. Report PASS/FAIL for each in a fenced markdown code block, one line per check: [PASS/FAIL] <name> — <notes>. After the block, one paragraph summary.' --output-format text\""
```

If the output contains "Not logged in", inform the user that /login is required on the VM (SSH in as the claude user and run `/login`), then offer to re-run the battery after they confirm.
