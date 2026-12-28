# claude-vps-operator

Infrastructure and orchestration for running multiple autonomous **Claude Code** worker sessions on a GCP VPS (or local macOS git worktrees), controlled from an **Operator** session you can drive from your phone via `claude.ai/code`.

> Built to develop and operate **[Atrium](https://github.com/cassinaooo/atrium)** — see [`docs/LESSONS.md`](docs/LESSONS.md) for the field notes and hard-won gotchas behind every design choice below.

---

## Architecture

Three layers:

1. **The operator machine (WSL / Linux / macOS)**
   - Hosts the **Operator** Claude Code session run from this repo.
   - Drives provisioning, worker lifecycle, health checks, and secret sync via `.claude/commands/` skills.
   - Reachable from your phone via `claude.ai/code`.

2. **The GCP VPS (ephemeral worker host)**
   - Ubuntu 22.04 VM (`n2-standard-4`, 80 GB) with nested virtualization (`KVM`) enabled for Android emulation.
   - SSH tunneled through **Google Identity-Aware Proxy (IAP)** (`35.235.240.0/20`). *(Security note: GCP's `default` VPC ships with `default-allow-ssh` (`0.0.0.0/0`); delete that rule in your project so IAP is the sole SSH entry point.)*
   - Runs N isolated **worker** Claude Code sessions (`claude remote-control --spawn same-dir`) as `systemd --user` units (`claude-worker-<name>.service`), one per git clone.
   - Symlinks each worker's Claude memory directory to the target repo's in-repo `.claude/memory/` so memory edits are branch-versioned and PR-reviewed like code.
   - Pre-installs `claude`, `gh`, `vercel`, `supabase`, `terraform`, `gcloud`, rootless `docker`, `playwright`, `stripe`, and `qemu-kvm`.

3. **The phone / IDE surface**
   - Talk to the **Operator** to manage VMs, secrets, and workers; talk to a **worker** to ship code.

---

## Persistence & Security Model

| State | Where it lives | Survives VM destroy? |
|---|---|---|
| GitHub SSH key | `~/.ssh/id_ed25519` → GCS backup (`<project>-vps-backups`) + Secret Manager | Yes |
| Worker memory | In-repo `.claude/memory/` inside target repos (symlinked at worker startup) | Yes (via `git push`) |
| Operator memory | Local `~/.claude/projects/.../memory/` → optional private git remote via PostToolUse hook | Yes |
| Worker CLI tokens | GCP Secret Manager (`var.vm_secrets`), fetched at boot into `~/.config/claude-vps/tokens.env` | Yes |
| Worker session transcripts | Archived to GCS on backup (`reference only` — never restored to a fresh VM) | Archive only |
| Claude OAuth token | `~/.claude/.credentials.json` | **No** — `/login` once after recreating a VM |

### Worker Guardrails

Workers launch with `--permission-mode bypassPermissions` (for mobile ergonomics) paired with two defense layers:
1. **Hard-enforced deny list** in `~/.claude/settings.json` (verified live by health-battery check 13): blocks `git push --force`, `git push origin main`, `git reset --hard`, `gh pr merge`, `gcloud iam *`, `gcloud storage rm/rb`, traffic-mutating `vercel` commands, and privilege escalation (`sudo`/`su`/`systemctl`).
2. **PATH shims** in `/usr/local/bin` for side-effect guardrails a deny list can't express (e.g. a `vercel` shim refusing unlinked runs so agents never auto-create stray Vercel projects).
3. **Least-privilege GCP Service Account (`claude-vps`)**: holds only `secretAccessor` on the explicit `var.vm_secrets` set, read-only Cloud Logging/Run viewer roles, and optional Vertex AI (`var.enable_vertex_ai`). Never grant the VM access to production billing keys or Terraform admin keys.

---

## First-Time Setup

**Prerequisites:** `gcloud`, `terraform` ≥ 1.5, `claude` CLI, `git`, `ssh`.

1. **Enable required GCP APIs:**
   ```bash
   export GCP_PROJECT_ID=your-gcp-project-id
   gcloud config set project "$GCP_PROJECT_ID"
   gcloud services enable compute.googleapis.com iam.googleapis.com \
     iap.googleapis.com secretmanager.googleapis.com
   ```

2. **Create a versioned GCS bucket for Terraform state:**
   ```bash
   export TFSTATE_BUCKET="${GCP_PROJECT_ID}-vps-tfstate"
   gcloud storage buckets create "gs://${TFSTATE_BUCKET}" \
     --location=us-central1 --uniform-bucket-level-access
   gcloud storage buckets update "gs://${TFSTATE_BUCKET}" --versioning
   ```

3. **Configure Terraform backend + variables:**
   ```bash
   cp terraform/backend.hcl.example terraform/backend.hcl
   cp terraform/terraform.tfvars.example terraform/terraform.tfvars
   # Edit backend.hcl (your state bucket) and terraform.tfvars (project_id, iap_user, vm_secrets)
   ```

4. **Generate the operator SSH keypair & authenticate `gcloud`:**
   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/claude_gcp -N "" -C "claude-gcp"
   gcloud auth application-default login
   gcloud auth login
   ```

5. **Provision the VPS & add the SSH alias:**
   ```bash
   cd terraform
   terraform init -backend-config=backend.hcl
   terraform apply
   # Paste `terraform output -raw ssh_config_snippet` into ~/.ssh/config
   ```

6. **Upload agent-scoped CLI tokens to GCP Secret Manager:**
   ```bash
   printf '%s' "$GITHUB_PAT" | gcloud secrets versions add GH_TOKEN --data-file=-
   gcloud secrets versions add GITHUB_SSH_KEY --data-file=- < ~/.ssh/id_ed25519
   ```

7. **Complete one-time `/login` on the VM and start the Operator:**
   ```bash
   ssh claude-vps -t "claude"   # run /login once
   cd /path/to/claude-vps-operator && claude
   ```

---

## Operator Skills (`.claude/commands/`)

| Skill | Purpose |
|---|---|
| `/create-vps` | Provision the VM, wait for bootstrap, remind to `/login` |
| `/destroy-vps` | Warn about unpushed work, back up SSH key + transcripts to GCS, `-target`-destroy VM only |
| `/recreate-vps` | `/destroy-vps` + `/create-vps` + `/perform-vps-env-test` |
| `/perform-vps-env-test` | Run the 13-check health battery via headless `claude -p` on the VM |
| `/perform-vps-env-test-via-worker` | Run the health battery inside a real worker session |
| `/start-feature-worker` | Start a named worker and print a TDD prompt |
| `/sync-secrets` | One-way sync GCP Secret Manager → GitHub Actions secrets (`GITHUB_REPO=owner/repo`) |

---

## Local macOS Worker & Operator Mode

Want local VS Code / Claude Code worktrees with the exact same least-privilege credential boundary (`claude-vps` SA impersonation) and deny list as VPS workers? See [`docs/MAC-SETUP.md`](docs/MAC-SETUP.md).

---

## Secrets Intake Without Chat Context (Optional Syncthing Pattern)

Rather than pasting sensitive keys into an LLM chat, you can sync a local `KEY=value` drop folder (`~/.claude-share/`) over a private tailnet (e.g., Syncthing over Tailscale). The operator inspects key names only (`grep -oE '^[A-Z_]+='`) and pipes values directly into `gcloud secrets versions add --data-file=-` so secret values never enter conversation history.

---

## Layout

```text
.
├── README.md
├── docs/
│   ├── LESSONS.md            # Distilled Claude Code, Terraform, Cloud Run & CI gotchas
│   └── MAC-SETUP.md          # Local macOS worker + operator setup guide
├── .claude/commands/         # Operator slash commands
├── terraform/                # Standalone GCP VPS Terraform (state migration helper in removed.tf.example)
└── scripts/                  # Worker lifecycle, Mac worktrees, backup, memory & secret sync glue
```

## License

[MIT](LICENSE)
