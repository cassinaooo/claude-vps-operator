Destroy the VPS VM while preserving secrets and GCS state.

Steps (run from /home/cassiano/claude-code-vps-operator/terraform/):

1. Merge all worker memories into the canonical project memory, then back up:
```bash
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "bash -l -c 'bash ~/claude-code-vps-operator/scripts/merge-worker-memories.sh 2>&1'" 2>&1 || true
bash /home/cassiano/claude-code-vps-operator/scripts/ssh-vps.sh \
  "bash -l -c 'bash ~/claude-code-vps-operator/scripts/backup-vm-state.sh 2>&1'" 2>&1
```

Note: merge-worker-memories.sh won't exist on the VM unless the operator repo
is cloned there. If it fails, the fallback is the claude -p inline merge inside
the script, which runs on the VM using the authenticated claude binary.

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
