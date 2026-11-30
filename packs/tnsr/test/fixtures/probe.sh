#!/bin/sh
# probe.sh '<jq program>' — read the TNSR RESTCONF fixture's state, which a
# mutating action changed, and print the program's JSON result. Behavior-case
# probe step only; the action under test never calls this endpoint.
set -eu
state=$(curl -q -sS --fail --globoff --proto '=https' --cacert /packs/tnsr/test/fixtures/server.crt \
	https://tnsr:8443/__fixture/state)
printf '%s' "$state" | jq -c "$1"
