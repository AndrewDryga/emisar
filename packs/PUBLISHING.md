# Publishing the pack registry

The pack catalog is published as immutable, versioned artifacts to the
public-read GCS bucket `emisar-pack-registry` (provisioned in
`infra/pack_registry.tf`; see `infra/README.md`). `emisar pack install` and
`emisar pack suggest` read it without authentication, so every pack
version/hash ever published must stay installable. Publishing appends and
never overwrites history. Public access is GET-only for exact object paths; the
bucket root is not a supported listing or discovery endpoint.

Both steps (build and publish) run through `packctl`, the maintainer CLI built
from `runner/cmd/packctl` (`go build -o ../bin/packctl ./cmd/packctl` from
`runner/`). It shares the runner's module, so local verification and CI
publishing use the same loader and the same content hash the runner enforces at
load time. `packctl` is a maintainer tool, not the host `emisar` binary, which
ships operator verbs only.

## Object layout

```
v1/catalog.json                                  latest catalog (mutable pointer)
v1/catalog/<sha256>.json                         immutable catalog snapshot (content-addressed)
v1/suggest.json                                  lean suggest index (mutable pointer)
packs.json                                       catalog facade alias (mutable pointer)
packs/suggest.json                               suggest facade alias (mutable pointer)
v1/schemas/{catalog,pack,action}.vN.schema.json  immutable versioned JSON schemas
v1/packs/<id>/<version>/<sha256>/pack.tar.gz     immutable pack tarball (content-addressed)
```

Immutability follows from content-addressing: a tarball lives under its
`content_hash`. Identical bytes always resolve to the same object, and a byte
change without a version bump lands at a different path. JSON schemas use an
explicit suite version in both their filename and `$id`; changing any schema
requires bumping `SchemaArtifactVersion`, so published schema bytes are never
replaced. The four mutable pointer objects carry two byte-identical documents at
their versioned and facade paths. They are overwritten each publish; the bucket's
object versioning keeps a bounded window of recent generations fetchable.

`content_hash` is the runner's load-time hash (`emisar pack validate` prints the
same value). It binds an expected value to exact bytes; it does not authenticate
the publisher or say the bytes are safe. The trust decision comes from the
catalog a portal is configured to read, or from an operator on the Packs page.
Install snippets pin `--hash sha256:…` and the runner rejects any tampered
tarball after download. Downloading from a registry that is not the portal's
configured catalog does not by itself make those bytes trusted.

### Rolling out the first pack with skills

Upgrade the portal and runner before installing a skill-bearing pack. Older
runners reject the `skills` field. An older portal can pin a version with
only its actions. Upgrading the portal preserves that decision, so a later
pack version is needed to pin the workflow. The configured catalog supplies
the skill bytes, including for retained versions. A manually trusted runner
advertisement alone supplies no workflow.

## Build

```bash
# Build the artifact tree from the repo packs dir. --repo-url is required: the
# catalog links each pack's source there and never assumes a repository.
packctl catalog build --packs ./packs --out ./dist/packs \
  --repo-url https://github.com/andrewdryga/emisar

# Enforce the "preserve every version/hash" guarantee: fetch the currently
# published catalog first and pass it as --previous. The build FAILS if any
# pack changed bytes for an already-published id+version — bump the version.
curl -fsS https://registry.emisar.dev/v1/catalog.json -o ./current-catalog.json
packctl catalog build --packs ./packs --out ./dist/packs \
  --repo-url https://github.com/andrewdryga/emisar --previous ./current-catalog.json
```

The build is deterministic: identical packs produce an identical catalog hash
and byte-identical tarballs, so re-running it is safe.

The downloaded live catalog is the only valid history source once the registry
exists. Do not use the repository's bundled catalog instead: a canceled release
can leave that file containing a pack version that was never published. The one
exception is pointer repair. When the live `v1/catalog.json` is missing or
unparseable, there is no live history to download, so CD's `packs-publish` falls
back to the committed catalog. That is the only record still readable without
listing access. Its verify step HEAD-checks every tarball URL, history included,
so a carried-forward version whose tarball never published fails the run loudly.
To restore the exact prior history instead, recover the pointer from a bucket
generation first (see Rollback). After the build, copy
`dist/packs/v1/catalog.json` to `portal/apps/emisar/priv/packs/catalog.json` so
the portal's bundled boot catalog and the next CD publication use the same
bytes.

## Publish

```bash
# Auth: CI uses Workload Identity; locally use gcloud.
export GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token)

# Preview first — no network calls.
packctl catalog publish --dir ./dist/packs --bucket emisar-pack-registry --dry-run

# Rehearse against the bucket — reads only, and no token for a public bucket.
# Every immutable object is compared with the stored copy by the rule the
# upload applies (equal bytes, or the same archive under another gzip
# encoding); one stored with different content fails here instead of mid-publish.
packctl catalog publish --dir ./dist/packs --bucket emisar-pack-registry --check

# Upload. Immutable objects use an if-generation-match:0 precondition, so an
# existing object is never overwritten (a precondition failure = identical bytes
# already published = skipped). The mutable pointers are overwritten last —
# v1/catalog.json last of all: it is the release-completion marker CD's drift
# probe compares, so a partial publish reads as unpublished and is retried.
packctl catalog publish --dir ./dist/packs --bucket emisar-pack-registry
```

The publisher service account (`emisar-pack-publisher`) holds `objectCreator`
only on the immutable prefixes, plus create/delete on the four exact mutable
pointer names above. It can append new artifacts and create new pointer
generations but cannot delete or change history. IAM enforces the append-only
guarantee.

## When CD publishes

In normal operation, CD publishes. A main push sets `packs_release`
(`tools/internal/ci/select.go`) when its diff changes pack sources or the pack
toolchain. If that fast path does not trigger, it sets `packs_release` when the
live `v1/catalog.json` no longer byte-matches the committed
`portal/apps/emisar/priv/packs/catalog.json` or cannot be read at all. After
exact-head CI passes, `packs-publish` in `.github/workflows/cd.yml` builds
against the live catalog and publishes through the protected-main
`pack-registry-production` environment. Pushing the signed commit is the
publication decision; the environment has no second reviewer.

`./run check packs` rehearses that job before the push, and CI runs it on every
pack or pack-toolchain change. It fetches the live catalog, builds against it,
requires the result to be the committed catalog, and runs
`packctl catalog publish --check` on the built tree. If the live catalog is
missing or malformed, the check rehearses against the committed one, as the job
itself repairs that state. A registry that cannot be reached fails the check.
Two failures it exists to catch before main moves:

- `immutable object … already exists with different bytes`: the tree builds an
  object the registry already serves with other content. For a schema, bump
  `SchemaArtifactVersion` (`runner/internal/catalog/schema.go`) and the three
  `$id`s; published schema bytes are never replaced.
- `the registry tree built against the published catalog is not the committed
  catalog`: the committed catalog was built from another history, or the
  checkout is behind the registry. Bring the checkout up to date first; a sync
  from behind writes a catalog that moves a published pack backwards.

The drift probe makes publication level-triggered on registry state rather
than edge-triggered on one push's diff. When a pack-changing push's CD run
fails, is cancelled, or its approval wait is superseded, the next green main
push raises the release again with no new pack change needed. Before the
probe, exactly that stranded 12 packs between 2026-07-29 and 2026-07-31.
When the registry already serves the committed bytes, no publish is
triggered. To inspect a suspected drift by hand:

```bash
curl -fsS https://registry.emisar.dev/v1/catalog.json \
  | jq -r '.packs[] | "\(.id)@\(.version)"' | sort > /tmp/live-versions.txt
for f in packs/*/pack.yaml; do
  awk '/^id:/{id=$2} /^version:/{v=$2} END{print id"@"v}' "$f"
done | sort | diff /tmp/live-versions.txt -
```

A non-empty diff means the registry is stale. Any main push (or a manual
publish, above) republishes it; watch the CD run through publication.

## Verify

```bash
# The published content hash for a pack must equal its local validate hash.
emisar pack validate ./packs/redis          # prints "hash: sha256:…"
curl -fsS https://registry.emisar.dev/v1/catalog.json \
  | jq -r '.packs[] | select(.id=="redis") | .content_hash'

# Round-trip the published tarball back to the same hash.
pack_verify_dir=$(mktemp -d) &&
  curl -fsS "$(curl -fsS https://registry.emisar.dev/v1/catalog.json | jq -r '.packs[]|select(.id=="redis").tarball_url')" \
  | tar -xz -C "$pack_verify_dir" && emisar pack validate "$pack_verify_dir"
```

## Retiring older versions (security / critical fix)

Retirement is for a **security or critical-correctness fix only, never a
routine version bump.** A safe-but-outdated version keeps working (operators
update at their own pace, and the portal nudges them without blocking);
retiring it needlessly fails the whole fleet closed and buries operators in
reviews.

When a shipped pack version carries a genuine security hole or critical defect,
retire every older version so a runner still advertising an old version
fails closed at dispatch.
You author retirement in the pack itself, as a `retired_below` floor in
`pack.yaml`. The decision and its exact floor then live in the pack's git
history, get reviewed in the PR, and ship through the normal publish. It needs
no portal deploy: each portal instance refreshes on a ten-minute timer and
starts refusing the retired version after its own next successful refresh.
The same mechanism gives power to whoever can write the catalog a portal
reads. They can set, lower, drop, or raise floors, authorize bytes already
installed on a host, and choose the risk and kind that policy evaluates for
those bytes. They still cannot install bytes, bypass the runner's descriptor
and argument checks or local admission, or erase audit.

```yaml
# 1. Fix the pack, BUMP its version, and declare the floor in packs/redis/pack.yaml.
#    Everything strictly below retired_below is retired; the current version must
#    be at or above it (the build rejects current < retired_below). To retire
#    every older version, set retired_below to the new current version.
version: 0.2.4         # was 0.2.3
retired_below: 0.2.4   # 0.2.3 and earlier are now retired
```

```bash
# 2. Rebuild against the live catalog and regenerate the BUNDLED catalog in the
#    SAME commit as the pack edit. `pack sync` fetches the live catalog, builds
#    with --previous (which enforces the monotonic floor: the build refuses to
#    LOWER or DROP an already-published retired_below), copies the result to
#    portal/apps/emisar/priv/packs/catalog.json (the portal's boot seed, so a
#    fresh VM carries the floor before its first refresh), and runs the focused
#    catalog tests. Old tarballs stay installable — retirement blocks dispatch,
#    not installation.
./run pack sync redis --fix

# 3. Commit and push. CD's packs-publish job publishes the floor (see "When CD
#    publishes"). If a retirement cannot wait for CD, the release owner may
#    publish the tree that sync built by hand first (see "Publish"), then commit
#    and push that same tree.

# 4. Verify in a test account after the next refresh (no deploy needed): a
#    runner pinned to the retired version now blocks with `pack_retired` at
#    dispatch, telling the operator to update the pack (an admin can still
#    explicitly re-trust the retired version on the Packs page — a deliberate,
#    audited override).
```

The build keeps the floor monotonic relative to the catalog supplied through
`--previous`: once `retired_below` is present there, the build refuses to lower
or drop it. That is why the procedure above always fetches the live catalog.
The portal does not re-enforce or detect the floor at runtime: a structurally
valid catalog that lowers or drops a floor is served as is, with no warning.
The publication procedure and write access to the bucket are
what hold the floor.

## Installing a specific version

`emisar pack install <name>=<version>` installs one published version by name,
resolving `<registry>/packs/<name>/versions/<version>/pack.tar.gz`. The registry
resolves only the version in the pack's current catalog entry and the versions
still in its history (`previous_versions`, normally up to three eligible prior
versions); anything older returns 404. Take the version and its hash from the
current catalog:

```bash
emisar pack install redis=<version> --hash sha256:<hash> --dest /etc/emisar/packs
```

A version outside that window installs from its immutable tarball URL with the
matching hash: `emisar pack install <tarball_url> --hash sha256:<hash>`.

The version window keeps the last few published versions of each pack
auto-trusted, so a runner on a slightly older shipped version dispatches
without landing in pending review.

Retired versions are a break-glass case. A retired version is still
installable (the immutable tarball is permanent) but is not dispatchable
without an admin override: the defense sits at the trust gate, not at
installation. To pull a retired tarball directly, use its content-addressed
GCS URL from a prior catalog generation (see Rollback for listing generations):

```bash
gcloud storage cat gs://emisar-pack-registry/v1/catalog.json#<generation> \
  | jq -r '.packs[]|select(.id=="redis").tarball_url'
```

## Serving domain (registry.emisar.dev)

The pack registry's canonical base is `https://registry.emisar.dev`, the
vendor-neutral serving domain. The shared HTTPS load balancer routes that host
straight to the same bucket (`infra/pack_registry.tf` and the host rule in
`infra/load_balancer.tf`), so every object path resolves identically at both
bases (`…/v1/catalog.json`). `packctl` writes `registry.emisar.dev` tarball URLs
into the catalog it builds (`defaultRegistryBaseURL`), and the portal refreshes
and pins against the same base (`EMISAR_PACK_CATALOG_URL` / the `runtime.exs`
default). The direct `storage.googleapis.com/emisar-pack-registry` URL is an
administration backing endpoint, not a customer-facing catalog base.
`packctl catalog publish` writes through the authenticated GCS API endpoint
(`DefaultGCSEndpoint`).

Do not publish unless the authoritative DNS records, managed certificate, and
load-balancer host rule are healthy. A publish writes the canonical base into
immutable tarball URLs, so first verify that the domain serves. The catalog
object is not the gate: a missing or malformed pointer is exactly what a
publish repairs, and CD's `packs-publish` preflight enforces the same split.

```bash
dig registry.emisar.dev A +short
dig registry.emisar.dev AAAA +short
curl -sS -o /dev/null -w '%{http_code}\n' https://registry.emisar.dev/v1/catalog.json
```

A `200` (healthy catalog) or `404` (missing pointer, which publishing restores)
both prove the serving path; a transport failure or any other status means the
domain itself needs repair before publication.

The A/AAAA and Certificate Manager authorization records live in `infra/dns.tf`.
The certificate must be ACTIVE before publication. The build rebuilds carried
`previous_versions` history against the canonical base from content-addressed
paths; do not hand-edit catalog URLs.

## Rollback

Immutable objects are never rolled back; they are content-addressed and
permanent. Only the mutable pointers can regress, and bucket versioning keeps
a bounded window of recent generations. Restore each document and its facade
alias from the same chosen generation. Restore the facade first and
`v1/catalog.json` last so the completion marker cannot advertise a half-restored
registry:

```bash
gcloud storage ls -a gs://emisar-pack-registry/v1/catalog.json
gcloud storage cp 'gs://emisar-pack-registry/v1/catalog.json#<generation>' \
  gs://emisar-pack-registry/packs.json
gcloud storage cp 'gs://emisar-pack-registry/v1/catalog.json#<generation>' \
  gs://emisar-pack-registry/v1/catalog.json
```

If a bad suggest index shipped, restore `packs/suggest.json` before
`v1/suggest.json`; when restoring both documents, restore the suggest pair
before the catalog pair so `v1/catalog.json` remains the last write.
