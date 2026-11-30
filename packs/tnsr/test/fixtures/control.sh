#!/bin/sh
# control.sh '<json>' — reset the TNSR RESTCONF fixture, optionally to another
# release shape ({"release":"25.10"}), with containers emptied
# ({"empty":["netgate-ipsec:ipsec-state"]}) or a rollback timer running
# ({"rollback":true}). Behavior-case arrange step only.
set -eu
body=${1:-}
[ -n "$body" ] || body='{}'
curl -q -sS --fail --globoff --proto '=https' --cacert /packs/tnsr/test/fixtures/server.crt \
	-X POST --data-binary "$body" https://tnsr:8443/__fixture/control >/dev/null
