locals {
  _external_ip = var.enable_static_ip ? google_compute_address.static_ip[0].address : google_compute_instance.vm.network_interface[0].access_config[0].nat_ip
  # When IAP SSH is enabled, the ready-to-paste commands tunnel through IAP so
  # they work regardless of the operator's public IP.
  _iap_flag = var.enable_iap_ssh ? " --tunnel-through-iap" : ""
  _ssh_base = "gcloud compute ssh n8n-vm --zone ${var.zone} --project ${var.project_id}${local._iap_flag}"
}

output "external_ip" {
  description = "The VM's external IP address (static or ephemeral)."
  value       = local._external_ip
}

output "ssh_command" {
  description = "Ready-to-paste gcloud compute ssh command (tunnels through IAP when enable_iap_ssh is true)."
  value       = local._ssh_base
}

output "app_url" {
  description = "HTTPS URL of the n8n application."
  value       = "https://${var.n8n_hostname}"
}

output "startup_script_log_command" {
  description = "SSH command to tail the startup-script journal log on the VM. Use this after terraform apply to monitor secret fetching and container startup."
  value       = "${local._ssh_base} -- sudo journalctl -u google-startup-scripts.service -f"
}
