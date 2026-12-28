Destroy the VPS VM while preserving secrets and GCS state.

Steps (run from the operator repo's `terraform/` dir —
`cd "$(git rev-parse --show-toplevel)/terraform"`; the repo lives at a
different path on each operator host, so never hardcode it):

1. Check for unpushed worker memory/code, then back up (SSH key + session
   transcripts only — worker memory is branch-versioned IN each repo since
   reader-app PR #270; its durability is `git push`, not this backup).

   The operator repo is **not** cloned on the VM, so the script must be
   copied over before it can run.

```bash
# Warn (don't block) about clones with uncommitted or unpushed work — that's
# the only state that still dies with the box. Report findings to the user
# and let them decide; code and memory ride the same branches now.
bash "$(git rev-parse --show-toplevel)"/scripts/ssh-vps.sh "bash -l -c '
  for d in /home/claude/projects/*/; do
    [ -d \"\$d/.git\" ] || continue
    S=\$(cd \"\$d\" && git status --porcelain 2>/dev/null | head -5)
    U=\$(cd \"\$d\" && git log --branches --not --remotes --oneline 2>/dev/null | head -5)
    [ -n \"\$S\$U\" ] && echo \"UNPUSHED WORK in \$d:\" && echo \"\$S\" && echo \"\$U\"
  done; true
'" 2>&1

# Copy the backup script to the VM and run it.
scp -o StrictHostKeyChecking=accept-new \
  "$(git rev-parse --show-toplevel)"/scripts/backup-vm-state.sh \
  claude-vps:/tmp/
bash "$(git rev-parse --show-toplevel)"/scripts/ssh-vps.sh \
  "bash -l -c 'bash /tmp/backup-vm-state.sh 2>&1'" 2>&1
```

2. Destroy only the VM and firewall — do NOT destroy secrets (prevent_destroy is set):
```bash
terraform destroy -auto-approve \
  -target=google_compute_instance.claude_vps \
  -target=google_compute_firewall.allow_iap_ssh
```

3. Clear the stale SSH host key:
```bash
ssh-keygen -f ~/.ssh/known_hosts -R claude-code-vps 2>/dev/null || true
```

4. Confirm the VM is gone:
```bash
gcloud compute instances list --project="${GCP_PROJECT_ID:-$(gcloud config get-value project)}"
```

Report success or any errors — including any UNPUSHED WORK findings from step 1.
