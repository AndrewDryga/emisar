variable "demo_runner_enrollment_key" {
  type        = string
  description = "Reusable enrollment key issued by the isolated demo workspace. An empty sensitive workspace variable omits its runner and network."
  sensitive   = true
  nullable    = false
  default     = ""

  validation {
    condition     = var.demo_runner_enrollment_key == "" || can(regex("^emkey-enroll-[A-Za-z0-9_-]{20,}$", var.demo_runner_enrollment_key))
    error_message = "Use a runner enrollment key issued by the demo workspace."
  }
}

module "demo_runner" {
  source = "./modules/demo-runner"
  count  = nonsensitive(var.demo_runner_enrollment_key != "") ? 1 : 0

  project_id     = var.project_id
  region         = var.region
  zone           = var.zones[0]
  portal_domain  = var.domain
  enrollment_key = var.demo_runner_enrollment_key
  depends_on     = [google_project_service.apis]
}
