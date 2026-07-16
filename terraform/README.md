# n8n GCP VM Deployment

Self-hosted [n8n](https://n8n.io) on a single Google Cloud Platform Compute
Engine VM. Infrastructure is managed with Terraform. Three containers run via
docker-compose on one VM: **n8n**, **Postgres 16**, and **Caddy** (automatic
HTTPS via Let's Encrypt).

All secrets are stored in GCP Secret Manager. The VM startup-script fetches
them at boot, renders configuration files, and starts the containers — the VM
self-heals on reboot without operator intervention.

---

## Prerequisites

Before running `terraform apply`, ensure the following are in place.

### Tools

- **`gcloud` CLI installed.** [Install guide](https://cloud.google.com/sdk/docs/install)
- **Application Default Credentials configured:**
  ```bash
  gcloud auth application-default login
  ```
- **Terraform >= 1.5 installed.** [Install guide](https://developer.hashicorp.com/terraform/install)
- **GCP billing enabled** on the target project (`your-gcp-project`).

### Secret Manager secrets

The VM startup-script reads six secrets from GCP Secret Manager on every boot.
Create and populate them before the VM first starts.

```bash
# n8n encryption key — CRITICAL: do not rotate after first boot (see warning below)
gcloud secrets create n8n-encryption-key --project your-gcp-project
printf "$(openssl rand -base64 32)" | \
  gcloud secrets versions add n8n-encryption-key --data-file=- --project your-gcp-project

# Postgres root password
gcloud secrets create postgres-root-password --project your-gcp-project
printf "$(openssl rand -base64 32)" | \
  gcloud secrets versions add postgres-root-password --data-file=- --project your-gcp-project

# Postgres non-root password (also used by n8n)
gcloud secrets create postgres-non-root-password --project your-gcp-project
printf "$(openssl rand -base64 32)" | \
  gcloud secrets versions add postgres-non-root-password --data-file=- --project your-gcp-project

# Database name (non-sensitive, stored in Secret Manager for consistency)
gcloud secrets create n8n-db-name --project your-gcp-project
printf "n8n" | \
  gcloud secrets versions add n8n-db-name --data-file=- --project your-gcp-project

# Non-root database username
gcloud secrets create n8n-db-user --project your-gcp-project
printf "n8n" | \
  gcloud secrets versions add n8n-db-user --data-file=- --project your-gcp-project

# Root database username
gcloud secrets create n8n-db-root-user --project your-gcp-project
printf "postgres" | \
  gcloud secrets versions add n8n-db-root-user --data-file=- --project your-gcp-project
```

> **WARNING — n8n encryption key:** n8n encrypts all stored credentials (OAuth
> tokens, API keys, passwords) using `N8N_ENCRYPTION_KEY`. Do NOT add a new
> version to the `n8n-encryption-key` secret after n8n has started. Changing
> the key value makes all stored n8n credentials permanently unrecoverable —
> every credential must be re-entered manually.
>
> Enable Secret Manager version destroy protection on this secret immediately
> after creation:
> ```bash
> gcloud secrets update n8n-encryption-key \
>   --no-destroy-all \
>   --project your-gcp-project
> ```

---

## Step 1 — Provision infrastructure

```bash
cd terraform/infra
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars:
#   - Set project_id to your GCP project ID
#   - Review n8n_image_tag (default is a pinned stable release)
#   - SSH defaults to IAP (enable_iap_ssh = true); no public IP to maintain.
#     Set ssh_source_cidrs instead only if you want direct-IP SSH.
terraform init
terraform apply
```

After `apply` completes, note the outputs:

```bash
terraform output
```

| Output | Description |
|---|---|
| `external_ip` | The VM's reserved static IP address |
| `app_url` | `https://n8n.example.com` |
| `ssh_command` | Ready-to-paste `gcloud compute ssh` command (tunnels through IAP when `enable_iap_ssh = true`) |
| `startup_script_log_command` | SSH command to tail the startup-script log |

> **SSH access:** With `enable_iap_ssh = true` (default), SSH is reached through
> Google IAP — `gcloud compute ssh n8n-vm --zone <zone> --tunnel-through-iap` —
> which works no matter what your public IP is. Your identity needs
> `roles/iap.tunnelResourceAccessor` (project owners have it by default). The
> `ssh_command` output already includes the `--tunnel-through-iap` flag.

The VM boots immediately and the startup-script runs automatically. Monitor
its progress with:

```bash
terraform output -raw startup_script_log_command | bash
```

---

## Step 2 — Create DNS A record

The `example.com` DNS zone is not managed by Terraform. After `terraform
apply`, create an A record manually in your DNS provider:

```
A  n8n.example.com  →  <external_ip from Step 1 output>
```

Once the DNS record propagates and port 80 is reachable, Caddy automatically
obtains a Let's Encrypt certificate via HTTP-01 ACME challenge. No manual
certificate management is required.

Monitor startup progress:

```bash
terraform output -raw startup_script_log_command | bash
```

---

## Step 3 — Verify

Open `https://n8n.example.com` in a browser.

You should see the n8n login page. Allow **2–5 minutes** after DNS propagation
for Caddy to complete the ACME challenge and obtain the TLS certificate.

If the page does not load after 10 minutes:
1. Check the startup-script log (see command above) for secret fetch errors.
2. Verify the DNS A record is correctly set.
3. Confirm ports 80 and 443 are reachable (`curl -I http://n8n.example.com`).

---

## Lab connectivity (Tailscale)

The n8n VM reaches hosts on a private LAN (that the GCP VPC cannot route to
directly) over a **Tailscale** tunnel. This is useful when custom nodes need to
call services that live on a network the VM cannot otherwise reach.

Tailscale runs as a **standalone `ts` container** (image `tailscale/tailscale`,
host networking, `NET_ADMIN`/`NET_RAW`, `tailscaled --state=/var/lib/tailscale/...`).
It is intentionally **not** part of the n8n docker-compose stack. The
startup-script ensures it is running on every boot (section "7b"), and it is
created with `--restart=always`, so:

- **Reboots / Docker daemon restarts:** the tunnel comes back automatically, with
  no operator action. Node identity and prefs (e.g. `--accept-routes`) persist in
  the `/var/lib/tailscale` host bind-mount on the stateful disk.
- **Missing container:** the startup-script re-creates it on the next boot.

> **First-time auth (brand-new VM only).** A freshly provisioned VM has an empty
> `/var/lib/tailscale` and therefore no Tailscale identity. After the first boot,
> authenticate the node once:
> ```bash
> eval "$(terraform output -raw ssh_command)"
> sudo docker exec ts tailscale up --accept-routes
> # follow the printed URL to authorize, or use an auth key:
> # sudo docker exec ts tailscale up --accept-routes --authkey tskey-...
> ```
> `--accept-routes` is required so the VM installs subnet routes (or simply use
> the instrument host's own `100.x` tailnet IP, which needs no subnet routing).
> This is a one-time step; identity then persists across reboots and image
> upgrades. (A full `terraform destroy` + re-provision wipes the disk and thus
> requires re-auth.)

A custom node's API credential should point its **Base URL** at the target
host's **tailnet (`100.x`) address** — not its LAN IP — since only the tailnet
address is routable from the VM.

---

## Updating n8n

Upgrading n8n is a **deliberate action** — do not rely on uncontrolled image
pulls. n8n performs irreversible Postgres schema migrations on first boot of a
new major version. An uncontrolled pull on a routine VM reboot could silently
trigger a migration that cannot be rolled back.

**To upgrade n8n:**

1. Edit `terraform/infra/terraform.tfvars` and bump `n8n_image_tag` to the
   desired release tag (e.g. `"1.95.0"`).

2. Run `terraform apply` to push the updated startup-script metadata to the VM:
   ```bash
   cd terraform/infra
   terraform apply
   ```

3. Apply the change by either:

   **Option A — Reboot the VM** (re-runs the full startup-script):
   ```bash
   eval "$(terraform output -raw ssh_command)"
   sudo reboot
   ```

   **Option B — Restart only the n8n container** (faster, no full reboot):
   ```bash
   eval "$(terraform output -raw ssh_command)"

   # Pull the new n8n image
   sudo docker run --rm \
     -v /var/run/docker.sock:/var/run/docker.sock \
     -v /var/n8n:/var/n8n \
     -w /var/n8n \
     docker/compose:latest pull n8n

   # Recreate the n8n container with the new image
   sudo docker run --rm \
     -v /var/run/docker.sock:/var/run/docker.sock \
     -v /var/n8n:/var/n8n \
     -w /var/n8n \
     docker/compose:latest up -d
   ```

> **Note on rollback:** if an upgrade causes problems, revert `n8n_image_tag`
> in `terraform.tfvars`, run `terraform apply`, and restart n8n as above. This
> only works if the new version did not run irreversible migrations. Always
> export your workflows before upgrading:
> **Settings → Import/Export → Export all workflows**.

---

## Custom node extensions

The VM startup-script creates `/var/n8n/custom-extensions/` on the host and
bind-mounts it into the n8n container at `/home/node/.n8n/custom-extensions`.
`N8N_CUSTOM_EXTENSIONS` is set to that container-side path. n8n scans for
`package.json` files in subdirectories of that path.

**To deploy a custom node package to the VM:**

1. Build the package locally: `npm ci && npm run build`
2. Copy the `dist/` directory and `package.json` to the VM:
   ```
   /var/n8n/custom-extensions/<package-name>/dist/
   /var/n8n/custom-extensions/<package-name>/package.json
   ```
3. Restart n8n:
   ```bash
   sudo docker run --rm \
     -v /var/run/docker.sock:/var/run/docker.sock \
     -v /var/n8n:/var/n8n \
     -w /var/n8n \
     docker/compose:latest restart n8n
   ```

SSH/SCP to the VM require `--tunnel-through-iap` (the VM has no direct port 22
access from public IPs). Deploy each package to its own subdirectory under
`/var/n8n/custom-extensions/<package-name>/` so multiple packages coexist
without conflict.

---

## Teardown

> **Warning:** Destroying the VM deletes the boot disk and all Docker named
> volumes (`db_storage`, `n8n_storage`). All n8n workflows and credentials
> will be permanently lost. Export your workflows before teardown.

The static IP resource has `lifecycle { prevent_destroy = true }`, which
causes `terraform destroy` to fail with an error. To tear down fully:

1. Remove or comment out the `prevent_destroy = true` block from
   `terraform/infra/main.tf` (inside `resource "google_compute_address" "static_ip"`).

2. Run `terraform apply` to remove the lifecycle guard:
   ```bash
   cd terraform/infra
   terraform apply
   ```

3. Run `terraform destroy`:
   ```bash
   terraform destroy
   ```

Alternatively, destroy all resources except the static IP using `--target`,
then release the IP manually in the GCP console.

---

## Estimated monthly cost

All figures are estimates for `us-central1`. Actual costs depend on usage,
egress, and GCP pricing changes.

| Resource | Cost |
|---|---|
| e2-small VM (730 hrs/mo, running continuously) | ~$13/mo |
| e2-medium VM (730 hrs/mo, running continuously) | ~$26/mo |
| Static external IP (attached to running VM) | ~$0/mo (free when in use) |
| Static external IP (VM stopped / `TERMINATED`) | ~$7/mo |
| Egress (minimal — public image pulls, occasional SSH) | ~$0–2/mo |
| **Total (e2-small, running)** | **~$13–15/mo** |

Setting `vm_desired_status = "TERMINATED"` in `terraform.tfvars` and running
`terraform apply` stops the VM (pauses compute charges) while preserving the
boot disk, static IP, and Docker volumes. The static IP incurs ~$7/mo while
the VM is stopped. For extended downtime, running `terraform destroy` and
re-provisioning is more cost-effective.

---

## Remote backend migration

By default, Terraform state is stored locally in
`terraform/infra/terraform.tfstate`. For team use or to protect against local
state loss, migrate to a GCS backend.

**1. Add a `backend` block to `terraform/infra/versions.tf`:**

```hcl
terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }

  backend "gcs" {
    bucket = "your-terraform-state-bucket"
    prefix = "n8n/infra"
  }
}
```

**2. Migrate existing local state:**

```bash
cd terraform/infra
terraform init -migrate-state
```

Terraform prompts you to confirm the migration. After migration, the local
`terraform.tfstate` file is no longer used and can be deleted.

> The GCS bucket must exist before running `init -migrate-state`. Create it
> manually in the GCP Console or with a separate Terraform configuration.
> The operator's identity (ADC) needs `storage.objects.create` and
> `storage.objects.get` on the bucket.
