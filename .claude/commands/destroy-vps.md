Destroy the VPS VM while preserving secrets and GCS state.

Steps (run from /home/cassiano/claude-code-vps-operator/terraform/):

1. Destroy only the VM and firewall — do NOT destroy secrets (prevent_destroy is set):
```bash
terraform destroy -auto-approve \
  -target=google_compute_instance.claude_vps \
  -target=google_compute_firewall.allow_iap_ssh
```

2. Clear the stale SSH host key:
```bash
ssh-keygen -f ~/.ssh/known_hosts -R claude-code-vps 2>/dev/null || true
```

3. Confirm the VM is gone:
```bash
gcloud compute instances list --project=reader-app-496702
```

Report success or any errors.
