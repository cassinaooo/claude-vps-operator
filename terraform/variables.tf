variable "project_id" {
  description = "GCP project ID"
  type        = string
  # Replace with your project ID. Run `gcloud projects list` to see options.
  default = "your-gcp-project-id"
}

variable "region" {
  description = "GCP region"
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "GCP zone"
  type        = string
  default     = "us-central1-a"
}

variable "instance_name" {
  description = "VM instance name"
  type        = string
  default     = "claude-code-vps"
}

variable "machine_type" {
  description = "GCP machine type. n2-standard-4 (4 vCPU / 16 GB) — N2 (not E2) so nested virtualization works for Android emulation; headroom for concurrent workers + Docker stack."
  type        = string
  default     = "n2-standard-4"
}

variable "disk_size_gb" {
  description = "Boot disk size in GB. 80 GB — doubled from 40 for Android SDK/emulator images + Docker layer cache headroom."
  type        = number
  default     = 80
}

variable "ssh_user" {
  description = "SSH username on the VM. Should match your local username for ergonomics."
  type        = string
  default     = "claude"
}

variable "transfer_bucket_name" {
  description = "Optional custom GCS bucket name for worker file transfers (defaults to <project_id>-vps-transfer)."
  type        = string
  default     = ""
}

variable "vm_secrets" {
  description = "Secret Manager secret IDs (SCREAMING_SNAKE_CASE) the worker VM SA is granted narrow secretAccessor on."
  type        = set(string)
  default     = ["GH_TOKEN", "GITHUB_SSH_KEY"]
}

variable "enable_vertex_ai" {
  description = "Enable Vertex AI API and grant the worker VM SA roles/aiplatform.user."
  type        = bool
  default     = false
}

variable "ssh_pubkey_path" {
  description = "Path to the public SSH key to install on the VM"
  type        = string
  default     = "~/.ssh/claude_gcp.pub"
}

variable "iap_user" {
  description = "Google identity granted IAP tunnel access. Format: 'user:foo@bar.com' or 'group:eng@bar.com'."
  type        = string
  # Required — no default. Set in terraform.tfvars or via -var.
}
