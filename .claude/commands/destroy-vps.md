Destroy the VPS VM while preserving secrets and GCS state.

Steps (run from /home/cassiano/claude-code-vps-operator/terraform/):

1. Merge all worker memories into the canonical project memory, then back up.

   The operator repo is **not** cloned on the VM, so these scripts must be
   copied over before they can run. Do NOT rely on `~/claude-code-vps-operator/...`
   paths existing on the VM — they don't, and a missing script fails silently,
   which would destroy the box with today's memory un-backed-up.

```bash
# Copy the scripts to the VM (the operator repo is not cloned there).
scp -o StrictHostKeyChecking=accept-new \
  /home/cassiano/claude-code-vps-operator/scripts/merge-worker-memories.sh \
  /home/cassiano/claude-code-vps-operator/scripts/backup-vm-state.sh \
  claude-vps:/tmp/

# Merge is best-effort (worker memory dirs are symlinks to one canonical, so
# this is usually a no-op); the backup is REQUIRED.
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "bash -l -c 'bash /tmp/merge-worker-memories.sh 2>&1'" 2>&1 || true
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "bash -l -c 'bash /tmp/backup-vm-state.sh 2>&1'" 2>&1
```

   **Fail-closed: verify the backup actually landed in GCS before destroying.**
   The canonical worker memory on the VM is not git-backed — GCS is the only
   copy a recreated box restores from. Confirm the archive is fresh (timestamp
   from this run) and contains the memory dir; if not, STOP and do not destroy.
```bash
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh "bash -l -c '
  gcloud storage ls -l gs://reader-app-496702-vps-backups/vm-state-latest.tar.gz
  gcloud storage cat gs://reader-app-496702-vps-backups/vm-state-latest.tar.gz 2>/dev/null \
    | tar tz 2>/dev/null | grep -c \"reader-app/memory/\"
'" 2>&1
```
   The grep count must be > 0 and the listed timestamp must match this run.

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
gcloud compute instances list --project=reader-app-496702
```

Report success or any errors.
