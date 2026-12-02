#!/bin/bash
set -euo pipefail
umask 077

release=emisar-0.32.1-linux-amd64
release_sha256=6a00956b1a1384141fe670d780fedb881980dc845a47677c8d0b2cdabd939a2a
install_dir=/usr/local/lib/emisar-demo
config_dir=/etc/emisar-demo
private_dir=/run/emisar-demo
script=/usr/local/libexec/emisar-demo-bootstrap

metadata() {
  curl --noproxy '*' --fail --silent --show-error --connect-timeout 5 --max-time 15 \
    -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1"
}

install_release() {
  # Fetch from signed Debian mirrors reachable over IPv6. Install all declared
  # linux-core host dependencies, even though local admission permits two reads.
  local sources=/run/emisar-demo-debian.list
  cat >"$sources" <<'SOURCES'
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian bookworm main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian bookworm-updates main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian-security bookworm-security main
SOURCES
  chmod 0644 "$sources"
  local -a apt_options=(-o Acquire::Retries=3 -o Acquire::ForceIPv6=true -o DPkg::Lock::Timeout=120
    -o "Dir::Etc::sourcelist=$sources" -o Dir::Etc::sourceparts=-)
  apt-get "${apt_options[@]}" update
  DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" install -y --no-install-recommends \
    ca-certificates dmidecode lvm2 mdadm procps smartmontools util-linux

  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error \
    --location --retry 3 --connect-timeout 10 --max-time 150 \
    "https://emisar.dev/releases/runner/runner-v0.32.1/$release.tar.gz" -o "$work/runner.tar.gz"
  printf '%s  %s\n' "$release_sha256" "$work/runner.tar.gz" | sha256sum -c --status
  # Publish a complete version in one rename so an interrupted extraction retries.
  local stage=$install_dir/.installing
  rm -rf -- "$stage"
  install -d -m 0700 "$stage"
  (
    umask 022
    tar --no-same-owner --no-same-permissions -xzf "$work/runner.tar.gz" -C "$stage" \
      "$release/emisar" "$release/packs/linux-core"
  )
  [[ $("$stage/$release/emisar" --version) == 'emisar version 0.32.1' ]]
  chmod 0755 "$stage/$release" "$stage/$release/packs"
  mv "$stage/$release" "$install_dir/$release"
  rmdir "$stage"
}

fetch_enrollment() {
  # The access token exists only in this root process. Only the separate,
  # root-readable EnvironmentFile receives the enrollment key.
  python3 - "$1" >"$work/runner.env" <<'PY'
import base64
import json
import re
import sys
import urllib.error
import urllib.request

resource = sys.argv[1]
if not re.fullmatch(r"projects/[a-z0-9-]+/secrets/emisar-demo-runner-enrollment/versions/[1-9][0-9]*", resource):
    sys.exit("Expected an exact demo enrollment secret version")
http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
metadata = urllib.request.Request(
    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token",
    headers={"Metadata-Flavor": "Google"},
)
try:
    with http.open(metadata, timeout=10) as response:
        token = json.load(response)["access_token"]
    request = urllib.request.Request(
        f"https://secretmanager.googleapis.com/v1/{resource}:access",
        headers={"Authorization": "Bearer " + token},
    )
    with http.open(request, timeout=20) as response:
        key = base64.b64decode(json.load(response)["payload"]["data"], validate=True)
except urllib.error.HTTPError as error:
    sys.exit(f"Demo enrollment credential lookup returned HTTP {error.code}")
if not re.fullmatch(rb"emkey-enroll-[A-Za-z0-9_-]{20,}", key):
    sys.exit("Secret Manager returned an invalid enrollment credential")
sys.stdout.buffer.write(b"EMISAR_ENROLLMENT_KEY=" + key + b"\n")
PY
}

prepare_runner() {
  if ! id emisar-demo >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /var/lib/emisar-demo --shell /usr/sbin/nologin emisar-demo
  fi
  install -d -m 0755 "$install_dir"
  install -d -m 0750 -g emisar-demo "$config_dir"
  install -d -m 0700 -o emisar-demo -g emisar-demo /var/lib/emisar-demo
  install -d -m 0700 "$private_dir"
  work=$(mktemp -d "$private_dir/.bootstrap.XXXXXXXX")
  trap 'rm -rf -- "$work"' EXIT

  if [[ ! -x $install_dir/$release/emisar ]]; then
    install_release
  fi
  ln -sfnT "$release" "$install_dir/current"
  metadata emisar-runner-config >"$work/config.yaml"
  # A 401 makes the runner discard its cached token. Keep its enrollment key
  # available for that retry, including after a VM reboot.
  local version
  version=$(metadata emisar-enrollment-secret)
  fetch_enrollment "$version"
  install -m 0640 -g emisar-demo "$work/config.yaml" "$config_dir/config.yaml.next"
  local diagnostic
  for diagnostic in linux.memory linux.disk_usage; do
    runuser -u emisar-demo -- "$install_dir/current/emisar" --config "$config_dir/config.yaml.next" \
      action describe "$diagnostic" >/dev/null
  done
  mv -f "$config_dir/config.yaml.next" "$config_dir/config.yaml"
  mv -f "$work/runner.env" "$private_dir/runner.env"
  systemctl start emisar-demo.service
}

if [[ $# == 1 && $1 == --prepare ]]; then
  prepare_runner
  exit
fi

install -d -m 0755 /usr/local/libexec
install -m 0700 "$0" "$script.next"
mv -f "$script.next" "$script"

# Only the bootstrap starts the runner, after installing the policy and pack.
cat >/etc/systemd/system/emisar-demo.service <<'UNIT'
[Unit]
Description=Emisar Demo Runner
After=network-online.target
Wants=network-online.target

[Service]
User=emisar-demo
Group=emisar-demo
EnvironmentFile=/run/emisar-demo/runner.env
ExecStart=/usr/local/lib/emisar-demo/current/emisar --config /etc/emisar-demo/config.yaml connect
Restart=on-failure
RestartSec=10s
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/emisar-demo
PrivateTmp=yes
LimitCORE=0
UNIT

cat >/etc/systemd/system/emisar-demo-bootstrap.service <<'UNIT'
[Unit]
Description=Install and configure the Emisar demo runner
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/emisar-demo-bootstrap --prepare
RemainAfterExit=yes
Restart=on-failure
RestartSec=45s
LimitCORE=0
[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 /etc/systemd/system/emisar-demo{,-bootstrap}.service
systemctl mask ssh.service ssh.socket >/dev/null
for unit in ssh.socket ssh.service; do
  if systemctl is-active --quiet "$unit"; then systemctl stop "$unit"; fi
done
systemctl daemon-reload
systemctl enable --now --no-block emisar-demo-bootstrap.service >/dev/null
