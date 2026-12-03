---
name: wire-protocol
sources: [runner/internal/cloud, runner/internal/attest, mcp/internal/attest, portal/apps/emisar_web/lib/emisar_web/runner_socket.ex, portal/apps/emisar_web/lib/emisar_web/runner_socket_drain.ex]
updated: 2026-12-03
---

# Runner wire protocol

The runner and portal communicate over one TLS websocket initiated by the
runner. The portal never opens a connection to a runner. Every message is a JSON
object with `type` and `protocol_version`; action-correlated messages also carry
`request_id`. The portal generates each ID and the runner treats it as an opaque
correlation value: 1 to 64 ASCII base64url characters (`[A-Za-z0-9_-]`). The
runner rejects values outside that stable safety boundary before lookup,
logging, acknowledgement, or in-memory retention.

Protocol version: **1**.

Unknown message types and unknown fields inside known messages are tolerated so
additive changes do not break an older peer. Every known message requires the
exact supported protocol version; a missing or different version closes the
session before the message is handled. Security-sensitive known fields use their
exact lowercase JSON names; case aliases are rejected.

## Trust boundaries

- TLS plus the persisted runner bearer token authenticate the websocket. There
  is no HMAC or signed session layer on top of TLS.
- The portal is authoritative for account scope, policy, approval, and audit.
- When signed dispatch is enforced, the customer CA is authoritative for the
  exact `run_action` execution intent. The portal relays that attestation but
  cannot forge or alter one that an honest runner will accept.
- Runner state, progress, and results are authenticated hop by hop by the TLS
  connection. End-to-end runner result signing is deferred.

## Connection lifecycle

```text
runner --(TLS connect with bearer token)--> portal
runner --(runner_state)-------------------> portal
portal --(run_action)---------------------> runner
runner --(action_started)----------------> portal
runner --(action_progress...)------------> portal
runner --(action_result)-----------------> portal
portal --(ack_result)---------------------> runner
runner --(heartbeat...)------------------> portal
```

The bootstrap auth key is exchanged through `POST /runner/register` for a
per-runner token, which is persisted owner-only. Every websocket upgrade then
uses that bearer token. Revoking the key or token makes the next registration or
upgrade fail.

Both HTTP bodies obey the same additive rule as the websocket frames: the runner
ignores fields it does not know, so the portal may grow either response without
coordinating a runner release. That matters especially for `register`: a host
reaching it has no cached token to fall back on, so a rejected response
is an enrollment that cannot complete at all. A bounded body and exactly one
JSON document are still required.

**Token rotation.** A token carries a 90-day life and a `refresh_after` the
runner persists beside it. Once that passes, the runner exchanges the token for
a successor over `POST /runner/token/refresh`, authenticated by the token
itself, with no enrollment key and no host access, so a leaked token
stops working without anyone touching the machine. The portal answers `409
not_due` before then, and the outgoing token stays valid for a grace window
after its successor is minted, so a runner that receives one and fails to
persist it still reconnects and tries again. Refresh failure of any kind leaves
the runner on its existing token; it never blocks a connect.

**Operator-requested rotation.** A runner advertising
`credential_rotation_supported: true` accepts a `refresh_credentials` frame
for its cached token. The portal first records a durable rotation request so
that credential is eligible for an early refresh. It delivers the request to
the authenticated connection and repeats it while pending on later runner
state/heartbeat messages. An offline runner receives it after reconnecting.

```json
{
  "type": "refresh_credentials",
  "protocol_version": 1,
  "token_prefix": "rnrtok-abcde"
}
```

`token_prefix` is the complete 12-character non-secret identifier (`rnrtok-`
plus five characters), not a token. The runner ignores missing, partial, or
nonmatching prefixes. For a matching credential whose refresh time is still
ahead, it persists a due-now `refresh_after` before ending the socket session.
The ordinary reconnect path performs the refresh; in-flight actions continue.
A failed credential-store write keeps the existing session and is retried.
Repeated requests for an already-due credential do not end its session or
reset its hourly refresh retry deadline. The persisted deadline also survives a
process restart. Rotation is complete only when the successor is used, not
when the request is queued or a successor is minted.

**Token expiry.** A token past its `expires_at` is refused wherever it is
presented: the websocket upgrade and `POST /runner/token/refresh` both answer
`401 {"error":"token_expired"}`, so a leaked credential cannot renew itself and
a retired one stops working when its grace window closes. `401` is
the recoverable shape on purpose: the runner discards its cached token and exits.
When its supervisor starts it again, it attempts registration if an enrollment
key remains configured. A spent single-use key recovers only the original
external ID while the key remains eligible. If the key is absent, expired, or
revoked, an operator must supply a fresh key.

A token with **no** `expires_at` never expires, and that is every token minted
before rotation existed. Those runners run a build with no refresh path, so
enforcement deliberately leaves them alone rather than expiring a fleet on the
same day; they gain an expiry by rotating, once their host is on a runner that
can ask. A runner or account disabled at the same time keeps its own
`403`. That verdict is recoverable by re-enabling, and a `401` would wrongly
send the runner off to re-register instead.

The runner uses configured `runner.id`, or its current hostname by default, as
its `external_id`. `POST /runner/register` requires that nonblank,
at-most-255-character value and returns
`400 {"error":"invalid_external_id"}` without consuming the enrollment key when
it is missing or invalid. Reconnects from the same host present the same value;
an ephemeral replacement with a new hostname enrolls as a new runner.
MCP runner references derive their identity suffix as the first 32 lowercase
hex characters of `sha256(external_id)`; the full external ID is never exposed
to MCP.

On disconnect the runner reconnects with bounded exponential backoff and sends a
fresh `runner_state`. In-flight actions continue and queue progress/results for
the next connection. Heartbeats let the portal expire half-open sockets. A
`heartbeat` frame carries one field beyond the envelope, `action_load`: the
number of runs in flight on the runner when it was sent. The portal records it
with the heartbeat for the runner's live status.

The portal sends `shutdown` before lifecycle-driven disconnects. A reversible
disable uses `reason: "runner_disabled"`; the runner retains its bearer token and
retries with bounded backoff. While disabled, websocket upgrades and
`POST /runner/token/refresh` return `403 {"error":"runner_disabled"}`; the
runner keeps its current token on that refresh answer and retries later. Enabling the same runner lets the next retry
connect without a host restart. A tenant-wide disable uses the same retryable
behavior with `reason: "account_disabled"` and
`403 {"error":"account_disabled"}` on both routes; its runners recover with their existing
tokens after the account is enabled. Deleting the runner uses terminal
`reason: "runner_revoked"`; invalid or removed credentials return `401`, the
runner discards the cached token, and the process stops rather than retrying a
revoked identity. `reason: "cloud_shutdown"` is also retryable; a portal node sends it only to the
runner sockets connected to that node when it shuts down, so during a rolling
deploy runners on the other nodes stay connected and only the draining node's
runners reconnect (to a remaining node). `reason: "runner_version_unsupported"`
is terminal until the binary is upgraded.

## `runner_state`

Sent after every connection and pack reload. The complete encoded frame must not
exceed 4 MiB (4,194,304 bytes); runners validate that before sending. The
message contains the runner version, hostname, group, labels, complete
pack/action advertisement, signature-enforcement state, trusted CA IDs, and
maximum attestation age. `enforce_signatures` and `max_attestation_age_seconds`
are persisted; `signing_ca_ids` currently is not, so the console cannot answer
which CA a runner trusts. Ask the host: `emisar state` prints the
`runner_state` catalog, admission, and signing fields this runner would
advertise, `signing_ca_ids` included. It omits `credential_rotation_supported`,
which only a connected client sets.

`credential_rotation_supported` is advertised by a connected client whose
dialer supports durable, operator-requested credential refresh. An absent or
false value does not promise support for the `refresh_credentials` message.

Every action descriptor includes `primary_executable_available`. A new runner
sets it to `false` and includes the bounded `missing_executable` name when the
program it would start does not resolve on the runner process's `PATH`. The
descriptor remains in the complete advertisement so exact trusted-manifest
comparison is unchanged; availability can only remove that action from
executable targets. Older runners omit the field and remain compatible. This is
a narrow startability fact, not a full health promise: credentials, sockets,
listeners, and commands invoked inside `/bin/sh -c` still require pack setup and
functional verification. The runner refreshes the advertisement after reload
and when this executable evidence changes.

Every loaded descriptor also includes the literal boolean `admission_allowed`,
computed from one local allow/deny and risk-ceiling policy snapshot. Denied
descriptors remain in the complete advertisement: admission is mutable host
evidence outside the trusted descriptor identity, distinct from executable
readiness. Portal first verifies the exact trusted hash and complete descriptor
set, then removes actions with either evidence set to false. Missing admission
evidence from older runners is unknown and rolling-compatible; malformed present
values fail closed. Re-advertisement clears stale evidence when a field is absent.
The runner still rechecks admission immediately before every execution.

The optional `degraded_packs` array names installed packs the runner's loader
skipped (unparseable or invalid on disk): each entry carries the pack
directory's basename as `pack` (the manifest may not have parsed, so no pack
id is guaranteed) and a `reason` bounded to 500 bytes. The portal stores it so
the console and MCP diagnostics can say "pack X failed to load on runner Y"
instead of the pack silently missing from the catalog. Additive: an older
portal ignores the field, and an older runner never sends it.

```json
{
  "type": "runner_state",
  "protocol_version": 1,
  "version": "0.10.0",
  "hostname": "dbcas103",
  "group": "cassandra",
  "labels": {"datacenter": "dc1", "rack": "rack3"},
  "credential_rotation_supported": true,
  "enforce_signatures": true,
  "signing_ca_ids": ["ca-prod-2026"],
  "max_attestation_age_seconds": 86400,
  "degraded_packs": [
    {"pack": "cloud-init", "reason": "packs: parse pack.yaml: yaml: unmarshal errors"}
  ],
  "packs": {
    "cassandra": {
      "version": "1.4.0",
      "hash": "sha256:7a65c099fe1d3c8d2b250d211d4792ec1e3919b87f49ffb998ee6e4366b4b6fe"
    }
  },
  "actions": [
    {
      "id": "cassandra.nodetool_status",
      "pack_id": "cassandra",
      "title": "Cassandra ring status",
      "summary": "Reports node state and ownership for the Cassandra ring.",
      "kind": "exec",
      "risk": "low",
      "description": "Runs nodetool status and returns the bounded result.",
      "side_effects": [],
      "args": [],
      "primary_executable_available": true,
      "admission_allowed": true
    }
  ]
}
```

Runner advertisements prove deployment only. MCP model-facing descriptors come
from the trusted manifest for the exact pack hash, the manifest the account
currently trusts, whether that trust was auto-pinned from the configured
published catalog or decided by an operator. A mismatch excludes that
runner/action from execution. Timeout and output-cap limits are not
advertised: the runner enforces them locally from the loaded pack YAML, and
the trusted manifest owns every execution semantic the portal reasons about.

## `run_action`

```json
{
  "type": "run_action",
  "protocol_version": 1,
  "request_id": "req_0000000000000000000000",
  "operation_id": "op_724NN9NMDZ1T76NARWCKM5A0D6",
  "action_id": "cassandra.nodetool_status",
  "expected_pack_hash": "sha256:7a65c099fe1d3c8d2b250d211d4792ec1e3919b87f49ffb998ee6e4366b4b6fe",
  "pack_ref": "cassandra@1.4.0/sha256:7a65c099fe1d3c8d2b250d211d4792ec1e3919b87f49ffb998ee6e4366b4b6fe",
  "args": {"host": "127.0.0.1", "port": 7199},
  "reason": "Confirm ring health before rerolling the canary.",
  "attestation": {
    "version": "emisar-attestation-v5",
    "tool": "run_action",
    "portal_origin": "https://emisar.dev",
    "action_id": "cassandra.nodetool_status",
    "pack_ref": "cassandra@1.4.0/sha256:7a65c099fe1d3c8d2b250d211d4792ec1e3919b87f49ffb998ee6e4366b4b6fe",
    "args_sha256": "...",
    "runner_refs": ["cassandra-dbcas103~8e9a70d2d45a1f23c8b4ae63da1384f1"],
    "reason": "Confirm ring health before rerolling the canary.",
    "evidence_sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "expected_sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    "operation_id": "op_724NN9NMDZ1T76NARWCKM5A0D6",
    "nonce": "0123456789abcdef0123456789abcdef",
    "issued_at": "2026-07-14T12:00:00Z",
    "sig": "...",
    "cert_chain": ["<standard-base64 DER leaf>", "<optional intermediate>"]
  }
}
```

Portal-originated unsigned dispatches may include an `opts` object with
`timeout_ms`, `max_stdout_bytes`, and `max_stderr_bytes`. Values are positive
integers, and each name carries its unit the way `duration_ms` and
`max_attestation_age_seconds` do elsewhere in this protocol. The field was
`timeout` in nanoseconds, matching Go's `time.Duration` JSON encoding, an
internal representation leaking onto a wire contract, where a caller sending
`30` meaning seconds got 30 nanoseconds and was clamped with no error anywhere,
because the portal validates this envelope as positive integers and knows
nothing of units. The portal validates it before persistence and the runner
clamps each value to the action's declared override bounds. Attested MCP dispatches never
carry overrides: the runner rejects them because they are not part of the signed
execution intent.

### Exact arguments

The portal relays the exact UTF-8 JSON value bytes from the MCP
`run_action.args` object. It does not reconstruct them from JSONB. The runner
rejects missing/non-object arguments, duplicate keys at any depth, case aliases
of known fields, invalid UTF-8, unpaired surrogates, more than 64 levels of JSON
nesting, arguments over 32 KiB, and a complete message over 128 KiB. It decodes
numbers with `UseNumber`; values above 2^53 are never converted through
`float64`.

### Signed action attestation v5

The runner also accepts the same envelope fields in `emisar-attestation-v6`,
which requires ML-DSA-65 throughout the certification path and signs the v6
version into the claim. The bridge carries v6 in bounded request metadata.
Runners with `signing.require_post_quantum` reject v5. See
[the signed dispatch contract](signed-dispatch.md#post-quantum-dispatch).

For v5 the bridge sends `Emisar-Attestation` as unpadded base64url of the bounded JSON
envelope. The portal accepts at most 16384 encoded header bytes, compares its
fields with the authenticated request, and relays the decoded envelope unchanged.
The Ed25519 or ECDSA P-256 leaf-key signature covers fixed JSON binding:

- literal version and tool name;
- canonical portal origin;
- exact action ID and immutable `pack_ref`;
- SHA-256 of the exact argument bytes;
- canonical sorted complete `runner_refs`;
- exact reason;
- SHA-256 of the approver-facing `evidence` and `expected` narrative;
- operation ID, nonce, and RFC3339 issuance time.

The narrative is bound by digest and never relayed: the two fields together run
to 6,000 characters against the 16 KiB envelope budget. Both are optional and both
are always hashed, so an absent one signs as the digest of the empty string.
That is what binds "the bridge sent no justification", denying a control plane
the chance to invent one. A verifier therefore takes `evidence_sha256` and
`expected_sha256` from the envelope rather than recomputing them from text it
does not have.

An enforcing runner verifies the presented certificate chain against its
configured trust anchors, applies the emisar certificate profile
(`emisar-x509-profile-v1`), then checks local group/label scope, origin,
freshness, durable nonce replay, exact local pack bytes and action membership,
argument digest, all delivery fields, and its own external-ID-derived target
suffix immediately before execution. Pack verification and execution use the
same immutable registry snapshot, so a concurrent reload cannot swap the action
between the gate and process start.

Unsigned portal/operator/runbook dispatch is accepted only when signature
enforcement is disabled. There is no compatibility mode for earlier attestation
formats.

## Start, progress, and result

`action_started` confirms that the runner durably reserved the dispatch,
passed its signature and pack-trust gates, and is entering the execution
engine. It is sent before any progress or terminal result. A still-active
handler repeats the message after reconnect so the portal can recover a quiet
run without relying on output as an implicit acknowledgement.

`action_progress` carries a monotonically increasing sequence, stream, and one
already-redacted, valid-UTF-8 output chunk. The runner normalizes invalid bytes
after redaction and before progress emission, parsing, audit hashing, or byte
counting, so every downstream representation uses one byte stream. U+0000 is
valid UTF-8 and survives that normalization, but the portal's database refuses
it, so the portal stores a NUL in a chunk or stream name as U+FFFD, strips it
from a result's `event_id`, and refuses structured output that carries one
(`validation_failed`).

**`seq` counts messages, not output lines.** A chunk holds as many consecutive
same-stream lines as accumulated while an earlier message was still waiting to
go out, bounded at 32 KiB. So a runner whose socket keeps up still sends each
line on its own, and one that falls behind ships the backlog together instead
of making the portal write a row per line. The portal stores one event per
message and compares its count against the result's `progress_chunks`, which
counts the same messages; a merged chunk therefore never reads as omitted
output. Because the portal deduplicates a replayed message on
`(request_id, seq)`, the bytes behind a seq never change once that message has
been handed to the transport. Larger text and JSON emissions are split at UTF-8
boundaries before queueing. The byte bound leaves room for worst-case JSON
escaping within the portal's 256 KiB encoded event-payload limit.

`action_result` is emitted after the process exits or the runner refuses the
call, and is replayed across reconnects until the portal returns `ack_result`.
If the portal's own persistence fails after it received the result, it sends a
`finalize_failed` error frame (portal to runner) naming the `request_id`; the
runner replays that one durable terminal result once on the same socket, so a
transient persistence fault recovers without waiting for a reconnect. The
reconnect replay remains the backstop. A portal-originated error frame carries
one fixed, bounded, operator-safe message per `code`, safe to write to a runner
log. It never echoes the internal failure reason, changeset, arguments,
attestation, output, or credentials. The `code` and `request_id` are the whole
correlation contract, and every rejection sharing a code is indistinguishable on
the wire. The portal sends three codes:

| Code | Sent when | `request_id` | Runner response |
| --- | --- | --- | --- |
| `bad_envelope` | a frame is not one JSON object with a `type` | none | logs it |
| `runner_state_failed` | the portal could not ingest a `runner_state` | none | logs it and does not resend that state |
| `finalize_failed` | the portal could not persist an `action_result` | the result's | replays that result once on the same socket |

There is no acknowledgement for an accepted `runner_state`.

The runner-to-portal direction has its own vocabulary, and the portal relies on
one code: `concurrency_cap_reached` means the runner is already at
`MaxConcurrentRuns` and did not start the dispatch, so the portal REQUEUES that
run rather than failing it. Treat it as a contract, not a diagnostic; the wire
golden pins it.

The portal finalizes an `action_result` idempotently. The result carries
terminal status, exit code, duration, emitted stream byte counts, total and dropped progress-chunk counts,
truncation flags, masked executed command, reason, and the
local audit event ID. Per-rule redaction hit counts exist in the runner's
local journal only. They are not on the wire, so "was anything masked in
this run, and by which rule" is an on-host question. A successful action with an opted-in `output.schema` also
carries `structured_output`: one JSON object, validated after runner-side
redaction and bounded to 8 KiB, 16 nesting levels, and 1,024 values. It is
omitted for every non-success result and every action without an output schema.
If the terminal or refusal event could not be persisted, `event_id` is absent
and `local_audit_failed` is true; the action's actual status does not change.
The remote executed command is at most 16 KiB of valid UTF-8 and sets
`executed_command_truncated` when shortened; the local runner audit keeps the
full masked command.
Raw output bytes are not repeated in the terminal message, and neither are
digests of them: the wire carries counts only. The emitted byte counts cover
every normalized, redacted byte admitted by the action's output caps, and
truncation flags disclose bytes omitted at those caps. Neither says that every
emitted chunk reached the portal. That is the `output_complete` question below.
Output digests live in the runner's local journal, which is the only place a
byte-level integrity question can be answered. The portal accepts unique chunks idempotently,
keeps later chunks even when an earlier one was lost, and persists
`output_complete` only when its accepted count matches the runner's total and
the runner reports no local drops.

Stable result statuses are `success`, `failed`, `error`, `validation_failed`,
`unknown_action`, `timed_out`, `blocked_by_admission`, `cancelled`,
`pack_hash_mismatch`, and `signature_invalid`.

For an otherwise-successful action, required JSON parse failures, output
truncation, typed-result complexity/size failures, and schema mismatches use
`validation_failed`. Timeout, cancellation, start failure, and an unsuccessful
exit retain their execution status and never carry a structured result.

For `validation_failed`, `reason` is a fixed code: `argument_invalid`,
`reason_required`, `output_invalid_json`, `output_truncated`,
`output_schema_unavailable`, `output_schema_mismatch`, `output_too_large`,
`output_too_complex`, `output_redaction_invalid_json`, or
`output_redaction_exceeded_limit`. Redacted human diagnostic detail remains in
`error` and the local audit. Portal stores a recognized code separately for MCP;
missing, malformed, and unrecognized reasons never become model-facing text or
prevent finalization merely because the optional code is unknown. Portal-side
output rejection uses its own classification against the trusted snapshot.

Results are authenticated by the runner websocket, not end-to-end signed. The
portal must not describe them as CA-verified runner receipts.

## Cancellation and acknowledgement

`cancel` names a `request_id`. If the action is running, the runner terminates it
with the configured grace period and still emits one terminal result. A cancel
that loses the race with completion is a no-op.

`ack_result` confirms durable portal receipt of an `action_result`. The runner
records the acknowledgement in its durable dispatch log so it need not resend
that result after reconnect. A lost acknowledgement can cause a duplicate
result; the portal reapplies neither output nor terminal state.

## Replay and failure behavior

The portal uses one stable `request_id`, `operation_id`, and dispatch digest for
delivery retries. The runner replay store binds that tuple before execution.
An identical duplicate returns the recorded in-progress or terminal state; the
same identifiers with different facts are refused. Replay records and signed
nonces are durable and bounded. Only one runner process may own a replay/nonce
store at a time.

If a host crashes after process start but before a terminal result is durable,
the runner reports status `failed` with reason `execution_outcome_unknown` after
restart and never executes that tuple again automatically. This is the
boundary for external side effects.

Malformed or oversized messages, invalid signatures, pack mismatches, replay
conflicts, and admission failures execute nothing and produce bounded errors
without echoing arguments, output, credentials, certificates, or signatures to
logs. A message rejected at the decode layer that still carries a usable
`request_id` is also journaled as a refusal and answered with a terminal
`failed` result (reason `dispatch_undecodable`), so the portal attributes the
run instead of waiting for its dispatch timeout; only a message too corrupt to
yield a `request_id` is dropped silently.

## Limits

The runner enforces these:

| Item | Limit |
| --- | ---: |
| Complete `run_action` message | 128 KiB |
| Correlation `request_id` | 1 to 64 ASCII bytes |
| Exact `args` object | 32 KiB |
| JSON nesting | 64 levels |
| Runner refs in one signed action | 16 |
| Concurrent actions per runner | 8 (fixed) |

The concurrency cap is a compiled constant: no config key, flag, or environment
variable changes it.

The `Emisar-Attestation` HTTP header never reaches the runner: it rides the
bridge-to-portal hop, and both the bridge and the portal bound it at 16384
encoded bytes (see [Signed action attestation v5](#signed-action-attestation-v5)).
The runner receives the decoded envelope inside `run_action`, under the message
limit above.

The portal enforces its own bounds on the same wire, and several of them decide
what a runner's peer really accepts:

| Item | Limit | Past it |
| --- | ---: | --- |
| Any inbound frame | 4 MiB | the transport closes with 1009 |
| No inbound frame at all (transport inactivity) | 60 s | the transport closes with 1002 |
| `request_id` on `action_started`, `action_progress`, `action_result`, and any `error` that carries one | exactly `req_` + 22 base64url characters | close 1002 |
| `error` frames per connection | 100 | close 1008 |
| `runner_state` frames per connection | 100 | close 1008 |
| No heartbeat or `runner_state` while other frames keep arriving (application heartbeat) | 90 s | normal close 1000 |
| Progress rows per run | 50,000 | chunk refused; the run continues |
| Progress bytes per run | 64 MiB | chunk refused; the run continues |
| One `action_progress` payload | 256 KiB | frame rejected |
| `degraded_packs` entries per `runner_state` | 32, `pack` cut to 80 characters, `reason` to 500 | extra entries dropped |
| Acknowledgement dedup window per socket | 5,000 request IDs | oldest IDs evicted |

The `request_id` shape needs the most care: the documented boundary above is what
the runner will accept from any portal, but the portal only ever mints `req_`
plus 22 base64url characters and closes the socket on anything else, so an
independent implementation must echo the ID it was given rather than normalize
it. `concurrency_cap_reached` is exempt from the error-frame budget only when
it names a dispatch the portal sent to that runner. A saturated runner
reporting honest back-pressure is following the contract, and its rate is
bounded by the portal's own dispatch rate. A cap frame the portal cannot
correlate (no request ID, or one it never issued to that runner) spends the
budget like any other error frame and writes no audit row: the budget exists for
a runner looping errors into the account's audit trail, and an uncorrelated
back-pressure claim is not an audit fact.

Close codes are the only verdict a runner gets, so the vocabulary is contract:

| Code | Meaning |
| ---: | --- |
| 1002 | unsupported `protocol_version`, a `request_id` outside the portal's shape, or no inbound frame for 60 s |
| 1008 | connection lease superseded, heartbeat lease expired, the identity connected from another process, or the error-frame or `runner_state` budget exhausted |
| 1000 | normal close: heartbeat silence past 90 s, or the portal finishing a drain or shutdown |
| 1009 | an inbound frame over 4 MiB |
| 1011 | the portal could not establish connection ownership |
| 1013 | this runner identity already has a live connection (typically a cloned data directory) |

The runner treats every close as reconnectable and backs off; a terminal verdict
reaches it only through a `shutdown` frame's `reason`. So a 1013 repeats until
one of the two hosts sharing the identity is given its own data directory.

The code in `mcp/internal/attest` and `runner/internal/attest` is
byte-identical and checked from repository CI, so both derive the same fixed
vectors.
