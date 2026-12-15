terraform {
  required_version = ">= 1.11"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }
}

variable "project_id" {
  type = string
}

variable "region" {
  type = string
}

variable "zone" {
  type = string
}

variable "portal_domain" {
  type = string
}

variable "enrollment_key" {
  type      = string
  sensitive = true
}

locals {
  runner_config = yamlencode({
    schema_version = 1
    runner         = { id = "demo-runner", group = "demo", labels = { environment = "demo" } }
    cloud = {
      url                = "wss://${var.portal_domain}"
      enrollment_key_env = "EMISAR_ENROLLMENT_KEY"
      token_path         = "/var/lib/emisar-demo/token"
    }
    paths     = { data_dir = "/var/lib/emisar-demo", packs = ["/usr/local/lib/emisar-demo/current/packs"] }
    admission = { allow = ["linux.memory", "linux.disk_usage"], max_risk = "low" }
    events    = { jsonl_path = "/var/lib/emisar-demo/events.jsonl" }
  })
  bootstrap_generation = sha256(jsonencode([local.runner_config, google_secret_manager_secret_version.enrollment.name]))
}

resource "google_compute_network" "demo" {
  project                 = var.project_id
  name                    = "emisar-demo"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "demo" {
  project                  = var.project_id
  name                     = "emisar-demo"
  region                   = var.region
  network                  = google_compute_network.demo.id
  ip_cidr_range            = "10.253.254.0/28"
  stack_type               = "IPV4_IPV6"
  ipv6_access_type         = "EXTERNAL"
  private_ip_google_access = true
}

# The public IPv6 address supports outbound connections only. Keep the deny
# ahead of ordinary network rules and install it before attaching the VM.
resource "google_compute_firewall" "deny_ipv6_ingress" {
  project       = var.project_id
  name          = "emisar-demo-deny-ipv6-ingress"
  network       = google_compute_network.demo.id
  direction     = "INGRESS"
  priority      = 0
  source_ranges = ["::/0"]

  deny {
    protocol = "all"
  }
}

resource "google_service_account" "demo" {
  project      = var.project_id
  account_id   = "emisar-demo-runner"
  display_name = "Emisar Demo Runner"
}

resource "google_secret_manager_secret" "enrollment" {
  project             = var.project_id
  secret_id           = "emisar-demo-runner-enrollment"
  deletion_protection = false
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "enrollment" {
  secret                 = google_secret_manager_secret.enrollment.id
  secret_data_wo         = var.enrollment_key
  secret_data_wo_version = nonsensitive(parseint(substr(sha256(var.enrollment_key), 0, 13), 16))
}

resource "google_secret_manager_secret_iam_member" "demo" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.enrollment.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.demo.email}"
}

# Detection consumes the configured identity and secret rather than maintaining
# a second naming convention or exempting all reads by the demo identity.
output "service_account_email" {
  description = "Configured demo identity for enrollment access detection."
  value       = google_service_account.demo.email
}

output "enrollment_secret_id" {
  description = "Dedicated enrollment secret ID for access detection."
  value       = google_secret_manager_secret.enrollment.secret_id
}

resource "google_compute_instance" "demo" {
  project                   = var.project_id
  name                      = "emisar-demo-runner"
  zone                      = var.zone
  machine_type              = "e2-micro"
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = 10
      type  = "pd-standard"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.demo.id
    stack_type = "IPV4_IPV6"
    ipv6_access_config {
      network_tier = "PREMIUM"
    }
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  service_account {
    email  = google_service_account.demo.email
    scopes = ["cloud-platform"]
  }

  metadata = {
    block-project-ssh-keys   = "true"
    enable-oslogin           = "TRUE"
    serial-port-enable       = "false"
    emisar-enrollment-secret = google_secret_manager_secret_version.enrollment.name
    emisar-runner-config     = local.runner_config
  }

  # The provider recreates the disposable host when the script, admission
  # policy, or pinned credential version changes. Regular reboots reuse its token.
  metadata_startup_script = "${file("${path.module}/startup.sh")}\n# Demo configuration generation ${local.bootstrap_generation}"

  depends_on = [google_compute_firewall.deny_ipv6_ingress, google_secret_manager_secret_iam_member.demo]
}
