Run the environment health battery **inside a real worker session** (systemd + remote-control), rather than via `claude -p` locally on the VM. Catches env issues that the local battery misses (TTY, systemd env, remote-control bridge, worktree spawn, etc.).

This skill is a human-in-the-loop flow: the operator starts a throwaway probe worker, hands the user a battery prompt to paste into the worker's claude.ai/code session, the user pastes the response back, the operator analyzes and tears down.

## Steps

### 1. Start a throwaway probe worker

```bash
bash "$(git rev-parse --show-toplevel)"/scripts/start-worker.sh battery-probe "${TARGET_REPO_URL:-https://github.com/your-org/your-repo.git}"
```

We use the reader-app repo because it's representative — the worker will land in a real project clone with `.claude/skills`, exposing any per-project issues alongside env issues.

### 2. Print the battery prompt for the user to paste

Tell the user to:
1. Open claude.ai/code
2. Connect to the **battery-probe** session (it should appear at the top of the list)
3. Paste this prompt verbatim:

---

```
Read ~/check-env.md and run every check. For each check, report PASS/FAIL/SKIP in a fenced markdown code block, one line per check:

[PASS/FAIL/SKIP] <check name> — <one-line notes including any version strings or counts>

After the code block, write one paragraph summarizing the overall result. Do not skip checks; if a check is genuinely not applicable (e.g. no workers cloned), report it as SKIP with reason.
```

---

### 3. Wait for the user to paste the response back

Once the user pastes the response:
- Verify all 12 checks ran
- Flag any FAILs
- Note any SKIPs and whether they're expected (worker integrity SKIP is expected for the probe worker since it IS the only worker)
- Report a summary

### 4. Tear down the probe worker

After the user confirms the report is acceptable:

```bash
bash "$(git rev-parse --show-toplevel)"/scripts/stop-worker.sh battery-probe
bash "$(git rev-parse --show-toplevel)"/scripts/ssh-vps.sh \
  "rm -f ~/.config/systemd/user/claude-worker-battery-probe.service && \
   systemctl --user daemon-reload && \
   rm -rf ~/projects/battery-probe"
```

This cleanly removes the probe worker, its systemd unit, and its project directory so it doesn't pollute the next run.

## When to use this vs the local battery

- **Local battery (`/perform-vps-env-test`)**: fast, runs via `claude -p`. Good for quick checks of CLIs, tokens, GCS, etc.
- **Worker battery (this skill)**: slower, requires UI round-trip. Use after major operator changes (new permissions, systemd unit changes, bootstrap script changes) to catch issues that only manifest in the actual worker environment.
