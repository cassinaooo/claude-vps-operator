# BACKLOG — VPS Operator hardening & follow-ups

> **When:** execute **after** the current major feature wave lands (forced-alignment Phase 1,
> UI revamp, in-flight feature/bug PRs) **and** the box is rebooted/recreated. Deferred until
> then — do not start unprompted.
> **Why deferred:** these changes touch live credentials and IAM that running workers depend on;
> safest during a planned reboot, not mid-flight.
> Surfaced at the start of each session via memory `project-backlog`.

---

## 1. Security posture — "read everything, write nothing *unreviewed* in prod"

Context: the `claude-vps` SA design is minimal, but the **tokens it can read** re-introduce broad
prod write. Fixing the tokens matters more than gating who reads them. Separate **standing VM
credentials** (headless, autonomous — the real blast radius) from **operator-session MCP tools**
(human-gated). The bar is *no unreviewed/destructive prod write* — PRs and scoped runtime SAs are
the gate; "zero write" is not the goal.

### 1a. GitHub (highest impact)
- Drop the **owner SSH key** and the **admin PAT** from the VM.
- Replace with a **fine-grained PAT** scoped to `reader-app` (`contents:write` — required to push PR
  branches — + `pull_requests:write`).
- ⚠️ PAT scope **cannot** prevent pushes to `main`; only **branch protection / rulesets** can, which
  need a **paid plan** on a private repo. Decide: pay for enforceable protection, or accept convention.

### 1b. GCP backups bucket
- `roles/storage.objectAdmin` → `roles/storage.objectCreator` **+ object-versioning + retention
  policy** (append-only, immutable backups).
- ❗Not `objectViewer` — that breaks the VM's own `backup-vm-state.sh` write path. The threat is
  *delete/overwrite of existing backups* (recovery-path destruction), not new writes.
- Ref: `terraform/main.tf:123-126`.

### 1c. GOOGLE_CREDENTIALS exposure (biggest blast radius — easy to miss)
- `claude-vps` SA has `secretAccessor` on **`GOOGLE_CREDENTIALS`** (`terraform/main.tf:217-220`) =
  the **reader-app terraform SA key** = prod infra admin reachable from **any** worker.
- Decide whether the VM should hold this at all; scope or remove.

### 1d. Supabase (agent/operator access)
- Swap agent DB access to a **read-only Postgres role** (SELECT only).
- Remove the **management token** (`SUPABASE_ACCESS_TOKEN`) from the worker/VM (it can mint service
  keys via the Management API — key-to-the-kingdom).
- Restrict the Supabase MCP to read tools; drop `execute_sql`(write), `apply_migration`,
  branch/edge/project-lifecycle.

### 1e. Vercel
- Read-only token for the agent; deploys via **CI / operator** only; drop `deploy_to_vercel` from the
  worker tool set.
- Confirm CI / git-push covers prod redeploys (operator used ad-hoc redeploy this session for the
  push-notification fix).

### 1f. claude.ai MCP connectors (operator session)
- Disable mutating connectors: GCE create/delete, Gmail/Drive writes, Sentry `update_issue`,
  Supabase/Vercel mutate.
- **Keep read** on **Sentry** and **Supabase** — the operator's only no-CLI-fallback diagnostic
  surfaces. VM/infra control already lives in `gcloud` CLI, not the connectors.

### Owner action items (cannot be done operator-side)
- Mint fine-grained GitHub PAT; revoke admin PAT + owner SSH key; decide paid plan / branch protection.
- Mint read-only Vercel token.
- Provide / authorize read-only Supabase role.
- Toggle claude.ai MCP connectors to read-only.

---

## 2. Forced-alignment aligner — least-privilege Supabase credential
- **Now (granted):** broad Supabase **service key** on the Cloud Run runtime SA (the access the spec
  requested). Isolated to the runtime identity, but bypasses RLS across all storage + the DB.
- **Harden to:** custom **`aligner`** Postgres role + **RLS on `storage.objects`** scoped to
  `bucket_id = 'snippet-audio'` (INSERT/SELECT/UPDATE) + a **pre-signed long-lived (~90-day) JWT**
  (`role: aligner`) signed with `JWT_SECRET` (operator-held, never on Cloud Run), stored in SM.
  Blast radius if the service is compromised → `snippet-audio` r/w only.
- Validation (2026-06-18): Supabase has **no native scoped API key** — S3 access keys and
  `service_role` both bypass RLS across all buckets; custom-role + RLS + signed JWT is the only
  bucket-scoped path.

---

## 3. Aligner infra ownership (applied this session — recorded)
- Terraform module + deploy workflow + IAM are **operator-authored**, not the autonomous worker.
- Bootstrap module must also grant the reader-app **CI SA** the narrow ongoing-redeploy roles:
  `run.developer` + `artifactregistry.writer` + `iam.serviceAccountUser` (actAs on the runtime SA),
  so post-bootstrap image redeploys don't need a second operator apply.
- Already done: enabled `run` + `artifactregistry` APIs in `reader-app-496702`; confirmed
  `reader-app-runtime@` SA exists; Vercel auths to GCP via a static SA key
  (`GOOGLE_APPLICATION_CREDENTIALS_JSON`) — confirm that key == `reader-app-runtime` before relying
  on the ID-token `run.invoker` path.

---

## 4. ✅ DONE (2026-06-19) — Worker read-access codified + Sentry hardened
- `claude-vps` `roles/logging.viewer` + `roles/run.viewer` → now declared in `terraform/main.tf`
  (`vps_logging_viewer`, `vps_run_viewer`), imported into state, applied (state clean).
- Worker Sentry token swapped from the write-capable `SENTRY_CI_AUTH_TOKEN` to a dedicated
  **read-only** `SENTRY_DEBUG_TOKEN` (verified read 200 / write probe 403); CI-token access revoked.
- `SENTRY_DEBUG_TOKEN` added to `vm_secrets` (managed + secretAccessor); `startup.sh` fetches it and
  installs/configures `sentry-cli` + `~/.sentryclirc` at boot → survives recreate.
- Agents directed to **prefer Sentry** for structured log reading (worker memory `project-log-access`);
  gcloud logging/run is the infra/deploy fallback.
