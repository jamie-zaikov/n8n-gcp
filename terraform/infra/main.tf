provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

# ── GCP API Enables ───────────────────────────────────────────────────────────

resource "google_project_service" "compute" {
  project            = var.project_id
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "iam" {
  project            = var.project_id
  service            = "iam.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "secretmanager" {
  project            = var.project_id
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "iap" {
  count              = var.enable_iap_ssh ? 1 : 0
  project            = var.project_id
  service            = "iap.googleapis.com"
  disable_on_destroy = false
}

# ── Networking ────────────────────────────────────────────────────────────────

# Dedicated VPC — created when use_default_network is false (the default).
resource "google_compute_network" "vpc" {
  count                   = var.use_default_network ? 0 : 1
  name                    = "n8n-vpc"
  auto_create_subnetworks = false
  project                 = var.project_id
}

# When reusing the default network, reference it as a data source so that
# terraform destroy cannot delete it (NFR-10).
data "google_compute_network" "default" {
  count   = var.use_default_network ? 1 : 0
  name    = "default"
  project = var.project_id
}

locals {
  network_self_link = var.use_default_network ? data.google_compute_network.default[0].self_link : google_compute_network.vpc[0].self_link
}

resource "google_compute_subnetwork" "subnet" {
  count         = var.use_default_network ? 0 : 1
  name          = "n8n-subnet"
  ip_cidr_range = "10.10.0.0/24"
  region        = var.region
  network       = google_compute_network.vpc[0].self_link
  project       = var.project_id
}

# ── Static External IP ────────────────────────────────────────────────────────

resource "google_compute_address" "static_ip" {
  count   = var.enable_static_ip ? 1 : 0
  name    = "n8n-ip"
  region  = var.region
  project = var.project_id
  labels  = var.labels

  lifecycle {
    prevent_destroy = true
  }
}

locals {
  instance_nat_ip = var.enable_static_ip ? google_compute_address.static_ip[0].address : null
}

# ── Firewall Rules ────────────────────────────────────────────────────────────

# Allow HTTP (80) and HTTPS (443). Both required: port 80 for Let's Encrypt
# HTTP-01 ACME challenge, port 443 for end-user HTTPS via Caddy.
# Ports 5432 (Postgres) and 5678 (n8n direct) are intentionally NOT opened (NFR-14).
resource "google_compute_firewall" "allow_http_https" {
  name    = "n8n-allow-http-https"
  network = local.network_self_link
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["80", "443"]
  }

  source_ranges = var.app_source_cidrs
  target_tags   = ["n8n"]
}

# Optional direct SSH rule — only created when ssh_source_cidrs is non-empty (FR-8).
# Prefer IAP (below) over pinning a public IP that changes.
resource "google_compute_firewall" "allow_ssh" {
  count   = length(var.ssh_source_cidrs) > 0 ? 1 : 0
  name    = "n8n-allow-ssh"
  network = local.network_self_link
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = var.ssh_source_cidrs
  target_tags   = ["n8n"]
}

# IAP SSH rule — allows tcp:22 only from Google's IAP TCP-forwarding range.
# SSH via: gcloud compute ssh n8n-vm --zone <zone> --tunnel-through-iap
# This decouples SSH access from the operator's (changing) public IP. The
# operator's identity needs roles/iap.tunnelResourceAccessor (project owners
# already have it). 35.235.240.0/20 is the fixed published IAP source range.
resource "google_compute_firewall" "allow_iap_ssh" {
  count   = var.enable_iap_ssh ? 1 : 0
  name    = "n8n-allow-iap-ssh"
  network = local.network_self_link
  project = var.project_id

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["n8n"]
}

# ── Service Account ───────────────────────────────────────────────────────────

resource "google_service_account" "vm_sa" {
  account_id   = "n8n-vm-sa"
  display_name = "n8n VM Service Account"
  project      = var.project_id
}

# ── Secret Manager IAM ────────────────────────────────────────────────────────

# Project-wide accessor — used when no specific secret IDs are provided.
# For production, prefer per-secret bindings via var.secret_ids.
resource "google_project_iam_member" "vm_sa_secret_accessor" {
  count   = length(var.secret_ids) == 0 ? 1 : 0
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = "serviceAccount:${google_service_account.vm_sa.email}"
}

# Per-secret bindings — used when var.secret_ids is non-empty (preferred for production).
resource "google_secret_manager_secret_iam_member" "vm_sa_secret_reader" {
  for_each  = toset(var.secret_ids)
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.vm_sa.email}"
}

# ── Logging IAM ───────────────────────────────────────────────────────────────

# Required for google-logging-enabled = "true" to actually ship startup-script
# and container logs to Cloud Logging (NFR-13). Without logWriter the logging
# agent fails with PermissionDenied on logging.logEntries.create.
resource "google_project_iam_member" "vm_sa_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.vm_sa.email}"
}

# ── Compute Instance ──────────────────────────────────────────────────────────

resource "google_compute_instance" "vm" {
  name           = "n8n-vm"
  machine_type   = var.machine_type
  zone           = var.zone
  project        = var.project_id
  desired_status = var.vm_desired_status

  tags   = ["n8n"]
  labels = var.labels

  boot_disk {
    initialize_params {
      image  = var.boot_image
      labels = var.labels
    }
  }

  # By default nic0 attaches to this module's own VPC/subnet. To attach the VM to
  # a pre-existing (e.g. shared) VPC — possibly in another project — set the
  # network_override_* variables in a private, gitignored tfvars file. When those
  # are unset the standalone-deployment behaviour is unchanged. Changing an
  # already-created VM's network/subnetwork is a replacement operation, so the
  # override exists to make config match a VM whose NIC was placed out-of-band.
  network_interface {
    network            = coalesce(var.network_override_self_link, local.network_self_link)
    subnetwork         = var.network_override_self_link != null ? var.subnetwork_override_self_link : (var.use_default_network ? null : google_compute_subnetwork.subnet[0].self_link)
    subnetwork_project = var.subnetwork_override_project
    network_ip         = var.network_override_ip

    access_config {
      nat_ip = local.instance_nat_ip
    }
  }

  service_account {
    email  = google_service_account.vm_sa.email
    scopes = ["cloud-platform"]
  }

  # google-logging-enabled: startup-script output and container logs forwarded
  # to Cloud Logging (NFR-13). ssh-keys is intentionally absent (NFR-9).
  metadata = {
    google-logging-enabled = "true"
    startup-script         = <<-SCRIPT
#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${var.project_id}"
N8N_HOSTNAME="${var.n8n_hostname}"
N8N_IMAGE_TAG="${var.n8n_image_tag}"
WORKDIR="/var/n8n"
SECRETSDIR="$${WORKDIR}/secrets"

echo "[startup] Starting n8n setup -- $(date)"

# ── 1. Create working directories ─────────────────────────────────────────────
mkdir -p "$${WORKDIR}" "$${SECRETSDIR}"
# mode 0700: non-root VM processes cannot list or traverse the secrets
# directory, even though two files inside it are set to 0644 for the n8n
# container (Fix 1).
chmod 0700 "$${SECRETSDIR}"
# Shared custom-extensions directory for n8n custom nodes (NFR-4).
# Custom node packages are deployed here as subdirectories.
# n8n scans this directory for package.json files when N8N_CUSTOM_EXTENSIONS
# is set to the container-side mount path.
mkdir -p "$${WORKDIR}/custom-extensions"

# ── 2. Fetch secrets from Secret Manager ──────────────────────────────────────
# All secret files are initially written 0600. The two files that are
# bind-mounted into the n8n container (uid 1000 / node) are then set to 0644
# so the container process can read them. The 0700 directory above prevents
# non-root host processes from reaching the directory (NFR-11).
# Container-Optimized OS does NOT ship the gcloud CLI. Run it from the
# google/cloud-sdk container instead; gcloud inside a GCE VM authenticates
# automatically via the metadata server using the VM's service account.
echo "[startup] Pulling cloud-sdk image for Secret Manager access..."
docker pull --quiet google/cloud-sdk:slim

fetch_secret() {
  local name="$1"
  local dest="$2"
  echo "[startup] Fetching secret: $${name}"
  docker run --rm --network host google/cloud-sdk:slim \
    gcloud secrets versions access latest \
      --secret="$${name}" \
      --project="$${PROJECT_ID}" \
      --quiet > "$${dest}"
  chmod 0600 "$${dest}"
}

fetch_secret "n8n-encryption-key"         "$${SECRETSDIR}/n8n_encryption_key"
fetch_secret "postgres-root-password"     "$${SECRETSDIR}/postgres_root_password"
fetch_secret "postgres-non-root-password" "$${SECRETSDIR}/postgres_non_root_password"
fetch_secret "n8n-db-name"                "$${SECRETSDIR}/n8n_db_name"
fetch_secret "n8n-db-user"                "$${SECRETSDIR}/n8n_db_user"
fetch_secret "n8n-db-root-user"           "$${SECRETSDIR}/n8n_db_root_user"

# Fix 1: n8n container runs as uid 1000 (node). A root-owned 0600 file returns
# EACCES to uid 1000; n8n cannot open N8N_ENCRYPTION_KEY_FILE or
# DB_POSTGRESDB_PASSWORD_FILE and the container refuses to start.
# These two bind-mounted files are set to 0644; the 0700 directory is the
# access control boundary for host processes.
chmod 0644 "$${SECRETSDIR}/n8n_encryption_key"
chmod 0644 "$${SECRETSDIR}/postgres_non_root_password"

echo "[startup] All secrets fetched."

# ── 3. Read secrets into shell variables ──────────────────────────────────────
PG_ROOT_PASS="$(cat $${SECRETSDIR}/postgres_root_password)"
PG_NONROOT_PASS="$(cat $${SECRETSDIR}/postgres_non_root_password)"
PG_DB="$(cat $${SECRETSDIR}/n8n_db_name)"
PG_USER="$(cat $${SECRETSDIR}/n8n_db_user)"
PG_ROOT_USER="$(cat $${SECRETSDIR}/n8n_db_root_user)"

# ── 4. Write postgres env-file (mode 0600) ────────────────────────────────────
# postgres:16 has no *_FILE support for POSTGRES_PASSWORD; env-file is the
# secure alternative. Read by Docker Compose engine (root) only.
cat > "$${WORKDIR}/postgres.env" <<EOF
POSTGRES_USER=$${PG_ROOT_USER}
POSTGRES_PASSWORD=$${PG_ROOT_PASS}
POSTGRES_DB=$${PG_DB}
POSTGRES_NON_ROOT_USER=$${PG_USER}
POSTGRES_NON_ROOT_PASSWORD=$${PG_NONROOT_PASS}
EOF
chmod 0600 "$${WORKDIR}/postgres.env"

# ── 5. Write n8n env-file (mode 0600) ─────────────────────────────────────────
# Sensitive values (encryption key, DB password) are NOT here. They are
# consumed via N8N_ENCRYPTION_KEY_FILE / DB_POSTGRESDB_PASSWORD_FILE from
# bind-mounted secret files — they never appear as plaintext in any file on
# disk (NFR-3, NFR-11).
cat > "$${WORKDIR}/n8n.env" <<EOF
DB_TYPE=postgresdb
DB_POSTGRESDB_HOST=postgres
DB_POSTGRESDB_PORT=5432
DB_POSTGRESDB_DATABASE=$${PG_DB}
DB_POSTGRESDB_USER=$${PG_USER}
N8N_HOST=$${N8N_HOSTNAME}
N8N_PROTOCOL=https
WEBHOOK_URL=https://$${N8N_HOSTNAME}
N8N_ENCRYPTION_KEY_FILE=/run/secrets/n8n_encryption_key
DB_POSTGRESDB_PASSWORD_FILE=/run/secrets/postgres_non_root_password
N8N_CUSTOM_EXTENSIONS=/home/node/.n8n/custom-extensions
EOF
chmod 0600 "$${WORKDIR}/n8n.env"

# ── 6. Render init-data.sh ────────────────────────────────────────────────────
# NOTE on escaping: this heredoc is inside a Terraform template string.
# Terraform processes ALL $${...} as escape sequences that produce $${...} in
# the rendered script. The shell's <<'INITEOF' single-quote quoting does NOT
# prevent Terraform interpolation — only $${...} does.
# At runtime, bash sees <<'INITEOF' and writes the content verbatim (including
# literal $${POSTGRES_NON_ROOT_USER}) into init-data.sh. The postgres container
# then expands those variables from its own environment.
#
# Fix 2: GRANT CREATE ON SCHEMA public is required for Postgres 15+ (postgres:16).
# Without it the non-root n8n user cannot CREATE TABLE in the public schema
# and n8n first-boot migrations fail with a permission-denied error.
cat > "$${WORKDIR}/init-data.sh" <<'INITEOF'
#!/bin/bash
set -e

if [ -n "$${POSTGRES_NON_ROOT_USER:-}" ] && [ -n "$${POSTGRES_NON_ROOT_PASSWORD:-}" ]; then
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER $${POSTGRES_NON_ROOT_USER} WITH PASSWORD '$${POSTGRES_NON_ROOT_PASSWORD}';
    GRANT ALL PRIVILEGES ON DATABASE $${POSTGRES_DB} TO $${POSTGRES_NON_ROOT_USER};
    GRANT CREATE ON SCHEMA public TO $${POSTGRES_NON_ROOT_USER};
EOSQL
else
  echo "SETUP INFO: No environment variables given!"
fi
INITEOF
chmod 0755 "$${WORKDIR}/init-data.sh"

# ── 7. Render docker-compose.yml ──────────────────────────────────────────────
# Fix 3: n8n image is pinned to N8N_IMAGE_TAG (from var.n8n_image_tag).
# Upgrading n8n: bump n8n_image_tag in terraform.tfvars, terraform apply,
# then reboot the VM or restart Compose. Uncontrolled pulls can trigger
# irreversible Postgres schema migrations.
cat > "$${WORKDIR}/docker-compose.yml" <<EOF
version: '3.8'

volumes:
  db_storage:
  n8n_storage:
  caddy_data:
  caddy_config:

services:
  postgres:
    image: postgres:16
    restart: always
    env_file:
      - /var/n8n/postgres.env
    volumes:
      - db_storage:/var/lib/postgresql/data
      - /var/n8n/init-data.sh:/docker-entrypoint-initdb.d/init-data.sh
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h localhost -U $${PG_ROOT_USER} -d $${PG_DB}"]
      interval: 5s
      timeout: 5s
      retries: 10

  n8n:
    image: docker.n8n.io/n8nio/n8n:$${N8N_IMAGE_TAG}
    restart: always
    env_file:
      - /var/n8n/n8n.env
    volumes:
      - n8n_storage:/home/node/.n8n
      - $${SECRETSDIR}/n8n_encryption_key:/run/secrets/n8n_encryption_key:ro
      - $${SECRETSDIR}/postgres_non_root_password:/run/secrets/postgres_non_root_password:ro
      - $${WORKDIR}/custom-extensions:/home/node/.n8n/custom-extensions:ro
    # Short-form depends_on: docker/compose v1 (the only Compose runner
    # available on COS) does not support the long-form condition syntax.
    # Postgres keeps its healthcheck; n8n relies on restart:always + its own
    # DB-connection retry to handle the brief startup race.
    depends_on:
      - postgres

  caddy:
    image: caddy:2-alpine
    restart: always
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - caddy_data:/data
      - caddy_config:/config
    command: caddy reverse-proxy --from $${N8N_HOSTNAME} --to n8n:5678
EOF
chmod 0644 "$${WORKDIR}/docker-compose.yml"

echo "[startup] Configuration files written."

# ── 7b. Tailscale: ensure the tunnel container is up ──────────────────────────
# Tailscale runs as a STANDALONE container (not part of the n8n compose stack)
# so the n8n VPC can reach hosts on a private LAN over the tailnet (e.g. a
# host's 100.x address). Node identity + prefs (accept-routes) persist
# in the host bind-mount /var/lib/tailscale, so a restart reconnects WITHOUT
# re-auth. restart=always handles plain reboots; this idempotent re-create makes
# it self-heal if the container is ever missing. Brought up before the n8n stack
# so the tunnel is ready when n8n starts.
# NOTE: a brand-new VM with an EMPTY /var/lib/tailscale has no identity and needs
# a one-time `tailscale up --authkey <key>` (see terraform/README.md); the disk's
# stateful partition preserves identity across reboots and image upgrades.
echo "[startup] Ensuring Tailscale (ts) container is up..."
if ! docker ps --format '{{.Names}}' | grep -qx ts; then
  docker rm -f ts 2>/dev/null || true
  docker run -d --name ts \
    --restart=always \
    --network=host \
    --cap-add=NET_ADMIN \
    --cap-add=NET_RAW \
    -v /var/lib/tailscale:/var/lib/tailscale \
    -v /dev/net/tun:/dev/net/tun \
    tailscale/tailscale \
    tailscaled --state=/var/lib/tailscale/tailscaled.state
  echo "[startup] Tailscale container (re)started."
else
  echo "[startup] Tailscale container already running."
fi

# ── 8. Pull images and start Compose ──────────────────────────────────────────
# COS does not persistently ship the docker compose CLI plugin.
# docker run --rm docker/compose:latest is the portable COS-compatible pattern.
echo "[startup] Pulling container images..."
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$${WORKDIR}:$${WORKDIR}" \
  -w "$${WORKDIR}" \
  docker/compose:latest pull --quiet

echo "[startup] Starting containers..."
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$${WORKDIR}:$${WORKDIR}" \
  -w "$${WORKDIR}" \
  docker/compose:latest up -d

echo "[startup] n8n stack started -- $(date)"
SCRIPT
  }

  depends_on = [
    google_project_service.compute,
    google_project_service.iam,
    google_project_service.secretmanager,
  ]
}
