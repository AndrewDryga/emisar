---
name: deployment
sources: [.github/workflows/ci.yml, .github/workflows/cd.yml, infra/iam.tf, infra/github_oidc.tf, infra/versions.tf, portal/config/runtime.exs, portal/apps/emisar/lib/emisar/release.ex]
updated: 2026-12-17
---

# CI/CD production setup

Workflow files are public. Store only secret **names**, never values, in the
repository. Pull requests run `.github/workflows/ci.yml`. After a push to
`main`, `.github/workflows/cd.yml` calls that reusable CI workflow from the same
commit, then performs delivery:

1. `Required - CI` completes for the exact commit.
2. Every successful `main` push builds, smoke-tests, vulnerability-scans, and
   publishes a portal image for that exact commit. CD publishes it by digest and
   attests it with its CI-produced SBOM. A separate extraction-only native
   diagnostics artifact is qualified on Linux amd64 at its real `/run` layout,
   including real NTP peer/error responses and private-library resolution without
   distribution fallback. Its runtime SBOM is derived from every shipped file's
   Debian owner, with the complete builder inventory and file/source evidence
   retained separately as hash-bound provenance. Raw scan findings are retained;
   finite diagnostics-only assessments require exact identities and final-byte
   predicates, expire, and never cover unknown findings. The final image scan
   has no exceptions. It is scanned and published in
   the same public GHCR repository with an immutable
   `admin-diagnostics-sha-…` purpose tag. It never becomes `latest` or starts on
   the production host; COS still installs the runner from its pinned release.
3. The same commit's `infra/` directory is uploaded as a provisional HCP
   Terraform configuration version and planned with that commit's immutable
   portal and diagnostics digests. Publisher and planner verify purpose,
   architecture, revision, image identity, archive/SBOM hashes and the native
   file manifest. Production planning fails closed if either publication fails;
   neither job rebuilds or substitutes an older artifact.
4. CD stops. A reviewer inspects the linked plan and uses HCP Terraform's
   **Confirm & Apply** button. GitHub never calls the apply API. Before applying,
   verify the run's commit in its `main <sha>` message is the commit intended
   for deployment. CD creates saved plans: they can plan concurrently without
   holding the workspace lock, never auto-apply, and HCP discards them if an
   earlier apply changes state before confirmation.

If a reviewer confirms the plan between GitHub polls, CD follows that same
run until HCP reports its outcome or the original polling deadline expires.
An `applied` summary means the manual apply already finished. Only a
`planned_and_saved` summary calls for confirmation.

`main` is the desired portal state. A failed or rejected plan never makes a
later run silently substitute the older applied image: the later commit receives
its own tested image and saved plan. Revert an application change from `main`
before applying later infrastructure work when that application state should not
ship.

When one commit changes packs and the portal, production planning waits for the
reviewed pack publication. Rejecting or canceling that publication halts the
plan. After the pack is published, rerun the newer commit's failed
`deployment-plan` job; its canonical-catalog check must pass before HCP receives
a configuration.

## GitHub environments

Configure these environments with the ref policies shown below:

| Environment | Approval | Secret | Required scope |
|---|---|---|---|
| `portal-production-plan` | Protected `main` only (no reviewer) | `TFC_PLAN_TOKEN` | Uploads the reviewed configuration and creates the saved production plan. Workspace auto-apply stays disabled and apply remains manual — the HCP Confirm & Apply is the human gate, so a second GitHub approval here would be redundant. |
| `pack-registry-production` | Protected `main` only; block admin bypass; no reviewer | None | Publishes a changed pack catalog after CI through short-lived, environment-bound GCP WIF credentials. Publication is serialized and refuses a commit superseded by newer `main`. |
| `public-releases` | No reviewer; block admin bypass; `runner-v*` and `mcp-v*` tag policies | None | Publishes signed runner and MCP releases through short-lived WIF credentials bound to the trusted workflow's exact path and SHA. After source verification passes, recover a downstream failure with **Re-run failed jobs**; a full rerun after `main` advances fails closed. |
| `mcp-registry-publication` | Exact `main` branch policy; block admin bypass; no reviewer | `MCP_PRIVATE_KEY` | Publishes the hosted server listing. Only the scheduled or manually dispatched workflow on protected `main` can receive the key. It independently verifies the selected signed release tag, its green Required - CI, and the live publisher-key proof before the secret is used. |

The signed tag is the founder's component-release decision; green CI and the
workflow checks prove the source. HCP's Confirm & Apply remains the separate
portal deployment decision.

Keep HCP Terraform workspace auto-apply disabled. Never store an HCP token as a
repository secret. The token's HCP permissions are broad, so the workflow never
calls the apply API, and the environment's branch policy exposes the token only
to protected `main`. The colocated admin
runner holds the same token for the HCP pack's reads; its admission denies
`tfc.apply_run`, `discard_run`, `cancel_run`, `retry_run`, and
`force_unlock_workspace`, so no MCP path reaches the apply either.
Treat HCP's Confirm & Apply as the production gate: review the saved plan
there before applying. Do not change CD back to standard plan-and-apply
runs: an unconfirmed standard plan holds the workspace lock indefinitely.

HCP dynamic GCP credentials use separate identities. Plans impersonate
`terraform-plan@emisar.iam.gserviceaccount.com`, which has read-only review
roles and cannot access secret payloads or mutate the project. Applies
impersonate `terraform@emisar.iam.gserviceaccount.com` through an
apply-phase-only WIF binding and service-specific administrative roles. The
workspace records its required `roles/logging.configWriter` binding in
`infra/iam.tf`; bootstrap it once before the first apply that creates Logging
configuration. Nothing under `infra/` manages the pool behind those
credentials; the only pool here is `github-actions` in `infra/github_oidc.tf`,
for the pack and release publishers. Verify the HCP provider's condition in the
GCP console, not from this tree: it must admit only the workspace
`infra/versions.tf` names — organization `Dryga`, project `emisar`, workspace
`emisar` — and only the `plan`/`apply` phases. Never restore the pool-wide
impersonation binding or `roles/editor`. The single workspace owns the complete
production stack, so its HCP token and apply identity are production-admin
credentials.

## Repository rules

Protect `main` with signed commits and the single required check `Required - CI`.
Keep linear history; disable force pushes and branch deletion. Do not require a
second reviewer; `Required - CI` is the merge gate. Do not require area-specific jobs:
unchanged areas intentionally report `skipped`, while `Required - CI` is stable
and always reports a conclusion.

## Release tags

Runner and MCP bridge releases accept only exact SemVer signed annotated tags
targeting current `main`. Their workflows verify GitHub's signature result and
the tag's commit before building or publishing. Product `v*` tags must be signed,
annotated, and reachable from `main`; the hosted MCP Registry workflow checks
ancestry, not the tip, because it publishes after the deploy lands. The runner
and bridge thin tag workflows call component-specific, no-input reusable workflows at one exact
commit SHA; the release WIF provider and service-account binding admit only
those called workflow identities. Rotate the pin only by first landing the new
called workflows, then updating both callers and Terraform in one reviewed
plan. Inside each reusable workflow, GitHub's `$/` self-repository reference
loads the shared verifier from that pinned commit even though the workspace
contains the release tag; the verifier also runs the environment-policy check
from its own trusted repository copy. Once verification succeeds, a runner or
MCP bridge recovery after `main`
advances uses **Re-run failed jobs**, preserving the successful verifier and
the original tag/source SHA; a full rerun deliberately fails instead of
weakening the current-main check. Product `v*` tags identify immutable source
for the hosted MCP Registry listing, but do not trigger its key-bearing workflow.
That workflow runs from protected `main` on its schedule or by manual dispatch
and verifies the selected tag before publication. Infrastructure deploys only
from reviewed `main` plans.

Use two release-tag rulesets. The creation-only ruleset matches `runner-v*` and
`mcp-v*` and grants bypass only to the named release tagger (user or dedicated
App), never the administrator role. The immutable-tag ruleset denies updates
and deletion with no bypass actors. Keeping these separate lets the release
tagger create a new tag without gaining authority to move or delete one.

The exact-workflow WIF and environment controls protect GCS publication and the
Sigstore identity. They do not remove a workflow's ability to request the
repository's native `GITHUB_TOKEN` with `contents: write` or `packages: write`.
GitHub Releases and GHCR therefore remain secondary mirrors: trust a binary or
image only after its provenance verifies against the exact reusable workflow
path and digest. Fully independent GitHub publication requires a separate
repository and publisher credential unavailable to workflows in this source
repository.

| Workflow | Tag | Publishes |
|---|---|---|
| `Release - Runner` | `runner-vX.Y.Z` | On-host runner binaries, checksums, and manifests under `emisar.dev/releases`, the identical files on GitHub Releases as a secondary mirror, and GitHub provenance. |
| `Release - MCP Bridge` | `mcp-vX.Y.Z` | Local stdio-to-HTTP bridge binaries, checksums, and manifests under `emisar.dev/releases`, the identical files on GitHub Releases as a secondary mirror, and GitHub provenance. |
| `Portal - Publish MCP Registry Listing` | `vX.Y.Z` source selected by a manual or scheduled `main` workflow | The hosted server's signed `server.json` listing; no binary artifact. Reconciles against the LIVE deploy: it publishes a version only once `/healthz` on emisar.dev reports it (applies are founder-gated, so the tag can precede its deploy by days — the listing follows the apply, not the tag). |

## Apply and verify a production plan

1. Open the saved plan linked from the successful `deployment-plan` job.
2. Verify its run message names the intended `main <commit>`, the image revision
   matches that commit, and inspect every resource action, output, and immutable
   portal and `admin_runner_diagnostics_image` digests.
3. Select **Confirm & Apply** in HCP Terraform. GitHub never applies the plan.
4. Wait for the managed instance group to replace instances with zero
   unavailable capacity. A replacement must pass `/healthz` after reaching the
   database once before the MIG removes an old instance; the load balancer
   independently requires `/readyz` before sending traffic.
5. Verify liveness, readiness, sign-in, runner reconnections, registry output,
   the expected MIG instance count across distinct zones, and the BEAM
   cluster view. Any `cluster discovery failed` or `cluster: can't connect` log
   now pages and blocks calling the rollout complete.

The public health endpoints report only status and product `version` — the exact
deployed Git revision is bound by the reviewed image digest at apply time (step 2)
and is deliberately not disclosed over the public probes (the repository is public).

```sh
expected_version="$(cat portal/VERSION)"
curl -fsS https://emisar.dev/healthz \
  | jq -e --arg version "$expected_version" '.status == "ok" and .version == $version'
curl -fsS https://emisar.dev/readyz \
  | jq -e --arg version "$expected_version" '.status == "ok" and .version == $version'
curl -fsS https://registry.emisar.dev/v1/catalog.json | jq '.schema_version'
```

## Runtime contract

Terraform renders production values into Secret Manager and the instance's
root-readable environment file. `portal/config/runtime.exs` is the source of
truth for required combinations. Do not duplicate secret values in GitHub
Actions, Terraform defaults, or local `.tfvars` files.

The Docker build context is the repository root because the portal embeds the
installer and pack catalog:

```sh
docker build -f portal/Dockerfile -t emisar/portal:local .
```

The release contains `bin/migrate`, `bin/server`, the remote console, compiled
assets, and runtime diagnostics. Cloud-init pulls the reviewed digest and starts
the container under `emisar.service`; the image's `bin/server` entry point runs
`bin/migrate` before booting the endpoint, so a failed migration aborts the
container. The migrations before it stay applied, so the previous version keeps
serving only if none of them changed what it reads. There is no separate migrate
step and no separate log — `emisar.service` is `Restart=always RestartSec=5`, so
a migration that keeps failing shows up as the unit restarting every five
seconds and retrying it. Ecto's advisory migration lock serializes concurrent
instance boots.

## Schema changes and rollback

Applied migrations are immutable. Rolling deployments briefly overlap old and
new application versions. Before 1.0 that window gets no expand/contract
releases, dual-version code, or backfill compensators: a schema change ships in
one release, as [solve the owned problem](../rules/shared-solve-the-owned-problem.md)
and `portal/.agent/kb/rules/elixir-migrations-frozen.md` require.

Rollback is another reviewed saved plan setting `container_image` to a
previously published `ghcr.io/andrewdryga/emisar@sha256:...` digest. An
application rollback does not reverse database changes, so a prior image is a
rollback candidate only if it runs against the current schema. Data recovery
restores Cloud SQL to a new instance or point in time and promotes it only after
isolated verification; the promotion steps are in `infra/README.md` →
"Promoting a restored clone".

Images published before IAM database runtime was added are not rollback
candidates: production has no database password or DATABASE_URL secret. The
separately pinned Cloud SQL Auth Proxy container is infrastructure and does not
change with an application rollback.

## Health and observability

- `/healthz` requires one successful database check after BEAM startup, then
  becomes database-independent liveness and drives auto-healing.
- `/readyz` checks database readiness and controls load-balancer eligibility.
- Both probes report the product `version`; post-apply verification compares it
  with `portal/VERSION`. The immutable source `revision` is bound by the reviewed
  image digest at apply time and is not disclosed over these public probes (the
  repository is public, so the exact deployed Git SHA would map production to any
  known advisory in that tree).
- `/metrics` on `METRICS_PORT` (default 9091) is private.
- `/ops/live` is the Phoenix LiveDashboard behind the staff login
  ([staff access](staff-access.md)).
- Production logs use structured Google Cloud JSON with secret-shaped metadata
  keys redacted.
- Sentry activates only when `SENTRY_DSN` is configured.

The GCP load balancer terminates TLS, preserves `X-Forwarded-Proto`, and appends
the client and forwarding-rule addresses to `X-Forwarded-For`. Backend ingress
is restricted to Google proxy and health-check ranges.
