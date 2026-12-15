// Package config loads and validates the runner configuration file.
package config

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"strings"

	"github.com/andrewdryga/emisar/runner/pkg/actionspec"
)

// MaxPreviewBytesLimit caps events.max_preview_bytes.
//
// One event line carries a stdout AND a stderr preview, and JSON escaping can
// expand a byte up to sixfold (a control byte becomes \u00XX), so at 64 KiB
// each the previews alone can take ~768 KiB of audit.MaxLineBytes (1 MiB), the
// ceiling both the tail reader and the hash-chain verifier scan with. The rest
// of the line is no small envelope: it also carries the request's args, the
// rendered argv and command, and the reason. The journal writer, not this
// limit, keeps every line under the ceiling by emptying bulk fields (previews
// first) and naming them in the event's omitted_fields.
//
// Refused rather than clamped: an operator who asked for megabyte previews is
// asking for previews the journal would then drop from every line, and this
// is the audit trail of a security product. Fail at load, say why.
const MaxPreviewBytesLimit = 64 * 1024

// MaxHeartbeatEveryLimit caps cloud.heartbeat_every at 45 seconds.
//
// The control plane closes a socket 90 seconds after the last heartbeat frame,
// and nothing else on the wire refreshes that watchdog. A wider interval means
// the runner connects, is closed mid-session, reconnects, and is closed again —
// forever, with no message on either end naming the config key. 45s keeps the
// paired 30s default plus a missed frame inside the watchdog.
//
// Refused rather than clamped, like events.max_preview_bytes: an operator who
// widened this on a metered link is asking for something that never connects,
// so say it at load.
const MaxHeartbeatEveryLimit = actionspec.Duration(45e9)

// MaxAttestationAgeLimit caps signing.max_attestation_age at one week.
//
// The window is the replay exposure of a signed dispatch AND the retention of
// the nonce journal that detects the replay. That journal is bounded (100k
// fresh entries), so a very wide window does not merely weaken replay
// protection — it eventually fills the journal, at which point the runner
// refuses EVERY signed dispatch. A week is far past any legitimate
// offline-queueing need and stays clear of that cliff.
//
// Refused rather than clamped, like events.max_preview_bytes: an operator who
// asked for a month-long window is asking for something that breaks dispatch
// later, so say it at load.
const MaxAttestationAgeLimit = actionspec.Duration(7 * 86_400e9)

// SchemaVersion is the currently supported config schema version.
const SchemaVersion = 1

// Config is the on-disk runner configuration. The runner has no HTTP
// listener; all commands arrive over an outbound websocket to the control
// plane.
type Config struct {
	SchemaVersion int `yaml:"schema_version"`

	// Source is the absolute path Load read this config from. Its directory
	// is the install's config root — runner.env and the operator's pack
	// credentials sit beside config.yaml — so callers protecting the runner's
	// own state need it, and no relative path in the file identifies it.
	// Never decoded: KnownFields rejects a `source:` key in the document.
	Source string `yaml:"-"`

	Runner    Runner    `yaml:"runner"`
	Cloud     Cloud     `yaml:"cloud"`
	Paths     Paths     `yaml:"paths"`
	Execution Execution `yaml:"execution"`
	Admission Admission `yaml:"admission,omitempty"`
	Signing   Signing   `yaml:"signing,omitempty"`
	Events    Events    `yaml:"events"`
	Redaction Redaction `yaml:"redaction"`
}

// Signing is the bridge-attested-dispatch gate: the strongest defense against
// a compromised control plane. When enforce_signatures is on, the runner runs a
// dispatch ONLY if it carries a valid attestation whose Ed25519, ECDSA P-256 or ML-DSA-65
// leaf key is vouched for by a certificate signed by one of the trusted CAs —
// so the cloud can relay a customer-authorized bridge's signed action but can
// never originate one itself.
// The runner ALSO advertises this to the cloud, which then disables its own
// (operator/runbook) dispatch to this runner.
//
// Each signed attestation binds the complete execution intent, including the exact
// argument, evidence, and expected-value digests and public runner reference set;
// the runner verifies each identity suffix locally. A cert's offline-CA-authored
// scope is an independent group/label ceiling. Trusting one CA instead of every
// leaf key makes onboarding one signature and no runner edits.
type Signing struct {
	EnforceSignatures  bool        `yaml:"enforce_signatures,omitempty"`
	RequirePostQuantum bool        `yaml:"require_post_quantum,omitempty"`
	TrustedCAs         []TrustedCA `yaml:"trusted_cas,omitempty"`
	// MaxAttestationAge bounds how far in the past (or future, for clock skew)
	// a signed dispatch's issued_at may be — it caps replay exposure and the
	// nonce cache. A dispatch queued while the runner was offline longer than
	// this is refused as stale and must be re-issued. Defaults to 24h. This is
	// INDEPENDENT of the cert's own validity window: a long cert TTL must never
	// widen the replay window.
	MaxAttestationAge actionspec.Duration `yaml:"max_attestation_age,omitempty"`
}

// TrustedCA is one certificate-authority public key the runner trusts.
// The offline CA issues short-lived X.509 certificates that vouch for leaf
// signing keys; the runner verifies the presented chain against these anchors,
// applies the emisar certificate profile, then verifies the attestation under
// the leaf key the certificate carries. An anchor is the CA certificate in PEM
// — safe to commit and ship with the rest of the config. The CA PRIVATE key
// stays offline/customer-held and never touches the runner or the portal.
type TrustedCA struct {
	// Name is a display label only — the runner advertises it so an operator
	// can confirm which anchors a host accepts. Trust comes from PEM alone;
	// an omitted name falls back to the certificate's Subject common name.
	Name string `yaml:"name,omitempty"`
	PEM  string `yaml:"pem"`
}

// Runner describes this runner's identity.
//
// ID is the operator's declared handle for this runner: the control plane
// registers it under this value as both its unique name and its identity.
// Unset, both default to the host's hostname — so containers, golden
// images, and hosts with colliding hostnames declare an id instead of
// renaming the OS host. Changing it re-enrolls the host as a NEW runner.
//
// Group is the primary categorization label the runner advertises to
// cloud. Cloud uses it to bucket runners in the UI without operator
// configuration (e.g., "all runners in group cassandra-us-east1").
type Runner struct {
	ID     string            `yaml:"id"`
	Group  string            `yaml:"group"`
	Labels map[string]string `yaml:"labels,omitempty"`
}

// Cloud configures the outbound websocket connection.
type Cloud struct {
	URL              string `yaml:"url"`
	EnrollmentKeyEnv string `yaml:"enrollment_key_env"`
	// AllowInsecure opts in to a cleartext (http/ws) control-plane URL on
	// a non-loopback host. Off by default: plaintext transmits the runner
	// enrollment key in the clear, so it's only permitted for loopback dev or
	// when an operator explicitly accepts the risk.
	AllowInsecure  bool                `yaml:"allow_insecure,omitempty"`
	TokenPath      string              `yaml:"token_path,omitempty"`
	HeartbeatEvery actionspec.Duration `yaml:"heartbeat_every,omitempty"`
	ReconnectMin   actionspec.Duration `yaml:"reconnect_min,omitempty"`
	ReconnectMax   actionspec.Duration `yaml:"reconnect_max,omitempty"`
}

// Paths configures filesystem locations.
type Paths struct {
	DataDir string `yaml:"data_dir"`
	// WorkDir is accepted and ignored. Nothing has ever read it — an action's
	// working directory comes from its own spec (execution.cwd) — but
	// install.sh wrote `work_dir:` into every host's config until 2026-08-06
	// and the loader uses KnownFields(true), so this field is what keeps those
	// configs loading. Deleting it shipped in runner 0.24.0 and crash-looped
	// every host installed before that date until the installer rolled each
	// one back. It leaves only through the deprecation path in
	// .agent/kb/specs/compatibility.md; IgnoredKeys names it so the runner
	// can tell the operator which line to delete.
	WorkDir string   `yaml:"work_dir,omitempty"`
	Packs   []string `yaml:"packs"`
}

// IgnoredKeys names the config keys this runner accepts but never reads — the
// lines an operator can delete. Empty for a config the current installer wrote.
func (c *Config) IgnoredKeys() []string {
	var keys []string
	if c.Paths.WorkDir != "" {
		keys = append(keys, "paths.work_dir")
	}
	return keys
}

// Execution sets default execution behaviour (per-action limits are still
// the source of truth; this is for the inherited-env allowlist and similar
// global knobs).
type Execution struct {
	InheritEnv []string `yaml:"inherit_env,omitempty"`
	// CancelGrace is the SIGTERM->SIGKILL window applied when an action
	// is cancelled (via cloud `cancel` or by the action's own timeout).
	// Defaults to 30s.
	CancelGrace actionspec.Duration `yaml:"cancel_grace,omitempty"`
}

// Admission is the local action allowlist / denylist. Defense-in-depth
// on top of cloud policy: a compromised control plane can ask the
// runner to execute any action, but admission decides what this host
// will actually permit. Both lists accept shell-style globs over action
// ids (e.g. `cassandra.*`, `*.restart`).
//
//   - Empty allow + empty deny → admit everything (default).
//   - Non-empty allow → action id MUST match at least one allow entry.
//   - Non-empty deny → action id MUST NOT match any deny entry.
//   - Both → allow gate first, then deny gate.
//
// Blocked actions stay in the catalog this runner advertises to cloud,
// marked `admission_allowed: false`: the portal lists them as denied and
// never dispatches them here, and the runner refuses them at dispatch.
type Admission struct {
	Allow []string `yaml:"allow,omitempty"`
	Deny  []string `yaml:"deny,omitempty"`
	// MaxRisk is an optional risk ceiling. When set, any action whose risk
	// exceeds it is advertised as not admitted AND refused at dispatch
	// (defense-in-depth, like Allow/Deny). Empty = no ceiling. Setting it to
	// e.g. `medium` is the one-flag switch that keeps high/critical actions
	// from running on this host.
	MaxRisk actionspec.Risk `yaml:"max_risk,omitempty"`
}

// Events configures the local JSONL journal.
type Events struct {
	JSONLPath       string `yaml:"jsonl_path"`
	MaxPreviewBytes int    `yaml:"max_preview_bytes,omitempty"`
	// MaxSizeBytes triggers JSONL rotation when the active file
	// reaches this size. Zero selects the 100 MiB default.
	MaxSizeBytes int64 `yaml:"max_size_bytes,omitempty"`
	// MaxBackups is how many rotated files to keep (.1 .. .N). Zero selects
	// the default of 5.
	MaxBackups int `yaml:"max_backups,omitempty"`
}

// Redaction holds global redaction rules applied to every action's output.
type Redaction struct {
	Rules []actionspec.RedactionRule `yaml:"rules,omitempty"`
}

// Validate normalises and checks the config.
func (c *Config) Validate() error {
	if c.SchemaVersion != SchemaVersion {
		return fmt.Errorf("config: unsupported schema_version %d (want %d)", c.SchemaVersion, SchemaVersion)
	}
	if c.Runner.Group == "" {
		return fmt.Errorf("config: runner.group required")
	}
	// A declared id is the runner's name and identity, and the control plane
	// bounds an identity to 1-255 nonblank characters — refuse a value the
	// registration would refuse anyway.
	c.Runner.ID = strings.TrimSpace(c.Runner.ID)
	if len(c.Runner.ID) > 255 {
		return fmt.Errorf("config: runner.id must be at most 255 characters")
	}
	// runner.id is optional; the host's current hostname is the default identity.
	//
	// Mirror the pack-env posture (actionspec.validateExecutionEnv): the
	// dynamic-linker (LD_*/DYLD_*), shell-startup (BASH_ENV), and
	// interpreter-option (actionspec.IsInterpreterHijackEnvVar) hijack vectors
	// must not reach an action's child. buildEnv inherits these named vars from
	// the runner's own process env, so an inherit_env listing LD_PRELOAD would
	// defeat the same protection the pack-env path enforces. Applies regardless
	// of cloud config — a local CLI runner spawns actions too.
	for _, name := range c.Execution.InheritEnv {
		if strings.HasPrefix(name, "LD_") || strings.HasPrefix(name, "DYLD_") ||
			actionspec.IsInterpreterHijackEnvVar(name) {
			return fmt.Errorf(
				"config: execution.inherit_env must not include %q (dynamic-linker/shell-init/interpreter-option hijack vector)",
				name,
			)
		}
	}
	if c.Cloud.URL == "" {
		// Permitted: developer using only CLI subcommands locally.
	} else {
		if c.Cloud.EnrollmentKeyEnv == "" {
			return fmt.Errorf("config: cloud.enrollment_key_env required when cloud.url is set")
		}
		// The bootstrap enrollment key must never reach a child process's environment
		// (readable via /proc/<pid>/environ, crash dumps, child logs). Refuse an
		// inherit_env that would leak it into every action the runner spawns.
		for _, name := range c.Execution.InheritEnv {
			if name == c.Cloud.EnrollmentKeyEnv {
				return fmt.Errorf(
					"config: execution.inherit_env must not include the enrollment key var %q — "+
						"it would leak the bootstrap secret into every action's environment",
					name,
				)
			}
		}
		if err := c.validateCloudTransportSecurity(); err != nil {
			return err
		}
	}
	if c.Cloud.HeartbeatEvery <= 0 {
		c.Cloud.HeartbeatEvery = actionspec.Duration(30e9) // 30s
	}
	if c.Cloud.HeartbeatEvery > MaxHeartbeatEveryLimit {
		return fmt.Errorf(
			"config: cloud.heartbeat_every must not exceed %s (the control plane's stale-socket watchdog closes the connection 90s after the last heartbeat, so a wider interval reconnects forever)",
			MaxHeartbeatEveryLimit.Std(),
		)
	}
	if c.Execution.CancelGrace <= 0 {
		c.Execution.CancelGrace = actionspec.Duration(30e9) // 30s
	}
	if c.Cloud.ReconnectMin <= 0 {
		c.Cloud.ReconnectMin = actionspec.Duration(1e9) // 1s
	}
	if c.Cloud.ReconnectMax <= 0 {
		c.Cloud.ReconnectMax = actionspec.Duration(60e9) // 60s
	}
	if len(c.Paths.Packs) == 0 {
		c.Paths.Packs = []string{"/etc/emisar/packs"}
	}
	if c.Events.JSONLPath == "" {
		return fmt.Errorf("config: events.jsonl_path required")
	}
	if c.Events.MaxPreviewBytes <= 0 {
		c.Events.MaxPreviewBytes = 4096
	}
	if c.Events.MaxPreviewBytes > MaxPreviewBytesLimit {
		return fmt.Errorf(
			"config: events.max_preview_bytes must not exceed %d (the journal may omit larger previews to keep each record within its line limit)",
			MaxPreviewBytesLimit,
		)
	}
	if c.Events.MaxSizeBytes < 0 {
		return fmt.Errorf("config: events.max_size_bytes must not be negative")
	}
	if c.Events.MaxBackups < 0 {
		return fmt.Errorf("config: events.max_backups must not be negative")
	}
	if c.Events.MaxSizeBytes == 0 {
		c.Events.MaxSizeBytes = 100 * 1024 * 1024 // 100 MiB
	}
	if c.Events.MaxBackups == 0 {
		c.Events.MaxBackups = 5
	}
	if err := c.validateSigning(); err != nil {
		return err
	}
	if c.Admission.MaxRisk != "" && !c.Admission.MaxRisk.Valid() {
		return fmt.Errorf(
			"config: admission.max_risk %q is not a valid risk (low|medium|high|critical)",
			c.Admission.MaxRisk,
		)
	}
	for i := range c.Redaction.Rules {
		if err := c.Redaction.Rules[i].Validate(); err != nil {
			return fmt.Errorf("config: redaction.rules[%d]: %w", i, err)
		}
	}
	return nil
}

// validateSigning checks the bridge-attested-dispatch config. enforce_signatures
// with no trusted_cas is a footgun — the runner would refuse EVERY dispatch — so
// it's rejected. Each CA's PEM must be present (the name is an
// optional display label); the PEM is parsed when the verifier is built at
// connect.
func (c *Config) validateSigning() error {
	if c.Signing.RequirePostQuantum && !c.Signing.EnforceSignatures {
		return fmt.Errorf("signing.require_post_quantum requires enforce_signatures")
	}
	if c.Signing.EnforceSignatures && strings.TrimSpace(c.Paths.DataDir) == "" {
		return fmt.Errorf(
			"config: signing.enforce_signatures requires paths.data_dir for durable replay protection")
	}
	if c.Signing.EnforceSignatures && len(c.Signing.TrustedCAs) == 0 {
		return fmt.Errorf(
			"config: signing.enforce_signatures is on but signing.trusted_cas is empty — " +
				"the runner would refuse every dispatch")
	}
	for i, ca := range c.Signing.TrustedCAs {
		if strings.TrimSpace(ca.PEM) == "" {
			return fmt.Errorf("config: signing.trusted_cas[%d].pem required", i)
		}
	}
	if c.Signing.MaxAttestationAge <= 0 {
		c.Signing.MaxAttestationAge = actionspec.Duration(86_400e9) // 24h
	}
	if c.Signing.MaxAttestationAge > MaxAttestationAgeLimit {
		return fmt.Errorf(
			"config: signing.max_attestation_age must not exceed %s (a wider replay window fills the nonce journal, and every signed dispatch is then refused)",
			MaxAttestationAgeLimit.Std(),
		)
	}
	return nil
}

// validateCloudTransportSecurity refuses a cleartext (http/ws) control-
// plane URL to a non-loopback host: the runner sends its enrollment key and
// per-runner token over that channel, so plaintext to a real host exposes
// credentials and invites MITM command injection. Loopback is allowed for
// local development; any other insecure endpoint requires an explicit
// cloud.allow_insecure opt-in so it can never happen by accident in prod.
func (c *Config) validateCloudTransportSecurity() error {
	if err := CheckEndpointScheme(c.Cloud.URL, c.Cloud.AllowInsecure); err != nil {
		// Cleartext to the cloud sends the runner enrollment key in plaintext.
		return fmt.Errorf("config: cloud.url %w (set cloud.allow_insecure: true to override)", err)
	}
	u, _ := url.Parse(c.Cloud.URL)
	if u.RawQuery != "" {
		return errors.New("config: cloud.url must not contain a query")
	}
	return nil
}

// CheckEndpointScheme validates an HTTP/WebSocket endpoint and rejects
// cleartext transport to a non-loopback host. Shared by cloud.url validation
// and pack fetches.
func CheckEndpointScheme(rawURL string, allowInsecure bool) error {
	u, err := url.Parse(rawURL)
	if err != nil {
		return fmt.Errorf("%q is not a valid URL: %w", rawURL, err)
	}
	if u.User != nil {
		return errors.New("endpoint URL must not contain credentials")
	}
	if !u.IsAbs() || u.Opaque != "" || u.Hostname() == "" || u.Fragment != "" {
		return fmt.Errorf("%q must be an absolute URL with a host and no fragment", rawURL)
	}
	switch strings.ToLower(u.Scheme) {
	case "https", "wss":
		return nil
	case "http", "ws":
		if allowInsecure || isLoopbackHost(u.Hostname()) {
			return nil
		}
		return fmt.Errorf("%q uses cleartext %s to a non-loopback host; use https", rawURL, u.Scheme)
	default:
		return fmt.Errorf("%q uses unsupported scheme %q (want http/https/ws/wss)", rawURL, u.Scheme)
	}
}

// isLoopbackHost reports whether host is localhost or a loopback IP, the
// only place cleartext cloud transport is safe without an explicit opt-in.
func isLoopbackHost(host string) bool {
	// DNS is case-insensitive, so accept any casing of localhost.
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
