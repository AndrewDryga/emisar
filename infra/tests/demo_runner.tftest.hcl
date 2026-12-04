mock_provider "google" {
  override_during = plan

  mock_resource "google_compute_network" {
    defaults = { id = "projects/review-fixture/global/networks/emisar-demo" }
  }

  mock_resource "google_compute_subnetwork" {
    defaults = { id = "projects/review-fixture/regions/us-west1/subnetworks/emisar-demo" }
  }

  mock_resource "google_service_account" {
    defaults = { email = "emisar-demo-runner@review-fixture.iam.gserviceaccount.com" }
  }

  mock_resource "google_secret_manager_secret" {
    defaults = { id = "projects/review-fixture/secrets/emisar-demo-runner-enrollment" }
  }

  mock_resource "google_secret_manager_secret_version" {
    defaults = { name = "projects/review-fixture/secrets/emisar-demo-runner-enrollment/versions/17" }
  }
}

variables {
  project_id     = "review-fixture"
  region         = "us-west1"
  zone           = "us-west1-b"
  portal_domain  = "review.invalid"
  enrollment_key = "emkey-enroll-fictional-credential-for-offline-test"
}

run "reviewer_isolation" {
  command = plan
  module { source = "./modules/demo-runner" }

  assert {
    condition = (
      !google_compute_network.demo.auto_create_subnetworks &&
      google_compute_subnetwork.demo.network == google_compute_network.demo.id &&
      google_compute_subnetwork.demo.ip_cidr_range == "10.253.254.0/28" &&
      google_compute_subnetwork.demo.ipv6_access_type == "EXTERNAL" &&
      length(google_compute_instance.demo.network_interface) == 1 &&
      google_compute_instance.demo.network_interface[0].subnetwork == google_compute_subnetwork.demo.id &&
      google_compute_instance.demo.network_interface[0].stack_type == "IPV4_IPV6" &&
      length(google_compute_instance.demo.network_interface[0].access_config) == 0 &&
      one(google_compute_instance.demo.network_interface[0].ipv6_access_config).network_tier == "PREMIUM"
    )
    error_message = "The demo needs one private IPv4 and external IPv6 interface on its own custom subnet."
  }

  assert {
    condition = (
      google_compute_firewall.deny_ipv6_ingress.network == google_compute_network.demo.id &&
      google_compute_firewall.deny_ipv6_ingress.direction == "INGRESS" &&
      google_compute_firewall.deny_ipv6_ingress.priority == 0 &&
      google_compute_firewall.deny_ipv6_ingress.source_ranges == toset(["::/0"]) &&
      one(google_compute_firewall.deny_ipv6_ingress.deny).protocol == "all" &&
      length(coalesce(google_compute_firewall.deny_ipv6_ingress.target_tags, toset([]))) == 0 &&
      length(coalesce(google_compute_firewall.deny_ipv6_ingress.target_service_accounts, toset([]))) == 0
    )
    error_message = "The demo firewall must deny every inbound IPv6 protocol across the whole network."
  }

  assert {
    condition = (
      one(google_compute_instance.demo.service_account).email == google_service_account.demo.email &&
      google_secret_manager_secret_iam_member.demo.member == "serviceAccount:${google_service_account.demo.email}" &&
      google_secret_manager_secret_iam_member.demo.role == "roles/secretmanager.secretAccessor" &&
      google_secret_manager_secret_iam_member.demo.secret_id == google_secret_manager_secret.enrollment.id &&
      output.service_account_email == google_service_account.demo.email &&
      output.enrollment_secret_id == google_secret_manager_secret.enrollment.secret_id &&
      google_compute_instance.demo.metadata["emisar-enrollment-secret"] == "projects/review-fixture/secrets/emisar-demo-runner-enrollment/versions/17" &&
      !strcontains(jsonencode(google_compute_instance.demo.metadata), var.enrollment_key) &&
      !strcontains(google_compute_instance.demo.metadata_startup_script, var.enrollment_key) &&
      google_secret_manager_secret_version.enrollment.secret_data == null
    )
    error_message = "The host must receive only its dedicated identity and exact enrollment secret reference."
  }

  assert {
    condition = (
      yamldecode(google_compute_instance.demo.metadata["emisar-runner-config"]).runner.id == "demo-runner" &&
      yamldecode(google_compute_instance.demo.metadata["emisar-runner-config"]).cloud.url == "wss://review.invalid" &&
      yamldecode(google_compute_instance.demo.metadata["emisar-runner-config"]).paths.packs == ["/usr/local/lib/emisar-demo/current/packs"] &&
      yamldecode(google_compute_instance.demo.metadata["emisar-runner-config"]).admission == {
        allow = ["linux.memory", "linux.disk_usage"], max_risk = "low"
      }
    )
    error_message = "The host must load the installed pack and admit exactly the two low-risk reviewer actions."
  }

  assert {
    condition = endswith(google_compute_instance.demo.metadata_startup_script, sha256(jsonencode([
      google_compute_instance.demo.metadata["emisar-runner-config"],
      "projects/review-fixture/secrets/emisar-demo-runner-enrollment/versions/17"
    ])))
    error_message = "A new admission configuration or credential version must change the provider's instance replacement trigger."
  }
}

run "rotated_enrollment" {
  command = plan
  module { source = "./modules/demo-runner" }

  variables {
    enrollment_key = "emkey-enroll-replacement-credential-for-offline-test"
  }

  override_resource {
    target          = google_secret_manager_secret_version.enrollment
    override_during = plan
    values          = { name = "projects/review-fixture/secrets/emisar-demo-runner-enrollment/versions/18" }
  }

  assert {
    condition = (
      tonumber(google_secret_manager_secret_version.enrollment.secret_data_wo_version) == parseint(substr(sha256(var.enrollment_key), 0, 13), 16) &&
      google_compute_instance.demo.metadata["emisar-enrollment-secret"] == "projects/review-fixture/secrets/emisar-demo-runner-enrollment/versions/18" &&
      endswith(google_compute_instance.demo.metadata_startup_script, sha256(jsonencode([
        google_compute_instance.demo.metadata["emisar-runner-config"],
        "projects/review-fixture/secrets/emisar-demo-runner-enrollment/versions/18"
      ])))
    )
    error_message = "Replacing the workspace key must rotate its write-only secret and deploy a host pinned to the new version."
  }
}
