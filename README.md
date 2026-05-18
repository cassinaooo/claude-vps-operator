# claude-code-vps-operator

Infrastructure and orchestration for running Claude Code on a GCP VPS,
controlled by a long-running "VPS Operator" Claude Code session that lives in
WSL and is reachable from a phone.

## Architecture

Three layers:

**1. The WSL box (local Windows machine, running WSL2 Ubuntu)**
- Hosts the **VPS Operator** — a long-running `claude --remote-control "VPS Operator"`
  session started from `operator/`.
- Reachable from your phone via claude.ai/code (Remote Control).
- The operator's job is to drive the VPS: spin up / shut down / snapshot the
  VM, and start / stop / inspect the worker processes inside it.

**2. The GCP VPS**
- A single Ubuntu 22.04 VM on GCE (default: `e2-medium` in `us-central1-a`).
- No public SSH — access is tunneled through Google IAP. The VM runs as a
  dedicated service account with zero project IAM bindings.
- Provisioned by Terraform (`terraform/`); state lives in a GCS bucket.
- Runs N **worker** Claude Code sessions, each `claude remote-control` in
  server mode under a systemd `--user` unit (`claude-worker-<project>.service`),
  one per project. Survives reboots and short network outages.
- Authenticated once via interactive `/login` (claude.ai OAuth). Token persists
  in `~/.claude/` on the VM.

**3. The phone (the actual UX surface)**
- Claude mobile app or claude.ai/code in a browser.
- Sees a list of Remote Control sessions: the Operator on WSL, plus one worker
  per project on the VPS.
- You talk to the Operator to *manage the system*; you talk to individual
  workers to *do project work*.
- Enable push notifications (`/config` → "Push when Claude decides") so workers
  can ping you when long tasks finish.

## Operator's mental model

The Operator agent has three tools, each for a specific job:

| Tool | Purpose | When to use |
|---|---|---|
| **Terraform** (`terraform/`) | Declarative infra shape | Change machine type, disk size, region, firewall rules. |
| **GCE MCP** (Claude.ai connector) | Runtime VM ops | Start, stop, snapshot, status the VM. Fast and conversational. |
| **SSH + scripts** (`scripts/`) | In-VM operations | Manage worker processes, tail logs, clone repos, check disk. |

Slash commands in `operator/commands/` codify the common workflows. The
operator's full instructions live in `operator/CLAUDE.md`.

## Prerequisites

All commands assume a POSIX shell. **On Windows, run them inside WSL (Ubuntu)** —
not PowerShell or CMD. Both the setup commands *and* the Operator itself run
in WSL. The repo should live in the WSL filesystem (e.g.,
`~/claude-code-vps-operator`), not on `/mnt/c/...`, because `ssh-keygen`, file
permissions, and Terraform's path expansion all behave better that way.

Install in WSL:

| Tool | Install |
|---|---|
| `gcloud` | https://cloud.google.com/sdk/docs/install#deb |
| `terraform` ≥ 1.5 | https://developer.hashicorp.com/terraform/install#linux |
| `claude` CLI | https://docs.anthropic.com/en/docs/claude-code |
| `git`, `ssh`, `ssh-keygen` | `sudo apt install -y git openssh-client` |

The SSH config you'll create later (`~/.ssh/config` inside WSL) is independent
of Windows' `%USERPROFILE%\.ssh\config`. `ssh claude-vps` only works from WSL.

## First-time setup

1. Pick a GCP project and enable the APIs Terraform will use:
   ```bash
   export PROJECT_ID=your-project-id
   gcloud config set project $PROJECT_ID
   gcloud services enable compute.googleapis.com iam.googleapis.com iap.googleapis.com
   ```
2. Create a GCS bucket for Terraform state (versioned, encrypted at rest):
   ```bash
   export TFSTATE_BUCKET=$PROJECT_ID-tfstate
   gcloud storage buckets create gs://$TFSTATE_BUCKET \
     --location=us-central1 --uniform-bucket-level-access
   gcloud storage buckets update gs://$TFSTATE_BUCKET --versioning
   ```
3. Copy the example backend config and fill in the bucket name:
   ```bash
   cp terraform/backend.hcl.example terraform/backend.hcl
   # edit terraform/backend.hcl — set bucket = "<your-bucket-name>"
   ```
4. Create `terraform/terraform.tfvars` with your project + IAP identity:
   ```hcl
   project_id = "your-project-id"
   iap_user   = "user:you@example.com"
   ```
5. Generate the SSH key Terraform will install on the VM:
   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/claude_gcp -N "" -C "claude-gcp"
   ```
6. Authenticate gcloud (both flavors — one for Terraform, one for IAP tunneling):
   ```bash
   gcloud auth application-default login   # used by Terraform
   gcloud auth login                       # used by the IAP ProxyCommand
   ```
7. Provision:
   ```bash
   cd terraform
   terraform init -backend-config=backend.hcl
   terraform apply
   ```
8. Paste `terraform output ssh_config_snippet` into `~/.ssh/config`, then
   `ssh claude-vps`. The connection routes through Google IAP — the VM has no
   internet-facing SSH port.
9. SSH to the VM **once** to authenticate Claude Code with claude.ai. This is
   the only manual VM session you'll need — Remote Control's docs require an
   interactive `/login`, and there's no headless way around it:
   ```bash
   ssh claude-vps
   echo $ANTHROPIC_API_KEY        # must be empty — Remote Control refuses to start otherwise
   claude
   # /login   — choose claude.ai, complete OAuth in the browser
   # /config  — enable "Push when Claude decides"
   # exit
   exit
   ```
   You'll re-do this if/when the OAuth token expires.

10. (Optional) Upload CLI tokens to Secret Manager for headless `vercel` /
    `supabase` / `gh` auth on the VM. Generate personal access tokens in each
    service's dashboard, then from WSL:
    ```bash
    printf '%s' "$VERCEL_PAT"   | gcloud secrets versions add vercel-token          --data-file=-
    printf '%s' "$SUPABASE_PAT" | gcloud secrets versions add supabase-access-token --data-file=-
    printf '%s' "$GITHUB_PAT"   | gcloud secrets versions add github-token          --data-file=-
    ```
    The VM picks them up as `VERCEL_TOKEN`, `SUPABASE_ACCESS_TOKEN`, `GH_TOKEN`
    in `.bashrc`, and each CLI honors its respective env var. Secrets you
    don't populate are skipped silently — only set the ones you actually use.

    If you upload tokens after the initial `terraform apply`, ask the Operator
    to *"refresh credentials on the VPS"* and it'll pull the new values.
11. From the WSL box, start the Operator:
    ```bash
    cd operator
    claude --remote-control "VPS Operator"
    ```
    Verify the session shows up at claude.ai/code from your phone.
12. From the phone, tell the Operator: *"Start a worker for project `foo` from
    `https://github.com/me/foo`."* It will run `scripts/start-worker.sh`, clone
    the repo into `~/projects/foo` on the VM, write the systemd unit, and start
    it. A `foo` Remote Control session should appear in the mobile app within
    seconds.

When you rotate a CLI token (vercel/supabase/github), upload with
`gcloud secrets versions add ...` and ask the Operator *"refresh credentials
on the VPS"*. Re-authenticating Claude.ai is the one case that still needs
SSH — see the constraints section.

## Operating the system

From your phone, talk to the **VPS Operator** to manage the box, and to
individual **workers** to do project work. Examples of things to ask the
Operator:

- *"Spin up the VPS"* → starts the VM via GCE MCP, waits for SSH, lists workers
- *"Shut down the VPS"* → confirms, then stops the VM to save billing
- *"Snapshot before I do something risky"* → boot disk snapshot for rollback
- *"Start a worker for `<project>` from `<repo-url>`"* → clones, writes systemd unit, starts
- *"What's running?"* → table of workers, status, uptime, project dir
- *"Tail logs for `<project>`"* → recent journalctl for that worker

## Constraints to know

Behaviors that affect day-to-day use:

- **`ANTHROPIC_API_KEY` must NOT be set** on the VPS. Remote Control refuses
  to start if it is. The startup script strips it from `/etc/environment`;
  don't add it back in `.bashrc`.
- **Claude.ai authentication on the VM is interactive-only.** Remote Control
  needs a `/login`-issued full-scope token, which can't be replicated
  headlessly. You SSH in once per VM (and again if OAuth expires) to run
  `claude /login`. This is the *only* manual VM session in the system; CLI
  tokens (vercel/supabase/github) flow through Secret Manager.
- **No `--dangerously-skip-permissions` over Remote Control.** Server mode
  doesn't expose it. Instead, the VM's `~/.claude/settings.json` pre-approves
  the common dev tool set (file ops, git, gh, docker, docker-compose, npm,
  python, etc.) so phone-side prompts are rare. `sudo`, `su`, and `systemctl`
  are explicitly denied. Edit `~/.claude/settings.json` on the VM to tighten
  or broaden.
- **Workers die after ~10 minutes of network outage.** systemd restarts them
  with `RestartSec=15`, but the conversation state of any individual session
  is lost on restart. The worker *server* survives.
- **Ultraplan disconnects Remote Control.** If you start one mid-session, your
  phone will lose the connection.
- **Some commands are local-only**: `/mcp`, `/plugin`, `/resume`. Most others
  work from mobile.
- **`--spawn worktree`** is what we use, so each session gets its own git
  worktree — safe for parallel exploration within a project. Project dir must
  be a git repo (the start-worker script ensures this).
- **`--capacity 8`** per worker process. Up to 32 is supported by Claude Code;
  8 is a reasonable default. Bump in `scripts/start-worker.sh` if you need more.

## Layout

```
.
├── README.md
├── terraform/                # provisioning + state config
│   ├── main.tf
│   ├── variables.tf
│   ├── outputs.tf
│   ├── startup.sh            # runs as root on VM first boot
│   └── backend.hcl.example   # copy to backend.hcl
├── operator/                 # VPS Operator agent's home
│   ├── CLAUDE.md             # operator's instructions
│   ├── .mcp.json             # project-local MCP servers
│   └── commands/             # slash commands
├── scripts/                  # bash glue invoked by the operator
└── .gitignore
```

## Known limitations

- **Claude.ai OAuth expiry on the VPS requires a one-time SSH.** When the
  token expires (interval unknown), workers fail with "requires a claude.ai
  subscription." Recovery is `ssh claude-vps && claude && /login`. The only
  manual VM session in the system.
- **Worktree session recovery on systemd restart is untested.** If a worker
  process is restarted, whether existing `--spawn worktree` sessions reconnect
  or are lost is an open question — verify on first incident.
- **Multi-process rate limits are undocumented.** Each `claude remote-control`
  server supports up to 32 sessions, but whether the Anthropic API rate-limits
  multiple concurrent server processes from one account is unknown.
- **No queueing or scheduling between workers.** One systemd unit per project,
  by design.
