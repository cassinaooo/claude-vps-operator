Create the VPS VM and wait for bootstrap to complete.

Steps (run terraform commands from the operator repo's `terraform/` dir —
`cd "$(git rev-parse --show-toplevel)/terraform"`; the repo lives at a
different path on each operator host, so never hardcode it):

1. Apply terraform:
```bash
terraform apply -auto-approve
```

2. Clear stale host key:
```bash
ssh-keygen -f ~/.ssh/known_hosts -R claude-code-vps 2>/dev/null || true
```

3. Poll until bootstrap completes (every 15s, up to 10 minutes):
```bash
bash "$(git rev-parse --show-toplevel)"/scripts/ssh-vps.sh \
  "grep -q 'Bootstrap complete' /var/log/claude-startup.log 2>/dev/null && echo YES || echo NO"
```
Keep polling until it prints `YES`. If it's still `NO` after 10 minutes, tail `/var/log/claude-startup.log` for errors and report.

Do **not** use `grep -c … || echo 0` here: once the log file exists but has no
match, `grep -c` prints `0` *and* exits non-zero, so the `|| echo 0` fires too
and you get `00` — which reads as "not zero" and reports a bootstrap that
hasn't happened. (Bit a real run on 2026-08-01.)

4. Tell the user that **/login is required** before starting any workers. Claude OAuth credentials are not persisted across VM recreations. SSH in as the claude user:

```bash
gcloud compute ssh claude@claude-code-vps \
  --tunnel-through-iap \
  --project="${GCP_PROJECT_ID:-$(gcloud config get-value project)}" \
  -- -t "claude"
```

Then `/login` and complete the browser OAuth flow.

Report success and remind the user about /login.
