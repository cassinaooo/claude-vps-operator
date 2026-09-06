# claude-code-vps-operator

Infrastructure and orchestration for running multiple Claude Code worker
sessions on a single GCP VPS, controlled from a long-running **VPS Operator**
Claude Code session that you reach from your phone via claude.ai/code.

## Architecture

Three layers:

**1. The operator machine (WSL / Linux)**
- Hosts the **VPS Operator** — a `claude` session run from this repo.
- Drives the VPS via the skills in `.claude/commands/` (Terraform, SSH, gcloud).
- You reach the Operator session from your phone via claude.ai/code.

**2. The GCP VPS**
- Single Ubuntu 22.04 VM (`n2-standard-4`, 80 GB, `us-central1-a`) with nested virtualization enabled (KVM) for Android emulation.
- SSH via Google IAP tunnel by default; direct SSH from the operator works too because the default VPC firewall keeps `:22` open. Key-only auth.
- Runs N **worker** Claude Code sessions, each a `claude remote-control`
  process under a systemd `--user` unit (`claude-worker-<name>.service`),
  one per project clone.
- Each worker's memory dir is a **symlink to its clone's in-repo memory**
  (`.claude/memory/` in reader-app — branch-versioned; memory edits ride the
  worker's feature PR and get reviewed like code; `main` is the vetted Memory).
- A PostToolUse hook on `Bash` injects a cleanup-sweep reminder whenever a
  worker runs `git push`. Push notifications fire to the paired Claude mobile
  app on task completion.
- `claude`, `vercel`, `supabase`, `gh`, `terraform`, `gcloud`, `docker`
  (rootless), `playwright`, `stripe`, `qemu-kvm` (KVM for Android emulation)
  are pre-installed system-wide.

**3. The phone (the UX surface)**
- Claude mobile app or claude.ai/code in a browser.
- Shows the Operator session plus one entry per worker.
- Talk to the **Operator** to *manage the system*; talk to a **worker** to
  *do project work*.

### GCS buckets

All in `<gcp-project>`, US-CENTRAL1, uniform bucket-level access. The
first four are defined in this repo's `terraform/`; `ui-previews` belongs to
the reader-app terraform.

| Bucket | Purpose | Public? |
|---|---|---|
| `-vps-backups` | SSH key + session transcripts, restored at boot. Versioned, `force_destroy = false` | No |
| `<transfer-bucket>` | Workers stage files and share them via short-lived signed URLs. 7-day lifecycle delete | No |
| `-app-tfstate` | Reader-app terraform state (separate from this repo's state) | No |
| `-book-page-images` | Per-page renders of source PDFs for the side-by-side translation reader | **Yes — `allUsers` read** |
| `-ui-previews` | UI preview artifacts (reader-app terraform, not this repo) | No |

`terraform destroy` in the destroy-vps skill is `-target`ed at the instance
and firewall only, so none of these are touched by a VM teardown.

## Persistence model

| State | Where it lives | Survives VM destroy? |
|---|---|---|
| GitHub SSH key | `~/.ssh/id_ed25519` → GCS backup, restored at boot | Yes |
| Reader-app worker memory | **In-repo** at `.claude/memory/` (reader-app PR #270), branch-versioned per clone; `start-worker.sh` symlinks the Claude project dir to the clone's copy. Memory edits ride feature PRs and are reviewed like code; `main` is the vetted Memory | Yes — via `git push`, same as code. Unpushed memory dies with the box exactly like unpushed code (destroy skill warns) |
| **Operator memory** | `~/.claude/projects/-home-cassiano-claude-code-vps-operator/memory/` → private GitHub repo (`cassinaooo/claude-operator-memory`), auto-pushed by a PostToolUse hook on every Edit/Write | Yes |
| CLI tokens (`gh`, `vercel`, `supabase`) | GCP Secret Manager → fetched at boot | Yes |
| Worker session transcripts | GCS `session-transcripts-*.tar.gz` (written by `backup-vm-state.sh`) | **Reference only — archived on every backup, NEVER restored to a VM** (restored session history skips the workspace-trust dialog, which breaks remote-control) |
| Claude OAuth token | `~/.claude/.credentials.json` | **No — `/login` after each recreate** |

Workers need a fresh interactive OAuth session for the workspace trust
dialog anyway, so the token isn't persisted. The `claude_credentials` secret
was removed.

## Secrets intake from phone (Syncthing)

Sensitive values (API keys, `.env` snippets, etc.) reach the operator via **Syncthing** to `~/.claude-share/` instead of being pasted into the chat. Files use `KEY=value` format; the operator reads keys only (e.g., `grep -oE '^[A-Z_]+=' file.env`) and streams values through shell pipes directly into `gcloud secrets versions add --data-file=-`, so secret values never enter the conversation context.

Setup: Syncthing installed as `<syncthing-service>.service`, web UI bound to the **Tailscale IP only** (`<tailscale-ip>:8384`), Android Syncthing app paired with the WSL box over the same tailnet.

The share (folder `claude-sync`, id `<syncthing-folder-id>`) is a mesh, not a hub — the phone, the WSL box, and the Mac operator host (`<mac-host>`) each pair with the others, so any two online devices sync directly and the phone doesn't need WSL awake. Peer over the tailnet address (`tcp://<tailscale-ip>:22000`), not just `dynamic`, or devices fall back to a public Syncthing relay. **The local path is `~/.claude-share/` on every host** — operator memory procedures and `scripts/mac-operator-bootstrap.sh`'s SSH-key fallback hardcode it; a host that puts the folder elsewhere needs a symlink at that path. Mac-side pairing procedure: [docs/MAC-SETUP.md](docs/MAC-SETUP.md#syncthing-secrets-intake).

## Operator skills

In `.claude/commands/`:

| Skill | Purpose |
|---|---|
| `/create-vps` | Provision the VM, wait for bootstrap, remind user to `/login` |
| `/destroy-vps` | Warn about unpushed work, back up SSH key + session transcripts to GCS, destroy VM (secrets preserved by `prevent_destroy`) |
| `/recreate-vps` | `/destroy-vps` + `/create-vps` + `/perform-vps-env-test` |
| `/perform-vps-env-test` | Run the 13-check battery via `claude -p` on the VM |
| `/perform-vps-env-test-via-worker` | Run the battery inside a real worker session (catches env issues the local battery misses) |
| `/start-feature-worker` | Start a named worker and print a TDD prompt to paste into the session |
| `/sync-secrets` | One-way sync GCP Secret Manager → GitHub Actions secrets for `reader-app` |

## First-time setup

Run everything inside WSL Ubuntu (not PowerShell). Keep the repo in the WSL
filesystem (e.g. `~/claude-code-vps-operator`).

**Prerequisites:** `gcloud`, `terraform` ≥ 1.5, `claude` CLI, `git`, `ssh`. On
macOS, terraform comes from `brew install hashicorp/tap/terraform` — it was
dropped from homebrew-core when HashiCorp relicensed to BUSL. Keep the CLI
version consistent across operator hosts: an apply records its version in the
state file, and an older CLI elsewhere will then refuse to touch it.

1. Enable GCP APIs:
   ```bash
   export PROJECT_ID=your-project-id
   gcloud config set project $PROJECT_ID
   gcloud services enable compute.googleapis.com iam.googleapis.com \
     iap.googleapis.com secretmanager.googleapis.com
   ```

2. Create a versioned GCS bucket for Terraform state:
   ```bash
   export TFSTATE_BUCKET=$PROJECT_ID-tfstate
   gcloud storage buckets create gs://$TFSTATE_BUCKET \
     --location=us-central1 --uniform-bucket-level-access
   gcloud storage buckets update gs://$TFSTATE_BUCKET --versioning
   ```

3. Configure Terraform backend + vars:
   ```bash
   cp terraform/backend.hcl.example terraform/backend.hcl
   # edit: bucket = "<your-bucket-name>"
   ```
   ```bash
   cp terraform/terraform.tfvars.example terraform/terraform.tfvars
   # edit: project_id, iap_user, and the zone/machine shape you want
   ```
   Values in `terraform.tfvars` **override** the `default`s in `variables.tf` —
   editing a default while the same key is set in tfvars has no effect.

4. Generate the SSH key Terraform installs on the VM:
   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/claude_gcp -N "" -C "claude-gcp"
   ```

5. Auth gcloud:
   ```bash
   gcloud auth application-default login   # used by Terraform
   gcloud auth login                       # used by the IAP ProxyCommand
   ```

6. Provision and add the SSH alias:
   ```bash
   cd terraform
   terraform init -backend-config=backend.hcl
   terraform apply
   # Paste `terraform output ssh_config_snippet` into ~/.ssh/config
   ```

7. Upload CLI tokens to Secret Manager (rotate without redeploying):
   ```bash
   printf '%s' "$VERCEL_PAT"   | gcloud secrets versions add vercel-token          --data-file=-
   printf '%s' "$SUPABASE_PAT" | gcloud secrets versions add supabase-access-token --data-file=-
   printf '%s' "$GITHUB_PAT"   | gcloud secrets versions add github-token          --data-file=-
   # SSH key for github.com (PEM contents):
   gcloud secrets versions add github-ssh-key --data-file=-  < ~/.ssh/id_ed25519
   ```

8. `/login` Claude Code on the VM:
   ```bash
   gcloud compute ssh claude@claude-code-vps \
     --tunnel-through-iap --project=$PROJECT_ID -- -t "claude"
   # then: /login   (browser OAuth flow)
   ```

9. Run the Operator from this repo:
   ```bash
   cd ~/claude-code-vps-operator
   claude
   ```
   It picks up `.claude/commands/` automatically. From the phone, ask it to
   `/perform-vps-env-test` to confirm everything is healthy.

## Operating the system

| Ask the Operator | What happens |
|---|---|
| "Recreate the VPS" | `/recreate-vps` — backup, destroy, create, run battery |
| "Start a worker for `<name>` from `<repo>`" | `/start-feature-worker` — clone, systemd unit, ready to receive prompts |
| "Run the health battery via a real worker" | `/perform-vps-env-test-via-worker` — spawn probe worker, you paste prompt, results back |
| "What's the VM status" | `gcloud compute instances describe …` via the Operator |

## Hooks and automation

PostToolUse hooks tighten the feedback loop on both sides of the system.

**Operator (`~/.claude/settings.json`):**
- `Edit|Write` → `scripts/sync-operator-memory.sh` (async). Every memory
  edit auto-commits and pushes to the private repo
  `cassinaooo/claude-operator-memory`. Laptop loss never loses memory.
- `Bash` → `scripts/operator-post-push-sweep.sh`. After any `git push`,
  injects a system reminder with the operator cleanup checklist
  (README sweep, memory sweep, skill sweep, CI watch, PR thread reply).

**Workers on the VPS (`~/.claude/settings.json` baked into `terraform/startup.sh`):**
- `Bash` → `~/.local/share/claude-hooks/post-push-cleanup.sh`. After a
  worker runs `git push`, injects the worker cleanup checklist (CI watch
  until green, memory update, codebase sweep, UI re-screenshot via
  Gemini, final commit + PR thread reply).
- `agentPushNotifEnabled: true` — push notifications fire to the paired
  Claude mobile app on long-task completion and decision points.

Both push-side hooks use the same shape: PostToolUse on `Bash`, exit code
2 + stderr surfaces as a system reminder to the agent. The agent then
runs the sweep before declaring the work done.

## Worker permissions

Workers are launched with `--permission-mode bypassPermissions` (set in the
systemd unit by `scripts/start-worker.sh`). This skips per-command approval
prompts — necessary because skill invocations chain many bash calls and
prompting on each one would make the UX unusable on a phone.

**`GH_TOKEN` is a fine-grained PAT, so workers cannot read check runs.**
GitHub offers **no Checks permission for fine-grained PATs** — this is a token
*type* limit, not a scope you can grant, so `gh pr checks` always fails with
`Resource not accessible by personal access token`. Workers watch CI with
`gh run list` / `gh run watch --exit-status` instead, which the token's Actions
permission covers; every gating check on reader-app is GitHub Actions. Granting
this would mean downgrading to a classic PAT with `repo` scope — coarse
read/write across every repo — which is not worth it. The operator's own `gh`
auth is a classic token and *can* read checks, so operator-side guidance still
uses `gh pr checks`.

The deny list in `~/.claude/settings.json` is **hard-enforced even under
bypassPermissions** (verified by check 13 in the battery). It blocks the
worker from doing damage to external systems:

| Pattern | Reason |
|---|---|
| `git push --force/-f` | Rewrites remote history |
| `git push origin main` | Direct push to main forbidden |
| `git reset --hard`, `git branch -D` | Irreversible local destruction |
| `gh pr merge` | Merges to main from a remote session |
| `gcloud storage rm/rb`, `gcloud iam *` | Destructive GCP ops |
| `vercel deploy/--prod/promote/redeploy/rollback/rm/alias` | Traffic-mutating Vercel commands |
| `sudo/su/systemctl/shutdown/reboot` | Privilege escalation / host control |
| `echo battery-deny-canary:*` | Sentinel for check 13 — proves deny is live |

To adjust without redeploying: edit `~/.claude/settings.json` on the VM. For
permanent changes, edit `terraform/startup.sh` and recreate the VM.

### PATH shims (guardrails the deny list can't express)

Some damage is a **side effect of allowed commands**, not a blockable pattern.
For those, `startup.sh` replaces the CLI entrypoint with a shim in
`/usr/local/bin` (shell aliases don't exist in workers' non-interactive Bash
calls — the guard must live where the command resolves):

- **`vercel`** — refuses to run unless the cwd (or an ancestor) has
  `.vercel/project.json`. An unlinked run auto-creates a NEW Vercel project
  named after the directory (the 2026-07-25 stray `agent-skills` project).
  Allowlisted link-free commands: `--version`/`-v`/`help`/`whoami`/`login`/
  `logout`. Escape hatch: `VERCEL_ALLOW_UNLINKED=1`.

### Service-account grants (read-only)

The `claude-vps` SA is minimal by design but holds a few **read-only** grants so
workers can debug:

| Role | Why |
|---|---|
| `roles/aiplatform.user` | Call Gemini via Vertex AI |
| `roles/logging.viewer` | Read Cloud Run / app logs (`gcloud logging read`) |
| `roles/run.viewer` | Read Cloud Run service + deploy/revision status |
| `secretAccessor` on `vm_secrets` | Read the worker CLI tokens (incl. `SENTRY_DEBUG_TOKEN`) |

For **structured log/error reading, agents prefer Sentry** — the read-only
`SENTRY_DEBUG_TOKEN` via the reader-app `/sentry-logs` skill, which resolves the
token from Secret Manager *inside* the script (never surfaced to agent context).
`gcloud logging`/`run` is the infra/deploy fallback. No write to logs, Cloud Run,
or Sentry.

## Mac worker mode (local, no systemd)

> Step-by-step user guide for both Mac modes: [`docs/MAC-SETUP.md`](docs/MAC-SETUP.md).

One command per worker: **`workers new <name>`** creates a git worktree at
`~/code/workers/<name>` off one canonical clone, installs deps, wires worker
mode, and cds into it; **`workers list`** shows the fleet. It's a shell function
generated by `mac-bootstrap.sh` (a script can't cd its parent shell) — so the
fleet is `git worktree list`, not N full clones. Unlike VPS workers there's no
systemd unit and no `claude remote-control`; the session is a VS Code window
you drive.

The tree is created **detached at `origin/main` with no branch** — the worker
names its own branch when it knows what the work is, since not every branch is
a feature. Detached also lets several workers sit on `origin/main` at once
without git's "already checked out in another worktree" error.

Every run ends with `mac-verify-worker.sh` (~3s, non-fatal): tokens, rendered
settings + deny list, memory symlink, direnv, **the 403 wall**, git clean. It's
the Mac-relevant subset of `scripts/check-env.md` as plain bash — that battery
is LLM-driven against `~/.check-env/` scripts that only exist on the VM.

`worker --remote <name>` places the worker on the VPS instead (wraps
`start-worker.sh`); nothing lands locally, so it doesn't cd. That path needs
**operator** credentials — the VPS SSH key — not worker credentials.

For closely-driven local sessions (VS Code + Claude Code extension) with the
same dependencies, credentials, and memory as VPS workers — without the
systemd/remote-control machinery. Directory-scoped: only linked clones get
worker credentials; the rest of the Mac keeps the personal identity.

```bash
bash scripts/mac-bootstrap.sh                    # once per machine (idempotent)
bash scripts/mac-link-worker.sh <clone-path>     # once per clone
```

- **`mac-bootstrap.sh`** — brew/npm deps (node, claude, gh, stripe, supabase,
  direnv, tmux), grants your user `tokenCreator` on the `claude-vps` SA,
  fetches tokens via `mac-refresh-cli-tokens.sh`, installs the post-push
  hook. (No memory pull — memory is in-repo and arrives by cloning.)
- **`mac-refresh-cli-tokens.sh`** — same nine agent tokens as the VPS
  `refresh-cli-tokens`, into the same `~/.config/claude-vps/tokens.env`, but
  fetched by **impersonating `claude-vps@`** instead of the metadata server.
  Impersonation preserves the credential boundary: your owner creds can read
  raw prod keys the VPS SA is denied — fetching as the SA keeps the exact
  403/200 matrix. The GitHub key lands at `~/.ssh/id_worker_ed25519` (never
  the personal `id_ed25519`).
- **`mac-link-worker.sh <clone>`** — memory symlink to the clone's own
  `.claude/memory` (same pattern as the VPS), a `.envrc` for human shells (direnv), and a
  rendered `.claude/settings.local.json` carrying the worker env inline plus
  the VPS deny list and post-push hook. The settings file is what makes
  **extension sessions** match — project settings apply no matter how the
  session was launched, direnv only covers shells. Both files go in
  `.git/info/exclude`. Re-run after a token refresh to re-render.

## Mac operator mode

The operator itself can also run on a Mac (counterpart to worker mode above):

```bash
bash scripts/mac-operator-bootstrap.sh   # from inside an operator repo clone
```

- Deps: terraform, gh, jq, node/claude (brew). The operator uses **your owner
  gcloud identity** — full access by design, no impersonation.
- VPS SSH: fetches the shared `claude_gcp` key (SM secret
  `OPERATOR_VPS_SSH_KEY`, falling back to the Syncthing share) and appends the
  `claude-vps` host block to `~/.ssh/config`. Both hosts hold the SAME keypair
  so it doesn't matter which machine ran the terraform apply that injected it.
- Memory: clones `cassinaooo/claude-operator-memory` and symlinks the project
  memory path at it. The sync hook is **multi-host aware** (pull-rebase before
  push, hostname in commit messages); WSL and Mac converge through the remote.
- Hooks are **project-scoped** in this repo's `.claude/settings.json` (paths
  via `$CLAUDE_PROJECT_DIR`) — they apply on any host that clones the repo;
  nothing lives in user-scope settings anymore.
- `terraform/terraform.tfvars` **and** `terraform/backend.hcl` are gitignored —
  copy both over (Syncthing) before running terraform from a second host.
  Without tfvars you don't get a silent wrong-shape apply: `project_id` falls
  back to the placeholder `your-gcp-project-id` and terraform errors out. The
  real risk is a *partial* tfvars — a missing `zone` or `disk_size_gb` plans a
  move or a destroy/recreate of the box.
- Skills in `.claude/commands/` must resolve the repo with
  `"$(git rev-parse --show-toplevel)"` — never a hardcoded path. The repo sits
  at a different location *and* a different directory name on each operator
  host (`/home/user/claude-code-vps-operator` on WSL,
  `~/code/claude-vps-operator` on the Mac). `$CLAUDE_PROJECT_DIR` is not a
  substitute: it's injected for hooks only and is unset in the Bash tool env.
- **One operator at a time**: memory syncs through git, session context does
  not. Don't drive conflicting VPS operations from both hosts concurrently.

## Secret management

**GCP Secret Manager (SM) is the source of truth.** GitHub Actions secrets are a sync target. All secrets use `SCREAMING_SNAKE_CASE` so the SM name == env var name == GH Actions secret name (no mental translation).

### Inventory (16 total in SM)

| Secret | Consumers |
|---|---|
| `VERCEL_TOKEN` | VM workers (refresh-cli-tokens), GH Actions |
| `SUPABASE_ACCESS_TOKEN` | VM workers, GH Actions |
| `GH_TOKEN` | VM workers (for `gh` CLI) — **SM-only**, GH Actions has its built-in `GITHUB_TOKEN` |
| `GITHUB_SSH_KEY` | VM workers (git clones over SSH) — **SM-only** |
| `GOOGLE_CREDENTIALS` | GH Actions (terraform CI auth), VM workers (when running terraform locally) |
| `SENTRY_DEBUG_TOKEN` | VM workers (read-only Sentry reading via `/sentry-logs`) — **SM-only** |
| `SUPABASE_PROJECT_REF`, `SUPABASE_DB_PASSWORD`, `SUPABASE_SECRET_KEY`, `NEXT_PUBLIC_SUPABASE_*` | App runtime |
| `AUTH_GOOGLE_ID`, `AUTH_GOOGLE_SECRET`, `AUTH_SECRET` | App runtime (auth.js / NextAuth) |
| `STRIPE_SANDBOX_*`, `STRIPE_PROD_*` (publishable + secret + webhook secret each) | App runtime payments — sandbox for dev/preview, prod for production; readable by the app terraform CI SA, **not** by the VM SA |
| `STRIPE_AGENT_SANDBOX_TOKEN`, `STRIPE_AGENT_PROD_TOKEN` | VM workers — Stripe **restricted keys** (full sandbox / read-only prod), the only Stripe credentials workers can reach; in `vm_secrets`, loaded into tokens.env at boot |
| `POSTHOG_AGENT_DEV_PREVIEW_TOKEN`, `POSTHOG_AGENT_PROD_TOKEN` | VM workers — PostHog **restricted keys** (full dev+preview / read-only prod); in `vm_secrets`, loaded into tokens.env at boot |
| `CLOUDFLARE_CI_TOKEN` | GH Actions — terraform DNS/zone management (account token `claude-ci`: Zone+DNS read/write, all zones) |
| `CLOUDFLARE_AGENT_TOKEN` | VM workers — read-only DNS/zone debugging (account token `claude-agent`); in `vm_secrets` |
| `CLOUDFLARE_OPERATOR_TOKEN` | Operator only — broad account token `claude-operator`; **SM-only, excluded from GH sync** |
| `CLOUDFLARE_EMAIL_ROUTING_TOKEN` | Operator only — account token `claude-email-routing` (Email Routing addresses/rules + DNS write; the settings/enable endpoints reject ALL account tokens); **SM-only, excluded from GH sync** |
| `OPERATOR_VPS_SSH_KEY` | Operator machines only — the shared `claude_gcp` private key for SSH-ing the VPS as the claude user (fetched by `mac-operator-bootstrap.sh`); owner-only IAM, **SM-only, excluded from GH sync** |
| `VERCEL_ORG_ID`, `VERCEL_PROJECT_ID` | GH Actions (vercel CLI deploys) |

The `terraform/main.tf` `vm_secrets` set lists the ones the VM SA (`claude-vps`) has IAM read access to. The terraform SA (`terraform@`) has its own narrow grant on `GOOGLE_CREDENTIALS`.

### Adding or rotating a secret

```bash
# 1. Upload to SM (source of truth)
printf '%s' "the-value" | gcloud secrets versions add SECRET_NAME \
  --data-file=- --project=<gcp-project>

# 2. Sync to GH Actions
/sync-secrets             # via the operator
# or directly:
bash scripts/sync-secrets-sm-to-gh.sh
```

For brand-new secret names that the VM needs to read, also add the name to `vm_secrets` in `terraform/main.tf` and `terraform apply`.

## How things fit together

- **Spawn mode**: workers use `claude remote-control --spawn same-dir`. On-demand
  sessions share the project clone (already trust-accepted). `--spawn worktree`
  was abandoned because each new worktree triggers a workspace trust dialog
  that can't be answered without a TTY, killing the spawned session silently.

- **Per-worker isolation**: each worker is its own git clone with its own
  `.claude/settings.json`, dev-server port (random per-PWD hash), and Supabase
  port block (also per-PWD hash). Workers do not interfere with each other.

- **Memory propagation**: memory is in-repo (`.claude/memory/`), so a new
  worker starts with whatever its base branch carries (usually `main` = the
  vetted Memory) and its own notes ride its feature PR. Cross-worker
  propagation happens at merge + rebase, deliberately — unvetted notes from
  in-flight work stay isolated on their branch. Unpushed memory dies with the
  box exactly like unpushed code (the destroy skill warns about both).

- **Health battery**: 13 checks at `~/.check-env/check-N.sh`, each invoked as
  `bash ~/.check-env/check-N.sh` (single command, pre-approved). Runnable
  either locally via `claude -p --permission-mode bypassPermissions`
  (`/perform-vps-env-test` — must match the systemd worker mode, else headless
  runs deny every check) or inside a real worker session
  (`/perform-vps-env-test-via-worker`). Check 13 spawns a
  separate `claude -p` to verify the deny list is runtime-enforced even
  under bypassPermissions.

- **Rootless Docker**: daemon runs as the `claude` user. Workers use
  `DOCKER_HOST=unix:///run/user/<uid>/docker.sock`.

- **`ANTHROPIC_API_KEY` on the VM**: remote-control uses OAuth, not the API
  key. Bootstrap strips it from `/etc/environment` so it never interferes.

## Gotchas (lessons learned the hard way)

**1. `--spawn worktree` is broken under systemd.** Each on-demand worktree is a new directory needing workspace trust accepted interactively. Systemd has no TTY, so the spawned session dies silently with "Workspace not trusted." Symptoms: app shows "Remote Control disconnected. The bridged Claude Code process stopped responding mid-turn." Always use `--spawn same-dir`.

**2. `claude remote-control` writes its TUI to `/dev/tty`, not stdout.** Running it in background with redirected output produces an EMPTY log file even when the process is running fine. To inspect, use the journal (`journalctl --user -u claude-worker-<name>`) or a PTY wrapper (`tmux` / `script`).

**3. The claude.ai/code UI sticks to dead sessions.** When you stop a worker and restart it with the same env ID, the app keeps routing to the old session. Symptom: "Queue feedback…" placeholder and blank chat, sent messages never reach the VM (capacity stays 0/8). **Fix**: in the app, tap **+ New session** from the home list — don't re-enter the existing chat.

**4. Battery checks must be pre-installed script files, not inline bash in markdown.** Agents unwrap multi-line bash blocks into semicolon-joined one-liners that don't match `Bash(echo:*)` etc. — every check then prompts. Each check is a script at `~/.check-env/check-N.sh` invoked as a single `bash <path>` command, matching `Bash(bash:*)` once.

**5. Claude OAuth on the VM is not persisted, by design.** Workers need a fresh interactive OAuth session for the workspace trust dialog anyway. `/login` is required after every VM recreation. The `claude-credentials` Secret Manager entry and `upload-claude-credentials.sh` script were removed.

**6. `Bash(VAR=value cmd)` is matched on `VAR=` prefix, not on `cmd`.** `NODE_ENV=test npm run test` will prompt even when both `NODE_ENV=*` and `npm:*` are allowed. Use `export NODE_ENV=test` on a separate line, or pass config as script flags.

**7. `-book-page-images` is world-readable by construction, and its public read can be revoked out from under you.** It carries an `allUsers` → `objectViewer` binding, so anything written there is public — never stage sensitive material in it. The binding only works while `constraints/storage.publicAccessPrevention` stays unenforced at the org level (it currently is: `booleanPolicy: {}`). GCS accepts only `inherited` or `enforced`, so there is no way to pin public access open from terraform; if the org ever enforces it, the reader's images start 403ing and nothing in the app will point at the cause. Public read also covers *serving only* — the write grant is the VM service account alone, so moving the render step to CI or the app runtime needs a new `objectAdmin` grant.

## Layout

```
.
├── README.md
├── .claude/commands/     # operator skills (slash commands)
├── terraform/            # provisioning
│   ├── main.tf
│   ├── variables.tf
│   ├── outputs.tf
│   └── startup.sh        # runs as root on first boot; bakes in
│                         # check-env scripts, settings.json, etc.
└── scripts/              # bash glue invoked by the operator
    ├── ssh-vps.sh
    ├── start-worker.sh           # symlinks the worker's memory dir to the clone's .claude/memory
    ├── stop-worker.sh
    ├── list-workers.sh
    ├── backup-vm-state.sh        # SSH key + session transcripts (memory is in-repo)
    ├── sync-secrets-sm-to-gh.sh  # SM → GH Actions one-way sync
    ├── sync-operator-memory.sh   # PostToolUse hook (operator side, Edit/Write)
    ├── operator-post-push-sweep.sh  # PostToolUse hook (operator side, Bash → git push)
    └── check-env.md      # source for the battery prompt (also embedded
                          # in startup.sh so workers find it at ~/check-env.md)
```
