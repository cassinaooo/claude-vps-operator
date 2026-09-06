terraform {
  required_version = ">= 1.5"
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

# Enable the IAP API so we can use it for SSH tunneling.
resource "google_project_service" "aiplatform" {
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

# Empty secret containers for the worker CLI tokens. Values are uploaded
# out-of-band so they never appear in tfvars, state, or git:
#
#   gcloud secrets versions add VERCEL_TOKEN          --data-file=<(printf %s "$PAT")
#   gcloud secrets versions add SUPABASE_ACCESS_TOKEN --data-file=<(printf %s "$PAT")
#   gcloud secrets versions add GH_TOKEN              --data-file=<(printf %s "$PAT")
#
# Claude.ai auth is intentionally NOT in this list — Remote Control's docs
# require an interactive `/login` on the VM, and replicating credentials across
# machines is unsupported. The user accepts a one-time SSH-in per VM to /login.
# A secret with no versions costs $0 and is skipped silently by the VM.
locals {
  # SCREAMING_SNAKE_CASE so SM secret name == env var name == GH Actions secret name.
  # See refresh-cli-tokens in startup.sh for how the VM consumes these.
  vm_secrets = toset([
    "VERCEL_TOKEN",
    "SUPABASE_ACCESS_TOKEN",
    "GH_TOKEN",
    "GITHUB_SSH_KEY",
    "SENTRY_DEBUG_TOKEN", # read-only Sentry token — worker log/error debugging
    # Stripe restricted keys for agents. Workers get ONLY these — full-access
    # sandbox + read-only prod. The raw STRIPE_PROD_* keys are deliberately
    # NOT in this set: the VM SA must never be able to read them.
    "STRIPE_AGENT_SANDBOX_TOKEN",
    "STRIPE_AGENT_PROD_TOKEN",
    # PostHog restricted keys for agents — full dev+preview, read-only prod.
    # Containers pre-existed (created out-of-band); imported into state.
    "POSTHOG_AGENT_DEV_PREVIEW_TOKEN",
    "POSTHOG_AGENT_PROD_TOKEN",
    # Cloudflare read-only token for agents (account token "claude-agent":
    # Zone Read + DNS Read, all zones). CI uses CLOUDFLARE_CI_TOKEN (GH-only);
    # the broad claude-operator token stays operator-side in SM, excluded
    # from the GH sync. Container pre-existed; imported into state.
    "CLOUDFLARE_AGENT_TOKEN",
  ])
}

resource "google_secret_manager_secret" "vm_secrets" {
  for_each  = local.vm_secrets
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

# Vertex AI — workers can call Gemini models via the aiplatform REST API.
# The token is obtained from the metadata server: gcloud auth print-access-token
resource "google_project_iam_member" "vps_aiplatform_user" {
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
}

resource "google_storage_bucket_iam_member" "vps_backup_write" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.claude_vps.email}"
}

# Transfer area bucket — workers upload files and generate short-lived signed
# URLs to share them (e.g. screenshots) without making the bucket public.
resource "google_storage_bucket" "transfer_area" {
  name          = var.transfer_bucket_name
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

# Book page images — per-page renders of source PDFs, served to readers by the
# side-by-side translation surface. Public read rather than signed URLs: a
# reader page loads many images at once, and signed URLs are single-object, so
# they break multi-asset pages (the lesson the ui-previews bucket taught us).
# Contents are derived artifacts, re-renderable from the source PDFs, so no
# versioning. Nothing here should ever be non-public — treat the bucket as
# world-readable by construction and keep anything sensitive out of it.
resource "google_storage_bucket" "book_page_images" {
  name          = "${var.project_id}-book-page-images"
  location      = var.region
  force_destroy = false

  uniform_bucket_level_access = true

  # "inherited" is the default, stated explicitly because the allUsers binding
  # below depends on it: GCS offers only "inherited" or "enforced", so there is
  # no way to pin public access open. If the org ever enforces public access
  # prevention, that binding stops working and the reader's images 403.
  public_access_prevention = "inherited"
}

resource "google_storage_bucket_iam_member" "book_page_images_public_read" {
  bucket = google_storage_bucket.book_page_images.name
  role   = "roles/storage.objectViewer"
  member = "allUsers"
}

# VM SA writes the pipeline's rendered pages. If the render step later moves to
# CI or the app runtime, that identity needs its own grant here — public read
# covers serving, not writing.
resource "google_storage_bucket_iam_member" "vps_book_page_images_write" {
  bucket = google_storage_bucket.book_page_images.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.claude_vps.email}"
}

# --- Reader-app terraform CI infra ---
# These resources support GitHub Actions running terraform for the reader-app
# repo (separate from the operator terraform managing this VPS). Kept here
# rather than in a separate repo because they're shared project-wide infra.

# Versioned bucket holding the reader-app's terraform state.
resource "google_storage_bucket" "app_tfstate" {
  name          = "${var.project_id}-app-tfstate"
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

# Dedicated SA used by GitHub Actions (and optionally by workers on the VM
# via the GOOGLE_CREDENTIALS secret) to read/write the app tfstate and run
# terraform plan/apply for app resources. Roles for managing actual app
# resources are added on-demand as the app's terraform grows.
resource "google_service_account" "terraform" {
  account_id   = "terraform"
  display_name = "Terraform CI"
  description  = "Used by GitHub Actions to apply reader-app terraform"
}

resource "google_storage_bucket_iam_member" "terraform_state_admin" {
  bucket = google_storage_bucket.app_tfstate.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.terraform.email}"
}

# SA key for the terraform SA, stored in Secret Manager so it can be:
#   - fetched by GH Actions (via the GOOGLE_CREDENTIALS GH Actions secret,
#     which is set manually from a key version)
#   - fetched by workers on the VM (claude-vps SA has secretAccessor below)
#
# The key itself is created out-of-band (gcloud iam service-accounts keys
# create) and uploaded to this secret. Terraform only manages the container,
# not the key value, so the key never lives in tfstate.
resource "google_secret_manager_secret" "terraform_sa_key" {
  secret_id = "GOOGLE_CREDENTIALS"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_secret_manager_secret_iam_member" "vps_terraform_key_access" {
  secret_id = google_secret_manager_secret.terraform_sa_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.claude_vps.email}"
}

# --- Reader-app runtime SA ---
# Used by the deployed app (on Vercel) to call Vertex AI for Gemini TTS and
# any other runtime GCP needs. Lives here (not in the app repo) so the app's
# terraform CI SA doesn't need project-level IAM admin roles — it only needs
# narrow secretAccessor on the one secret below, granted right here.
resource "google_service_account" "reader_app_runtime" {
  account_id   = "reader-app-runtime"
  display_name = "Reader app runtime"
  description  = "Used by reader-app on Vercel to call GCP services (Vertex AI Gemini, etc.) at runtime"
}

resource "google_project_iam_member" "reader_app_runtime_aiplatform" {
  project    = var.project_id
  role       = "roles/aiplatform.user"
  member     = "serviceAccount:${google_service_account.reader_app_runtime.email}"
  depends_on = [google_project_service.aiplatform]
}

# SA key for the reader-app-runtime SA, stored in Secret Manager. Key value
# is uploaded out-of-band; terraform only manages the container. The app's
# terraform reads this via a google_secret_manager_secret_version data source
# and pushes the value to Vercel as env var GOOGLE_APPLICATION_CREDENTIALS_JSON.
resource "google_secret_manager_secret" "reader_app_runtime_key" {
  secret_id = "GOOGLE_APPLICATION_CREDENTIALS_JSON"
  replication {
    auto {}
  }
  depends_on = [google_project_service.secretmanager]
  lifecycle {
    prevent_destroy = true
  }
}

# Narrow grants: the app's terraform CI SA can read THIS secret only.
# Two roles needed: secretAccessor (read payload via versions.access) and
# viewer (read metadata via versions.get/list). The terraform data source
# `google_secret_manager_secret_version` with `version = "latest"` calls
# versions.list to resolve "latest" → version number, then versions.access.
# secretAccessor alone is insufficient; plan errors with 403 on
# secretmanager.versions.get. Both grants scoped to this one secret —
# no project-level authority.
resource "google_secret_manager_secret_iam_member" "terraform_runtime_key_access" {
  secret_id = google_secret_manager_secret.reader_app_runtime_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.terraform.email}"
}

resource "google_secret_manager_secret_iam_member" "terraform_runtime_key_viewer" {
  secret_id = google_secret_manager_secret.reader_app_runtime_key.id
  role      = "roles/secretmanager.viewer"
  member    = "serviceAccount:${google_service_account.terraform.email}"
}

# --- App-side SM secrets the terraform CI SA needs to read ---
# These SM secrets are created out-of-band (gcloud) and consumed by the
# reader-app's terraform via google_secret_manager_secret_version data
# sources to wire Vercel env vars. Both roles needed: secretAccessor (read
# payload) + viewer (read metadata to resolve "latest"). Same pattern as
# the reader_app_runtime_key grants above. Add a name to this set when a
# new SM secret is wired into the app's terraform/env_vars.tf.
locals {
  app_tf_readable_secrets = toset([
    "SENTRY_DSN",
    "SENTRY_CI_AUTH_TOKEN",
    "SENTRY_ORG",
    "SENTRY_PROJECT",
    "MCP_AUTH_SECRET",
    # Stripe payments — sandbox for dev/preview, prod for production.
    "STRIPE_SANDBOX_PUBLISHABLE_KEY",
    "STRIPE_SANDBOX_SECRET_KEY",
    "STRIPE_PROD_PUBLISHABLE_KEY",
    "STRIPE_PROD_SECRET_KEY",
    "STRIPE_SANDBOX_WEBHOOK_SECRET",
    "STRIPE_PROD_WEBHOOK_SECRET",
  ])
}

resource "google_secret_manager_secret_iam_member" "terraform_app_secret_accessor" {
  for_each  = local.app_tf_readable_secrets
  secret_id = "projects/${var.project_id}/secrets/${each.key}"
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.terraform.email}"
}

resource "google_secret_manager_secret_iam_member" "terraform_app_secret_viewer" {
  for_each  = local.app_tf_readable_secrets
  secret_id = "projects/${var.project_id}/secrets/${each.key}"
  role      = "roles/secretmanager.viewer"
  member    = "serviceAccount:${google_service_account.terraform.email}"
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
