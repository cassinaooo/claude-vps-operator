# Security Policy

## Hardening Notes for Self-Deployers

- **Lock down SSH to Google IAP only:** GCP's `default` VPC ships with a `default-allow-ssh` firewall rule (`0.0.0.0/0` on TCP `:22`). Terraform firewall rules are additive, so delete `default-allow-ssh` in your GCP project if you want SSH reachable exclusively through Identity-Aware Proxy (IAP).
- **Least-privilege VM service account:** Keep `var.vm_secrets` strictly limited to agent-scoped / read-only tokens (never grant the worker VM access to production billing keys, database admin credentials, or Terraform CI admin keys).
- **Branch protection:** Always enforce branch protection + required CI checks on `main` in target repositories so compromised or misbehaving workers cannot push directly to `main`.

## Reporting a Vulnerability

Please do not open public issues for security vulnerabilities. Report them privately via **GitHub Security Advisories** on this repository.
