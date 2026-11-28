#!/usr/bin/env bash
# install-mcp.sh — Install or upgrade the emisar-mcp stdio bridge.
#
# The bridge is a single self-contained Go binary that an MCP-aware
# client (Claude Desktop, Claude Code, Cursor, VS Code, Gemini CLI, Codex CLI,
# Grok, …) launches as a child process and talks to over stdin/stdout. It
# proxies JSON-RPC frames to the emisar control plane's
# `/api/mcp/rpc` endpoint and forwards responses back.
#
# Usage:
#
#   curl -fsSL https://emisar.dev/install-mcp.sh | sudo bash
#
#   # Pin a version:
#   curl -fsSL https://.../install-mcp.sh | sudo bash -s -- --version mcp-vX.Y.Z
#
#   # Install to a per-user location (no sudo):
#   curl -fsSL https://.../install-mcp.sh | INSTALL_DIR=$HOME/.local/bin bash
#
#   # Uninstall — binary, client entries, CLI credential, and rotation state:
#   curl -fsSL https://.../install-mcp.sh | sudo bash -s -- --uninstall
#
# The script is idempotent. It does not register a service. After
# installing, an interactive run authenticates the direct CLI and scans for
# local LLM clients (Claude
# Code, Claude Desktop, Cursor, VS Code, Gemini CLI, Codex CLI, OpenClaw,
# OpenCode, Windsurf, Pi, Copilot CLI, Zed, Hermes, Goose, Grok CLI) and offers
# to add emisar to each — asking per client; a non-interactive or --yes
# run skips that entirely. For the clients whose "stop asking" setting can be
# scoped to the emisar server alone (Claude Code, Gemini CLI, Codex CLI, Grok
# CLI), it then offers once to silence that client's own per-tool prompt for
# emisar; declining is the default and no global approval setting is ever
# touched. The API keys come from one browser approval
# (the script prints an approval link; no key is ever typed or copied)
# and land in owner-only CLI state, client configs, or VS Code's private
# environment file, pointed at EMISAR_URL.
# Manual per-client snippets stay available on the portal's
# /app/agents page.

set -Eeuo pipefail

# GitHub owner/repo slugs are case-insensitive, so an operator may paste the
# display casing (AndrewDryga/emisar). Lowercase it so the OFFICIAL_REPO gate
# runs provenance instead of skipping it. The signer SAN (ATTESTATION_WORKFLOW)
# keeps its exact casing — a separate constant, not derived from REPO.
REPO="$(printf '%s' "${EMISAR_REPO:-andrewdryga/emisar}" | tr '[:upper:]' '[:lower:]')"
OFFICIAL_REPO="andrewdryga/emisar"
RELEASE_BASE_URL="https://emisar.dev/releases/mcp"
# Matched literally against the signing certificate's SubjectAlternativeName,
# which carries GitHub's canonical owner casing (AndrewDryga) — NOT the
# lowercase spelling REPO uses. Deriving this from REPO reads as obviously
# correct and fails every verification, so it is written out. A fork gets no
# default: pinning ours would fail their install, so they set their own or the
# checksum stands alone. The official default depends on the resolved release
# tag and is selected below.
ATTESTATION_WORKFLOW="${EMISAR_ATTESTATION_WORKFLOW:-}"
ATTESTATION_SOURCE_REF=""
ATTESTATION_DENY_SELF_HOSTED=0
# The portal this bridge talks to. A self-hosted or dev portal's install
# command overrides it (the client configs written below carry it).
EMISAR_URL="${EMISAR_URL:-https://emisar.dev}"
EMISAR_URL="${EMISAR_URL%/}"
# The bridge validates origins and serializes client configuration. Here the
# URL is only displayed or passed as one quoted argument; reject control bytes
# before they can alter terminal output, without duplicating its URL policy.
safe_display_value() {
  case "$1" in
    "") return 1 ;;
    *[[:cntrl:]]*) return 1 ;;
  esac
  return 0
}
INSTALL_DIR="${INSTALL_DIR:-}"
INSTALL_DIR_EXPLICIT=0
[ -n "${INSTALL_DIR}" ] && INSTALL_DIR_EXPLICIT=1
VERSION="${VERSION:-}"     # empty → latest mcp-v* tag
MODE="install"             # install|uninstall

usage() {
  cat <<'USAGE'
emisar-mcp installer

Usage: install-mcp.sh [--version TAG] [--install-dir DIR] [--uninstall] [--yes]

Flags:
  --version TAG       Install a specific MCP release. Accepts
                      `mcp-vX.Y.Z`, `vX.Y.Z`, or bare `X.Y.Z`
                      (auto-prefixed with `mcp-v`). Default: latest.
  --install-dir DIR   Where to place the `emisar-mcp` binary. By default,
                      existing user-local and system installs are upgraded;
                      a fresh install uses /usr/local/bin.
  --uninstall         Remove the emisar-mcp binary (from the conventional
                      locations, or --install-dir), the emisar entry and
                      .emisar-bak backups in detected LLM client configs,
                      every stored direct-CLI account, and bridge rotation
                      state.
                      Connected keys stay valid until revoked on the portal's
                      /app/agents; unused installer keys stay hidden and expire
                      after 30 days.
  --yes               Skip the confirmation prompt and interactive CLI/client
                      authentication.
  --help              This message.

Env vars accepted: VERSION, INSTALL_DIR, EMISAR_REPO, EMISAR_GITHUB_TOKEN,
ASSUME_YES, EMISAR_URL, EMISAR_ATTESTATION_WORKFLOW (the portal defaults to
https://emisar.dev — a self-hosted portal's install command sets EMISAR_URL).
USAGE
}

# A yes/no environment variable accepts the spellings people actually type.
# These used to require the literal "1", so `ASSUME_YES=true curl | sudo bash`
# silently stayed interactive, hit a prompt with no terminal, and died — the
# operator asked for unattended and got the opposite. The flags still set 1.
truthy() {
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    1 | true | yes | y | on) return 0 ;;
    *) return 1 ;;
  esac
}

ASSUME_YES="${ASSUME_YES:-0}"
# Set by accept_missing_verifier when the operator (or --yes) accepted an
# install without GitHub CLI: the checksum from the release mirror stands alone.
verifier_missing=0

require_value() {
  local flag="$1"
  if [ "$#" -lt 2 ] || [ -z "$2" ] || [[ "$2" == -* ]]; then
    printf 'flag %s requires a value\n' "$flag" >&2
    usage >&2
    exit 2
  fi
}

normalize_version() {
  case "$1" in
    mcp-v*) printf '%s\n' "$1";;
    v*)     printf 'mcp-%s\n' "$1";;
    *)      printf 'mcp-v%s\n' "$1";;
  esac
}

# newer_version A B — true when semver A is strictly newer than B. Sorted
# numerically field by field, the same way resolve_latest_from_github picks the
# highest tag: `sort -V` is not on every host this runs on, and a lexical
# compare puts 0.9.0 above 0.10.0.
newer_version() {
  [ "$1" != "$2" ] || return 1
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" = "$1" ]
}

select_attestation_policy() {
  ATTESTATION_SOURCE_REF=""
  ATTESTATION_DENY_SELF_HOSTED=0
  if [ -n "${ATTESTATION_WORKFLOW}" ] || [ "${REPO}" != "${OFFICIAL_REPO}" ]; then
    return 0
  fi

  ATTESTATION_WORKFLOW="AndrewDryga/emisar/.github/workflows/mcp-release-trusted.yml"
  ATTESTATION_SOURCE_REF="refs/tags/${VERSION}"
  ATTESTATION_DENY_SELF_HOSTED=1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      require_value "$@"
      VERSION="$2"
      shift 2
      ;;
    --install-dir)
      require_value "$@"
      INSTALL_DIR="$2"
      INSTALL_DIR_EXPLICIT=1
      shift 2
      ;;
    --uninstall)   MODE="uninstall"; shift;;
    --yes|-y)      ASSUME_YES=1; shift;;
    --help|-h)     usage; exit 0;;
    *) echo "unknown flag: $1" >&2; usage >&2; exit 2;;
  esac
done

# --version and the VERSION environment variable are one input, so they accept
# the same spellings. Normalizing only in the flag arm refused `VERSION=0.5.0`
# and `VERSION=v0.5.0`, which `--version` accepts.
[ -z "${VERSION}" ] || VERSION="$(normalize_version "${VERSION}")"

log()  { printf '%s\n' "$*" >&2; }
warn() { printf '\033[1;33m[install-mcp]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[install-mcp]\033[0m %s\n' "$*" >&2; exit 1; }

# Checked here rather than beside the assignment: `die` has to exist first.
safe_display_value "${EMISAR_URL}" ||
  die "EMISAR_URL must be nonempty and contain no control characters"

# --proto-redir is https-only: this helper may carry EMISAR_GITHUB_TOKEN, and a
# redirect that downgrades the scheme would put that bearer on the wire in the
# clear. The URL is either the hardcoded GitHub HTTPS API or a test TLS server.
github_api() {
  if [ -n "${EMISAR_GITHUB_TOKEN:-}" ]; then
    # Header via process substitution, never argv — /proc/PID/cmdline is
    # world-readable while each API call runs.
    curl --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 --retry 2 -fsSL -H 'Accept: application/vnd.github+json' \
      -H @<(printf 'Authorization: Bearer %s\n' "${EMISAR_GITHUB_TOKEN}") "$@"
  else
    # Bash 3.2 (the macOS system Bash) treats an expanded empty local array as
    # unbound under `set -u`, so keep the no-token path array-free.
    curl --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 --retry 2 -fsSL -H 'Accept: application/vnd.github+json' "$@"
  fi
}

require_immutable_release() {
  local version="$1" release
  release=$(github_api \
    "https://api.github.com/repos/${REPO}/releases/tags/${version}") \
    || die "could not verify release metadata for ${version}"
  grep -Eq '"immutable"[[:space:]]*:[[:space:]]*true' <<<"$release" || \
    die "release ${version} is mutable and is no longer trusted; install the latest immutable MCP release"
}

# Take the HIGHEST version, not the first: the API orders by creation, so a
# patch backported to an older line after a newer minor shipped sits at the
# top. Sorted numerically field by field, because `sort -V` is not portable to
# every host this runs on and a lexical sort puts v0.9.0 above v0.10.0. No
# matching release fails the pipeline under pipefail, like a failed API call.
resolve_latest_from_github() {
  local releases
  releases=$(github_api "https://api.github.com/repos/${REPO}/releases?per_page=100") || return 1
  printf '%s\n' "${releases}" \
    | tr '{' '\n' \
    | grep -v '"draft":[[:space:]]*true' \
    | grep -v '"prerelease":[[:space:]]*true' \
    | grep -oE '"tag_name":[[:space:]]*"mcp-v[0-9]+\.[0-9]+\.[0-9]+"' \
    | sed -E 's/.*"mcp-v([0-9]+\.[0-9]+\.[0-9]+)".*/\1/' \
    | sort -t. -k1,1n -k2,2n -k3,3n \
    | tail -1 \
    | sed -E 's/^/mcp-v/'
}

release_manifest_tag() {
  local url="$1" component="$2" out tag version revision expected
  out=$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 120 --retry 2 -fsSL "$url") || return 1
  printf '%s\n' "$out" | grep -Eq '"schema_version"[[:space:]]*:[[:space:]]*1([,[:space:]}]|$)' || return 2
  printf '%s\n' "$out" | grep -Eq '"component"[[:space:]]*:[[:space:]]*"'"$component"'"' || return 2
  tag=$(printf '%s\n' "$out" | grep -oE '"tag"[[:space:]]*:[[:space:]]*"mcp-v[0-9]+\.[0-9]+\.[0-9]+"' | sed -E 's/.*"(mcp-v[0-9]+\.[0-9]+\.[0-9]+)"/\1/') || return 2
  version=$(printf '%s\n' "$out" | grep -oE '"version"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"' | sed -E 's/.*"([0-9]+\.[0-9]+\.[0-9]+)"/\1/') || return 2
  revision=$(printf '%s\n' "$out" | grep -oE '"source_revision"[[:space:]]*:[[:space:]]*"[0-9a-f]{40}"' | sed -E 's/.*"([0-9a-f]{40})"/\1/') || return 2
  [ "$(printf '%s\n' "$tag" | wc -l | tr -d ' ')" -eq 1 ] || return 2
  [ "$(printf '%s\n' "$version" | wc -l | tr -d ' ')" -eq 1 ] || return 2
  [ "$(printf '%s\n' "$revision" | wc -l | tr -d ' ')" -eq 1 ] || return 2
  expected=${tag#mcp-v}
  [ "$version" = "$expected" ] || return 2
  if printf '%s\n' "$version" | grep -Eq '(^|\.)0[0-9]'; then
    return 2
  fi
  printf '%s\n' "$tag"
}

resolve_latest_version() {
  local version status
  if [ "$REPO" = "$OFFICIAL_REPO" ]; then
    if version=$(release_manifest_tag "${RELEASE_BASE_URL}/latest.json" mcp); then
      printf '%s\n' "$version"
      return 0
    else
      status=$?
      if [ "$status" -eq 2 ]; then
        die "the Emisar release mirror returned an invalid MCP latest.json"
      fi
      warn "Emisar release mirror unavailable — falling back to the GitHub release mirror"
    fi
  fi
  resolve_latest_from_github
}

mirror_release_base() {
  local version="$1" tag status
  if tag=$(release_manifest_tag "${RELEASE_BASE_URL}/${version}/manifest.json" mcp); then
    [ "$tag" = "$version" ] || return 2
    printf '%s/%s\n' "$RELEASE_BASE_URL" "$version"
    return 0
  else
    status=$?
    [ "$status" -ne 2 ] || return 2
  fi
  return 1
}

github_release_base() {
  local version="$1"
  require_immutable_release "$version"
  printf 'https://github.com/%s/releases/download/%s\n' "$REPO" "$version"
}

fetch_release_files() {
  local base="$1" tmp="$2"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 --retry 2 -fsSL -o "${tmp}/${TARBALL}" "${base}/${TARBALL}" &&
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 --retry 2 -fsSL -o "${tmp}/SHA256SUMS-MCP" "${base}/SHA256SUMS-MCP"
}

# A named function rather than an inline block, so the behavior suite can drive
# the refusal directly. The checksum proves the downloaded bytes match the
# manifest; when signature attestation is configured, a bad signature fails the
# install closed, and a missing `gh` is decided by accept_missing_verifier
# before anything is downloaded. install.sh's sha_verify is named for the same
# reason.
verify_release_checksum() {
  local tmp="$1" tarball="$2"
  local checksum_line
  if command -v sha256sum >/dev/null 2>&1; then
    sha_check() { sha256sum -c -; }
  elif command -v shasum >/dev/null 2>&1; then
    sha_check() { shasum -a 256 -c -; }
  else
    die "neither sha256sum nor shasum found — cannot verify download"
  fi

  checksum_line="$(grep -E "  ${tarball}\$" "${tmp}/SHA256SUMS-MCP" || true)"
  [ -n "$checksum_line" ] || die "checksum manifest does not list ${tarball}"

  (
    cd "${tmp}"
    printf '%s\n' "$checksum_line" | sha_check >/dev/null
  ) || die "checksum verification failed for ${tarball}"
}

# GitHub CLI checks the release checksum's signature. Without it the install
# rests on the checksum from the release mirror alone, so an operator at a
# terminal is asked first, and an unattended --yes run is warned and continues.
# Decided before any download, so a declined prompt costs nothing. A fork or
# mirror without a signing workflow has no signature to check.
accept_missing_verifier() {
  [ -n "${ATTESTATION_WORKFLOW}" ] || return 0
  command -v gh >/dev/null 2>&1 && return 0
  warn "GitHub CLI (gh) is not installed, so the release checksum signature cannot be checked"
  if ! confirm "continue with the checksum from the release mirror only?"; then
    die "aborted: install GitHub CLI to check the release signature, or pass --yes to continue on the checksum alone"
  fi
  verifier_missing=1
}

verify_checksum_attestation() {
  local checksums="$1" bundle_url="$2" bundle="$3"
  if [ -z "${ATTESTATION_WORKFLOW}" ]; then
    warn "no checksum-signature workflow configured for ${REPO}; trusting the operator-selected repository's checksum policy"
    return 0
  fi
  if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 120 --retry 2 -fsSL \
    -o "${bundle}" "${bundle_url}"; then
    rm -f -- "${bundle}"
    die "could not download the checksum signature for ${VERSION}"
  fi
  command -v gh >/dev/null 2>&1 ||
    die "GitHub CLI is required to verify the checksum signature"
  local -a verify_args=(
    attestation verify "${checksums}"
    --bundle "${bundle}"
    --repo "${REPO}"
    --signer-workflow "${ATTESTATION_WORKFLOW}"
  )
  [ -z "${ATTESTATION_SOURCE_REF}" ] || verify_args+=(--source-ref "${ATTESTATION_SOURCE_REF}")
  [ "${ATTESTATION_DENY_SELF_HOSTED}" = "0" ] || verify_args+=(--deny-self-hosted-runners)
  gh "${verify_args[@]}" >/dev/null 2>&1 ||
    die "the checksum signature for ${VERSION} did not verify against ${ATTESTATION_WORKFLOW}"
  log "checksum signature verified."
}

# install.sh's confirm(), kept identical by the installer parity check.
confirm() {
  if truthy "$ASSUME_YES"; then return 0; fi

  # `curl | bash` makes stdin the script content, not a terminal — so a
  # plain `read` consumes the NEXT LINE of the script and reports an
  # "empty" answer to every prompt. Try /dev/tty so the operator can
  # actually answer. No controlling terminal means there is nobody who can
  # consent, so the safe answer is no; unattended callers must pass --yes.
  if [ -t 0 ]; then
    # stderr, not stdout: a caller inside $(...) would capture the prompt.
    printf '%s [y/N] ' "$1" >&2
    read -r reply || reply=""
  elif { exec 3</dev/tty; } 2>/dev/null; then
    printf '%s [y/N] ' "$1" >/dev/tty
    read -r reply <&3 || reply=""
    exec 3<&-
  else
    return 1
  fi
  case "$reply" in [yY]|[yY][eE][sS]) return 0;; *) return 1;; esac
}

# ---------------------------------------------------------------------
# Detect OS + arch
# ---------------------------------------------------------------------

case "$(uname -s)" in
  Linux)  OS=linux;;
  Darwin) OS=darwin;;
  *) die "unsupported OS: $(uname -s) (linux + darwin only)";;
esac

case "$(uname -m)" in
  x86_64|amd64)  ARCH=amd64;;
  arm64|aarch64) ARCH=arm64;;
  *) die "unsupported arch: $(uname -m) (amd64 + arm64 only)";;
esac

invoking_user_home() {
  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    if command -v getent >/dev/null 2>&1; then
      getent passwd "${SUDO_USER}" | cut -d: -f6
      return
    fi
    if command -v dscl >/dev/null 2>&1; then
      dscl . -read "/Users/${SUDO_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}'
      return
    fi
    # getent is Linux, dscl is macOS, and the OS gate above admits nothing else.
    die "could not resolve ${SUDO_USER}'s home directory"
  fi
  printf '%s\n' "${HOME}"
}

# The numeric owner "uid:gid" of a path — GNU stat, then BSD/macOS stat.
dir_owner() {
  stat -c '%u:%g' "$1" 2>/dev/null || stat -f '%u:%g' "$1" 2>/dev/null
}

# A sudo run that upgrades a user-owned directory (e.g. ~/.local/bin) must leave
# the binary owned by that user, not root: otherwise a later no-sudo upgrade
# cannot hard-link the root-owned file for rollback on any host with
# protected_hardlinks (the Linux default), and sudo becomes mandatory forever.
# Root-owned destinations (e.g. /usr/local/bin) are left untouched.
preserve_owner_for_sudo() {
  local dir="$1" file="$2" dir_uidgid
  [ "$(id -u)" -eq 0 ] || return 0
  dir_uidgid=$(dir_owner "${dir}")
  case "${dir_uidgid}" in
    ""|0:*) return 0;;
    *) chown "${dir_uidgid}" "${file}" || \
      die "could not set ${dir_uidgid} ownership on ${file}";;
  esac
}

# A prior no-sudo install is common, while the portal's one-line upgrade uses
# sudo. Upgrade every conventional location that already contains the bridge
# so an LLM client cannot keep launching a stale copy after a successful run.
resolve_install_dirs() {
  local user_home="$1"
  local system_dir="${2:-/usr/local/bin}"
  local dirs=""
  local candidate

  for candidate in "${user_home}/.local/bin" "${system_dir}"; do
    if [ -x "${candidate}/emisar-mcp" ]; then
      dirs="${dirs}${dirs:+
}${candidate}"
    fi
  done
  if [ -z "${dirs}" ]; then
    dirs="${system_dir}"
  fi
  printf '%s\n' "${dirs}"
}

make_temp_dir() {
  local parent="${TMPDIR:-/tmp}"

  # sudo commonly preserves TMPDIR. A root-owned child is still replaceable by
  # the owner of a non-sticky parent, so privileged downloads always use /tmp.
  if [ "$(id -u)" -eq 0 ]; then
    parent=/tmp
  fi
  mktemp -d "${parent%/}/emisar-mcp-install.XXXXXX"
}

# ---------------------------------------------------------------------
# Uninstall
# ---------------------------------------------------------------------
# The reverse of the install path. The bridge removes its own entry, and the
# backup this installer wrote, from every detected LLM client config and drops
# the stored direct-CLI accounts and rotation state; then the binaries go.
# That order is load-bearing: once the binary is gone nothing can clean a
# client config, so a missing or failing bridge is reported, never skipped.
# A key removed from a config keeps working until revoked in the portal. An
# unused installer key stays hidden and expires after 30 days, so the exit line
# explains both cases.

# Run the bridge as the person who invoked sudo, so Go's UserConfigDir, the
# owner-only credential state, and every client config it writes belong to that
# person rather than root.
run_cli_as_invoking_user() {
  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    sudo -H -u "${SUDO_USER}" "${first_bin}" "$@"
  else
    "${first_bin}" "$@"
  fi
}

installed_bridge() {
  local dir
  while IFS= read -r dir; do
    [ -n "${dir}" ] || continue
    if [ -x "${dir}/emisar-mcp" ]; then
      printf '%s\n' "${dir}/emisar-mcp"
      return 0
    fi
  done <<<"${install_dirs}"
  return 1
}

# The version this installed bridge reports, or "" when none is installed
# or it cannot answer. Runs as the invoking user like every other call into an
# already-installed bridge, so a sudo install never executes a user-owned
# binary as root. `first_bin` is what run_cli_as_invoking_user invokes.
installed_bridge_version() {
  local first_bin="$1" reported
  [ -x "${first_bin}" ] || return 0
  reported=$(run_cli_as_invoking_user --version 2>/dev/null) || return 0
  case "${reported}" in
    "emisar-mcp "[0-9]*.[0-9]*.[0-9]*) printf '%s\n' "${reported#emisar-mcp }" ;;
  esac
}

# Keep the no-downgrade decision local to each destination. An up-to-date user
# copy must not hide an old system copy, or authorize replacing a newer one.
select_upgrade_install_dirs() {
  local dir current_version selected="" suffix path_bin
  path_bin=$(type -P emisar-mcp || true)
  while IFS= read -r dir; do
    [ -n "${dir}" ] || continue
    current_version=$(installed_bridge_version "${dir}/emisar-mcp")
    suffix=""
    if [ -n "${path_bin}" ] && [ "${dir}/emisar-mcp" -ef "${path_bin}" ]; then
      suffix=" (first on PATH)"
    fi
    if [ -n "${current_version}" ]; then
      if [ "${version_pinned}" = "0" ] && ! newer_version "${VERSION#mcp-v}" "${current_version}"; then
        log "${dir}/emisar-mcp ${current_version} is already current${suffix}"
        continue
      fi
      if newer_version "${current_version}" "${VERSION#mcp-v}"; then
        warn "installing emisar-mcp ${VERSION#mcp-v} over the newer ${current_version} at ${dir} because --version asked for it"
      fi
    fi
    if [ -e "${dir}/emisar-mcp" ]; then
      log "  ${dir}/emisar-mcp: $(printf '%q' "${current_version:-unknown}") → ${VERSION#mcp-v}${suffix}"
    else
      log "  Install ${VERSION#mcp-v} in ${dir}"
    fi
    selected="${selected}${selected:+
}${dir}"
  done <<<"${install_dirs}"
  install_dirs="${selected}"
}

# The operator's shell does not inherit this run's EMISAR_URL, and a bare
# `emisar-mcp connect` falls back to https://emisar.dev, so a hint for any other
# portal names its origin.
connect_command() {
  if [ "${EMISAR_URL}" = "https://emisar.dev" ]; then
    printf 'emisar-mcp connect\n'
  else
    printf 'emisar-mcp connect --url %q\n' "${EMISAR_URL}"
  fi
}

# A bare --uninstall searches only the conventional directories, so a bridge
# installed with --install-dir needs the same flag to be found and removed.
uninstall_command() {
  local flags=""
  [ -z "${1:-}" ] || flags=" --install-dir $(printf '%q' "$1")"
  printf 'curl -fsSL https://emisar.dev/install-mcp.sh | sudo bash -s -- --uninstall%s\n' "${flags}"
}

do_uninstall() {
  local dir bin_dst bridge

  log "This removes emisar-mcp and its local connections from this machine."
  while IFS= read -r dir; do
    [ -n "${dir}" ] || continue
    if [ -e "${dir}/emisar-mcp" ]; then
      log "  → ${dir}/emisar-mcp"
    fi
  done <<<"${install_dirs}"

  if ! confirm "remove emisar-mcp, all stored CLI accounts, rotation state, and detected LLM client entries?"; then
    die "aborted by user"
  fi

  if bridge=$(installed_bridge); then
    first_bin="${bridge}"
    if ! run_cli_as_invoking_user disconnect --help >/dev/null 2>&1; then
      warn "the installed bridge is older than this script and cannot remove its own client entries"
      warn "  reinstall it first (curl -fsSL ${EMISAR_URL}/install-mcp.sh | sudo bash), then re-run --uninstall"
    elif ! run_cli_as_invoking_user disconnect --all --forget --yes; then
      warn "some LLM client entries could not be removed — remove them by hand"
    fi
  else
    warn "no emisar-mcp binary found — LLM client entries and stored accounts were left in place"
  fi

  while IFS= read -r dir; do
    [ -n "${dir}" ] || continue
    bin_dst="${dir}/emisar-mcp"
    if [ -e "${bin_dst}" ] || [ -L "${bin_dst}" ]; then
      if rm -f -- "${bin_dst}" 2>/dev/null; then
        log "removed ${bin_dst}"
      else
        warn "could not remove ${bin_dst} (re-run with sudo)"
      fi
    fi
    # Leftovers from an interrupted upgrade's staging/rollback.
    rm -f -- "${dir}/.emisar-mcp.old."* "${dir}/.emisar-mcp.new."* 2>/dev/null || true
  done <<<"${install_dirs}"

  log "uninstalled — connected keys stay valid until revoked at ${EMISAR_URL}/app/agents; unused installer keys stay hidden and expire after 30 days"
}

# ---------------------------------------------------------------------
# Resolve targets + dispatch
# ---------------------------------------------------------------------

user_home=$(invoking_user_home)
if [ "${INSTALL_DIR_EXPLICIT}" = "0" ]; then
  install_dirs=$(resolve_install_dirs "${user_home}")
else
  install_dirs="${INSTALL_DIR}"
fi

if [ "${MODE}" = "uninstall" ]; then
  do_uninstall
  exit 0
fi

# ---------------------------------------------------------------------
# Resolve version
# ---------------------------------------------------------------------

device="this machine"
[ "${OS}" != darwin ] || device="this Mac"
log "Hi! This installs emisar-mcp. It lets AI tools like Claude Code and Cursor run actions through Emisar at ${EMISAR_URL}. You can also run emisar-mcp help to use it from the command line."
if [ "${REPO}" = "${OFFICIAL_REPO}" ]; then
  log "The release contains one signed binary."
fi
log "Install locations:"
while IFS= read -r dir; do
  log "  ${dir}/emisar-mcp"
done <<<"${install_dirs}"
if truthy "${ASSUME_YES}"; then
  log "After installation, run '$(connect_command)' to choose which tools to connect."
else
  log "After installation, you can pick which AI tools on ${device} to connect and approve access in your browser."
fi
log ""
version_pinned=1
if [ -z "${VERSION}" ]; then
  version_pinned=0
  VERSION=$(resolve_latest_version) || die "could not resolve latest MCP release"
fi
[[ "${VERSION}" =~ ^mcp-v[0-9]+\.[0-9]+\.[0-9]+$ ]] || \
  die "release version must match mcp-vMAJOR.MINOR.PATCH (got '${VERSION}')"

# An unpinned install takes the newest release the metadata offers, and stale or
# rolled-back metadata can offer a real, correctly attested OLDER one. Nobody
# asked to go backwards here, so refuse — `emisar update` applies the same rule
# for the runner. An explicit --version stays the deliberate rollback route.
select_upgrade_install_dirs
if [ -z "${install_dirs}" ]; then
  log "Connect a client with the installed bridge: $(connect_command)"
  log "Manual client snippets: ${EMISAR_URL}/app/agents/connect"
  exit 0
fi
select_attestation_policy

VERSION_NUM="${VERSION#mcp-v}"
TAR_NAME="emisar-mcp-${VERSION_NUM}-${OS}-${ARCH}"
TARBALL="${TAR_NAME}.tar.gz"
BASE_URL=""
RELEASE_SOURCE=""
if [ "$REPO" = "$OFFICIAL_REPO" ]; then
  if BASE_URL=$(mirror_release_base "$VERSION"); then
    RELEASE_SOURCE="Emisar release mirror"
  else
    status=$?
    [ "$status" -ne 2 ] || die "the Emisar release mirror returned an invalid manifest for ${VERSION}"
  fi
fi
if [ -z "$BASE_URL" ]; then
  BASE_URL=$(github_release_base "$VERSION") || die "could not verify GitHub release mirror metadata for ${VERSION}"
  RELEASE_SOURCE="GitHub release mirror"
fi

if ! confirm "Go ahead?"; then
  die "aborted by user"
fi

# ---------------------------------------------------------------------
# Download + verify
# ---------------------------------------------------------------------

tmp="$(make_temp_dir)" || die "could not create a private temporary directory"
staged_paths=""
backup_paths=""
activated_paths=""
installed_paths=""
transaction_active=0

rollback_installations() {
  local bin_dst bin_backup path
  local expected_backup
  local failed=0

  if [ -n "${activated_paths}" ]; then
    while IFS= read -r bin_dst; do
      [ -n "${bin_dst}" ] || continue
      bin_backup="${bin_dst%/*}/.emisar-mcp.old.$$"
      expected_backup=0
      if [ -n "${backup_paths}" ]; then
        while IFS= read -r path; do
          if [ "${path}" = "${bin_backup}" ]; then
            expected_backup=1
            break
          fi
        done <<<"${backup_paths}"
      fi
      if [ -e "${bin_backup}" ]; then
        if [ "${bin_backup}" -ef "${bin_dst}" ]; then
          rm -f "${bin_backup}"
        elif ! mv -f "${bin_backup}" "${bin_dst}"; then
          warn "could not restore ${bin_dst} from ${bin_backup}"
          failed=1
        fi
      elif [ "${expected_backup}" -eq 1 ]; then
        warn "rollback link ${bin_backup} is missing; leaving ${bin_dst} unchanged"
        failed=1
      elif ! rm -f "${bin_dst}"; then
        warn "could not remove newly installed ${bin_dst}"
        failed=1
      fi
    done <<<"${activated_paths}"
  fi

  if [ "${failed}" -eq 0 ]; then
    transaction_active=0
    return 0
  fi
  return 1
}

cleanup() {
  local status=$?
  trap - EXIT HUP INT TERM

  if [ "${transaction_active}" -eq 1 ] && ! rollback_installations; then
    warn "automatic rollback was incomplete; restore the .emisar-mcp.old.$$ files before retrying"
    status=1
  fi
  if [ -n "${staged_paths}" ]; then
    while IFS= read -r path; do
      [ -z "${path}" ] || rm -f -- "${path}"
    done <<<"${staged_paths}"
  fi
  if [ "${transaction_active}" -eq 0 ] && [ -n "${backup_paths}" ]; then
    while IFS= read -r path; do
      [ -z "${path}" ] || rm -f -- "${path}"
    done <<<"${backup_paths}"
  fi
  rm -rf -- "${tmp}"
  exit "${status}"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

accept_missing_verifier
printf 'Downloading %s… checking the release… ' "${VERSION_NUM}" >&2
if ! fetch_release_files "$BASE_URL" "$tmp"; then
  if [ "$RELEASE_SOURCE" != "Emisar release mirror" ]; then
    die "failed to download ${VERSION} from ${BASE_URL}"
  fi
  warn "Emisar release download failed — falling back to the GitHub release mirror"
  rm -f "${tmp}/${TARBALL}" "${tmp}/SHA256SUMS-MCP"
  BASE_URL=$(github_release_base "$VERSION") || die "could not verify GitHub release mirror metadata for ${VERSION}"
  fetch_release_files "$BASE_URL" "$tmp" || die "failed to download ${VERSION} from both release mirrors"
fi

# sha_value is the staging/activation integrity helper used further down;
# verify_release_checksum owns the download comparison itself.
if command -v sha256sum >/dev/null 2>&1; then
  sha_value() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  sha_value() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  die "neither sha256sum nor shasum found — cannot verify download"
fi

if [ "${verifier_missing}" = "1" ]; then
  warn "checksum signature not checked: GitHub CLI is not installed"
else
  verify_checksum_attestation \
    "${tmp}/SHA256SUMS-MCP" \
    "${BASE_URL}/SHA256SUMS-MCP.sigstore.jsonl" \
    "${tmp}/SHA256SUMS-MCP.sigstore.jsonl"
fi
verify_release_checksum "${tmp}" "${TARBALL}"

# --no-same-owner/--no-same-permissions: the archive's recorded uid/gid and mode
# bits are not a trust input; the install path sets what it needs explicitly.
tar -C "${tmp}" --no-same-owner --no-same-permissions -xzf "${tmp}/${TARBALL}"

# ---------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------

bin_src="${tmp}/${TAR_NAME}/emisar-mcp"
if [ ! -x "${bin_src}" ]; then
  die "expected ${bin_src} inside tarball but it was missing"
fi
expected_version="emisar-mcp ${VERSION_NUM}"
source_version=$("${bin_src}" --version) || die "downloaded binary did not respond to --version"
[ "${source_version}" = "${expected_version}" ] || \
  die "downloaded binary reported '${source_version}', expected '${expected_version}'"
source_sha=$(sha_value "${bin_src}")

# Preflight every target before changing any active binary. The installer may
# run as root while one target is user-writable, so it executes only bin_src in
# the root-owned temporary directory; destination files are verified by digest.
while IFS= read -r INSTALL_DIR; do
  case "${INSTALL_DIR}" in
    *$'\n'*|"") die "invalid empty or multiline install directory" ;;
  esac
  if [ ! -d "${INSTALL_DIR}" ]; then
    mkdir -p "${INSTALL_DIR}" 2>/dev/null || \
      die "could not create ${INSTALL_DIR} (re-run with sudo, or set --install-dir to a writable path)"
  fi
  if [ ! -w "${INSTALL_DIR}" ]; then
    die "${INSTALL_DIR} is not writable (re-run with sudo, or set --install-dir)"
  fi
done <<<"${install_dirs}"

while IFS= read -r INSTALL_DIR; do
  bin_dst="${INSTALL_DIR}/emisar-mcp"
  bin_staged="${INSTALL_DIR}/.emisar-mcp.new.$$"
  install -m 0755 "${bin_src}" "${bin_staged}"
  preserve_owner_for_sudo "${INSTALL_DIR}" "${bin_staged}"

  staged_paths="${staged_paths}${staged_paths:+
}${bin_staged}"
  staged_sha=$(sha_value "${bin_staged}")
  [ "${staged_sha}" = "${source_sha}" ] || \
    die "staged binary checksum changed at ${bin_staged}; no installation was activated"
done <<<"${install_dirs}"

activate_installations() {
  local INSTALL_DIR bin_dst bin_staged bin_backup installed_sha path

  # Link every old executable before changing any active path. Hard links keep
  # the exact old bytes on the destination filesystem and make rollback an
  # atomic rename too. Symlinks and special files are refused rather than
  # silently changing their semantics.
  while IFS= read -r INSTALL_DIR; do
    bin_dst="${INSTALL_DIR}/emisar-mcp"
    bin_backup="${INSTALL_DIR}/.emisar-mcp.old.$$"
    if [ -L "${bin_dst}" ] || { [ -e "${bin_dst}" ] && [ ! -f "${bin_dst}" ]; }; then
      warn "existing ${bin_dst} is not a regular file; refusing to replace it"
      return 1
    fi
    if [ -f "${bin_dst}" ]; then
      if ! ln "${bin_dst}" "${bin_backup}"; then
        warn "could not create rollback link ${bin_backup}; no installation was activated"
        return 1
      fi
      backup_paths="${backup_paths}${backup_paths:+
}${bin_backup}"
    fi
  done <<<"${install_dirs}"

  transaction_active=1
  while IFS= read -r INSTALL_DIR; do
    bin_dst="${INSTALL_DIR}/emisar-mcp"
    bin_staged="${INSTALL_DIR}/.emisar-mcp.new.$$"
    # Record the attempt first so a catchable signal after rename restores it.
    activated_paths="${activated_paths}${activated_paths:+
}${bin_dst}"
    if ! mv -f "${bin_staged}" "${bin_dst}"; then
      warn "could not atomically activate ${bin_dst}"
      return 1
    fi
    installed_sha=$(sha_value "${bin_dst}")
    if [ "${installed_sha}" != "${source_sha}" ]; then
      warn "installed binary checksum changed at ${bin_dst}"
      return 1
    fi
  done <<<"${install_dirs}"

  transaction_active=0
  installed_paths="${activated_paths}"
  staged_paths=""
  if [ -n "${backup_paths}" ]; then
    while IFS= read -r path; do
      if [ -n "${path}" ] && ! rm -f -- "${path}"; then
        warn "could not remove rollback link ${path}"
      fi
    done <<<"${backup_paths}"
  fi
  backup_paths=""
}

activate_installations || die "installation failed; rolling back previous installations"

# ---------------------------------------------------------------------
# Hand the connection phase to the installed bridge
# ---------------------------------------------------------------------
# `emisar-mcp connect` detects the LLM clients installed for this user, offers
# each one individually, and leaves a client that already carries an emisar
# entry untouched (so the portal's upgrade one-liner stays quiet). The API keys
# come from one device-grant approval (RFC 8628 shape): the operator approves
# the printed link in the portal and the poll delivers the keys straight into
# the bridge's own credential state and the client configs — no secret ever
# touches argv, env, history, or sudo's syslog. This script only places the
# binary and hands over the terminal.

tty_available() {
  if [ -t 0 ]; then
    return 0
  fi
  if { exec 3</dev/tty; } 2>/dev/null; then
    exec 3<&-
    return 0
  fi
  return 1
}

# The same truthy contract controls both the install confirmation and whether
# the unattended path may hand off to an interactive browser flow.
interactive_connect_available() {
  ! truthy "${ASSUME_YES}" && tty_available
}
# Plain human-facing output for the interactive phases — no log prefix.
# (Named `out`, and never `say` — macOS ships a text-to-speech /usr/bin/say
# that would win if the function definition were ever missed.)
out() {
  printf '%s\n' "$*"
}

# Bold section line when stdout is a terminal; plain otherwise.
hdr() {
  if [ -t 1 ]; then
    printf '\033[1m%s\033[0m\n' "$*"
  else
    printf '%s\n' "$*"
  fi
}

# Secondary/reference lines (the verify/uninstall footer) — faint on a
# terminal, plain otherwise.
dim() {
  if [ -t 1 ]; then
    printf '\033[2m%s\033[0m\n' "$*"
  else
    printf '%s\n' "$*"
  fi
}
# ---------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------

out ""
hdr "Done! ${expected_version} is installed."
while IFS= read -r bin_dst; do
  out "  ${bin_dst}"
done <<<"${installed_paths}"

first_bin=${installed_paths%%$'\n'*}

# The bridge owns the connection phase: it detects the LLM clients installed
# for this user, runs ONE browser approval covering the direct CLI and every
# client the operator picks, and writes each client's own config shape. Give it
# the terminal explicitly — under the documented `curl … | sudo bash` this
# script's own stdin is the pipe, not the operator.
if interactive_connect_available; then
  # sudo's env_reset clears per-user config-root overrides before this script
  # runs, so connect below uses the default roots; nothing here can recover them.
  if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    roots=()
    if command -v hermes >/dev/null || [ -d "${user_home}/.hermes" ]; then roots+=(HERMES_HOME); fi
    if command -v goose >/dev/null || [ -d "${user_home}/.config/goose" ]; then roots+=(GOOSE_PATH_ROOT); fi
    if [ "${OS}" = linux ] && { command -v code >/dev/null || [ -d "${user_home}/.config/Code" ] || [ -d "${user_home}/.config/Claude" ]; }; then
      roots+=(XDG_CONFIG_HOME)
    fi
    if [ -n "${roots[*]:-}" ]; then
      dim "sudo normally clears these config overrides: ${roots[*]}. If you use one, run '$(connect_command)' in your own shell."
    fi
  fi
  run_cli_as_invoking_user connect --url "${EMISAR_URL}" </dev/tty ||
    warn "connection setup did not finish — run '$(connect_command)', or use the manual snippets at ${EMISAR_URL}/app/agents/connect"
else
  out ""
  out "Connect this machine and your LLM clients: $(connect_command)"
  out "Manual client snippets: ${EMISAR_URL}/app/agents/connect"
fi

out ""
dim "For commands, run emisar-mcp help. To connect more tools, run $(connect_command)."
out ""
dim "To remove everything later:"
uninstall_dir=""
[ "${INSTALL_DIR_EXPLICIT}" = "0" ] || uninstall_dir="${install_dirs}"
dim "  $(uninstall_command "${uninstall_dir}")"
