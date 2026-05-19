---
description: Start a new Claude Code worker on the VPS for a specific project
argument-hint: <project-name> [git-repo-url]
---

Start a new Claude Code worker.

Parse $ARGUMENTS into <project-name> and optional <git-repo-url>.

Steps:
1. If a repo URL was provided, clone it into `~/projects/<project-name>` on the VPS (skip if dir exists).
2. If no repo URL and `~/projects/<project-name>` doesn't exist, ask the user whether to create an empty directory or abort.
3. Run `../scripts/start-worker.sh <project-name>` to install and enable the systemd unit.
   The script handles two one-time prompts automatically via tmux:
   - Workspace trust dialog (Enter to accept, pre-selected)
   - "Enable Remote Control?" (y to accept)
4. Confirm the service is active: `ssh claude-vps "systemctl --user is-active claude-worker-<project-name>"`.
5. Report the session name the user should look for in claude.ai/code (it will be the project name).

If the worker fails to start, run `ssh claude-vps "journalctl --user -u claude-worker-<project-name> -n 50"` and report the error.
