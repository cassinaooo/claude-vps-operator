# Field Notes & Hard-Won Lessons

Distilled operational lessons from running autonomous multi-worker Claude Code fleets across GCP VPSs, macOS worktrees, Terraform, Cloud Run, and GitHub Actions (used to build [Atrium](https://github.com/cassinaooo/atrium)).

---

## 1. Claude Code Remote-Control & Worker Internals

### Always use `--spawn same-dir` under systemd
`claude remote-control --spawn worktree` creates a fresh directory for every on-demand session. Each new directory triggers an interactive workspace-trust dialog, which cannot be answered without a TTY under `systemd`, causing spawned sessions to die silently with `"Workspace not trusted"`. Pre-trust one clone per worker and run `--spawn same-dir`.

### `claude remote-control` writes its TUI to `/dev/tty`, not stdout
Redirecting stdout/stderr to a log file produces an empty log even when the process is healthy. Inspect live workers via `journalctl --user -u claude-worker-<name>` or wrap interactive runs in a PTY (`tmux` / `script`).

### `--permission-mode bypassPermissions` still enforces the deny list
`--permission-mode bypassPermissions` is a CLI flag (not a `settings.json` key) that eliminates per-command approval friction on mobile. Crucially, the `permissions.deny` list in `~/.claude/settings.json` remains **hard-enforced** even under `bypassPermissions` — verify it continuously with a canary check (`echo battery-deny-canary:*`) in your health battery.

### Use PATH shims for side-effect guardrails a deny list can't express
Some dangerous actions are side effects of otherwise allowed commands (for example, running `vercel` outside a linked directory silently auto-creates a brand-new Vercel project). Shell aliases don't apply to non-interactive Bash tool calls; place a small wrapper shim in `/usr/local/bin/<tool>` that enforces preconditions before `exec`-ing the real binary.

### Poll the workspace-trust dialog via `tmux capture-pane` (never fixed `sleep`)
On a cold VM reboot, Claude Code startup latency varies enough that a fixed `sleep` races the workspace-trust prompt. Launch in `tmux`, poll `tmux capture-pane` until the trust prompt renders, and send acceptance programmatically.

### Pin worker models via `Environment=ANTHROPIC_MODEL=`
`claude remote-control` does not accept a `--model` flag. To pin a specific model for a worker, inject `Environment=ANTHROPIC_MODEL=<model>` into its systemd unit file.

### `claude.ai/code` UI sticks to dead sessions after a worker restart
Stopping and restarting a worker with the same environment ID can leave the web/mobile UI routing messages to the old dead session (manifesting as a blank chat or stuck queue). Tap **+ New session** from the home list instead of re-entering the old thread.

### Resuming a dropped worker session
To recover a restarted worker with full prior context, attach via `tmux`, run `claude --resume <session-uuid>`, and enter `/remote-control` interactively. Watch for CLI version skew between `/usr/local/bin/claude` and `~/.npm-global/bin/claude`.

### Don't persist Claude OAuth tokens across VM recreations
Workers need an interactive session for initial OAuth/trust anyway, and replicating OAuth tokens across machines is unsupported. Treat Claude login as ephemeral (`/login` once after recreating a VM) while persisting SSH keys and CLI tokens via Secret Manager.

### Health battery checks must be pre-installed script files
Agents frequently unwrap multi-line inline bash blocks into semicolon-joined one-liners that fail prefix-based permission matchers. Bake each check into a standalone file (`~/.check-env/check-N.sh`) invoked as a single `bash ~/.check-env/check-N.sh` command, and run headless battery tests with `--permission-mode bypassPermissions` to match real systemd workers.

### In-repo worker memory beats out-of-band syncing
Store worker memory inside the target repo at `.claude/memory/` and symlink Claude Code's project memory directory to the clone's copy at worker startup. Memory edits then ride feature PRs, get code-reviewed alongside the code they describe, never leak unvetted branch state across parallel workers, and survive VM destruction automatically via `git push`.

### Preserve the 403 wall on local Mac workers via SA impersonation
When running local Mac worktree workers alongside an operator machine with owner-level `gcloud` credentials, never let workers inherit your owner credentials. Fetch worker tokens by **impersonating the least-privilege `claude-vps` service account** so local workers hit the exact same Secret Manager `403` boundary as VPS workers. Render worker env + deny lists into `.claude/settings.local.json` (git-excluded) so IDE extensions inherit the same guardrails as `direnv` shells.

---

## 2. Agent Prompting & Multi-Agent Operations

### Don't fight the weights
Strongly RLHF'd agent habits (such as chaining `git commit && git push`, or running multi-step commands) are stronger than prompt instructions alone. Whenever a guardrail fights a natural model habit, redesign the hook/permission boundary to accept the habit safely instead of hoping prose instructions will suppress it.

### Operator context hygiene
Keep the **Operator** session focused on infrastructure, orchestration, and prompt authoring — avoid deep-diving target application code inside the Operator context. Tell workers to validate assumptions directly against the codebase in their understand phase, and pass user requirements verbatim rather than injecting operator-invented implementation plans.

### Goal + constraints + concrete examples (never prescribe solutions)
Strong worker prompts state the **goal**, hard **constraints**, concrete **examples/acceptance criteria**, and an explicit **cleanup/verification checklist** — without micromanaging implementation options.

### Detached worktrees let workers name their own branches
Create local worktrees detached at `origin/main` rather than pre-creating a `feature/...` branch. Multiple workers can start cleanly off `origin/main` without hitting Git's "already checked out" lock, and each worker picks an accurate prefix (`fix/`, `chore/`, `feat/`) once it understands the change.

### Never merge stacked PRs in a loop with `--delete-branch`
Deleting a merged base branch on GitHub **automatically closes** any open PR targeting that branch. Retarget dependent PRs onto `main` first (or merge the tip as one combined PR), then verify `main` contains all expected commits.

### Resolve repo paths dynamically in skills
Never hardcode local checkout paths in `.claude/commands/` skills — different operator hosts keep clones in different directories, and `$CLAUDE_PROJECT_DIR` is injected for hooks only (unset in normal Bash tool calls). Resolve paths with `"$(git rev-parse --show-toplevel)"`.

---

## 3. Terraform, GCP & Cloud Run Gotchas

### Secret Manager `version = "latest"` needs BOTH `secretAccessor` and `viewer`
Terraform's `google_secret_manager_secret_version` data source calls `versions.list` to resolve `"latest"` before reading the payload. Granting `roles/secretmanager.secretAccessor` alone fails `terraform plan` with `403` on `secretmanager.versions.get`. Always pair `secretAccessor` with `roles/secretmanager.viewer` per secret.

### Hand-applied bootstrap modules get destroyed by CI unless handed off cleanly
If a project owner hand-applies a gated Terraform module (e.g., `TF_VAR_enable_aligner=true`) with elevated creds, the next CI run will plan to **destroy** those resources unless: (1) the CI workflow sets the same gate flag, and (2) the CI service account has read access (`getIamPolicy` / `securityReviewer`) to refresh the created IAM bindings.

### Use `-target` when applying IAM/secret edits while an ephemeral VM is down
If your dev VPS is intentionally destroyed to save cost, a bare `terraform apply` for a Secret Manager or IAM change will silently recreate the VM. Always pass `-target=...` and inspect the plan for `google_compute_instance`.

### `terraform.tfvars` silently overrides `variables.tf` defaults
Editing a `default` in `variables.tf` has zero effect if the same key is set in your gitignored `terraform.tfvars`. Keep both aligned when changing machine shape, disk size, or zone.

### Cloud Run tag-pinned `0%`-traffic preview revisions can leak warm instances 24/7
A tagged Cloud Run preview revision deployed with `--no-traffic` still inherits `min_instance_count > 0` from the service template unless `--min-instances 0` is passed explicitly. Because a tagged revision stays "active" even at `0%` traffic, it holds warm instances (and bills 24/7) until the tag is removed. Always pass `--min-instances 0` on tagged previews and clean up tags on PR close.

### GCP `default-allow-ssh` stays open unless explicitly deleted
Adding an IAP-only firewall rule (`35.235.240.0/20`) does **not** override GCP's pre-created `default-allow-ssh` (`0.0.0.0/0` on `:22`) rule — VPC allow rules are additive. Explicitly remove `default-allow-ssh` to make IAP the sole SSH path.

### GCS signed URLs break multi-asset web pages; `publicAccessPrevention` cannot be forced open
GCS signed URLs authorize a single object path — an HTML page that loads relative JS/CSS/image assets fails with 403s on every sub-resource. For multi-asset bundles, use IAM-authenticated `storage.cloud.google.com` links (private) or a dedicated public-read bucket (`allUsers` `objectViewer`, noting org-level `publicAccessPrevention = enforced` overrides bucket settings).

### Multiple local `supabase start` stacks can wedge a shared VM
Supabase's Docker containers default to `restart=unless-stopped`. Running several full stacks concurrently on one VM can starve memory/disk and leave containers crash-looping until SSH becomes unresponsive. Use per-clone port blocks and stop stacks when a worker finishes (or run lean stacks with `-x storage-api -x imgproxy`).

---

## 4. GitHub Actions & Secrets Hygiene

### `gh secret set NAME --body -` stores the literal character `-`
To pipe a secret cleanly from stdin without exposing it in process args, omit `--body` completely:
```bash
printf '%s' "$VALUE" | gh secret set SECRET_NAME --repo owner/repo
```

### Fine-grained GitHub PATs cannot read Check Runs
GitHub does not offer a Checks permission for fine-grained PATs, so `gh pr checks` always fails with `403 Resource not accessible by personal access token`. Have workers watch CI with `gh run list` / `gh run watch --exit-status` (covered by the Actions permission) instead of downgrading to a broad classic PAT.

### Editing `.github/workflows/*.yml` requires SSH or `workflow` scope
The GitHub REST contents API returns `404` when a token lacks `workflow` scope. Push workflow changes over SSH on a feature branch and merge via PR.

### Keep canonical `SCREAMING_SNAKE_CASE` secret names end-to-end
Use the exact same `SCREAMING_SNAKE_CASE` name in Secret Manager, GitHub Actions secrets, and runtime env vars — bridge vendor-specific env names in a thin app seam rather than renaming secrets across systems.

### No-fallback cutover sequencing
When migrating to a hard-required env var (no fallback), wire the secret into the hosting platform **and confirm a fresh build/deploy reads it** before merging code that removes the fallback. A Terraform env-var apply alone does not redeploy an already-built serverless app.
