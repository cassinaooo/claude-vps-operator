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

output "gcloud_start_command" {
  description = "Start the VM."
  value       = "gcloud compute instances start ${var.instance_name} --zone=${var.zone} --project=${var.project_id}"
}
