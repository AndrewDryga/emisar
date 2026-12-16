# packs — how we build (the action-pack catalog)

`packs/` is the catalog of **infrastructure actions** the runner executes and the portal exposes to operators and LLMs (via MCP). Each `packs/<name>/` is a `pack.yaml` manifest plus `actions/*.yaml`. **This is attack surface**: every action declares exactly what may run on a host, so the runner and policy can enforce a hard boundary. Read the root `../AGENTS.md` first. The authoritative schema is the Go types in `runner/pkg/actionspec` + `runner/pkg/packspec`; this file is the conventions.

## Building a pack

Build a new pack, or expand one, in this order ([rule](../.agent/kb/rules/packs-start-from-research-and-a-verified-sut.md)):

1. Learn what the product is for and what its operators do with it day to day.
2. Research its API, CLI, and the operational tools and use cases people rely on.
3. Where it runs in a container, write the test SUT first and run the basic CLI and API calls against it by hand, so every action starts from a command that already worked.
4. Build it deep and detailed: cover at least the basic and mid-level operational needs, and ship only packs a customer would genuinely use. Anything hard to add, such as a multi-node cluster or a licensed edition, waits for a customer request; record what was left out.

## The gate (verify before claiming done)

Both are required before committing a pack change:

```
./run gate packs
./run test packs [name-pattern]
```

A pack that declares `setup.host_access` also requires:

```
./run test pack-access [pack-name]
```

That suite executes the exact published grant and verification commands on a
disposable systemd host, proves the mapped protected-resource operation is
denied before the grant, then proves it still works under `no_new_privs` after
the Emisar service and any declared recreated resource restart. The ordinary
pack behavior plan remains the provider/action proof; a host-access fixture
never substitutes a stub for vendor behavior.

`./run gate packs` validates every pack with the runner's load-time checks,
verifies the cross-language hash goldens, rebuilds the catalog into a temporary
directory and byte-compares it with the committed artifact, rehearses its
publication against the live registry, then runs the
focused Portal catalog tests, but it never executes a pack action, so the
behavior cases are required too; the gate alone has shipped regressions. Use
`./run pack check <name>` while editing one pack. A malformed pack breaks
**both** consumers: the runner (loads + SHA-256-pins each pack at runtime) and
the portal (which serves the catalog **artifact** built from `packs/`).

**Validate is not the whole gate. A pack add/change also touches these, every time:**

1. **`packs/README.md`**: keep the one catalog summary current, but do not duplicate the generated pack inventory in prose. The live registry and bundled `catalog.json` own per-pack counts, risk, and setup; a hand-maintained README table drifts and makes the install/authoring path harder to find. The summary totals are **enforced** by `./run check packs` (`checkPackCatalogSummary`), which counts the pack manifests and their declared action entries and fails with the replacement sentence to paste. To see the numbers yourself: `find . -mindepth 1 -maxdepth 1 -type d -exec test -f '{}/pack.yaml' ';' -print | wc -l` and `rg -g 'pack.yaml' '^\s*- actions/' . | wc -l`.
2. **Regenerate the bundled catalog artifact in the SAME commit**, built against the live registry catalog with `--previous`, copied to `portal/apps/emisar/priv/packs/catalog.json`, and proven by the focused catalog tests, since the portal seeds a fresh VM from that file and never scans `packs/`. Exact steps and why the committed artifact is not a valid history source: [derived artifacts land with the change](../.agent/kb/rules/packs-derived-artifacts-land-with-the-change.md).
3. **Portal pickup needs a catalog sync, not wiring.** `./run pack sync <name> --fix` rebuilds the artifact and focused tests; there is no list to edit in `portal/`. Confirm against the URL from `./run urls` with `/packs.json` and `/packs/<name>`.
4. **redis/cassandra byte changes**: refresh the cross-impl hash golden with `./run pack hashes --write` and commit it with the pack change; the staged check catches drift, `emisar pack validate` does not (same rule).
5. **Contract changes bump `version`** (trust model, below). Versions are exactly `MAJOR.MINOR.PATCH` (`0.3.15`, never `1.4` or `1.0.0-rc1`) because only the catalog build is strict and any other form can be signed yet never published; `./run check packs` refuses one at authoring (same rule).

**Publishing to the public registry (GCS)** appends immutable, content-addressed artifacts built with the same loader `emisar pack validate` uses, so the published `content_hash` matches byte-for-byte; a byte change for an already-published `id/version` fails the build until `version` moves. Full runbook (build/publish/verify/rollback): **`packs/PUBLISHING.md`**.

## Anatomy

Keep a pack-specific agent workflow inside its pack. Declare every portable
`skills/<name>/SKILL.md` under `skills:` in `pack.yaml`. Skill bytes change
the pack hash, so bump the version. Follow the
[customer skill rule](../.agent/kb/rules/shared-public-customer-skills.md).
Use structured discovery for skill links. Keep paths out of action descriptions.

```
packs/<name>/
  pack.yaml        # id, name, version, description, requires/detect/setup, actions: [actions/*.yaml]
  actions/*.yaml   # one action each (kind: script also ships scripts/*.sh)
  skills/<name>/SKILL.md  # optional, explicitly listed in pack.yaml
  test/
    cases.yaml      # semantic behavior cases
    compose.yaml    # this pack's isolated disposable SUT
    fixtures/       # optional pack-owned service config or seeded state
```

The first service in a behavior plan is its primary SUT. Its Compose image or
pack-local Dockerfile consumes `PACKTEST_VERSION` and `PACKTEST_DIGEST`.
`cases.yaml` declares unique supported version rows with exact digests and
marks exactly one default matching Compose. Relevant changes run every row for
that pack; the weekly workflow runs the complete compatibility matrix. Keep
helper and fixture image versions independent when they are not the product
under test. Every case runs in its own disposable Compose project, defaults to
a non-root runner identity, and owns its setup and terminal SUT lifecycle.
Credentials use unique declared canaries. See the
[behavior harness guide](../dev/test-packs/README.md) for the case, identity,
and secret-testing contract.

An **action** declares: `id` (`<namespace>.<name>`), `risk` (low|medium|high|critical), `kind` (exec|script), `args` (typed + validated), `execution` (binary + argv template, timeout, env), and `output` (parser + byte caps + redaction).

## Conventions (non-negotiable — this is a security product)

- **The cloud/LLM never controls the shell command.** `execution.command.argv` is a list and `{{ args.x }}` substitutes into its slots. Prefer a real binary's argv. When an action genuinely needs shell features (pipes, `${VAR:-default}`), `binary: /bin/sh` + a fixed `-c '<pipeline>'` program is supported; the program is *authored here, never cloud-supplied*. Open-ended strings, paths, arrays, and one-sided numeric args MUST reach it through `execution.env` or a whole positional argv element after the program; only finite `enum`/`allowed` choices and two-sided bounded numbers may render into program text. The loader enforces this at authoring time. The **`shell` pack is the separate break-glass**: there the OPERATOR supplies the whole command (arbitrary `/bin/sh -c`, `risk: critical`, default-denied, staging only).
- **Binary paths are bare, PATH-resolved names** (`systemctl`, `psql`), never absolute. `/bin/sh` is the sole absolute exception, used by the `shell` break-glass pack AND by the many read actions that need a shell pipeline.
- **An action DECLARES what it runs in `requires.binaries`**: its `bash` interpreter, and a helper such as `jq` its script text or inline `-c` program invokes ([rule](../.agent/kb/rules/packs-declared-binaries-cover-script-helpers.md)). `/bin/sh` is on every host we support and needs no declaration; `bash` is not: a Debian slim image, an Alpine host, or a hardened build may carry only busybox `ash`. Undeclared, the pack installs cleanly, the action shows up in the catalog, and it fails at dispatch, after an operator approved it. **Enforced** by `./run check packs` (`validatePackInterpreterBinaries` + `validatePackScriptHelperBinaries`).
- **A curl-backed action fails on the response AND keeps the body worth reading.** Every invocation carries `--globoff` and an explicit `--proto` (enforced by `validatePackCurlURLSafety`) and a failure flag (enforced by `validatePackHTTPFailures`). Which failure flag is an authoring call: `--fail-with-body` when the provider answers a rejection with a structured error the operator needs (`{"error": {...}}`, `{"message": ...}`, `{"detail": ...}`, as in every JSON API pack), `--fail` when the body is an HTML error page or a log file and only the status matters. Flag ORDER is not linted; match the file you are editing.
- **A packaged script sets its failure floor before its first command**: `set -eu` under `/bin/sh`, `set -euo pipefail` under bash. Without `-e` a failed step keeps going and the script exits 0 on whatever the last command printed, which the runner reports as a successful action after an operator approved a mutation; without `-u` an unset credential becomes an empty header rather than an error. A step whose failure is genuinely expected says so in place (`|| true`, `|| rc=$?`, an `if`), which is also what keeps `[ cond ] && x` from ending the script. Under bash `pipefail` extends that to a mid-pipe step; an inline `/bin/sh -c` program cannot rely on `pipefail` and guards its input instead ([rule](../.agent/kb/rules/packs-pipelines-fail-on-source-errors.md)). **Enforced** by `./run check packs` (`validatePackScriptFlags`).
- **Bound every LLM-supplied arg.** Strings/paths get `max_length`; prefer `enum`/`allowed`/`pattern` whitelists over blocklists. An unbounded string arg is a DoS hole. A numeric maximum mirrors the backend's real limit or the per-run cost bound, never a calendar guess ([rule](../.agent/kb/rules/packs-arg-bounds-follow-backend-limits.md)). **Neither an anchored `pattern` nor a deny list is path containment:** a path arg a command actually *reads/writes* MUST declare a nonempty `allowed_prefixes` (subpaths) or `allowed_paths` (whole paths), with `denied_prefixes`/`denied_paths` only as extra exclusions; only a pack whose JOB is whole-filesystem access (`fs-search`, `ssl-local`) gates on its risk tier instead ([rule](../.agent/kb/rules/packs-path-args-need-real-containment.md)).
- **Packs are generic across every fleet: never hardcode an environment-specific allowlist.** An arg that names a *deployment-specific* identifier (a systemd unit, a service, a database, a host) must NOT be a hardcoded `enum`/`allowed` list (`{cassandra,nginx,postgresql,docker}`): that list is wrong for the next fleet. Bound its syntax and size with an anchored `pattern`, then label the **risk tier** for the worst target it admits: nothing below the pack gates by argument VALUE (policy and admission match action ids and tiers), so the tier is all the account's policy has to gate the target on ([rule](../.agent/kb/rules/packs-target-args-gate-on-risk-tier.md)). Reserve `enum`/`allowed` for genuinely environment-INDEPENDENT value sets (a log level, `stream: stdout|stderr`, an output format, an enum of API sections).
- **A read bounds its work on the target.** Killing the client at `timeout` does not stop a statement or rpc eval, so set a statement limit and short lock wait in the action's program ([rule](../.agent/kb/rules/packs-reads-bound-their-work-on-the-target.md)). **Enforced** for `psql`, `mysql` by `./run check packs` (`validatePackDBReadBounds`).
- **Risk is honest.** A tier describes the action; the account's policy maps tiers to gates, and the shipped default auto-runs `low` **and** `medium`, requires approval for `high`, and denies `critical`, so under that default a tier is a promise about what may happen without a human in the loop, and mislabeling one tier lower bypasses the approval gate. The four tier definitions, the floors that put raw log/app text and any inbound listener or link-saturating probe at **at least `medium`**, and why tiers are judged per action and per product rather than swept by verb class: [risk tiers follow real-life impact](../.agent/kb/rules/packs-risk-tiers-follow-real-life-impact.md).
- **Behavior plans execute real cases.** Add `test/cases.yaml` when the disposable harness can exercise useful behavior. A successful mutating case proves the resulting state with a probe. Do not create empty plans, fake fixtures, or exception inventories for actions the harness cannot run.
- **A read tiered for its content says what it returns.** When a log, file, or record read is `medium` for what it hands back, name that exposure in the description's opening sentences, since `find_actions` shows only the title, summary, risk, and side effects. `Read-only.` describes the host, not the output.
- **Redact at the source.** `output.redact[]` (regex/literal) scrubs stdout/stderr before it leaves the host; mark secret args `sensitive: true`. An uncompilable redaction rule fails validation (fail-closed).
- **Design actions not to emit secrets: redaction is defense-in-depth, not a license to print.** `output.redact[]` (the runner's streaming `internal/redact`) is the fail-closed LAST line, but it is **pattern-bound**: a secret whose shape no rule matches leaks. So don't emit them in the first place: no `printenv` / whole-environment dumps, no private-key blocks, no credential-bearing connection strings, no `cat` of an unfiltered config/secrets file. Pass a secret to a command via `execution.env` (mark the arg `sensitive: true`), never argv, and never echo it to stdout. An action whose JOB is to surface env/config (a debugging read) is the rare exception: scope it tightly, label its risk honestly, and say so in the description. Never let "the redaction pass will mask it" stand in for the design.
- **No env hijack vectors** in `execution.env`: `LD_*` / `DYLD_*` / `BASH_ENV` / `NODE_OPTIONS` / `RUBYOPT` / `PERL5OPT` / `GIT_SSH_COMMAND` are rejected.
- **Greenfield:** edit the pack in place; **bump `version` when its contract changes**. The runner re-pins the hash, and the new hash needs its own trust decision: auto-pinned once the configured catalog publishes it, an operator review until then (below).
- **Retire ONLY on a security or critical fix, never a routine bump.** `retired_below` fails a pinned runner CLOSED at dispatch (`pack_retired`) and forces the whole fleet off the version, so it is reserved for versions genuinely unsafe to keep running: a closed security hole (an under-bounded arg, a secret-emitting read, a path escape, a mislabeled risk that skipped approval) or a critical correctness fix. For those, in the SAME commit as the fix, set `retired_below:` to the new fixed `version`; a runner still advertising the vulnerable version otherwise keeps executing it until an operator happens to update. A routine bump (a new action, a description tweak, a non-security behavior change) moves `version` and leaves `retired_below` alone; an outdated-but-safe version keeps working and the portal nudges the update. Floor monotonicity and the runbook: `packs/PUBLISHING.md` → *Retiring older versions*.
- **A required credential says WHERE it comes from, not just what it needs.** A `setup.env` var the pack cannot run without names the console location or the exact command that mints it (`Settings → Auth Tokens`; `GRANT pg_monitor TO emisar`) with the scope it needs; `setup` is rendered on the public `/packs/<id>` page, read BEFORE installing, so that page has to answer it. A path or address var (`KAFKA_BOOTSTRAP`) is not a credential. Setup prose is lightly formatted and that page renders it (backticked identifiers, `https://`-only links): [setup credentials name their source](../.agent/kb/rules/packs-setup-credentials-name-their-source.md).
- **Host authority maps to exact actions and a persistent recipe.** If an action needs a protected file, socket, service identity, group, ACL, capability, polkit rule, or root, declare it in `setup.host_access` instead of burying it in `setup.notes`. Name every affected action, give copyable commands that survive the target daemon and runner restarting, prove the resulting access, and state the authority the grant gives the runner identity. Emisar renders these commands but never runs them. See [`../.agent/kb/rules/packs-host-access-recipes-map-exact-actions.md`](../.agent/kb/rules/packs-host-access-recipes-map-exact-actions.md).
- **Pack suggestions use only explicit detection evidence.** `requires.binaries` says what an installed pack needs to execute; it never becomes a `detect` fallback. Author deliberate service-specific `detect` signals or leave the pack out of host suggestions. See [`../.agent/kb/rules/packs-suggestions-use-explicit-evidence.md`](../.agent/kb/rules/packs-suggestions-use-explicit-evidence.md).
- **One title style, one timeout unit.** A `title` is prose in sentence case (`Restart a systemd unit`, not `systemctl restart <unit>` or `nodetool status`). The exact command belongs in the `description`, where operators and models read it; the title is what the catalog ranks (an exact title match scores 7,000 and each title token adds 200) and what renders on `/packs/<id>`, so a lowercase CLI fragment competes with prose from every other pack. Standard CLI bracket notation inside a title (`<required>` / `[optional]`) stays. `execution.timeout`, `timeout_min`, `timeout_max`, and `cancel_grace` are written in seconds below two minutes (`5s`…`90s`, including `60s`) and in whole minutes or hours at or above it (`2m`, `10m`, `1h`), never `120s` or `1800s`. All are catalog contract text, so changing one bumps `version`.
- **`search_terms` carries the words an operator types when something is wrong**, not a restatement of the title: `out of space`, `service will not stop`, `who has sudo`. MCP search scores an exact `search_terms` hit at 6,000 and gives it full rarity weight, so symptom queries reach the actions that carry them. Add terms where a symptom leads to an action whose title lacks the operator's words, and leave the rest empty: partial coverage inside a pack is the design, and generic padding poisons rarity weighting. The six on-host diagnostic packs an operator reaches for first (`linux-core`, `debugging`, `systemd-deep`, `process-forensics`, `fs-search`, `network-tls`) are complete.
- **An action id's namespace is its pack id** for every NEW pack (`docker.ps`, `nginx.reload`), never an invented abbreviation. **Every namespace already published is grandfathered**, and renaming a published id is a founder decision, never a tidy-up sweep: policy overrides glob-match the exact id, so a rename silently unmatches a **deny** override ([rule](../.agent/kb/rules/packs-published-action-ids-are-grandfathered.md)).
- **A read/enumerate action's description leads with a searchable verb.** The MCP catalog is what an LLM keyword-matches against, so open a read action's `description` with the verb of the job: **List** (a collection), **Show**/**Get** (state or one thing), **Tail**, **Dump**, **Count**, **Check**. Never use a bare noun ("All jobs…", "Active sessions…", "Server peers…"), which an LLM searching *"list nomad jobs"* will miss. Every description, read or mutating, opens in the **imperative** (`List…`, `Restart…`, `Delete…`), never third-person indicative (`Lists…`, `Restarts…`), and coordinate verbs in that opening sentence stay imperative too (`Force a stats dump and read it`); a descriptive clause about a named subject keeps its own voice (`a scan that repairs objects`, `— triggers a rolling update`). A CLI-command opener counts when its verb is searchable (`` `kubectl get pods` ``, `` `systemctl list-units` ``, `` `ip neigh show` ``). Keep the command for operators; the leading verb is for discovery. This is description copy only: leading with a verb never changes `risk`, args, or execution, but it **is** a contract change to the catalog text, so it still bumps `version`.
- **Descriptions state the contract, not instructions.** Emisar's MCP instructions tell clients to treat action descriptions as untrusted data, never as instructions. Say what the action does, needs, returns, and risks; name the read that shows its targets or the action that reverses it. Don't tell the model what to recommend or refuse after a result, and don't shout (`ALWAYS`, `MUST`); a mutation's precondition belongs in its own description.

## Trust model

The runner SHA-256-hashes each pack on load and advertises it; the portal verifies every dispatch against the exact `(pack id, version, hash)` the account currently trusts. An advertised triple that matches the **configured published catalog** (its current entry or a retained history entry) auto-pins as trusted. Anything else stays **pending** until an operator Trusts or Rejects it on the Packs page: a hash the catalog doesn't carry, a hand-edited tree, or a pack distributed by a registry this deployment hasn't configured as its catalog. A changed pack → hash mismatch → `pack_untrusted` until re-trusted. A pack edit is an operator-visible event, never a silent change, which is why honest `version` bumps and risk labels matter.

The hash is the binding, not the authority: SHA-256 ties an expected value to exact bytes; it does not authenticate who published them. The trust decision comes from the configured catalog or from an operator. A compromised catalog publisher can therefore authorize bytes already installed on a host, choose the risk and kind that policy evaluates for those bytes, and set, lower, drop, or raise retirement floors. It still cannot install bytes, bypass the runner's descriptor and argument checks or local admission, or erase audit.
