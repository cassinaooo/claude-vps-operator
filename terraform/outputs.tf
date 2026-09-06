output "ssh_config_snippet" {
  description = "Paste this into ~/.ssh/config on your WSL box for `ssh claude-vps` to work. Routes through Google IAP — no public IP exposure."
  value = <<-EOT

    Host claude-vps
      HostName ${var.instance_name}
      User ${var.ssh_user}
      IdentityFile ${replace(var.ssh_pubkey_path, ".pub", "")}
      ProxyCommand gcloud compute start-iap-tunnel %h %p --listen-on-stdin --project=${var.project_id} --zone=${var.zone}
      ServerAliveInterval 60
      ServerAliveCountMax 10

  EOT
}

output "gcloud_stop_command" {
  description = "Stop the VM to avoid billing when idle."
  value       = "gcloud compute instances stop ${var.instance_name} --zone=${var.zone} --project=${var.project_id}"
}

output "backup_bucket" {
  description = "GCS bucket for VM state backups. Run scripts/backup-vm-state.sh to snapshot; startup.sh restores automatically on fresh VMs."
  value       = "gs://${google_storage_bucket.backups.name}"
}

output "transfer_bucket" {
  description = "GCS bucket workers use to stage files. Generate signed URLs with: gcloud storage sign-url gs://<bucket>/<object> --duration=1h --region=us-central1"
  value       = "gs://${google_storage_bucket.transfer_area.name}"
}

output "book_page_images_bucket" {
  description = "Public GCS bucket for per-page PDF renders. Objects are world-readable at https://storage.googleapis.com/<bucket>/<object> — never put anything sensitive here."
  value       = "gs://${google_storage_bucket.book_page_images.name}"
}

output "gcloud_start_command" {
  description = "Start the VM."
  value       = "gcloud compute instances start ${var.instance_name} --zone=${var.zone} --project=${var.project_id}"
}
