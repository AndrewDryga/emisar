# infra — agent manual

Terraform for running emisar on **Google Cloud** to a **SOC 2 Type II** posture
(compute + Cloud SQL + LB + DNS + secrets + monitoring), adapted from
`../onlytty/infra`. **LIVE — this is production.** Cloud DNS is authoritative
and the registrar DS completes a validating DNSSEC chain. Read `README.md` for
the shape and `.agent/COMPLIANCE.md` (internal, git-ignored) for the control
mapping; this file is the rules.

## Gate

```bash
./run gate infra
```

Run it from the repository root. It checks Terraform formatting, initializes
without the remote backend, validates, runs TFLint, renders and validates
the production cloud-init templates, and loads `packs/emisar-admin/` with the
runner built from this tree — the private pack is never published, so this gate
is the only thing that reads its specs before an admin-runner boots on them.
CI runs the same gate with no cloud credentials. The app-side clustering
(`Emisar.Cluster.GCE` + `…/gce/client.ex`, `application.ex`, `runtime.exs`,
`rel/env.sh.eex`, `mix.exs`) lives in `portal/` and is gated by
`./run gate portal`. A live `plan`/`apply` is the separate, credentials-gated
deploy step. For demo runner changes, run both checks below. A fresh data
directory avoids a Terraform 1.17.2 hang when reinitializing a cached local
module. The tests use a mocked provider for isolation and credential rotation.

```bash
(
  export TF_DATA_DIR="$(mktemp -d)"
  trap 'rm -rf -- "$TF_DATA_DIR"' EXIT
  ./run gate infra && terraform -chdir=infra test -filter=tests/demo_runner.tftest.hcl
)
```

## Non-negotiable rules

1. **Private by default.** The database and production VMs have only private IPs.
   Production egress uses Cloud NAT, ingress uses LB and IAP ranges, and SSH
   requires IAP and OS Login. Never add `ipv4_enabled = true`, an `access_config`
   (external IPv4), or a `0.0.0.0/0` firewall source. Only the demo runner may
   use external IPv6 for outbound traffic, on its own unpeered VPC with a
   priority-zero deny for all IPv6 ingress installed before the VM starts.
2. **Least-privilege IAM — no Owner/Editor.** The VM SA gets exactly the roles in
   `iam.tf` and per-secret `secretAccessor`. Add the minimum role for a new need;
   never a broad `roles/editor`.
3. **Stateful resources are destroy-guarded.** The DNS zone and Cloud SQL carry
   `prevent_destroy` + (DB) `deletion_protection`. Removing either is a deliberate,
   reviewed act — never to make a `terraform destroy` "work".
4. **Secrets discipline.** Secret custody is Terraform Cloud BY DECISION:
   externally-issued credentials enter as SENSITIVE workspace variables
   (`variables.tf`), machine secrets such as SECRET_KEY_BASE are generated
   ephemerally in-config, and write-only provider arguments keep payloads out of
   new state snapshots while delivering them to Secret Manager or Cloud SQL. A
   required high-entropy credential with a write-only version trigger derives
   that trigger from a bounded payload hash; rotation must not require a second
   hand-maintained counter when the workspace value can be its source of truth.
   Never put a secret value in git, a `.tf` default, or a tfvars file — the TFC
   workspace (org `Dryga` / project `emisar`) is the only entry point, and access
   to it is production access. A new portal application secret = a sensitive
   variable + a `secret_definitions` entry (`app_secrets`, the container, and
   the VM accessor binding derive from it) + (if optional) an
   `optional_secret_values` entry.
5. **The zone is authoritative and DNSSEC-validating.** Every durable public
   record belongs in `dns.tf`. Keep the registrar DS aligned with
   `dnssec_ds_record`; a future key rotation must activate the child key before
   adding its parent DS and retain the old DS until resolver convergence.
6. **Clustering is flag-gated.** `Emisar.Cluster.GCE` activates only when
   `EMISAR_CLUSTER_PROJECT` is set. Local and single-node releases leave the
   topology empty.
7. **DMARC / MTA-STS ramp, never jump.** `none → quarantine → reject` and
   `testing → enforce`, gated on clean reports.
8. **Migrations run on boot under Ecto's advisory lock** (the release server entrypoint), so concurrent
   instances are safe. Applied portal migrations stay frozen (portal AGENTS.md §8).
9. **Portal rollouts preserve serving capacity.** Reserve exactly the steady-state
   fleet with automatic consumption and let the rollout surge use on-demand
   capacity; a stockout may delay deployment but must not remove a serving VM,
   and it is never bought off with a reserved slot or warm spare that idles
   between rollouts
   ([rule](../.agent/kb/rules/infra-no-standing-spend-for-transient-scarcity.md)).
   Auto-healing uses DB-independent `/healthz`; the load balancer uses DB-aware
   `/readyz`. Never collapse the probes or return to delete-before-create updates.
   A regional MIG's fixed surge must be at least its zone count; keep
   `max_surge_fixed = length(var.zones)` and `max_unavailable_fixed = 0`. A dry
   zone must not pin a rollout, so the group repairs in an alternate zone —
   `allow_changing_zone` requires `force_update_on_repair`, and is unsupported on
   an `EVEN` / `ANY_SINGLE_ZONE` shape or a stateful group; adding stateful
   configuration or narrowing the shape silently costs that escape. Old and
   new app versions overlap briefly during a rollout; before 1.0 a schema change
   still ships in one release, with no expand/contract phases
   ([rule](../.agent/kb/rules/shared-solve-the-owned-problem.md)). Readiness-contract
   replacements use generation-named health checks and backend services with
   `create_before_destroy`, so the URL map switches between complete serving paths
   only after `backendServices.getHealth` reports every expected VM healthy.
   Retain the previous backend for the documented edge-propagation hold after the
   URL-map switch; a pre-switch sleep does not protect edge proxies that still
   resolve the previous backend reference. Never edit the only live backend's
   readiness contract in place, or replace the health barrier with only a fixed
   sleep. The regional MIG is named `emisar`;
   changing its zone set requires an explicitly staged migration because two
   same-named MIGs cannot overlap. Portal port 4000 is a committed fleet contract,
   not a workspace variable; changing it requires a separately staged successor
   fleet and backend rather than an ordinary rollout.
10. **The pack registry is one bucket.** Keep immutable packs, catalog snapshots,
   schemas, and the live catalog/suggest documents plus their two facade aliases
   in the existing public registry bucket. Enforce create-only immutable prefixes
   and exact-pointer-only create/delete needed for replacement through conditional
   IAM; do not add a history bucket, mirror publisher, or route cutover.
11. **Infrastructure helpers stay out of the portal image.** Run the Cloud SQL
   Auth Proxy as a separately pinned, cloud-init-managed container. Install a
   host-native helper such as the private self-administration runner from its
   pinned, checksum-verified release and supervise it with systemd; that runner
   enters the BEAM through the colocated release's `bin/emisar rpc` and never a
   second transport
   ([rule](../.agent/kb/rules/infra-colocated-admin-release-rpc.md)). The portal
   Dockerfile contains only the application release; never use it as a bundle for
   binaries that COS can install directly. COS mounts writable persistent paths
   `noexec`: invoke stored scripts through their interpreter, keep durable helper
   state under `/var`, and place boot-recreatable executables under `/run`.
   **Every byte change under `packs/emisar-admin/` bumps that pack's `version`,
   and only the apply that ships it enforces a fix** — it is never published, so
   `retired_below` retires nothing there
   ([rule](../.agent/kb/rules/packs-private-packs-have-no-retirement-floor.md)).
12. **Validate notebook runtimes in their real writable paths.** Livebook's
   `Mix.install/1` executes downloaded build tools from `HOME`, so its bounded,
   ephemeral home tmpfs must opt into `exec` while retaining `nosuid` and `nodev`.
   Behavior-probe the rendered mount with the pinned runtime image; a test-only
   cache or environment override is not proof that a real notebook session works.
13. **Livebook public assets bypass IAP by path, never by host.** Widgets execute
   on `livebookusercontent.com` without an operator IAP cookie, so route only
   `/public/*` to a non-IAP backend and keep the IAP backend as the host default.
   Retain URL-map tests for both the public asset and protected operator paths;
   never make the whole Livebook host public to fix widget loading.

## House style

Comments explain **why** (the abuse case, the ordering
hazard, the SOC 2 control), never restate the resource. One concern per file
(`network`/`compute`/`database`/`load_balancer`/`secrets`/`iam`/`monitoring_*`/`dns`). Values that vary
or carry a security decision are variables with a description that IS the
documentation. A resource that can outlive a count-gated resource it references
reads it as a splat (`A[*].attr`), never a hard `A[0]` index that bakes
existence into the graph
([rule](../.agent/kb/rules/infra-optional-resource-splat-refs.md)).
**This is a PUBLIC repo — committed defaults are a generic
reference configuration, never the production deployment's actual shape.**
Environment sizing (machine type, node count, DB tier/availability/disk) and
contact addresses are Terraform Cloud workspace variables; never commit values,
prose, or comments that reveal the deployment's scale, spend posture, or a
personal email. When you change what the stack enforces, keep `.agent/COMPLIANCE.md`
(the internal control mapping — git-ignored BY DECISION: candid gap notes are
for us, not the public repo) honest and current in the same change.

Keep repeatable validation, verification, and recovery tooling. Delete one-time
bootstrap, migration, and live-cleanup executables once their operation is
complete; git history retains the evidence without leaving a stale mutation path.

Operator-visible names are product copy. Private alerting objects use Title Case
and an `Emisar:` prefix so they group clearly in vendor consoles. Monitor names
must also read naturally when spoken by an automated call, so omit punctuation
there (`Emisar Control Plane`). Public status-page resources use customer-facing
product terms (`Control Plane`, `Action Pack Registry`), never CLI commands,
Terraform identifiers, or lowercase implementation labels. Put related monitors
in a named group instead of leaving them ungrouped. Stable top-level workload
resources use the product name, not topology hashes or implementation suffixes.
