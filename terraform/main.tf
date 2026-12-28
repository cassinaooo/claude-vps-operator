terraform {
  required_version = ">= 1.7"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }

  # State lives in GCS so it survives laptop loss, is versioned, and encrypted
  # at rest. Bucket and prefix are supplied at init time via backend.hcl
  # (gitignored) — see backend.hcl.example.
  backend "gcs" {}
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

# Enable Vertex AI only when workers need Gemini access via metadata ADC.
resource "google_project_service" "aiplatform" {
  count              = var.enable_vertex_ai ? 1 : 0
  service            = "aiplatform.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "iap" {
  service            = "iap.googleapis.com"
  disable_on_destroy = false
}

# Enable Secret Manager — used for headless CLI tokens (vercel/supabase/github).
resource "google_project_service" "secretmanager" {
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

# Empty secret containers for worker CLI tokens. Values are uploaded
# out-of-band so they never appear in tfvars, state, or git:
#
#   gcloud secrets versions add GH_TOKEN       --data-file=<(printf %s "$PAT")
#   gcloud secrets versions add GITHUB_SSH_KEY --data-file=- < ~/.ssh/id_ed25519
#
# Claude.ai auth is intentionally NOT in this list — Remote Control requires an
# interactive `/login` on the VM, and replicating credentials across machines is
# unsupported. A secret with no versions costs $0 and is skipped silently by the VM.
resource "google_secret_manager_secret" "vm_secrets" {
  for_each  = var.vm_secrets
  secret_id = each.key
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
  lifecycle {
    prevent_destroy = true
  }
}

# Per-secret IAM — narrow grants so the VM SA can read only these secrets,
# not the project's whole secret inventory.
resource "google_secret_manager_secret_iam_member" "vm_access" {
  for_each  = google_secret_manager_secret.vm_secrets
  secret_id = each.value.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.claude_vps.email}"
}

# Dedicated service account for the VM with no project roles. If the VM is
# compromised, the attacker mints a token via the metadata server that grants
# access to *nothing* in this project. The VM's actual workload (apt, npm,
# GitHub, Anthropic API) is all internet egress and needs no GCP perms.
#
# To grant a role later (e.g. for Cloud Logging or Secret Manager):
#   resource "google_project_iam_member" "vps_logging" {
#     project = var.project_id
#     role    = "roles/logging.logWriter"
#     member  = "serviceAccount:${google_service_account.claude_vps.email}"
#   }
resource "google_service_account" "claude_vps" {
  account_id   = "claude-vps"
  display_name = "Claude VPS — minimal-perms SA"
}

# Optional Vertex AI access — workers can call Gemini via metadata ADC.
resource "google_project_iam_member" "vps_aiplatform_user" {
  count      = var.enable_vertex_ai ? 1 : 0
  project    = var.project_id
  role       = "roles/aiplatform.user"
  member     = "serviceAccount:${google_service_account.claude_vps.email}"
  depends_on = [google_project_service.aiplatform]
}

# Read-only logging + Cloud Run — workers read aligner logs + deploy/revision
# status for debugging. Agents prefer Sentry for structured log reading (see
# worker memory project-log-access); these are the infra/deploy fallback.
# Read-only: no write to logs or Cloud Run.
resource "google_project_iam_member" "vps_logging_viewer" {
  project = var.project_id
  role    = "roles/logging.viewer"
  member  = "serviceAccount:${google_service_account.claude_vps.email}"
}

resource "google_project_iam_member" "vps_run_viewer" {
  project = var.project_id
  role    = "roles/run.viewer"
  member  = "serviceAccount:${google_service_account.claude_vps.email}"
}

# State backup bucket — stores claude OAuth credentials, project memory, and
# the GitHub SSH key so a recreated VM can restore them automatically at boot,
# eliminating the need for a manual /login. Versioned so accidental overwrites
# are recoverable. force_destroy=false so terraform destroy won't wipe backups.
resource "google_storage_bucket" "backups" {
  name          = "${var.project_id}-vps-backups"
  location      = var.region
  force_destroy = false

  uniform_bucket_level_access = true

  versioning {
    enabled = true
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_storage_bucket_iam_member" "vps_backup_write" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.claude_vps.email}"
}

# Transfer area bucket — workers upload files and generate short-lived signed
# URLs to share them (e.g. screenshots) without making the bucket public.
locals {
  transfer_bucket_name = var.transfer_bucket_name != "" ? var.transfer_bucket_name : "${var.project_id}-vps-transfer"
}

resource "google_storage_bucket" "transfer_area" {
  name          = local.transfer_bucket_name
  location      = var.region
  force_destroy = true

  uniform_bucket_level_access = true

  # Auto-delete objects after 7 days — transfer area is ephemeral by design.
  lifecycle_rule {
    condition { age = 7 }
    action { type = "Delete" }
  }
}

# VM SA can create, read, and delete objects in the transfer bucket.
resource "google_storage_bucket_iam_member" "vps_transfer_write" {
  bucket = google_storage_bucket.transfer_area.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.claude_vps.email}"
}

# SA can sign its own tokens, which is required for generating signed URLs
# via `gcloud storage sign-url`. Without this, signing fails with a 403.
resource "google_service_account_iam_member" "vps_sign_blobs" {
  service_account_id = google_service_account.claude_vps.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.claude_vps.email}"
}

# Grant the operator IAP tunnel access. Without this, IAM blocks the tunnel
# before sshd ever sees a packet.
resource "google_project_iam_member" "iap_tunnel_user" {
  project = var.project_id
  role    = "roles/iap.tunnelResourceAccessor"
  member  = var.iap_user
}

# Firewall: SSH only from Google's IAP CIDR. The VM is no longer reachable from
# the public internet — all SSH flows through gcloud's IAP tunnel, which checks
# IAM (see google_project_iam_member.iap_tunnel_user) before forwarding traffic.
resource "google_compute_firewall" "allow_iap_ssh" {
  name    = "${var.instance_name}-allow-iap-ssh"
  network = "default"

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["35.235.240.0/20"] # Google IAP forwarding range
  target_tags   = ["claude-code"]
}

resource "google_compute_instance" "claude_vps" {
  name         = var.instance_name
  machine_type = var.machine_type
  zone         = var.zone
  tags         = ["claude-code"]

  # Nested virtualization for Android emulation (KVM inside the VM). Requires an
  # N2/C2/etc. machine type (NOT E2, which can't do nested virt) — see var.machine_type.
  advanced_machine_features {
    enable_nested_virtualization = true
  }

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2204-lts"
      size  = var.disk_size_gb
      type  = "pd-standard"
    }
  }

  network_interface {
    network = "default"
    # Ephemeral external IP — needed only for egress (apt, npm, GitHub).
    # Inbound is restricted to IAP by the firewall above. To eliminate the
    # public IP entirely, remove this block and add Cloud NAT.
    access_config {}
  }

  metadata = {
    ssh-keys = "${var.ssh_user}:${file(pathexpand(var.ssh_pubkey_path))}"
    # The startup script runs on first boot to install Node, Claude Code, etc.
    startup-script = file("${path.module}/startup.sh")
  }

  # Dedicated SA with no project roles (see resource above). cloud-platform
  # scope is the modern default; IAM does the actual gating.
  service_account {
    email  = google_service_account.claude_vps.email
    scopes = ["cloud-platform"]
  }

  # Allow stop/start without recreating; useful for cost saving when idle.
  allow_stopping_for_update = true

  # If you change machine_type, Terraform will stop + modify + restart.
  lifecycle {
    ignore_changes = [
      metadata["ssh-keys"], # Don't fight gcloud-injected SSH keys
    ]
  }
}
