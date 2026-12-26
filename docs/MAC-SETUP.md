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
  gcloud auth login                                # CLI + the IAP ProxyCommand
  gcloud auth application-default login            # separate credential, used by terraform
  gcloud config set project <your-gcp-project-id>
  gcloud config set compute/zone <your-gcp-zone>        # must match terraform.tfvars
  gcloud config set compute/region us-east1
  ```
  Both logins are needed for operator mode. `gcloud auth login` does **not**
  give terraform credentials — without ADC, `terraform init` fails at the GCS
  backend with `could not find default credentials`.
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
exec zsh      # pick up the direnv hook + the `workers` function
claude        # /login once — persists on this machine, unlike VPS recreates
```

### Per worker

```bash
workers new <name>       # e.g. workers new epub-toc
workers list             # see the fleet
```

That's the whole thing. `workers new` creates a git **worktree** at
`~/code/workers/<name>`, installs dependencies, puts the tree in worker mode,
and **cd**s you into it. First run also clones `reader-app` to
`~/code/reader-app` as the canonical repo; every later worker reuses its object
store, so a new worker costs seconds plus `npm ci`.

The layout stays tidy — real repos at the top, workers grouped underneath:

```
~/code/claude-vps-operator     # this repo
~/code/reader-app              # canonical clone (object store for the worktrees)
~/code/workers/<name>          # one per worker
```

**No branch is created.** The tree starts **detached at `origin/main`**, and the
worker names its own branch when it knows what the work is (`git switch -c
<name>`) — not every branch is a feature. Detached also means several workers
can sit on `origin/main` at once without git's "branch already checked out in
another worktree" error. `workers list` shows `(detached <sha>)` until a branch
exists, then the branch name.

Re-running `workers new <name>` on an existing worker is the supported way to
pick up rotated tokens — it re-renders the settings and leaves your tree and
branch untouched.

**Every run ends with an environment check** (`mac-verify-worker.sh`, ~3s):
tokens present · `settings.local.json` 0600 with the full env and deny list ·
memory pointing at the tree's in-repo `.claude/memory` · direnv exporting
tokens inside the tree · **the 403 wall** (agent tokens readable, raw prod
secrets denied) · git clean. Failures are printed but non-fatal — you still get
your tree. `--no-verify` skips it. This is the Mac-relevant subset of the VPS
battery (`scripts/check-env.md`), rewritten as plain bash: that battery is
LLM-driven via `claude -p` against `~/.check-env/` scripts that only exist on
the VM, and half its checks (rootless docker, systemd units, Playwright OS
packages) have no meaning on a Mac worker.

**Remote workers:** `workers new --remote <name>` puts the worker **on the VPS**
instead — a systemd unit and clone on the box, driven from claude.ai/code.
Nothing lands on the Mac, so it doesn't cd you anywhere. This needs **operator**
credentials (the VPS SSH key), not worker credentials, and the box must be up.

`workers` is a **shell function**, not a script on `PATH` — only a function can
change your shell's directory. `mac-bootstrap.sh` generates it at
`~/.config/claude-vps/workers.zsh` (the operator repo path is baked in at
install time) and sources it from `~/.zshrc`. Pass a second argument to use a
different repo: `workers new <name> git@github.com:you/other-repo.git`.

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

- New task → `workers new <name>` → open that dir in VS Code and start a session
- Remind agents (template does this): commit memory to the branch, previews
  come from CI — no manual `vercel` commands
- Done with a worker? `git -C ~/code/reader-app worktree remove <path>` (add
  `--force` — the tree carries untracked `node_modules` and worker files), then
  delete the branch if it's merged

### After a secret rotation

```bash
bash ~/code/claude-vps-operator/scripts/mac-refresh-cli-tokens.sh
workers new <each-worker-name>   # re-renders settings env; tree untouched
```

---

## 2. Operator mode

```bash
cd ~/code/claude-vps-operator
bash scripts/mac-operator-bootstrap.sh
gh auth login        # if gh isn't already authenticated here
```

What it does: adds terraform to the deps (from `hashicorp/tap` — terraform is
no longer in homebrew-core) · fetches the shared `claude_gcp` VPS key from
Secret Manager (`OPERATOR_VPS_SSH_KEY`) · adds the `claude-vps`
host block to `~/.ssh/config` (IAP tunnel, zone-pinned) · clones the operator
memory repo to `~/.claude-operator-memory` and symlinks it in.

The operator hooks (memory auto-push, post-push sweep) come **with the repo**
(`.claude/settings.json`, project scope) — nothing else to configure.

Manual leftovers:
- **`terraform/terraform.tfvars` and `terraform/backend.hcl` are gitignored** —
  copy both from WSL (Syncthing) before any terraform run from the Mac; tfvars
  pins zone + machine shape, backend.hcl points `terraform init` at the GCS
  state bucket. See `terraform.tfvars.example` / `backend.hcl.example` for the
  shape, but copy the real files — the examples are placeholders.
- **Match terraform CLI versions across hosts before the first apply.**
  `required_version = ">= 1.5"` accepts any newer CLI, but an apply writes the
  CLI's version into the state file and an older CLI on the other host will
  then refuse to touch it. Check `terraform version` on both (WSL was bumped
  1.8.5 → 1.15.8 on 2026-08-01 for exactly this; old binary kept as
  `~/.local/bin/terraform-1.8.5.bak`).
- **Syncthing** (phone secret intake) is not set up by the script — see
  "Syncthing secrets intake" below.

**Rule: one active operator at a time.** WSL and Mac operator memory converge
through git (the hook pull-rebases), but session context doesn't — don't drive
conflicting VPS operations from both hosts at once.

### Syncthing secrets intake

The `claude-sync` folder (your Syncthing folder ID) is the secrets handoff pipe: the
phone drops `.env`-style files, every paired host mirrors them. Pair the Mac
with **both** the WSL box and the phone, so any two online devices sync
directly and the phone doesn't depend on WSL being awake.

**Prerequisite — Tailscale.** The WSL Syncthing GUI is only reachable over the
tailnet. Install the GUI app (`brew install --cask tailscale-app` — the
`tailscale` *formula* is CLI + a sudo `tailscaled` daemon in userspace-network
mode, wrong shape for an interactive Mac), log in, then confirm:

```bash
tailscale status                                  # Mac + <primary-operator-host> listed
curl -so /dev/null -w '%{http_code}\n' http://<primary-host-tailscale-ip>:8384   # → 200
```

If that curl fails, the WSL box is asleep or its Syncthing died (a known flake
there) — fix the far end before pairing, don't debug from here.

**Install + pair:**

```bash
brew install syncthing && brew services start syncthing   # UI: localhost:8384
```

1. Local UI → **Actions → Show ID**; give the Mac a real device name (it
   self-names as its LAN IP otherwise).
2. On the WSL UI (`http://<primary-host-tailscale-ip>:8384`, reachable from the Mac's own
   browser) → **Add Remote Device** → paste the Mac's ID → **Sharing** tab →
   tick `claude-sync` → Save.
3. Back on the Mac UI, accept the incoming device, then accept the `claude-sync`
   folder invite. Set the device's Addresses to `dynamic` **plus**
   `tcp://<primary-host-tailscale-ip>:22000` — without the tailnet address the two connect
   through a public Syncthing relay instead of directly.
4. Phone: Syncthing app → **Devices → ＋** → scan the QR from the Mac's
   Actions → Show ID → name it → tick `claude-sync` → save, then accept the
   prompt on the Mac.

**Local path.** WSL uses `~/.claude-share/`, and the operator's memory and
`mac-operator-bootstrap.sh`'s SSH-key fallback both hardcode that path. If you
put the folder anywhere else on the Mac (e.g. `~/syncthing/claude-share`),
symlink `~/.claude-share` at it so those procedures keep working.

**Discipline:** this folder holds live secrets. List file *names* only
(`ls -lat ~/.claude-share/`); never open a file or print its contents into a
session. Values move by pipe — `grep '^KEY=' file.env | cut -d= -f2- |
gcloud secrets versions add --data-file=-` — so they never enter context.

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
  --project=<your-gcp-project-id> >/dev/null && echo AGENT-OK   # succeeds
gcloud secrets versions access latest --secret=STRIPE_PROD_SECRET_KEY \
  --project=<your-gcp-project-id> 2>&1 | grep -q PERMISSION_DENIED && echo WALL-OK

# operator SSH to the box (operator mode, box must be up)
bash ~/code/claude-vps-operator/scripts/ssh-vps.sh hostname  # → claude-code-vps
```

---

## 4. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| token lines say "not readable" during bootstrap | impersonation grant hasn't propagated — wait ~1 min, re-run `mac-refresh-cli-tokens.sh` |
| `.envrc` not loading | `exec zsh` after bootstrap (direnv hook was just added); or `direnv allow` in the clone |
| extension session missing env | re-run `workers new <name>` (re-renders `settings.local.json`); restart the session |
| `workers: command not found` | `exec zsh` after bootstrap — it's a function sourced from `~/.zshrc`, not a binary on `PATH` |
| `workers new` reports a 403-wall FAIL | impersonation broke — re-run `mac-bootstrap.sh` (re-grants `tokenCreator`); until it passes, sessions in that tree may reach secrets they shouldn't |
| `workers new --remote` says no `~/.ssh/claude_gcp` | remote workers need operator mode — run `mac-operator-bootstrap.sh` |
| `workers new <name>` says the dir "is not a worktree" | something else already occupies `~/code/workers/<name>` — move it or pick another name |
| `supabase start` fails | OrbStack not running / `docker` missing |
| `ssh claude-vps` hangs | box is destroyed/stopped, or zone in `~/.ssh/config` drifted from `terraform.tfvars` |
| memory files "missing" in a clone | the clone's branch predates the in-repo memory seeding — rebase on `main` |
| `~/.claude-share/` empty on the Mac | Syncthing folder not accepted, or accepted at another path without the compat symlink — check `localhost:8384` |
| Syncthing syncing but slow | device connected via a public relay — add `tcp://<primary-host-tailscale-ip>:22000` to the WSL device's Addresses |
