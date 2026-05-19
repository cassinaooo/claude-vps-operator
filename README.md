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
- Drives the VPS: spin up / shut down / snapshot the VM, start / stop / inspect workers.

**2. The GCP VPS**
- A single Ubuntu 22.04 VM on GCE (`e2-standard-2`, 40 GB disk, `us-central1-a`).
- SSH access via Google IAP tunnel — no public SSH port exposed.
- Runs N **worker** Claude Code sessions, each a `claude remote-control` server
  under a systemd `--user` unit (`claude-worker-<project>.service`), one per project.
- Workers survive reboots and short network outages.
- `claude`, `vercel`, and `supabase` CLIs are installed system-wide in `/usr/local/bin`.
- Authenticated once via interactive `/login` (claude.ai OAuth). Token persists
  in `~/.claude/` on the VM.

**3. The phone (the actual UX surface)**
- Claude mobile app or claude.ai/code in a browser.
- Shows the Operator session (on WSL) plus one worker per project (on the VPS).
- Talk to the Operator to *manage the system*; talk to individual workers to *do project work*.
- Enable push notifications (`/config` → "Push when Claude decides") so workers
  can ping you when long tasks finish.

## Operator's mental model

| Tool | Purpose | When to use |
|---|---|---|
| **Terraform** (`terraform/`) | Declarative infra shape | Machine type, disk size, region, firewall rules |
| **GCE MCP** (Claude.ai connector) | Runtime VM ops | Start, stop, snapshot, status |
| **SSH + scripts** (`scripts/`) | In-VM operations | Worker processes, logs, repos, disk |

Slash commands in `operator/commands/` codify the common workflows. Full
instructions in `operator/CLAUDE.md`.

## Prerequisites

Run everything inside WSL (Ubuntu) — not PowerShell or CMD. Keep the repo in
the WSL filesystem (e.g. `~/claude-code-vps-operator`).

| Tool | Install |
|---|---|
| `gcloud` | https://cloud.google.com/sdk/docs/install#deb |
| `terraform` ≥ 1.5 | `wget` + unzip to `~/.local/bin` if not in apt |
| `claude` CLI | https://docs.anthropic.com/en/docs/claude-code |
| `git`, `ssh`, `ssh-keygen` | `sudo apt install -y git openssh-client` |

## First-time setup

1. Enable GCP APIs:
   ```bash
   export PROJECT_ID=your-project-id
   gcloud config set project $PROJECT_ID
   gcloud services enable compute.googleapis.com iam.googleapis.com iap.googleapis.com
   ```
2. Create a versioned GCS bucket for Terraform state:
   ```bash
   export TFSTATE_BUCKET=$PROJECT_ID-tfstate
   gcloud storage buckets create gs://$TFSTATE_BUCKET \
     --location=us-central1 --uniform-bucket-level-access
   gcloud storage buckets update gs://$TFSTATE_BUCKET --versioning
   ```
3. Configure Terraform backend and variables:
   ```bash
   cp terraform/backend.hcl.example terraform/backend.hcl
   # edit backend.hcl — set bucket = "<your-bucket-name>"
   ```
   Create `terraform/terraform.tfvars`:
   ```hcl
   project_id = "your-project-id"
   iap_user   = "user:you@example.com"
   ```
4. Generate the SSH key Terraform will install on the VM:
   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/claude_gcp -N "" -C "claude-gcp"
   ```
5. Authenticate gcloud:
   ```bash
   gcloud auth application-default login   # used by Terraform
   gcloud auth login                       # used by the IAP ProxyCommand
   ```
6. Provision:
   ```bash
   cd terraform
   terraform init -backend-config=backend.hcl
   terraform apply
   ```
7. Paste `terraform output ssh_config_snippet` into `~/.ssh/config` (WSL).
   Test with `ssh claude-vps` — the connection tunnels through Google IAP.

8. Authenticate Claude Code **as the `claude` user** — this is where workers
   store their OAuth token, so it must be done under that account.

   From WSL:
   ```bash
   ssh claude-vps   # connects as claude
   claude
   # /login   — choose claude.ai, complete OAuth in the browser
   # /config  — enable "Push when Claude decides"
   # exit
   exit
   ```

   Alternatively, from the GCP Console browser SSH (which connects as your
   Google identity):
   ```bash
   sudo su - claude
   claude
   # /login
   # /config  → enable "Push when Claude decides"
   # exit
   exit
   ```

   Repeat when the OAuth token expires.

9. (Optional) Upload CLI tokens to Secret Manager:
   ```bash
   printf '%s' "$VERCEL_PAT"   | gcloud secrets versions add vercel-token          --data-file=-
   printf '%s' "$SUPABASE_PAT" | gcloud secrets versions add supabase-access-token --data-file=-
   printf '%s' "$GITHUB_PAT"   | gcloud secrets versions add github-token          --data-file=-
   ```
   The VM fetches them at boot into `~/.config/claude-vps/tokens.env`. Secrets
   you skip are silently ignored. To rotate, upload a new version and ask the
   Operator to *"refresh credentials on the VPS"*.

10. Start the Operator from WSL:
    ```bash
    cd operator
    claude --remote-control "VPS Operator"
    ```
    Verify the session appears at claude.ai/code on your phone.

11. From the phone, tell the Operator: *"Start a worker for project `foo` from
    `https://github.com/me/foo`."* It will clone the repo, write the systemd
    unit, and start it. A `foo` Remote Control session appears in the mobile app
    within seconds.

## Operating the system

Talk to the **VPS Operator** to manage the box; talk to individual **workers**
to do project work. Examples:

- *"Spin up the VPS"* → starts the VM, waits for SSH, lists workers
- *"Shut down the VPS"* → confirms, stops the VM to save billing
- *"Snapshot before I do something risky"* → boot disk snapshot for rollback
- *"Start a worker for `<project>` from `<repo-url>`"* → clones, writes systemd unit, starts
- *"What's running?"* → table of workers, status, uptime, project dir
- *"Tail logs for `<project>`"* → recent journalctl for that worker
- *"Refresh credentials on the VPS"* → pulls latest secret versions, no restart needed

## Maintenance

**Rotate a CLI token** (vercel/supabase/github):
```bash
printf '%s' "$NEW_PAT" | gcloud secrets versions add <secret-name> --data-file=- --project=reader-app-496702
```
Then ask the Operator: *"refresh credentials on the VPS"*.

**Renew Claude.ai OAuth** (when workers report auth errors):
```bash
# From GCP Console SSH on the VM:
sudo su - claude
claude
# /login
# exit
exit
```

**Destroy and recreate the VM** (e.g. to test infra changes):
```bash
cd terraform
terraform destroy   # type "yes" when prompted
terraform apply
# Clear the stale SSH host key:
ssh-keygen -f ~/.ssh/known_hosts -R claude-code-vps
# Re-upload secrets (destroy wipes Secret Manager values):
printf '%s' "$PAT" | gcloud secrets versions add vercel-token --data-file=-
printf '%s' "$PAT" | gcloud secrets versions add supabase-access-token --data-file=-
printf '%s' "$PAT" | gcloud secrets versions add github-token --data-file=-
# Re-login as claude (see step 8 above)
```

**Start a worker on a fresh VM:** `start-worker.sh` handles the two one-time
Claude Code prompts automatically (workspace trust + "Enable Remote Control?")
using a tmux session. No manual intervention needed.

## Worker permissions

Workers run with a two-list permission model in `~/.claude/settings.json`:

**Pre-approved (no prompt):** file ops, git read/commit/push, gh, docker, npm scripts, node, python, curl, gcloud auth/storage read, Gemini API calls, jq, base64, process inspection.

**Always prompts (deny list overrides allow):**

| Command | Reason |
|---|---|
| `git push --force/-f` | Rewrites remote history |
| `git reset --hard` | Irreversible local discard |
| `git branch -D` | Force branch deletion |
| `gh pr merge` | Merges to main from a remote session |
| `gcloud storage rm/rb` | Deletes objects or buckets |
| `gcloud iam *` | Any IAM mutation |
| `npm install` | Production dependency changes |
| `sudo/su/systemctl` | Privilege escalation / host control |

To adjust without reprovisioning: edit `~/.claude/settings.json` directly on the VM. The startup script rewrites it on fresh VMs, so persist permanent changes in `terraform/startup.sh`.

## How things fit together

- **`ANTHROPIC_API_KEY` on the VPS** — Remote Control uses OAuth (not an API key).
  The startup script strips it from `/etc/environment` so it never interferes.
- **Claude.ai auth** — issued via interactive `/login` on the VM, once per VM
  (or when the token expires). CLI tokens (vercel/supabase/github) flow through
  Secret Manager and rotate without SSH.
- **Worker restarts** — systemd restarts crashed workers with `RestartSec=15`.
  Individual session state is lost on restart, but the worker server comes back.
- **Worker capacity** — `--capacity 8` per worker. Up to 32 is supported.
- **Rootless Docker** — the daemon runs as the `claude` user. Workers use
  `DOCKER_HOST=unix:///run/user/<uid>/docker.sock`.

## Layout

```
.
├── README.md
├── terraform/          # provisioning + state config
│   ├── main.tf
│   ├── variables.tf
│   ├── outputs.tf
│   ├── startup.sh      # runs as root on VM first boot
│   └── backend.hcl.example
├── operator/           # VPS Operator agent's home
│   ├── CLAUDE.md       # operator instructions
│   ├── .mcp.json       # project-local MCP servers
│   └── commands/       # slash commands
└── scripts/            # bash glue invoked by the operator
```
