# n8n on GCP

Deploys self-hosted [n8n](https://n8n.io) to Google Cloud on a single
Container-Optimized OS (COS) Compute Engine VM running a docker-compose stack —
**n8n + Postgres 16 + Caddy** (automatic HTTPS via Let's Encrypt) — delivered
through the instance startup-script. All secrets are sourced from GCP Secret
Manager at boot, so the VM self-heals on reboot without operator intervention.

- **Terraform module:** `terraform/infra/`
- **Full deploy guide:** [`terraform/README.md`](terraform/README.md)
- **Target (example):** project `your-gcp-project`, region `us-central1`, zone `us-central1-a`, hostname `n8n.example.com`

Copy `terraform/infra/terraform.tfvars.example` to `terraform.tfvars`, fill in
your own `project_id` and `n8n_hostname`, and keep any environment-specific
identifiers (shared-VPC self-links, internal IPs) in that **gitignored** file —
never in version control.

---

## Layout

```
terraform/
  README.md            Full step-by-step deploy, upgrade, and teardown guide
  infra/
    main.tf            VM, VPC/subnet, firewall, service account, IAM, startup-script
    variables.tf       Inputs (project, region, machine type, CIDRs, labels, ...)
    outputs.tf         external_ip, app_url, ssh_command, ...
    versions.tf        Provider + Terraform version constraints
    terraform.tfvars.example
.github/workflows/
  ci.yml               gitleaks secret scan · terraform fmt/validate · tfsec
```

## Quick start

```bash
cd terraform/infra
cp terraform.tfvars.example terraform.tfvars   # then edit project_id, n8n_hostname
terraform init
terraform apply
```

See [`terraform/README.md`](terraform/README.md) for prerequisites (Secret
Manager setup, DNS), SSH-over-IAP access, deliberate n8n upgrades, custom node
extensions, cost estimates, and remote-state migration.

---

## Security notes

- **No secrets in this repo.** All sensitive values live in GCP Secret Manager;
  the VM fetches them at boot into mode-0600 files. `terraform.tfvars`,
  `*.tfstate`, and `*.auto.tfvars` are gitignored.
- **SSH via IAP by default** (`enable_iap_ssh = true`) — no public port 22.
- The app is exposed to `0.0.0.0/0` on 80/443 by default; restrict
  `app_source_cidrs` for non-public deployments.
- CI runs gitleaks (full history) and tfsec on every push and PR.
