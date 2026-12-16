# emisar action packs

An action pack is a versioned, content-addressed (hash-identified) directory of
declared infrastructure operations. Each action fixes the binary, argv shape,
typed arguments, risk, limits, redaction, and side-effect description that the
runner will enforce.

Packs are how emisar adds capabilities without giving an agent a shell or
adding another MCP server. The catalog in this repository currently contains
**116 packs and 2,164 actions** across Linux, databases, containers,
orchestrators, cloud providers, networking, storage, runtimes, data
orchestration, observability, engineering work tracking, and billing operations.

Browse the current catalog and every action at
[emisar.dev/packs](https://emisar.dev/packs).

## Install the packs a host needs

The runner installer suggests a small starter set from the binaries and
services detected on the host. Add another published pack by name:

```sh
sudo emisar pack install redis
sudo emisar pack info redis
```

`pack install` downloads the artifact, validates it, computes its content hash,
prints its setup requirements, and reloads a running runner. `pack info` shows
the required binaries and environment, risk profile, and a low-risk action to
use for verification.

For a repeatable rollout, pin both version and hash from the registry page:

```sh
sudo emisar pack install redis=<version> --hash sha256:<hash>
```

The same command accepts a local directory or an HTTPS tarball:

```sh
sudo emisar pack install ./my-pack
sudo emisar pack install https://registry.example.com/my-pack.tar.gz --hash sha256:...
```

Ship only the packs a host needs. A smaller local catalog means fewer actions
can run on the host and gives the agent a shorter list to reason over.

## Pack anatomy

```text
my-pack/
  pack.yaml
  actions/
    status.yaml
    restart.yaml
  scripts/            optional files executed by declared script actions
  skills/
    check-service/
      SKILL.md        optional workflow for an agent
```

`pack.yaml` owns identity, version, descriptive metadata, setup requirements,
and the explicit action-file list. Each action YAML declares one operation.

A minimal action looks like this:

```yaml
schema_version: 1
id: web.service_status
title: Show service status
kind: exec
risk: medium
description: >
  Show the current systemd status for one web service. Recent journal entries
  can contain personal or sensitive application data.
side_effects:
  - Reads service state and recent status output.

args:
  - name: unit
    type: string
    required: true
    description: Systemd unit to query.
    validation:
      # A generic pack cannot enumerate the services a fleet runs. The pattern
      # keeps the argument injection-safe; the account's policy gates the run
      # on the action's risk tier and id, never on this value.
      pattern: "^[a-zA-Z0-9@:_.][a-zA-Z0-9@:_.\\-]{0,127}$"

execution:
  command:
    binary: systemctl
    argv: [status, "{{ args.unit }}", --no-pager]
  timeout: 15s

output:
  parser: text
  max_stdout_bytes: 131072
  max_stderr_bytes: 8192
```

Actions that need a machine-readable result can opt in with a complete bounded
Draft 2020-12 object schema. This is allowed only with `parser: json` and
`parser_required: true`. The runner redacts stdout first, strictly parses one
JSON object, validates it against the schema, and returns it only on success.
External references and schemas/results above the documented complexity and 8
KiB wire limits are rejected. Schema numbers must survive a float64 round trip —
an integer above 2^53 fails pack load and catalog build, and the error names the
canonical form to write instead. `multipleOf` must be a positive integer. See
[`showcase.json_output`](showcase/actions/json_output.yaml) for the executable
reference.

The caller chooses `unit`; it cannot replace `systemctl`, add another flag, or
pass a value the pattern rejects. The runner validates the same schema again on
the host before execution. A public pack never hardcodes one fleet's service
names into an `enum`: that list is wrong for the next fleet.

Nothing below the pack filters by argument value. Account policy uses the risk
tier and the action id, and the runner's admission gate is action-id allow/deny
patterns plus a risk ceiling. Admission hides whole actions from a host, not
particular targets. So the tier is what stands between a caller and a given
unit. It is what the account's resolved policy weighs, alongside the action id,
when it decides whether the run proceeds on its own, waits for a human, or is
refused. Under the shipped default, that makes a `high` action wait for an
approver. The approver sees the resolved unit in the run's arguments — and in
the exact command, when the runner's pack is provably the published one — before
deciding. A different policy answers differently for the same tier, so label the
tier honestly: it is the only signal the pack gets to send.

The complete schema, including paths, arrays, script actions, examples, output
parsers, execution users, and redaction, is at
[emisar.dev/docs/action-packs](https://emisar.dev/docs/action-packs). The
[`showcase` pack](showcase/) is the executable reference.

## Ship a workflow with a pack

Declare the file relative to `pack.yaml`. For example, the [Postgres pack](postgres/pack.yaml)
ships [a diagnostic workflow](postgres/skills/diagnose-postgres/SKILL.md).

```yaml
skills:
  - skills/diagnose-postgres/SKILL.md
```

Use one UTF-8 Markdown file per skill with LF line endings. Start with
`---`, a plain `name: diagnose-postgres` matching the directory, a plain
one-line `description` of up to 1,024 bytes, and a closing `---`, each on
its own line. Names use up to 64 lowercase ASCII letters or digits separated
by single hyphens. A pack can declare up to eight files of 16 KiB each.
Include no secrets. The catalog publishes the full text. Update the runner
before installing a pack that declares skills. Older runners reject the new field.

The exact bytes travel in the archive and count toward the pack hash. Bump
the version for any edit. MCP serves the workflow pinned from the configured
registry when the caller has a compatible, connected runner for the pack.
Trusting a local action advertisement alone cannot supply agent instructions.
Pack skills never grant execution rights or skip approval.

## Trust and drift

The runner computes a SHA-256 content hash from the complete pack. The control
plane pins the exact hash the account trusts, and the runner recomputes it
before every dispatch.

A version whose hash matches the portal's configured published catalog — its
current entry or one of the previous versions it keeps — auto-pins as trusted.
Everything else blocks until an admin trusts that exact version and hash on the
Packs page. That includes a custom pack, a pack from a registry this deployment
has not configured as its catalog, and any hash the catalog does not carry.
Hand-editing a version on one host creates a different hash; the Packs page
reports that as drift rather than silently treating it as the published pack.

The hash check is content integrity, not publisher identity. The hash binds an
expected value to exact bytes; the catalog or an operator supplies the decision
to trust them. Trusting a hash means trusting the action definitions, including
their declared risk and side effects. Review custom and third-party packs as
code.

## Credentials stay on the runner

Packs do not carry credentials, and callers do not send credentials as action
arguments. The command-line tool named by an action reads its normal host-local
environment or configuration file.

Put required values in the runner's mode-0600 environment file,
`/etc/emisar/runner.env` on a default install:

```sh
PGHOST=postgres.internal
PGUSER=emisar
PGPASSWORD=<secret>
```

Then allowlist only the variable names the action process needs. This block
belongs in the runner's own configuration, `/etc/emisar/config.yaml` on a
default install, not in an action's YAML, whose `execution:` block has no
`inherit_env` key:

```yaml
execution:
  inherit_env:
    - PGHOST
    - PGUSER
    - PGPASSWORD
```

An install made with `--etc-dir DIR` keeps both files in `DIR` instead.
Restart the runner after changing either file. `emisar pack info postgres`
reports required variables and points out names missing from `inherit_env` when
a runner config is available. File-based credentials such as a kubeconfig or
`.pgpass` still require correct filesystem ownership and service-user access.

## Risk and policy

Every action declares one risk tier. The caller cannot lower it.

| Tier | Intended meaning | Examples |
| --- | --- | --- |
| `low` | Read-only or negligible impact | uptime, disk use, service status |
| `medium` | Limited, reversible state change or heavier diagnostic | refresh metadata, start a bounded profile |
| `high` | Production-affecting or user-visible change | restart a service, restart or reset a cloud VM, scale a workload, kill a query, drain a Nomad node |
| `critical` | Broad or difficult-to-reverse change | reboot a host from its OS, switch server power, terminate an instance, flush a datastore, drain a Kubernetes node |

Tiers are set per action, not per verb, so similar operations can sit in
different rows: `ec2.reboot_instance` and `gcp.instance_reset` are `high`, while
`linux.reboot_host` and `pfsense.reboot` are `critical`. Read an action's own
tier in the catalog or with `emisar action describe <id>` before relying on a
policy default.

Account policy decides whether an action runs, waits for approval, or is denied.
The first override whose glob matches the action id decides; otherwise the
policy's default for the action's tier applies. The shipped default runs `low`
and `medium`, sends `high` to approval, and denies `critical`; an account is
free to map the tiers differently. The runner can narrow the decision again with
host-local admission allow/deny patterns and a risk ceiling.

Risk is only useful when the action's text is honest. `side_effects` must name
the actual mutation, interruption, data exposure, and blast radius; the portal
shows that text to the agent, operator, and approver.

## The shell exception

The [`shell` pack](shell/) is a staging-only break-glass (emergency-only) tool.
Its single action runs an arbitrary operator-supplied script, bypassing the
declared-action model that the rest of emisar exists to provide.

It is critical-risk, denied by default, and has no detection rule, so it is
never suggested automatically. Do not install or enable it on production
runners.

## Author a pack

Start with the [`showcase` pack](showcase/) or let a coding agent use the public
[`author-pack` skill](../skills/author-pack/SKILL.md).

1. Create `pack.yaml` and one YAML file per action.
2. Keep executable and argv structure fixed; expose only the smallest set of
   typed arguments the operation needs.
3. State risk and side effects conservatively.
4. Declare setup requirements and a low-risk verification action.
5. Validate with the same loader the runner uses:

   ```sh
   emisar pack validate ./my-pack
   ```

6. Test typical success, denial, invalid-argument, and missing-tool or
   missing-credential paths before distribution.

Private-registry and publishing workflows are documented at
[emisar.dev/docs/pack-registry](https://emisar.dev/docs/pack-registry) and
[emisar.dev/docs/publishing-packs](https://emisar.dev/docs/publishing-packs).

## Repository maintenance

Catalog contributors must read [`AGENTS.md`](AGENTS.md). A pack change is not
complete until the pack validates, its behavior plan passes when one exists,
the catalog artifacts are current, the runner/portal contract checks pass, and
the public counts above match the manifests.
