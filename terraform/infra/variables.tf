variable "project_id" {
  type        = string
  description = "GCP project ID. No default — terraform plan fails immediately if not provided."
}

variable "region" {
  type        = string
  default     = "us-central1"
  description = "GCP region for all resources."
}

variable "zone" {
  type        = string
  default     = "us-central1-a"
  description = "GCP zone for the Compute Engine VM."
}

variable "machine_type" {
  type        = string
  default     = "e2-small"
  description = "Compute Engine machine type. e2-small is the baseline. Upgrade to e2-medium if you observe memory pressure from running n8n and Postgres concurrently under sustained load."
}

variable "boot_image" {
  type        = string
  default     = "cos-cloud/cos-stable"
  description = "Boot disk image family for the VM. Defaults to Container-Optimized OS, which ships with Docker Engine preinstalled."
}

variable "use_default_network" {
  type        = bool
  default     = false
  description = "When true, reuse the project's default VPC network instead of creating a dedicated one. The default VPC is referenced as a data source and cannot be destroyed by terraform destroy."
}

variable "enable_static_ip" {
  type        = bool
  default     = true
  description = "When true, reserve a static external IP address for the VM with prevent_destroy lifecycle protection. Recommended when DNS is pointed at this IP. When false, an ephemeral IP is used."
}

# ── VM network override (private/shared-VPC attachment) ─────────────────────────
# Optional. Leave all null (the default) for the standalone deployment, where the
# VM attaches to this module's own VPC/subnet. To attach the VM to a pre-existing
# VPC — including a shared VPC in another project — set these in a private,
# gitignored tfvars file so no environment-specific network identifiers land in
# version control.
variable "network_override_self_link" {
  type        = string
  default     = null
  description = "Full self-link of an existing VPC network to attach the VM's nic0 to, overriding this module's own VPC. When null, the module's VPC is used."
}

variable "subnetwork_override_self_link" {
  type        = string
  default     = null
  description = "Full self-link of the subnetwork for the VM's nic0. Required when network_override_self_link is set."
}

variable "subnetwork_override_project" {
  type        = string
  default     = null
  description = "Project ID that owns the override subnetwork (the shared-VPC host/spoke project). Null when the subnetwork lives in this deployment's own project."
}

variable "network_override_ip" {
  type        = string
  default     = null
  description = "Static internal IP to assign the VM's nic0 when using the network override. Null lets GCP assign one."
}

variable "app_source_cidrs" {
  type        = list(string)
  default     = ["0.0.0.0/0"]
  description = "Source CIDR ranges allowed to reach ports 80 and 443 (HTTP/HTTPS). Default is open to the public internet — restrict for non-public deployments."
}

variable "ssh_source_cidrs" {
  type        = list(string)
  default     = []
  description = "Source CIDR ranges allowed to reach port 22 (SSH) directly. Default is empty — no direct SSH firewall rule is created. Prefer enable_iap_ssh over pinning a public IP that changes."
}

variable "enable_iap_ssh" {
  type        = bool
  default     = true
  description = "When true, enable the IAP API and a firewall rule allowing SSH (tcp:22) from Google's IAP TCP-forwarding range (35.235.240.0/20). SSH via `gcloud compute ssh <vm> --tunnel-through-iap`, which works regardless of the operator's public IP. The operator's identity needs roles/iap.tunnelResourceAccessor (project owners already have it)."
}

variable "secret_ids" {
  type        = list(string)
  default     = []
  description = "When non-empty, grants the VM service account secretAccessor on only these specific secret resource IDs (e.g. 'projects/my-project/secrets/my-secret'). When empty, a project-wide secretAccessor IAM binding is used instead. Use per-secret bindings in production to follow the principle of least privilege."
}

variable "labels" {
  type        = map(string)
  default     = {}
  description = "GCP resource labels for cost tracking and Cloud Monitoring filtering. Applied to every resource in this config that supports labels: the VM, its boot disk, and the static IP. (Networks, subnets, firewall rules, service accounts, and IAM bindings have no labels field in GCP and cannot be labeled.)"
}

variable "vm_desired_status" {
  type        = string
  default     = "RUNNING"
  description = "Desired power state of the VM. Set to TERMINATED to stop the VM without destroying it (pauses compute charges while preserving the boot disk, static IP, and Docker volumes). Must be RUNNING or TERMINATED."

  validation {
    condition     = contains(["RUNNING", "TERMINATED"], var.vm_desired_status)
    error_message = "vm_desired_status must be RUNNING or TERMINATED."
  }
}

variable "n8n_hostname" {
  type        = string
  default     = "n8n.example.com"
  description = "Public hostname for the n8n instance. Used in the Caddy reverse-proxy command, N8N_HOST, and WEBHOOK_URL environment variables. Change only for alternate environments."
}

variable "n8n_image_tag" {
  type        = string
  default     = "1.91.3"
  description = "n8n container image tag. Pin to a specific stable release — do not use 'latest'. Upgrading n8n is a deliberate action: bump this value in terraform.tfvars, run terraform apply, then reboot the VM or restart Compose manually. Uncontrolled version changes on reboot can trigger irreversible Postgres schema migrations."
}
