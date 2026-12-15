# Secret Manager access by a principal we did not expect.
#
# `google_logging_project_sink.security_evidence` collects every
# AccessSecretVersion into a 400-day locked bucket, and nothing read it. This
# turns that evidence into detection for ONE case: a principal outside the
# expected set below — a leaked user credential, a new service account, a
# foreign identity — reading a secret version.
#
# Be precise about what it does NOT catch, because the exclusion list is load
# bearing and reads like an oversight. An attacker holding the VM service
# account's token is EXEMPT here by design: that identity reads the configured
# portal runtime and admin-runner secrets on every boot, so alerting on it would
# page on each instance replacement and be muted within a week. Stolen-VM-token abuse stays an
# evidence-sink question, answered from the locked bucket after the fact, not a
# page. Do not "fix" this by dropping the VM SA from expected_secret_readers —
# that trades a real control for a noisy one. If we want that case to page, it
# needs a RATE condition over the boot-time baseline (roughly instance_count ×
# (len(runtime_secrets) + len(admin_runner_secrets)) per startup, plus the reads
# service restarts and retries add), which is a separate policy.

locals {
  # The principals whose access is routine. Splat, not [0] — Livebook is
  # count-gated, and a hard index would make disabling it a graph edit rather
  # than a flag flip.
  expected_secret_readers = concat(
    [google_service_account.vm.email],
    google_service_account.livebook[*].email,
    # The apply identity is excluded deliberately. The provider reads secret
    # versions during refresh, so including it would fire on every plan — and an
    # alert that pages on ordinary work is one people learn to close. Its access
    # is bounded by Terraform Cloud custody, which is production access reviewed
    # on its own terms (see infra/AGENTS.md rule 4).
    ["terraform@${var.project_id}.iam.gserviceaccount.com"],
  )

  # HCP runs plans as a SECOND identity (.agent/kb/runbooks/deployment.md): read-only
  # review roles, deliberately without secretmanager.versions.access. The
  # exclusion above was written when there was one Terraform identity, so a
  # refresh that touches a secret version is audited as a PERMISSION_DENIED by a
  # principal this metric does not know — and pages "Treat as a credential
  # incident" for the read-only identity doing exactly what it is scoped to be
  # refused. Only its DENIAL is excluded, not the principal: if the plan
  # identity ever SUCCEEDS at reading a secret, the read-only boundary has
  # broken and that is precisely what this alert should say.
  expected_secret_denial = join(" AND ", [
    "protoPayload.authenticationInfo.principalEmail=\"terraform-plan@${var.project_id}.iam.gserviceaccount.com\"",
    "protoPayload.status.code=7", # gRPC PERMISSION_DENIED
  ])

  # Demo bootstrap reads only its enrollment secret. Do not exempt the identity
  # wholesale: other secrets and denied reads still need investigation. Success
  # may omit status.code; accept that or explicit OK, never a nonzero error.
  # Audit resource names can use the project ID or number. Anchor the whole
  # version path so similarly named secrets or another project cannot match.
  expected_demo_secret_access = [
    for demo in module.demo_runner : join(" AND ", [
      "protoPayload.authenticationInfo.principalEmail=\"${demo.service_account_email}\"",
      "protoPayload.resourceName=~\"^projects/(${var.project_id}|${data.google_project.current.number})/secrets/${demo.enrollment_secret_id}/versions/[^/]+$\"",
      "(NOT protoPayload.status.code:* OR protoPayload.status.code=0)",
    ])
  ]
}

resource "google_logging_metric" "unexpected_secret_access" {
  project = var.project_id
  name    = "emisar_unexpected_secret_access"

  filter = join(" AND ", concat(
    [
      "protoPayload.serviceName=\"secretmanager.googleapis.com\"",
      "protoPayload.methodName=\"google.cloud.secretmanager.v1.SecretManagerService.AccessSecretVersion\"",
    ],
    [
      for email in local.expected_secret_readers :
      "NOT protoPayload.authenticationInfo.principalEmail=\"${email}\""
    ],
    ["NOT (${local.expected_secret_denial})"],
    [for access in local.expected_demo_secret_access : "NOT (${access})"],
  ))

  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
  }

  depends_on = [
    google_project_service.apis,
    google_project_iam_member.terraform_apply_authority,
  ]
}

resource "google_monitoring_alert_policy" "unexpected_secret_access" {
  display_name = "Emisar: Unexpected Secret Manager Access"
  combiner     = "OR"

  documentation {
    content   = "Unexpected Secret Manager version access was recorded. Routine portal VM, Livebook workbench and Terraform apply access is excluded, as are Terraform plan permission denials and successful reads by the configured demo runner of its own enrollment secret. Other demo reads and demo denials remain included. Inspect the security-evidence entry to identify the principal, secret version, caller or delegation and result. Treat successful unexpected access as a credential incident until shown otherwise: establish how the token was obtained and rotate every exposed secret. A denied attempt does not by itself prove disclosure."
    mime_type = "text/markdown"
  }

  user_labels = {
    component = "secret-manager"
    signal    = "security"
  }

  conditions {
    display_name = "Secret Read By An Unexpected Principal"
    condition_threshold {
      # Monitoring rejects a condition filter that does not restrict resource.type.
      # Secret Manager has no monitored resource of its own, so its audit entries —
      # and therefore this metric's series — carry the generic `audited_resource`.
      filter          = "resource.type = \"audited_resource\" AND metric.type = \"logging.googleapis.com/user/${google_logging_metric.unexpected_secret_access.name}\""
      comparison      = "COMPARISON_GT"
      threshold_value = 0
      duration        = "0s"
      aggregations {
        alignment_period   = "300s"
        per_series_aligner = "ALIGN_DELTA"
      }
    }
  }

  notification_channels = local.paging_notification_channels
}
