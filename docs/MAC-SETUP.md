# Mac Setup — User Guide

Run reader-app **workers** (closely-driven, VS Code + Claude Code extension)
and/or the **operator** natively on a Mac. No Linux VM, no systemd — workers
get the same dependencies, credentials, and memory as on the VPS; only linked
clones get worker credentials, the rest of the Mac stays yours.

---

## 0. Prerequisites (once)

- **Homebrew** — https://brew.sh
- **OrbStack** — provides `docker` for workers' `supabase start` stacks
- **gcloud CLI** — authenticated as your owner account and configured:
  ```bash
  gcloud auth login
  gcloud config set project reader-app-496702
  gcloud config set compute/zone us-east1-c        # must match terraform.tfvars
  gcloud config set compute/region us-east1
  ```
- **Personal GitHub SSH key** in `~/.ssh` (for cloning; workers push with
  their own key, fetched separately)
- The operator repo:
  ```bash
  git clone git@github.com:cassinaooo/claude-vps-operator.git ~/code/claude-vps-operator
  ```

---

## 1. Worker mode

### Install (once per machine)

```bash
bash ~/code/claude-vps-operator/scripts/mac-bootstrap.sh
```

What it does: brew/npm deps (node, claude, gh, jq, direnv, tmux, stripe,
supabase) · grants your user impersonation rights on the `claude-vps` service
account · fetches the 9 agent tokens into `~/.config/claude-vps/tokens.env` ·
fetches the worker GitHub key to `~/.ssh/id_worker_ed25519` (your personal key
is never touched) · installs the post-push cleanup hook.

Then:

```bash
exec zsh      # pick up the direnv hook
claude        # /login once — persists on this machine, unlike VPS recreates
```

### Per worker

```bash
worker <name>            # e.g. worker epub-toc
```

That's the whole thing. It creates a git **worktree** at `~/code/<name>` on
branch `feature/<name>`, installs dependencies, puts the tree in worker mode,
and **cd**s you into it. First run also clones `reader-app` to `~/code/reader-app`
as the canonical repo; every later worker reuses its object store, so a new
worker costs seconds plus `npm ci`. `worker` with no arguments lists the fleet.

Re-running `worker <name>` on an existing worker is the supported way to pick
up rotated tokens — it re-renders the settings and leaves your tree untouched.

`worker` is a **shell function**, not a script on `PATH` — only a function can
change your shell's directory. `mac-bootstrap.sh` generates it at
`~/.config/claude-vps/worker.zsh` (the operator repo path is baked in at
install time) and sources it from `~/.zshrc`. Pass a second argument to use a
different repo: `worker <name> git@github.com:you/other-repo.git`.

Under the hood it calls `mac-link-worker.sh`, which wires three things, all
scoped to that tree:
- **Memory** — symlinks the Claude project memory path to the clone's own
  `.claude/memory/` (memory is in-repo and branch-versioned; notes the agent
  writes ride its feature PR and are reviewed like code)
- **`.envrc`** — your own terminal gets worker credentials when you `cd` in
- **`.claude/settings.local.json`** — worker env + the VPS deny list + the
  post-push hook, so **VS Code extension sessions** behave identically to VPS
  workers no matter how they're launched

Both files are git-excluded; the clone stays clean.

### Day to day

Open the clone in VS Code, start a Claude Code session, work. The session has
the agent tokens (Stripe sandbox-full/prod-RO, PostHog, Cloudflare-RO, Vercel,
Supabase, GH, Sentry), the deny list, and gcloud impersonated as `claude-vps@`
— the same 403 wall as the box: agents **cannot** read raw prod secrets even
though your owner creds could.

- New feature → `worker <name>` → open that dir in VS Code and start a session
- Remind agents (template does this): commit memory to the branch, previews
  come from CI — no manual `vercel` commands
- Done with a worker? `git -C ~/code/reader-app worktree remove <path>` (add
  `--force` — the tree carries untracked `node_modules` and worker files), then
  delete the branch if it's merged

### After a secret rotation

```bash
bash ~/code/claude-vps-operator/scripts/mac-refresh-cli-tokens.sh
worker <each-worker-name>     # re-renders settings env; tree untouched
```

---

## 2. Operator mode

```bash
cd ~/code/claude-vps-operator
bash scripts/mac-operator-bootstrap.sh
gh auth login        # if gh isn't already authenticated here
```

What it does: adds terraform to the deps · fetches the shared `claude_gcp`
VPS key from Secret Manager (`OPERATOR_VPS_SSH_KEY`) · adds the `claude-vps`
host block to `~/.ssh/config` (IAP tunnel, zone-pinned) · clones the operator
memory repo to `~/.claude-operator-memory` and symlinks it in.

The operator hooks (memory auto-push, post-push sweep) come **with the repo**
(`.claude/settings.json`, project scope) — nothing else to configure.

Manual leftovers:
- **`terraform/terraform.tfvars` is gitignored** — copy it from WSL (Syncthing)
  before any terraform apply from the Mac; it pins zone + machine shape.
- **Match terraform CLI versions across hosts before the first apply.**
  `required_version = ">= 1.5"` accepts any newer CLI, but an apply writes the
  CLI's version into the state file and an older CLI on the other host will
  then refuse to touch it. Check `terraform version` on both (WSL was bumped
  1.8.5 → 1.15.8 on 2026-08-01 for exactly this; old binary kept as
  `~/.local/bin/terraform-1.8.5.bak`).
- **Syncthing** (phone secret intake) is not set up by the script — pair the
  Mac as a device in the Syncthing UI if you want `~/.claude-share/` here too.

**Rule: one active operator at a time.** WSL and Mac operator memory converge
through git (the hook pull-rebases), but session context doesn't — don't drive
conflicting VPS operations from both hosts at once.

---

## 3. Verify it worked

```bash
# tokens present?
grep -c '^export' ~/.config/claude-vps/tokens.env          # expect 9

# directory scoping live? (inside a linked clone)
cd ~/code/reader-app && echo $VERCEL_TOKEN | head -c 8      # non-empty
cd ~ && echo ${VERCEL_TOKEN:-unset}                         # unset

# the 403 wall holds? (both from inside the clone)
gcloud secrets versions access latest --secret=STRIPE_AGENT_SANDBOX_TOKEN \
  --project=reader-app-496702 >/dev/null && echo AGENT-OK   # succeeds
gcloud secrets versions access latest --secret=STRIPE_PROD_SECRET_KEY \
  --project=reader-app-496702 2>&1 | grep -q PERMISSION_DENIED && echo WALL-OK

# operator SSH to the box (operator mode, box must be up)
bash ~/code/claude-vps-operator/scripts/ssh-vps.sh hostname  # → claude-code-vps
```

---

## 4. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| token lines say "not readable" during bootstrap | impersonation grant hasn't propagated — wait ~1 min, re-run `mac-refresh-cli-tokens.sh` |
| `.envrc` not loading | `exec zsh` after bootstrap (direnv hook was just added); or `direnv allow` in the clone |
| extension session missing env | re-run `worker <name>` (re-renders `settings.local.json`); restart the session |
| `worker: command not found` | `exec zsh` after bootstrap — it's a function sourced from `~/.zshrc`, not a binary on `PATH` |
| `worker <name>` says the dir "is not a worktree" | something else already occupies `~/code/<name>` — move it or pick another name |
| `supabase start` fails | OrbStack not running / `docker` missing |
| `ssh claude-vps` hangs | box is destroyed/stopped, or zone in `~/.ssh/config` drifted from `terraform.tfvars` |
| memory files "missing" in a clone | the clone's branch predates the in-repo memory seeding — rebase on `main` |
