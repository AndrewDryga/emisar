mock_provider "google" {}
mock_provider "random" {}
mock_provider "betteruptime" {}

variables {
  project_id                     = "review-fixture"
  release_cookie_value           = "fictional-release-cookie-for-offline-tests"
  container_image                = "ghcr.io/andrewdryga/emisar@sha256:0000000000000000000000000000000000000000000000000000000000000000"
  admin_runner_diagnostics_image = "ghcr.io/andrewdryga/emisar@sha256:1111111111111111111111111111111111111111111111111111111111111111"
  emisar_runner_enrollment_key   = "emkey-enroll-fictional-offline-test"
  emisar_tfe_token               = "fictional-offline-test"
  emisar_sentry_auth_token       = "fictional-authentication-for-offline-tests"
  alert_email                    = "test@example.invalid"
  betterstack_api_token          = "fictional-offline-test"
  oncall_emails                  = ["test@example.invalid"]
  disable_billing                = true
}

run "disabled_by_default" {
  command = plan
  plan_options { target = [google_secret_manager_secret_version.optional] }
  assert {
    condition     = !contains(keys(google_secret_manager_secret_version.optional), "emisar-x-ads-conversions")
    error_message = "Empty credentials must not create an X secret version."
  }
}

run "formatted_credentials" {
  command = plan
  plan_options { target = [google_secret_manager_secret_version.optional] }
  variables {
    x_ads_conversions_json = <<-JSON
      {
        "consumer_key": "example",
        "consumer_secret": "a+b/c=",
        "access_token": "sample",
        "access_token_secret": "test",
        "pixel_id": "pixel",
        "event_id": "event"
      }
    JSON
  }
  assert {
    condition = (
      !can(regex("[\\r\\n]", local.optional_secret_values["emisar-x-ads-conversions"])) &&
      jsondecode(local.optional_secret_values["emisar-x-ads-conversions"]) == jsondecode(var.x_ads_conversions_json) &&
      tonumber(google_secret_manager_secret_version.optional["emisar-x-ads-conversions"].secret_data_wo_version) ==
      parseint(substr(sha256(jsonencode(jsondecode(var.x_ads_conversions_json))), 0, 13), 16)
    )
    error_message = "The version and Docker env value must both use compact JSON with unchanged credentials."
  }
}

run "missing_fields" {
  command = plan
  plan_options { target = [google_secret_manager_secret_version.optional] }
  variables { x_ads_conversions_json = "{}" }
  expect_failures = [var.x_ads_conversions_json]
}

run "invalid_json" {
  command = plan
  plan_options { target = [google_secret_manager_secret_version.optional] }
  variables { x_ads_conversions_json = "{" }
  expect_failures = [var.x_ads_conversions_json]
}

run "invalid_field" {
  command = plan
  plan_options { target = [google_secret_manager_secret_version.optional] }
  variables {
    x_ads_conversions_json = jsonencode({
      consumer_key        = "example"
      consumer_secret     = "test"
      access_token        = "embedded\nnewline"
      access_token_secret = "test"
      pixel_id            = "pixel"
      event_id            = "event"
    })
  }
  expect_failures = [var.x_ads_conversions_json]
}
