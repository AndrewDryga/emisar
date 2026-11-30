#!/bin/sh
# tnsr.sh — packaged with the "tnsr" emisar pack. emisar loads it from disk
# when the pack is trusted, journals its SHA-256 with every run, and runs it
# through /bin/sh. It is never fetched or assembled at request time.
#
# Every action runs one subcommand: `tnsr.sh <subcommand>`. The subcommand
# fixes the RESTCONF paths, methods, and jq projections. The action's validated
# arguments arrive only through TNSR_A_* environment variables, never as program
# text. Request bodies are built by jq from those values and list keys are
# percent-encoded with jq's @uri, so an argument can never change which path
# is addressed or inject JSON.
#
# Connection settings are operator configuration, never action arguments:
#   TNSR_URL          https://host[:port] of the TNSR RESTCONF server. Plain
#                     http is accepted only for a loopback address.
#   TNSR_USERNAME     \ RESTCONF `authentication-type user` (PAM). Sent as an
#   TNSR_PASSWORD     / Authorization header through curl's stdin config.
#   TNSR_CLIENT_CERT  \ RESTCONF `authentication-type client-certificate`:
#   TNSR_CLIENT_KEY   / PEM file paths on the runner host. The CN is the user.
#   TNSR_CA_CERT      CA bundle that signed the RESTCONF server certificate.
#   TNSR_INSECURE     "true" skips server certificate verification.
#
# Nothing secret reaches argv: the Authorization header and file paths travel
# in a curl config document on stdin (-K -), and request bodies are files.
#
# Reads that return secret-bearing YANG nodes use allowlist projections, so a
# secret leaf is never named and never emitted. The two config reads that must
# return whole subtrees delete the TNSR secret leaves by name (closed key space
# from the TNSR YANG models); output.redact in each action is the backstop.
set -eu
umask 077

fail() {
	printf 'tnsr: %s\n' "$1" >&2
	exit "${2:-1}"
}

cmd=${1:-}
[ -n "$cmd" ] || fail "missing subcommand" 2

# ---------------------------------------------------------------------------
# Connection configuration
# ---------------------------------------------------------------------------

base=${TNSR_URL:-}
if [ -z "$base" ]; then
	if [ -z "${TNSR_URL+set}" ]; then
		fail "TNSR_URL is not passed to the action; allowlist it in the runner's execution.inherit_env and set it to https://host[:port] of the RESTCONF server." 2
	fi
	fail "TNSR_URL is empty; set it to https://host[:port] of the RESTCONF server." 2
fi
base=${base%/}
case $base in
*[!A-Za-z0-9.:/_\[\]-]*)
	fail "TNSR_URL must be scheme://host[:port] with no user info, path, query, or spaces." 2
	;;
esac
case $base in
https://*) hostport=${base#https://} ;;
http://127.0.0.1 | http://127.0.0.1:* | http://localhost | http://localhost:* | http://\[::1\] | http://\[::1\]:*)
	hostport=${base#http://}
	;;
http://*)
	fail "TNSR_URL uses plain http to a non-loopback host, which would send RESTCONF logins unencrypted; use https." 2
	;;
*) fail "TNSR_URL must start with https:// (plain http is accepted only for a loopback address)." 2 ;;
esac
case $hostport in
'' | */*) fail "TNSR_URL must be scheme://host[:port] with no path." 2 ;;
esac

if [ -z "${TNSR_USERNAME:-}" ] && [ -z "${TNSR_CLIENT_CERT:-}" ]; then
	fail "No RESTCONF login is configured. Set TNSR_USERNAME and TNSR_PASSWORD (authentication-type user) or TNSR_CLIENT_CERT and TNSR_CLIENT_KEY (authentication-type client-certificate), and allowlist them in execution.inherit_env." 2
fi
if [ -n "${TNSR_USERNAME:-}" ] && [ -z "${TNSR_PASSWORD:-}" ]; then
	if [ -z "${TNSR_PASSWORD+set}" ]; then
		fail "TNSR_USERNAME is set but TNSR_PASSWORD is not passed to the action; allowlist it in execution.inherit_env." 2
	fi
	fail "TNSR_USERNAME is set but TNSR_PASSWORD is empty." 2
fi
if [ -n "${TNSR_CLIENT_CERT:-}" ] && [ -z "${TNSR_CLIENT_KEY:-}" ]; then
	fail "TNSR_CLIENT_CERT is set but TNSR_CLIENT_KEY is empty; both PEM paths are required." 2
fi

# The curl config is held in a shell variable and written to curl's stdin by
# the printf builtin, so the Authorization header never appears in argv.
curl_cfg=$(jq -rn '
	def q:
		if (index("\n") != null) or (index("\r") != null) then
			error("a TNSR connection setting contains a line break")
		else
			"\"" + (split("\\") | join("\\\\") | split("\"") | join("\\\"")) + "\""
		end;
	(env.TNSR_USERNAME // "") as $user
	| (if $user != "" then
			"header = " + ("Authorization: Basic " + (($user + ":" + (env.TNSR_PASSWORD // "")) | @base64) | q)
		else empty end),
	  (if (env.TNSR_CLIENT_CERT // "") != "" then
			"cert = " + (env.TNSR_CLIENT_CERT | q), "key = " + (env.TNSR_CLIENT_KEY | q)
		else empty end),
	  (if (env.TNSR_CA_CERT // "") != "" then "cacert = " + (env.TNSR_CA_CERT | q) else empty end),
	  (if (env.TNSR_INSECURE // "") == "true" then "insecure" else empty end)
') || fail "could not build the RESTCONF connection settings" 2

tmp=$(mktemp -d "${TMPDIR:-/tmp}/emisar-tnsr.XXXXXXXX") || fail "could not create a private temporary directory"
trap 'rm -rf -- "$tmp"' 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

req_timeout=25
max_body=16777216

# ---------------------------------------------------------------------------
# RESTCONF transport
# ---------------------------------------------------------------------------

# api_error CODE METHOD PATH — report a RESTCONF error and exit. The message is
# taken from the ietf-restconf:errors body; a body that is not one is cut short.
api_error() {
	ae_detail=$(jq -r '
		(.["ietf-restconf:errors"].error // empty)
		| (if type == "array" then .[] else . end)
		| [(."error-tag" // ""), (."error-message" // ""),
		   ((."error-path" // "") | if . == "" then "" else "at " + . end)]
		| map(select(. != "")) | join(": ")
	' "$tmp/body" 2>/dev/null | head -n 3 | cut -c1-400 | tr '\n' ';' | sed 's/;$//') || ae_detail=""
	if [ -z "$ae_detail" ]; then
		ae_detail=$(head -c 300 "$tmp/body" 2>/dev/null | tr -d '\000' | tr '\n\r' '  ') || ae_detail=""
	fi
	case $1 in
	401) ae_hint="authentication failed; check TNSR_USERNAME and TNSR_PASSWORD or the client certificate, and the RESTCONF authentication-type" ;;
	403) ae_hint="denied by NACM; grant this RESTCONF user the rule listed in the pack setup" ;;
	404) ae_hint="no such resource on this TNSR release" ;;
	409) ae_hint="the entry already exists" ;;
	415) ae_hint="unsupported media type" ;;
	*) ae_hint="" ;;
	esac
	fail "RESTCONF $2 $3 returned HTTP $1${ae_detail:+: $ae_detail}${ae_hint:+ ($ae_hint)}"
}

# request METHOD PATH [BODY_FILE] [empty] — one RESTCONF request; the response
# body lands in $tmp/body. With "empty", a 404 whose error says the instance
# does not exist (Clixon's answer for an empty container) becomes {}.
request() {
	rq_method=$1
	rq_path=$2
	rq_data=${3:-}
	rq_missing=${4:-}
	set -- -q --globoff --proto '=https,http' --max-redirs 0 -sS -K - \
		--connect-timeout 10 --max-time "$req_timeout" --max-filesize "$max_body" \
		-H 'Accept: application/yang-data+json' -X "$rq_method" \
		-o "$tmp/body" -w '%{http_code}'
	if [ -n "$rq_data" ]; then
		set -- "$@" -H 'Content-Type: application/yang-data+json' --data-binary "@$rq_data"
	fi
	: >"$tmp/body"
	if code=$(printf '%s\n' "$curl_cfg" | curl "$@" "$base$rq_path"); then
		rq_rc=0
	else
		rq_rc=$?
	fi
	if [ "$rq_rc" -ne 0 ]; then
		case $rq_rc in
		63) fail "RESTCONF response for $rq_method $rq_path exceeded $max_body bytes" ;;
		28) fail "RESTCONF $rq_method $rq_path timed out after ${req_timeout}s" ;;
		*) fail "could not complete RESTCONF $rq_method $rq_path at $base: transport error $rq_rc" ;;
		esac
	fi
	case "$code" in
	2*)
		[ -s "$tmp/body" ] || printf '{}' >"$tmp/body"
		return 0
		;;
	404)
		if [ "$rq_missing" = empty ] && jq -e '
			[.. | strings | select(index("does not exist") != null)] | length > 0
		' "$tmp/body" >/dev/null 2>&1; then
			printf '{}' >"$tmp/body"
			return 0
		fi
		;;
	esac
	api_error "$code" "$rq_method" "$rq_path"
}

# get PATH NAME [empty] — GET into $tmp/NAME.
get() {
	request GET "$1" "" "${3:-}"
	mv -- "$tmp/body" "$tmp/$2"
}

# exists PATH — 0 when the data node exists, 1 when RESTCONF says it does not.
exists() {
	request GET "$1" "" empty
	jq -e 'length > 0' "$tmp/body" >/dev/null
}

# rpc MODULE:NAME NAME [INPUT_FILE] — POST an operation into $tmp/NAME. The
# input file already holds {"<module>:input":[{...}]}, the form Netgate's
# RESTCONF examples use.
rpc() {
	request POST "/restconf/operations/$1" "${3:-}"
	mv -- "$tmp/body" "$tmp/$2"
}

# body NAME JQ_PROGRAM [jq args...] — build a request body file from TNSR_A_*
# values with jq, never by string concatenation.
body() {
	bd_name=$1
	bd_prog=$2
	shift 2
	jq -n "$@" "$JQ_LIB$bd_prog" >"$tmp/$bd_name" || fail "could not build the request body" 2
}

# enc VALUE — percent-encode one RESTCONF list key (RFC 8040 section 3.5.3).
enc() {
	jq -rn --arg v "$1" '$v | @uri'
}

# out JQ_PROGRAM [jq args...] — project the named response files to stdout.
out() {
	ou_prog=$1
	shift
	jq -n "$@" "$JQ_LIB$ou_prog"
}

# textout FILE MAXCHARS — print an RPC's `stdout` leaf as text, clipped.
textout() {
	jq -r --argjson n "$2" "$JQ_LIB"'unwrap | (.stdout // .result // "") | text_out($n)' "$1"
}

# ---------------------------------------------------------------------------
# Shared jq definitions
# ---------------------------------------------------------------------------

# RFC 7951 encodes 64-bit integers and decimal64 as strings; `num` reads both.
# `ident` drops a module prefix from an identityref or member name. `child`
# finds a member whether or not it carries a module prefix (augmented nodes
# such as netgate-vrrp:vrrp do).
JQ_LIB='
def num: if type == "string" then (tonumber? // .) else . end;
def ident: if type == "string" then (split(":") | last) else . end;
def flag: if . == [null] then true elif . == null then false else . end;
def list: if . == null then [] elif type == "array" then . else [.] end;
def unwrap: if type == "object" and length == 1 then (to_entries[0].value) else . end;
def items(k): if type == "array" then . elif type == "object" and has(k) then (.[k] | list) elif type == "object" and length == 0 then [] else [.] end;
def child(k): if type == "object" then ([to_entries[] | select(.key | ident == k) | .value] | first) else null end;
def clip(n): if type == "string" and length > n then .[:n] + "..." else . end;
def text_out(n):
	(if type == "string" then . else "" end) as $t
	| if ($t | length) > n then $t[:n] + "\n[output truncated after \(n) characters; narrow the request]" else $t end;
def opt(k; v): if v == null or v == "" then {} else {(k): v} end;
def secret_leaves: ["psk", "key", "secret", "password", "user-password", "bind-password",
	"private-key", "network-key", "authentication-key", "key-string", "auth-string",
	"area-password", "domain-password", "md5", "clear", "community-name", "token",
	"license-phrase", "export-password", "base64"];
def strip_secrets:
	secret_leaves as $s
	| walk(if type == "object" then with_entries(select((.key | ident) as $k | ($s | index([$k])) == null)) else . end);
def ip4int:
	split(".") | if length == 4 then (map(tonumber? // -1)) as $o
		| if any($o[]; . < 0 or . > 255) then null else ((($o[0] * 256 + $o[1]) * 256 + $o[2]) * 256 + $o[3]) end
	else null end;
def ip4net:
	(split("/")) as $p | ($p[0] | ip4int) as $a
	| (if ($p | length) == 2 then ($p[1] | tonumber? // -1) else 32 end) as $l
	| if $a == null or $l < 0 or $l > 32 then null else {addr: $a, len: $l} end;
def ip4contains($outer; $inner):
	($outer | ip4net) as $o | ($inner | ip4net) as $i
	| if $o == null or $i == null or $i.len < $o.len then false
	  else (pow(2; 32 - $o.len)) as $b | (($o.addr / $b) | floor) == (($i.addr / $b) | floor) end;
def endpoint:
	if . == null then null else
	{
		address: (."ipv4-prefix" // ."ipv6-prefix" // null),
		prefix_table: (."prefix-table-name"),
		interface_addresses: (."if-name"),
		ports: (if ."port-min" != null then
				(if ."port-max" != null and ."port-max" != ."port-min" then "\(."port-min")-\(."port-max")" else "\(."port-min")" end)
			else null end),
		port_table: (."port-table-name"),
		inverted: ((.inverted // false) | flag)
	} | with_entries(select(.value != null and .value != false))
	end;
def protocols: (."protocol-set") | if . == null then null else (tostring | split(" ")) end;
'

# ---------------------------------------------------------------------------
# Argument helpers (values arrive from the validated action arguments)
# ---------------------------------------------------------------------------

limit_arg() {
	la_value=${1:-}
	case $la_value in
	'' | *[!0-9]*) fail "limit must be a positive integer" 2 ;;
	esac
	printf '%s' "$la_value"
}

# count_set VALUE... — how many of the values are non-empty.
count_set() {
	cs_n=0
	for cs_v in "$@"; do
		if [ -n "$cs_v" ]; then cs_n=$((cs_n + 1)); fi
	done
	printf '%s' "$cs_n"
}

# A destination that is a bare address becomes a host prefix.
host_prefix() {
	case $1 in
	*/*) printf '%s' "$1" ;;
	*:*) printf '%s/128' "$1" ;;
	*) printf '%s/32' "$1" ;;
	esac
}

# ---------------------------------------------------------------------------
# System, license, dataplane
# ---------------------------------------------------------------------------

cmd_system_status() {
	get /restconf/data/netgate-system:system-state sys
	get /restconf/data/netgate-dataplane:dataplane-state dp empty
	out '
	($s[0] | unwrap) as $sys | ($d[0] | unwrap) as $dp
	| ($sys."total-ram" | num) as $total | ($sys."free-ram" | num) as $free
	| (($dp.cpu.threads.thread // []) | list) as $threads
	| {
		product: {
			vendor: ($sys.product."product-vendor"),
			name: ($sys.product."product-name"),
			model: ($sys.product."product-model"),
			version: ($sys.product."product-version"),
			serial: ($sys.product."product-serial")
		},
		platform: {
			os_name: ($sys.platform."os-name"),
			os_release: ($sys.platform."os-release"),
			os_version: ($sys.platform."os-version"),
			machine: ($sys.platform.machine)
		},
		uptime_seconds: (($sys.uptime | num) as $u | if ($u | type) == "number" then (($u / 100) | floor) else null end),
		memory: {
			total_ram: $total, free_ram: $free,
			shared_ram: ($sys."shared-ram" | num), buffer_ram: ($sys."buffer-ram" | num),
			total_swap: ($sys."total-swap" | num), free_swap: ($sys."free-swap" | num),
			used_percent: (if ($total | type) == "number" and $total > 0 and ($free | type) == "number"
				then (((($total - $free) * 1000 / $total) | floor) / 10) else null end)
		},
		dataplane: {
			config_synced: (if $dp | has("config-synced") then $dp."config-synced" else null end),
			worker_threads: ([$threads[] | select(.type == "workers")] | length),
			threads: [$threads[] | {
				id: (.id | num), name: (.name), type: (.type),
				cpu_id: (."cpu-id" | num), core: (.core | num), socket: (."cpu-socket" | num)
			}]
		}
	}' --slurpfile s "$tmp/sys" --slurpfile d "$tmp/dp"
}

cmd_license() {
	rpc netgate-license:license-get lic
	out '
	($l[0] | unwrap) as $lic
	| {
		licensed_to: ($lic.name),
		extensions: [(($lic.extensions.extension // []) | list)[] | {
			name: (.name), value: ((.value) | clip(200)), oid: (.oid)
		}]
	}' --slurpfile l "$tmp/lic"
}

cmd_dataplane_counters() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-200}")
	rpc netgate-interface:packet-counters pc
	out '
	($p[0] | unwrap | .stdout // "") as $text
	| [$text | split("\n")[]
		| split(" ") | map(select(. != ""))
		| select(length >= 4 and (.[0] | tonumber? // null) != null)
		| {count: (.[0] | tonumber), node: .[1], reason: (.[2:-1] | join(" ")), severity: .[-1]}] as $rows
	| [$rows[]
		| select($severity == "all" or .severity == $severity)
		| select($node == "" or (.node | index($node)) != null)] as $match
	| ($match | sort_by(-.count)) as $sorted
	| {
		counters: $sorted[:$limit],
		returned: ([$sorted[:$limit][]] | length),
		total_matching: ($match | length),
		truncated: (($match | length) > $limit),
		parsed: (($rows | length) > 0 or ($text | length) == 0)
	}
	| if .parsed then del(.parsed) else . + {raw: ($text | text_out(20000))} | del(.parsed) end
	' --slurpfile p "$tmp/pc" --arg severity "${TNSR_A_SEVERITY:-all}" \
		--arg node "${TNSR_A_NODE_CONTAINS:-}" --argjson limit "$lim_limit"
}

# ---------------------------------------------------------------------------
# Interfaces
# ---------------------------------------------------------------------------

IF_LIB='
def counters_summary: (.counters // {}) as $c | {
	rx_bytes: ($c."rx-bytes" | num), tx_bytes: ($c."tx-bytes" | num),
	rx_packets: ($c."rx-packets" | num), tx_packets: ($c."tx-packets" | num),
	rx_errors: ($c."rx-error" | num), tx_errors: ($c."tx-error" | num),
	drops: ($c.drop | num), punts: ($c.punt | num),
	rx_miss: ($c."rx-miss" | num), rx_no_buffer: ($c."rx-no-buffer" | num),
	rx_bits_per_second: ($c."rx-bits-average" | num), tx_bits_per_second: ($c."tx-bits-average" | num),
	rx_packets_per_second: ($c."rx-packets-average" | num), tx_packets_per_second: ($c."tx-packets-average" | num)
};
def nz(v): (v | num) as $n | ($n | type) == "number" and $n > 0;
def issues:
	(.counters // {}) as $c
	| [ (if (."admin-status" // "") == "up" and (."link-status" // "") != "up" then "link down while admin up" else empty end),
	    (if nz($c."rx-error") then "rx errors" else empty end),
	    (if nz($c."tx-error") then "tx errors" else empty end),
	    (if nz($c."rx-miss") then "rx misses (receive ring overrun)" else empty end),
	    (if nz($c."rx-no-buffer") then "rx no-buffer drops" else empty end),
	    (if nz($c.drop) then "dataplane drops" else empty end) ];
def acl_bindings:
	(."access-list" // {}) as $a
	| {
		input: [(($a.input."acl-list" // []) | list)[] | {acl: ."acl-name", sequence: (.sequence | num)}],
		output: [(($a.output."acl-list" // []) | list)[] | {acl: ."acl-name", sequence: (.sequence | num)}],
		macip: ($a.macip."macip-name")
	};
def vrrp_instances(fam):
	[ ((.[fam] // {}) | child("vrrp") // {}) | ((."vrrp-instance" // []) | list)[] | {
		family: fam, vrid: (.vrid | num), state: ((.state) | ident),
		priority: (.priority | num), preempt: (.preempt.enabled),
		accept_mode: (."accept-mode"),
		advertise_interval_centiseconds: (."advertise-interval-centi-sec" | num),
		virtual_addresses: [(((."virtual-ipv4-addresses"."virtual-ipv4-address" // ."virtual-ipv6-addresses"."virtual-ipv6-address") // []) | list)[] | (."ipv4-address" // ."ipv6-address")],
		is_owner: (."is-owner"),
		master_down_interval: (."master-down-interval" | num), skew_time: (."skew-time" | num),
		virtual_mac: (."virtual-mac"),
		tracked_interfaces: [((.track.interfaces.interface // []) | list)[] | {interface: .interface, priority_decrement: (."priority-decrement" | num)}]
	} ];
def iface_summary: {
	name, description: (.description),
	admin: (."admin-status"), link: (."link-status"),
	link_speed: (."link-speed" | num), duplex: (."link-duplex"), mtu: (."link-mtu" | num),
	mac: (."mac-address"), vrf: (.vrf),
	ipv4: [((.ipv4.address.ip // []) | list)[]], ipv6: [((.ipv6.address.ip // []) | list)[]],
	vlan: (if .subif != null and (.subif."outer-vlan-id" != null or .subif.subid != null) then
		{subid: (.subif.subid | num), outer_vlan: (.subif."outer-vlan-id" | num), inner_vlan: (.subif."inner-vlan-id" | num), dot1ad: (.subif.dot1ad)} else null end),
	bond: (.bond."if-name"),
	counters: counters_summary,
	issues: issues
};
'

cmd_interfaces() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-100}")
	get /restconf/data/netgate-interface:interfaces-state ifs empty
	out "$IF_LIB"'
	[(($i[0] | unwrap | .interface // []) | list)[]
		| select($contains == "" or (.name | index($contains)) != null)
		| iface_summary
		| select($problems != "true" or (.issues | length) > 0)] as $all
	| {
		interfaces: $all[:$limit],
		returned: ([$all[:$limit][]] | length),
		total_matching: ($all | length),
		truncated: (($all | length) > $limit)
	}' --slurpfile i "$tmp/ifs" --arg contains "${TNSR_A_NAME_CONTAINS:-}" \
		--arg problems "${TNSR_A_PROBLEMS_ONLY:-false}" --argjson limit "$lim_limit"
}

cmd_interface() {
	name=${TNSR_A_NAME:-}
	[ -n "$name" ] || fail "name is required" 2
	key=$(enc "$name")
	get "/restconf/data/netgate-interface:interfaces-state/interface=$key" st empty
	if ! jq -e 'length > 0' "$tmp/st" >/dev/null; then
		fail "interface $name does not exist; list interface names with tnsr.interfaces" 3
	fi
	get "/restconf/data/netgate-interface:interfaces-config/interface=$key" cf empty
	out "$IF_LIB"'
	([($s[0] | unwrap) | list[]] | first) as $st
	| ([($c[0] | unwrap) | list[]] | first // {}) as $cf
	| ($st | iface_summary) + {
		if_index: ($st."if-index" | num),
		counters: (($st.counters // {}) | with_entries(.value |= num)),
		counters_reset_time: ($st.counters."reset-time" | num),
		access_lists: ($st | acl_bindings),
		ipv4_settings: (($st.ipv4 // {}) | {mtu: (.mtu | num), tcp_mss: (.tcp.mss.value | num), unnumbered: (.unnumbered)}),
		vrrp: (($st | vrrp_instances("ipv4")) + ($st | vrrp_instances("ipv6"))),
		config: ($cf | strip_secrets | {
			enabled: (.enabled), description: (.description), mtu: (.mtu | num),
			rx_mode: (."rx-mode"), vrf: (.vrf), mac_address: (."mac-address"),
			ipv4: [((.ipv4.address.ip // []) | list)[]], ipv6: [((.ipv6.address.ip // []) | list)[]],
			ipv4_tcp_mss: (.ipv4.tcp.mss), ipv6_tcp_mss: (.ipv6.tcp.mss),
			dhcp_client: (."dhcp-client"), bond: (.bond), bridge: (.bridge),
			lldp: (.lldp), vlan_tag_rewrite: (."vlan-tag-rewrite"),
			collect_detailed_stats: (."collect-detailed-stats")
		})
	}' --slurpfile s "$tmp/st" --slurpfile c "$tmp/cf"
}

cmd_bonds() {
	get /restconf/data/netgate-interface:interfaces-state/bond-table bonds empty
	get /restconf/data/netgate-interface:interfaces-state/lacp-table lacp empty
	out '
	def partner(p): (p // {}) | {system: (.system), system_priority: (."system-priority" | num), key: (.key | num), port: (."port-number" | num), port_priority: (."port-priority" | num), state: (.state | num)};
	{
		bonds: [(($b[0] | unwrap | .bond // []) | list)[] | {
			instance: (.instance | num), interface: (."if-name"), mode: (.mode),
			load_balance: (."load-balance"), mac: (."mac-address"),
			active_members: (."active-slaves" | num), members: (.slaves | num),
			member_interfaces: [((."slave-if-table"."slave-if" // []) | list)[] | {interface: ."if-name", passive: (.passive), long_timeout: (."long-timeout")}],
			degraded: ((."active-slaves" | num) as $a | (.slaves | num) as $m | ($a | type) == "number" and ($m | type) == "number" and $a < $m)
		}],
		lacp: [(($l[0] | unwrap | ."lacp-entry" // []) | list)[] | {
			member: ."slave-if-name", bond: (."bond-if-name"),
			rx_state: (."rx-state"), tx_state: (."tx-state"),
			mux_state: (."mux-state"), ptx_state: (."ptx-state"),
			actor: partner(.actor), partner: partner(.partner)
		}]
	}' --slurpfile b "$tmp/bonds" --slurpfile l "$tmp/lacp"
}

cmd_vrrp() {
	get /restconf/data/netgate-interface:interfaces-state ifs empty
	out "$IF_LIB"'
	[(($i[0] | unwrap | .interface // []) | list)[] | . as $ifrow
		| (vrrp_instances("ipv4") + vrrp_instances("ipv6"))[]
		| {interface: $ifrow.name, link: ($ifrow."link-status")} + .] as $all
	| {
		instances: $all,
		count: ($all | length),
		master_count: ([$all[] | select(.state == "master")] | length)
	}' --slurpfile i "$tmp/ifs"
}

cmd_clear_interface_counters() {
	name=${TNSR_A_NAME:-}
	if [ -n "$name" ]; then
		if ! exists "/restconf/data/netgate-interface:interfaces-state/interface=$(enc "$name")"; then
			fail "interface $name does not exist; list interface names with tnsr.interfaces" 3
		fi
	fi
	body in '{"netgate-interface:input": [opt("interface"; $name)]}' --arg name "$name"
	rpc netgate-interface:clear-interface-counters res "$tmp/in"
	out '{cleared: (if $name == "" then "all interfaces" else $name end)}' --arg name "$name"
}

cmd_interface_set_enabled() {
	name=${TNSR_A_NAME:-}
	enabled=${TNSR_A_ENABLED:-}
	[ -n "$name" ] || fail "name is required" 2
	case $enabled in true | false) ;; *) fail "enabled must be true or false" 2 ;; esac
	key=$(enc "$name")
	get "/restconf/data/netgate-interface:interfaces-config/interface=$key" before empty
	if ! jq -e 'length > 0' "$tmp/before" >/dev/null; then
		fail "interface $name has no configuration entry; list interface names with tnsr.interfaces" 3
	fi
	body in '{"netgate-interface:interface": [{name: $name, enabled: ($enabled == "true")}]}' \
		--arg name "$name" --arg enabled "$enabled"
	request PATCH "/restconf/data/netgate-interface:interfaces-config/interface=$key" "$tmp/in"
	get "/restconf/data/netgate-interface:interfaces-state/interface=$key" after empty
	out '
	([($b[0] | unwrap) | list[]] | first // {}) as $before
	| ([($a[0] | unwrap) | list[]] | first // {}) as $after
	| {
		interface: $name,
		enabled: ($enabled == "true"),
		previously_enabled: (if $before | has("enabled") then $before.enabled else null end),
		admin_status: ($after."admin-status"),
		link_status: ($after."link-status")
	}' --slurpfile b "$tmp/before" --slurpfile a "$tmp/after" --arg name "$name" --arg enabled "$enabled"
}

# ---------------------------------------------------------------------------
# Neighbors and routing
# ---------------------------------------------------------------------------

cmd_neighbors() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-200}")
	get /restconf/data/netgate-neighbor:neighbor-state/neighbor-table nb empty
	out '
	[(($n[0] | unwrap | .interface // []) | list)[] | . as $ifrow
		| select($iface == "" or $ifrow."if-name" == $iface)
		| ((.neighbors."neighbor-entry" // []) | list)[]
		| {interface: $ifrow."if-name", address: ."ip-address", mac: (."mac-address"),
		   static: (."is-static"), age: (.age | num)}
		| select($address == "" or .address == $address)
		| select($mac == "" or ((.mac // "") | ascii_downcase) == ($mac | ascii_downcase))] as $all
	| {
		neighbors: $all[:$limit],
		returned: ([$all[:$limit][]] | length),
		total_matching: ($all | length),
		truncated: (($all | length) > $limit)
	}' --slurpfile n "$tmp/nb" --arg iface "${TNSR_A_INTERFACE:-}" --arg address "${TNSR_A_ADDRESS:-}" \
		--arg mac "${TNSR_A_MAC:-}" --argjson limit "$lim_limit"
}

ROUTE_LIB='
def hop: {
	via: (."ipv4-address" // ."ipv6-address" // null), interface: (."if-name"),
	next_hop_table: (."next-hop-table-name"), weight: (.weight | num),
	drop: (.drop), local: (.local),
	null_send_unreach: (."null-send-unreach"), null_send_prohibit: (."null-send-prohibit")
} | with_entries(select(.value != null));
def route(fam): {
	family: fam, destination: ."destination-prefix", description: (.description),
	priority: (.priority | num), class: (.class),
	next_hops: [((."next-hop".hop // []) | list)[] | hop]
} | with_entries(select(.value != null));
'

cmd_static_routes() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-500}")
	get /restconf/data/netgate-route-table:route-table-state/static-routes rt empty
	out "$ROUTE_LIB"'
	[(($r[0] | unwrap | ."route-table" // []) | list)[] | select($table == "" or .name == $table)] as $tables
	| [$tables[] | . as $t | (((."ipv4-routes".route // []) | list)[] | route("ipv4")), (((."ipv6-routes".route // []) | list)[] | route("ipv6"))
		| {table: $t.name} + .] as $routes
	| {
		tables: [$tables[] | {name, id: (.id | num), description: (.description)}],
		routes: $routes[:$limit],
		returned: ([$routes[:$limit][]] | length),
		total_matching: ($routes | length),
		truncated: (($routes | length) > $limit)
	}' --slurpfile r "$tmp/rt" --arg table "${TNSR_A_TABLE:-}" --argjson limit "$lim_limit"
}

cmd_route_lookup() {
	dest=${TNSR_A_DESTINATION:-}
	[ -n "$dest" ] || fail "destination is required" 2
	prefix=$(host_prefix "$dest")
	body in '{"netgate-route-table:input": [{"table-name": $table, prefix: $prefix, exact: ($exact == "true")}]}' \
		--arg table "${TNSR_A_TABLE:-default}" --arg prefix "$prefix" --arg exact "${TNSR_A_EXACT:-false}"
	rpc netgate-route-table:route-lookup res "$tmp/in"
	out '
	($r[0] | unwrap | .route // {}) as $route
	| {
		table: ($route."table-name" // $table), table_id: ($route."table-id" | num),
		query: $prefix,
		matched_prefix: ($route."destination-prefix"),
		priority: ($route.priority | num),
		paths: [(($route.paths.path // []) | list)[] | {
			path_id: (."path-id" | num), via: (."ip-address"), interface: (."if-name"),
			weight: (.weight | num), drop: (.drop), local: (.local),
			null_send_unreach: (."null-send-unreach"), null_send_prohibit: (."null-send-prohibit")
		} | with_entries(select(.value != null))]
	}' --slurpfile r "$tmp/res" --arg table "${TNSR_A_TABLE:-default}" --arg prefix "$prefix"
}

route_paths() {
	rp_table=$1
	rp_dest=$2
	case $rp_dest in
	*:*) rp_fam=ipv6-routes ;;
	*) rp_fam=ipv4-routes ;;
	esac
	cfg_path="/restconf/data/netgate-route-table:route-table-config/static-routes/route-table=$(enc "$rp_table")/$rp_fam/route=$(enc "$rp_dest")"
	state_path="/restconf/data/netgate-route-table:route-table-state/static-routes/route-table=$(enc "$rp_table")/$rp_fam/route=$(enc "$rp_dest")"
	table_path="/restconf/data/netgate-route-table:route-table-config/static-routes/route-table=$(enc "$rp_table")"
}

cmd_static_route_add() {
	table=${TNSR_A_TABLE:-default}
	dest=${TNSR_A_DESTINATION:-}
	nexthop=${TNSR_A_NEXT_HOP:-}
	iface=${TNSR_A_INTERFACE:-}
	blackhole=${TNSR_A_BLACKHOLE:-false}
	[ -n "$dest" ] || fail "destination is required" 2
	if [ "$blackhole" = true ]; then
		[ -z "$nexthop" ] && [ -z "$iface" ] || fail "blackhole routes take no next_hop or interface" 2
	else
		[ -n "$nexthop" ] || [ -n "$iface" ] || fail "give next_hop, interface, or blackhole: true" 2
	fi
	case $dest in
	*:*) case $nexthop in '' | *:*) ;; *) fail "an IPv6 destination needs an IPv6 next_hop" 2 ;; esac ;;
	*) case $nexthop in *:*) fail "an IPv4 destination needs an IPv4 next_hop" 2 ;; esac ;;
	esac
	route_paths "$table" "$dest"
	exists "$table_path" || fail "route table $table does not exist; list tables with tnsr.static_routes" 3
	if exists "$cfg_path"; then
		fail "a static route for $dest already exists in table $table; delete it first or inspect it with tnsr.static_routes" 3
	fi
	body in '
	{"netgate-route-table:route": [
		{"destination-prefix": $dest}
		+ opt("description"; $description)
		+ {"next-hop": {hop: [
			{"hop-id": 0}
			+ (if $blackhole == "true" then {drop: true} else {} end)
			+ (if $nexthop == "" then {} elif ($dest | index(":")) != null then {"ipv6-address": $nexthop} else {"ipv4-address": $nexthop} end)
			+ opt("if-name"; $iface)
		]}}
	]}' --arg dest "$dest" --arg description "${TNSR_A_DESCRIPTION:-}" --arg blackhole "$blackhole" \
		--arg nexthop "$nexthop" --arg iface "$iface"
	request PUT "$cfg_path" "$tmp/in"
	get "$state_path" after empty
	out "$ROUTE_LIB"'
	([($a[0] | unwrap) | list[]] | first) as $r
	| {
		table: $table, destination: $dest, created: true,
		applied: ($r != null),
		route: (if $r == null then null else ($r | route(if ($dest | index(":")) != null then "ipv6" else "ipv4" end)) end)
	}' --slurpfile a "$tmp/after" --arg table "$table" --arg dest "$dest"
}

cmd_static_route_delete() {
	table=${TNSR_A_TABLE:-default}
	dest=${TNSR_A_DESTINATION:-}
	[ -n "$dest" ] || fail "destination is required" 2
	route_paths "$table" "$dest"
	get "$cfg_path" before empty
	if ! jq -e 'length > 0' "$tmp/before" >/dev/null; then
		out '{table: $table, destination: $dest, deleted: false, reason: "no static route for this destination in the table"}' \
			--arg table "$table" --arg dest "$dest"
		return 0
	fi
	request DELETE "$cfg_path"
	exists "$state_path" && still=true || still=false
	out "$ROUTE_LIB"'
	([($b[0] | unwrap) | list[]] | first) as $r
	| {
		table: $table, destination: $dest, deleted: true, still_in_state: ($still == "true"),
		deleted_route: ($r | route(if ($dest | index(":")) != null then "ipv6" else "ipv4" end))
	}' --slurpfile b "$tmp/before" --arg table "$table" --arg dest "$dest" --arg still "$still"
}

# ---------------------------------------------------------------------------
# Dynamic routing (FRR through netgate-bgp / netgate-ospf / netgate-ospf6)
# ---------------------------------------------------------------------------

cmd_bgp_summary() {
	body in '{"netgate-bgp:input": [{request: "summary", "vrf-id": $vrf} + opt("family"; $family)]}' \
		--arg vrf "${TNSR_A_VRF:-default}" --arg family "${TNSR_A_FAMILY:-}"
	rpc netgate-bgp:bgp-show res "$tmp/in"
	textout "$tmp/res" 60000
}

cmd_bgp_neighbors() {
	peer=${TNSR_A_PEER:-}
	view=${TNSR_A_VIEW:-}
	family=${TNSR_A_FAMILY:-}
	if [ -n "$view" ]; then
		[ -n "$peer" ] || fail "view needs a peer" 2
		[ -n "$family" ] || fail "view needs a family (ipv4 or ipv6)" 2
	fi
	body in '{"netgate-bgp:input": [{request: "neighbors", "vrf-id": $vrf} + opt("peer"; $peer) + opt("param"; $view) + opt("family"; $family)]}' \
		--arg vrf "${TNSR_A_VRF:-default}" --arg peer "$peer" --arg view "$view" --arg family "$family"
	rpc netgate-bgp:bgp-show res "$tmp/in"
	textout "$tmp/res" 60000
}

cmd_bgp_prefix() {
	prefix=${TNSR_A_PREFIX:-}
	[ -n "$prefix" ] || fail "prefix is required" 2
	case $prefix in *:*) family=ipv6 ;; *) family=ipv4 ;; esac
	body in '{"netgate-bgp:input": [{request: "network", "vrf-id": $vrf, net: $prefix, family: $family}]}' \
		--arg vrf "${TNSR_A_VRF:-default}" --arg prefix "$prefix" --arg family "$family"
	rpc netgate-bgp:bgp-show res "$tmp/in"
	textout "$tmp/res" 60000
}

cmd_ospf() {
	body in '{"netgate-ospf:input": [{request: $request} + opt("vrf-id"; $vrf) + opt("param"; $param)]}' \
		--arg request "${TNSR_A_VIEW:-neighbor}" --arg vrf "${TNSR_A_VRF:-}" --arg param "${TNSR_A_LSA_TYPE:-}"
	rpc netgate-ospf:ospf-show res "$tmp/in"
	textout "$tmp/res" 60000
}

cmd_ospf6() {
	body in '{"netgate-ospf6:input": [{request: $request} + opt("vrf-id"; $vrf)]}' \
		--arg request "${TNSR_A_VIEW:-neighbor}" --arg vrf "${TNSR_A_VRF:-}"
	rpc netgate-ospf6:ospf6-show res "$tmp/in"
	textout "$tmp/res" 60000
}

cmd_bgp_reset() {
	peer=${TNSR_A_PEER:-}
	[ -n "$peer" ] || fail "peer is required" 2
	body in '{"netgate-bgp:input": [{"vrf-id": $vrf, peer: $peer, soft: ($soft == "true")}]}' \
		--arg vrf "${TNSR_A_VRF:-default}" --arg peer "$peer" --arg soft "$1"
	rpc netgate-bgp:bgp-clear res "$tmp/in"
	out '($r[0] | unwrap | .stdout // "") as $text
	| {peer: $peer, vrf: $vrf, reset: (if $soft == "true" then "soft" else "hard" end), output: ($text | text_out(4000))}' \
		--slurpfile r "$tmp/res" --arg peer "$peer" --arg vrf "${TNSR_A_VRF:-default}" --arg soft "$1"
}

cmd_bfd_sessions() {
	get /restconf/data/netgate-bfd:bfd-state/bfd-table bfd empty
	out '
	[(($b[0] | unwrap | ."bfd-session" // []) | list)[] | {
		session: (."session-number" | num), name: (."session-name"),
		interface: (.interface), local_address: (."local-ip-address"),
		peer_address: (."peer-ip-address"), state: (.state),
		authenticated: (.authenticated), auth_key_ref: (."conf-key-id" | num),
		desired_min_tx_us: (."desired-min-tx" | num), required_min_rx_us: (."required-min-rx" | num),
		detect_multiplier: (."detect-multiplier" | num)
	}] as $s
	| {sessions: $s, count: ($s | length), not_up: [$s[] | select(.state != "up") | .name // (.session | tostring)]}
	' --slurpfile b "$tmp/bfd"
}

# ---------------------------------------------------------------------------
# VPN: IPsec and WireGuard
# ---------------------------------------------------------------------------

cmd_ipsec_tunnels() {
	get /restconf/data/netgate-ipsec:ipsec-state st empty
	get /restconf/data/netgate-ipsec:ipsec-config cf empty
	out '
	def child_sa: {
		name, sas: [((.sa // []) | list)[] | {
			id: (."unique-id" | num), state: (.status.state),
			bytes_in: (.status."bytes-received" | num), packets_in: (.status."packets-received" | num),
			bytes_out: (.status."bytes-sent" | num), packets_out: (.status."packets-sent" | num),
			age_seconds: (.status.age | num), rekey_in_seconds: (.status."rekey-time" | num),
			expire_in_seconds: (.status."expire-time" | num), udp_encapsulation: (.status."udp-encapsulation"),
			inbound_spi: (.crypto."inbound-spi"), outbound_spi: (.crypto."outbound-spi"),
			encryption: (.crypto."encryption-algorithm"), cipher_bits: (.crypto."encryption-keylen" | num),
			integrity: (.crypto."integrity-algorithm"), dh_group: (.crypto."dh-group")
		}]
	};
	def ike_sa: {
		id: (."ike-unique-id" | num), name: (.name), version: (.version | num),
		state: (.status.state), age_seconds: (.status.age | num),
		rekey_in_seconds: (.status."rekey-time" | num), reauth_in_seconds: (.status."reauth-time" | num),
		local: {address: (."local-addr"), port: (."local-port" | num), id: (.crypto."local-id")},
		remote: {address: (."remote-addr"), port: (."remote-port" | num), id: (.crypto."remote-id"),
			virtual_addresses: [((."remote-virtual-addr" // []) | list)[]]},
		initiator: (.crypto.initiator),
		encryption: (.crypto."encryption-algorithm"), cipher_bits: (.crypto."encryption-keylen" | num),
		integrity: (.crypto."integrity-algorithm"), prf: (.crypto."prf-algorithm"),
		dh_group: (.crypto."dh-group"),
		child_sas: [((."child-sa" // []) | list)[] | child_sa]
	};
	def tunnel_config: {
		enabled: (."tunnel-enable"), remote_type: (."remote-type"), tunnel_type: (."tunnel-type"),
		crypto_type: (.crypto."config-type"),
		ike_version: (.crypto.ike.version | num), ike_role: (.crypto.ike.role),
		identities: [((.crypto.ike.identity // []) | list)[] | {peer, type, value: (.value)}],
		authentication: [((.crypto.ike.authentication // []) | list)[] | {peer, methods: [((.round // []) | list)[] | (
			if has("psk") then "psk" elif has("certificate") then "certificate" elif has("ca-certificate") then "ca-certificate"
			elif has("eap-tls-ca-certificate") then "eap-tls" elif has("eap-radius") then "eap-radius" else "unknown" end)]}],
		child_sa_config: [((.crypto.ike."child-sa" // []) | list)[] | {name, mode: (.mode),
			traffic_selectors: [((."traffic-selector" // []) | list)[] | {local: (.local), remote: (.remote)}]}]
	};
	(($c[0] | unwrap | .tunnel // []) | list) as $cfg
	| (($s[0] | unwrap | .tunnel // []) | list) as $st
	| ([$cfg[] | .instance | num] + [$st[] | .instance | num] | unique) as $ids
	| [$ids[] | . as $id
		| ([$cfg[] | select((.instance | num) == $id)] | first) as $tc
		| ([$st[] | select((.instance | num) == $id)] | first) as $ts
		| {instance: $id, description: ($tc.description // $ts.description // null)}
		+ {config: (if $tc == null then null else ($tc | tunnel_config) end)}
		+ {ike_sas: [(($ts."ike-sa" // []) | list)[] | ike_sa]}
		| .established = ([.ike_sas[] | select((.state // "" | ascii_upcase) == "ESTABLISHED")] | length > 0)
		| .issue = (if (.config.enabled // false) and (.established | not) then "enabled but no established IKE SA"
			elif .established and ([.ike_sas[].child_sas[].sas[] | select((.state // "" | ascii_upcase) == "INSTALLED")] | length) == 0
				then "IKE SA established but no installed child SA" else null end)
		| select($instance == "" or (.instance | tostring) == $instance)
		| select($problems != "true" or .issue != null)] as $all
	| {tunnels: $all, count: ($all | length), with_issues: ([$all[] | select(.issue != null)] | length)}
	' --slurpfile s "$tmp/st" --slurpfile c "$tmp/cf" --arg instance "${TNSR_A_INSTANCE:-}" \
		--arg problems "${TNSR_A_PROBLEMS_ONLY:-false}"
}

cmd_wireguard() {
	get /restconf/data/netgate-interface:interfaces-state/netgate-wireguard:wireguard-interfaces wg empty
	get /restconf/data/netgate-interface:interfaces-state ifs empty
	# Allowlist projection: the interface private key that TNSR returns in
	# this state tree is never named, so it can never be emitted.
	out "$IF_LIB"'
	(($i[0] | unwrap | .interface // []) | list) as $ifs
	| [(($w[0] | unwrap | .interface // []) | list)[] | . as $wg
		| ([$ifs[] | select(.name == $wg."if-name")] | first) as $ifrow
		| {
			instance: (.instance | num), interface: (."if-name"), description: (.description),
			source_address: (."source-address"), listen_port: (.port | num),
			public_key: (."public-key"),
			link: ($ifrow."link-status"), admin: ($ifrow."admin-status"),
			counters: (if $ifrow == null then null else ($ifrow | counters_summary | {rx_bytes, tx_bytes, rx_packets, tx_packets, rx_errors, tx_errors, drops}) end),
			peers: [((.peers.peer // []) | list)[] | {
				peer_id: (."peer-id" | num), description: (.description),
				endpoint: (."endpoint-address"), port: (.port | num),
				allowed_prefixes: [((."allowed-prefixes".prefix // []) | list)[]],
				public_key: (."public-key"), flags: (.flags | num)
			}]
		}] as $all
	| {interfaces: $all, count: ($all | length)}
	' --slurpfile w "$tmp/wg" --slurpfile i "$tmp/ifs"
}

# ---------------------------------------------------------------------------
# VPF (stateful firewall and NAT)
# ---------------------------------------------------------------------------

VPF_LIB='
def rule_action:
	if (.pass // false) == true then "pass"
	elif (."return-rst" // false) == true then "block-return-rst"
	elif (."return-icmp" // false) == true then "block-return-icmp"
	else "block" end;
def filter_rule: {
	sequence: (.sequence | num), description: (.description),
	action: rule_action, direction: (.direction // "out"),
	ip_version: (."ip-version" // "any"), protocols: (.filter | protocols),
	from: (.filter.from | endpoint), to: (.filter.to | endpoint),
	stateful: (.stateful // false), tentative: (.tentative // false), vrf_bound: (."vrf-bound" // false),
	tcp_flags: (if .filter."tcp-flags-mask" != null or .filter."tcp-flags-value" != null then {mask: .filter."tcp-flags-mask", value: .filter."tcp-flags-value"} else null end),
	icmp: (if .filter."icmp-type" != null or .filter."icmp-code" != null then {type: (.filter."icmp-type" | num), code: (.filter."icmp-code" | num)} else null end),
	dest_route_table: (."dest-route-table" // .filter."dest-route-table" // null),
	matches: (if ."match-statistics" == null then null else {packets: (."match-statistics".packets | num), bytes: (."match-statistics".bytes | num)} end)
} | with_entries(select(.value != null));
def nat_rule:
	(.translation // {}) as $t
	| {
		sequence: (.sequence | num), description: (.description),
		direction: (.direction), algorithm: (.algorithm),
		dynamic: (.dynamic // false), no_port_translation: (."no-port-translation" // false),
		endpoint_independent: (."endpoint-independent" // false), vrf_bound: (."vrf-bound" // false),
		match: {from: (.match.from | endpoint), to: (.match.to | endpoint), protocols: (.match | protocols)} | with_entries(select(.value != null)),
		translation: ({
			interface_address: ($t."if-name"), prefix: ($t.prefix), prefix_table: ($t."prefix-table-name"),
			port: ($t.port | num),
			port_range: (($t."translation-range" // (if $t."port-max" != null then $t else null end)) as $r
				| if $r == null then null else {min: ($r."port-min" | num), max: ($r."port-max" | num)} end),
			port_mapping_start: ($t."port-range-start" | num)
		} | with_entries(select(.value != null))),
		dest_route_table: (."dest-route-table"),
		matches: (if ."match-statistics" == null then null else {packets: (."match-statistics".packets | num), bytes: (."match-statistics".bytes | num)} end)
	} | with_entries(select(.value != null));
'

cmd_vpf_status() {
	get /restconf/data/netgate-vpf:vpf-state/enable en empty
	get /restconf/data/netgate-vpf:vpf-state/options opts empty
	get /restconf/data/netgate-vpf:vpf-state/ha ha empty
	rpc netgate-vpf:vpf-connection-statistics-get stats
	out '
	def proto4(o): {tcp: (o.tcp | num // 0), udp: (o.udp | num // 0), icmp: (o.icmp | num // 0), other: (o.other | num // 0)}
		| . + {total: (.tcp + .udp + .icmp + .other)};
	def sumk(xs): reduce xs[] as $x ({tcp: 0, udp: 0, icmp: 0, other: 0, total: 0};
		.tcp += $x.tcp | .udp += $x.udp | .icmp += $x.icmp | .other += $x.other | .total += $x.total);
	def flat(fam; st): {tcp: (.["\(fam)-tcp-\(st)"] | num // 0), udp: (.["\(fam)-udp-\(st)"] | num // 0),
		icmp: (.["\(fam)-icmp-\(st)"] | num // 0), other: (.["\(fam)-other-\(st)"] | num // 0)} | . + {total: (.tcp + .udp + .icmp + .other)};
	(($st[0] | unwrap | ."per-thread" // []) | list) as $threads
	| ($threads | map(has("ip4")) | any) as $typed
	| ($o[0] | unwrap) as $opts
	| ($h[0] | unwrap) as $ha
	| {
		enabled: (($e[0] | unwrap) | if type == "boolean" then . elif . == [null] then true elif . == {} then false else . end),
		interfaces: [(($opts.interfaces.interface // []) | list)[] | {
			interface: ."if-name", filter_ruleset: (."filter-ruleset"),
			filter_ruleset_post_nat: (."filter-ruleset-post-nat"), nat_ruleset: (."nat-ruleset")
		} | with_entries(select(.value != null))],
		limits: {
			max_connections_per_thread: {ip4: ($opts.startup."max-connections-per-thread".ip4 | num), ip6: ($opts.startup."max-connections-per-thread".ip6 | num)},
			max_block_connections_per_thread: (if $opts.startup."max-block-connections-per-thread" == null then null
				else {ip4: ($opts.startup."max-block-connections-per-thread".ip4 | num), ip6: ($opts.startup."max-block-connections-per-thread".ip6 | num)} end),
			nat_port_range: (if $opts.startup."port-mapping" == null then null
				else {min: ($opts.startup."port-mapping"."min-port" | num), max: ($opts.startup."port-mapping"."max-port" | num)} end)
		},
		timeouts_seconds: ($opts.runtime.timeouts // null | if . == null then null else (walk(if type == "string" then (tonumber? // .) else . end)) end),
		drop_options: ($opts.runtime."drop-options"),
		connections: (if $typed then {
			by_thread: [$threads[] | {
				thread: (."thread-index" | num),
				ip4_active: {filter: proto4(.ip4.active.filter), nat_endpoint_dependent: proto4(.ip4.active."nat-endpoint-dependent"), nat_endpoint_independent: proto4(.ip4.active."nat-endpoint-independent")},
				ip6_active: {filter: proto4(.ip6.active.filter), nat_endpoint_dependent: proto4(.ip6.active."nat-endpoint-dependent"), nat_endpoint_independent: proto4(.ip6.active."nat-endpoint-independent")}
			}],
			ip4_active: {
				filter: sumk([$threads[] | proto4(.ip4.active.filter)]),
				nat_endpoint_dependent: sumk([$threads[] | proto4(.ip4.active."nat-endpoint-dependent")]),
				nat_endpoint_independent: sumk([$threads[] | proto4(.ip4.active."nat-endpoint-independent")])
			},
			ip6_active: {
				filter: sumk([$threads[] | proto4(.ip6.active.filter)]),
				nat_endpoint_dependent: sumk([$threads[] | proto4(.ip6.active."nat-endpoint-dependent")]),
				nat_endpoint_independent: sumk([$threads[] | proto4(.ip6.active."nat-endpoint-independent")])
			},
			ip4_expired_filter: sumk([$threads[] | proto4(.ip4.expired.filter)])
		} else {
			by_thread: [$threads[] | {thread: (."thread-index" | num), ip4_active: flat("ip4"; "active"), ip6_active: flat("ip6"; "active")}],
			ip4_active: sumk([$threads[] | flat("ip4"; "active")]),
			ip6_active: sumk([$threads[] | flat("ip6"; "active")]),
			ip4_expired: sumk([$threads[] | flat("ip4"; "expired")]),
			note: "this TNSR release reports connection counts without the filter/NAT breakdown"
		} end),
		ha: {
			exporters: [(($ha.exporter // []) | list)[] | {local: "\(."local-address"):\(."local-port")", remote: "\(."remote-address"):\(."remote-port")",
				mtu: (.mtu | num), last_sent_seconds_ago: (."last-sent-ago" | num), last_heard_seconds_ago: (."last-heard-ago" | num)} | with_entries(select(.value != null))],
			importers: [(($ha.importer // []) | list)[] | {local: "\(."local-address"):\(."local-port")", remote: "\(."remote-address"):\(."remote-port")",
				last_sent_seconds_ago: (."last-sent-ago" | num), last_heard_seconds_ago: (."last-heard-ago" | num)} | with_entries(select(.value != null))]
		}
	}' --slurpfile e "$tmp/en" --slurpfile o "$tmp/opts" --slurpfile h "$tmp/ha" --slurpfile st "$tmp/stats"
}

cmd_vpf_filter_rules() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-300}")
	rs=${TNSR_A_RULESET:-}
	if [ -n "$rs" ]; then
		get "/restconf/data/netgate-vpf:vpf-state/filter-rulesets/ruleset=$(enc "$rs")" r empty
		jq -e 'length > 0' "$tmp/r" >/dev/null ||
			fail "filter ruleset $rs does not exist; list rulesets with tnsr.vpf_filter_rules" 3
	else
		get /restconf/data/netgate-vpf:vpf-state/filter-rulesets r empty
	fi
	out "$VPF_LIB"'
	($r[0] | unwrap | items("ruleset")) as $sets
	| [$sets[] | . as $s | ((.rules.rule // []) | list)[] | {ruleset: $s.name} + filter_rule] as $rules
	| {
		rulesets: [$sets[] | {name, description: (.description), rule_count: (((.rules.rule // []) | list) | length)}],
		rules: $rules[:$limit],
		returned: ([$rules[:$limit][]] | length),
		total_rules: ($rules | length),
		truncated: (($rules | length) > $limit)
	}' --slurpfile r "$tmp/r" --argjson limit "$lim_limit"
}

cmd_vpf_nat_rules() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-300}")
	rs=${TNSR_A_RULESET:-}
	if [ -n "$rs" ]; then
		get "/restconf/data/netgate-vpf:vpf-state/nat-rulesets/ruleset=$(enc "$rs")" r empty
		jq -e 'length > 0' "$tmp/r" >/dev/null ||
			fail "NAT ruleset $rs does not exist; list rulesets with tnsr.vpf_nat_rules" 3
	else
		get /restconf/data/netgate-vpf:vpf-state/nat-rulesets r empty
	fi
	out "$VPF_LIB"'
	($r[0] | unwrap | items("ruleset")) as $sets
	| [$sets[] | . as $s | ((.rules.rule // []) | list)[] | {ruleset: $s.name} + nat_rule] as $rules
	| {
		rulesets: [$sets[] | {name, description: (.description), rule_count: (((.rules.rule // []) | list) | length)}],
		rules: $rules[:$limit],
		returned: ([$rules[:$limit][]] | length),
		total_rules: ($rules | length),
		truncated: (($rules | length) > $limit)
	}' --slurpfile r "$tmp/r" --argjson limit "$lim_limit"
}

cmd_vpf_tables() {
	table=${TNSR_A_TABLE:-}
	lim=$(limit_arg "${TNSR_A_LIMIT:-200}")
	if [ -n "$table" ]; then
		# Fetch only the named table: a GeoIP prefix table can be large.
		key=$(enc "$table")
		get "/restconf/data/netgate-vpf:vpf-state/prefix-tables/table=$key" pt empty
		get "/restconf/data/netgate-vpf:vpf-state/port-tables/table=$key" ports empty
		if ! jq -e 'length > 0' "$tmp/pt" >/dev/null && ! jq -e 'length > 0' "$tmp/ports" >/dev/null; then
			fail "table $table does not exist; list tables with tnsr.vpf_tables" 3
		fi
	else
		get /restconf/data/netgate-vpf:vpf-state/prefix-tables pt empty
		get /restconf/data/netgate-vpf:vpf-state/port-tables ports empty
	fi
	out '
	($p[0] | unwrap | items("table")) as $pt
	| ($q[0] | unwrap | items("table")) as $qt
	| ([$pt[] | select($table == "" or .name == $table)]) as $pts
	| ([$qt[] | select($table == "" or .name == $table)]) as $qts
	| {
		prefix_tables: [$pts[] | ((.prefixes.prefix // []) | list) as $e | {
			name, description: (.description), entry_count: ($e | length),
			entries: [$e[:$limit][] | {prefix: ."ip-prefix", description: (.description)} | with_entries(select(.value != null))],
			truncated: (($e | length) > $limit)
		}],
		port_tables: [$qts[] | ((.ports.port // []) | list) as $e | {
			name, description: (.description), entry_count: ($e | length),
			ports: [$e[:$limit][] | {port: (."port-value" | num), description: (.description)} | with_entries(select(.value != null))],
			truncated: (($e | length) > $limit)
		}]
	}
	| if $address == "" then . else
		. + {address_matches: [$pt[] | .name as $n | ((.prefixes.prefix // []) | list)[]
			| select(if ($address | index(":")) != null then (."ip-prefix" | ascii_downcase) == ($address | ascii_downcase)
				else ip4contains(."ip-prefix"; $address) end)
			| {table: $n, prefix: ."ip-prefix"}],
			address_note: (if ($address | index(":")) != null then "IPv6 addresses are matched exactly; IPv4 addresses are matched against containing prefixes" else null end)}
		| with_entries(select(.value != null))
	  end
	' --slurpfile p "$tmp/pt" --slurpfile q "$tmp/ports" --arg table "$table" \
		--arg address "${TNSR_A_ADDRESS:-}" --argjson limit "$lim"
}

# Selectors shared by vpf_connections and vpf_connections_clear. Only leaves
# present in every supported release (25.10, 26.02, 26.10) are sent.
conn_selectors() {
	jq -n "$JQ_LIB"'
	def sel(addr; pkey; akey): if addr == "" then {} elif (addr | index("/")) != null then {(pkey): addr} else {(akey): addr} end;
	def portsel(v; k): if v == "" then {} else {(k): (v | tonumber)} end;
	sel($src; "source-prefix"; "source-address")
	+ sel($dst; "destination-prefix"; "destination-address")
	+ sel($xlat; "translation-prefix"; "translation-address")
	+ portsel($sport; "source-id") + portsel($dport; "destination-id") + portsel($xport; "translation-id")
	+ (if $proto == "" then {} elif ($proto | tonumber? // null) != null then {protocol: ($proto | tonumber)} else {protocol: $proto} end)
	+ (if $kind == "filter" then {"filter-only": true} elif $kind == "nat" then {"nat-only": true} else {} end)
	' --arg src "${TNSR_A_SOURCE:-}" --arg dst "${TNSR_A_DESTINATION:-}" --arg xlat "${TNSR_A_TRANSLATION:-}" \
		--arg sport "${TNSR_A_SOURCE_PORT:-}" --arg dport "${TNSR_A_DESTINATION_PORT:-}" \
		--arg xport "${TNSR_A_TRANSLATION_PORT:-}" --arg proto "${TNSR_A_PROTOCOL:-}" --arg kind "${TNSR_A_TYPE:-any}"
}

cmd_vpf_connections() {
	limit=$(limit_arg "${TNSR_A_LIMIT:-100}")
	conn_selectors >"$tmp/sel" || fail "could not build the connection selectors" 2
	body in '{"netgate-vpf:input": [$sel[0] + {limit: $limit}]}' --slurpfile sel "$tmp/sel" --argjson limit "$limit"
	rpc netgate-vpf:vpf-connections-get res "$tmp/in"
	out '
	def secs: num | if type == "number" then ((. * 10 | floor) / 10) else . end;
	[(($r[0] | unwrap | .connection // []) | list)[] | {
		thread: (."thread-index" | num),
		action: (if ."is-block" == true or ."is-pass" == false then "block" elif ."is-pass" == true then "pass" else null end),
		post_nat: (."is-post-nat"),
		protocol: (.protocol),
		state: (."tcp-state" // ."generic-state" // null),
		interface: (."bound-to-interface" // ."owner-interface" // null),
		route_table: (."bound-to-route-table" // ."owner-route-table" // null),
		direction: (."forward-key".direction),
		source: (."forward-key"."source-address"), source_port: (."forward-key"."source-id" | num),
		destination: (."forward-key"."destination-address"), destination_port: (."forward-key"."destination-id" | num),
		translation: (if ."translation-address" == null then null else {address: ."translation-address", port: (."translation-id" | num)} end),
		last_heard_seconds_ago: ((."last-heard-ago" // ."last-heard") | secs),
		expires_in_seconds: (."expires-in" | secs), expired_seconds_ago: (."expired-ago" | secs),
		packets_forward: (."packets-fw" | num), bytes_forward: (."bytes-fw" | num),
		packets_back: (."packets-bk" | num), bytes_back: (."bytes-bk" | num)
	} | with_entries(select(.value != null))] as $c
	| {connections: $c, returned: ($c | length), limit: $limit, may_have_more: (($c | length) >= $limit)}
	' --slurpfile r "$tmp/res" --argjson limit "$limit"
}

cmd_vpf_connections_clear() {
	conn_selectors >"$tmp/sel" || fail "could not build the connection selectors" 2
	if ! jq -e 'del(."filter-only", ."nat-only", .protocol) | length > 0' "$tmp/sel" >/dev/null; then
		fail "give at least one address or port selector; clearing every connection, or every connection of a protocol, is not offered" 2
	fi
	if jq -e '[.[] | strings | select(endswith("/0"))] | length > 0' "$tmp/sel" >/dev/null; then
		fail "a /0 prefix selects every connection; give a narrower prefix" 2
	fi
	body in '{"netgate-vpf:input": [$sel[0]]}' --slurpfile sel "$tmp/sel"
	rpc netgate-vpf:vpf-connections-clear res "$tmp/in"
	out '
	($r[0] | unwrap) as $o
	| {
		ipv4_connections_cleared: ($o."ip4-connections-cleared" | num // 0),
		ipv6_connections_cleared: ($o."ip6-connections-cleared" | num // 0),
		selectors: $sel[0]
	}' --slurpfile r "$tmp/res" --slurpfile sel "$tmp/sel"
}

prefix_table_paths() {
	pt_table=$1
	pt_prefix=$2
	pt_cfg_table="/restconf/data/netgate-vpf:vpf-config/prefix-tables/table=$(enc "$pt_table")"
	pt_cfg_entry="$pt_cfg_table/prefixes/prefix=$(enc "$pt_prefix")"
	pt_state_entry="/restconf/data/netgate-vpf:vpf-state/prefix-tables/table=$(enc "$pt_table")/prefixes/prefix=$(enc "$pt_prefix")"
}

cmd_vpf_prefix_add() {
	table=${TNSR_A_TABLE:-}
	prefix=${TNSR_A_PREFIX:-}
	[ -n "$table" ] && [ -n "$prefix" ] || fail "table and prefix are required" 2
	prefix_table_paths "$table" "$prefix"
	get "$pt_cfg_table" tbl empty
	# A table must not hold overlapping prefixes, and VPF expects the network
	# address of a prefix; check IPv4 here so the change cannot half-apply.
	check=$(out '
	([($t[0] | unwrap | list[])] | first // {}) as $tbl
	| ([($tbl.prefixes.prefix // []) | list[] | ."ip-prefix"]) as $existing
	| if ($tbl | length) == 0 then "missing"
	  elif ($tbl | has("mmdb-file") or has("csv-file")) then "file"
	  elif ($existing | index([$prefix])) != null then "exists"
	  elif ($prefix | index(":")) != null then "ok"
	  else
		($prefix | ip4net) as $n
		| if $n == null then "invalid"
		  elif ($n.addr % pow(2; 32 - $n.len)) != 0 then "host-bits"
		  else ([$existing[] | select((index(":") == null) and (ip4contains(.; $prefix) or ip4contains($prefix; .)))]) as $over
			| if ($over | length) > 0 then "overlap " + ($over | join(", ")) else "ok" end
		  end
	  end' --slurpfile t "$tmp/tbl" --arg prefix "$prefix" | jq -r .)
	case $check in
	ok) ;;
	missing) fail "prefix table $table does not exist; list tables with tnsr.vpf_tables" 3 ;;
	file) fail "prefix table $table loads its entries from a file; only inline tables can be edited" 3 ;;
	invalid) fail "prefix $prefix is not a valid IPv4 prefix" 2 ;;
	host-bits) fail "prefix $prefix has host bits set; use the network address of the prefix" 2 ;;
	overlap*) fail "prefix $prefix overlaps ${check#overlap } already in table $table; a VPF table cannot hold overlapping prefixes" 3 ;;
	exists)
		out '{table: $table, prefix: $prefix, changed: false, reason: "prefix already in the table"}' \
			--arg table "$table" --arg prefix "$prefix"
		return 0
		;;
	*) fail "could not check prefix table $table" ;;
	esac
	body in '{"netgate-vpf:prefix": [{"ip-prefix": $prefix} + opt("description"; $description)]}' \
		--arg prefix "$prefix" --arg description "${TNSR_A_DESCRIPTION:-}"
	request PUT "$pt_cfg_entry" "$tmp/in"
	exists "$pt_state_entry" && applied=true || applied=false
	out '{table: $table, prefix: $prefix, changed: true, applied: ($applied == "true")}' \
		--arg table "$table" --arg prefix "$prefix" --arg applied "$applied"
}

cmd_vpf_prefix_remove() {
	table=${TNSR_A_TABLE:-}
	prefix=${TNSR_A_PREFIX:-}
	[ -n "$table" ] && [ -n "$prefix" ] || fail "table and prefix are required" 2
	prefix_table_paths "$table" "$prefix"
	exists "$pt_cfg_table" || fail "prefix table $table does not exist; list tables with tnsr.vpf_tables" 3
	if ! exists "$pt_cfg_entry"; then
		out '{table: $table, prefix: $prefix, changed: false, reason: "prefix not in the table"}' \
			--arg table "$table" --arg prefix "$prefix"
		return 0
	fi
	request DELETE "$pt_cfg_entry"
	exists "$pt_state_entry" && still=true || still=false
	out '{table: $table, prefix: $prefix, changed: true, still_in_state: ($still == "true")}' \
		--arg table "$table" --arg prefix "$prefix" --arg still "$still"
}

filter_rule_paths() {
	fr_set=$1
	fr_seq=$2
	fr_cfg_set="/restconf/data/netgate-vpf:vpf-config/filter-rulesets/ruleset=$(enc "$fr_set")"
	fr_cfg_rule="$fr_cfg_set/rules/rule=$fr_seq"
	fr_state_rule="/restconf/data/netgate-vpf:vpf-state/filter-rulesets/ruleset=$(enc "$fr_set")/rules/rule=$fr_seq"
}

cmd_vpf_filter_rule_add() {
	rs=${TNSR_A_RULESET:-}
	seq=${TNSR_A_SEQUENCE:-}
	action=${TNSR_A_ACTION:-}
	direction=${TNSR_A_DIRECTION:-}
	[ -n "$rs" ] && [ -n "$seq" ] || fail "ruleset and sequence are required" 2
	case $seq in *[!0-9]*) fail "sequence must be a positive integer" 2 ;; esac
	case $action in pass | block | block-return-rst | block-return-icmp) ;; *) fail "action must be pass, block, block-return-rst, or block-return-icmp" 2 ;; esac
	case $direction in in | out) ;; *) fail "direction must be in or out" 2 ;; esac
	# A stateful block rule keeps dropping a matched flow until its state
	# expires, so only pass rules are stateful unless the caller says so.
	stateful=${TNSR_A_STATEFUL:-}
	if [ -z "$stateful" ]; then
		[ "$action" = pass ] && stateful=true || stateful=false
	fi
	[ "$(count_set "${TNSR_A_FROM_PREFIX:-}" "${TNSR_A_FROM_TABLE:-}" "${TNSR_A_FROM_INTERFACE:-}")" -le 1 ] ||
		fail "give at most one of from_prefix, from_table, or from_interface" 2
	[ "$(count_set "${TNSR_A_TO_PREFIX:-}" "${TNSR_A_TO_TABLE:-}" "${TNSR_A_TO_INTERFACE:-}")" -le 1 ] ||
		fail "give at most one of to_prefix, to_table, or to_interface" 2
	[ "$(count_set "${TNSR_A_FROM_PORTS:-}" "${TNSR_A_FROM_PORT_TABLE:-}")" -le 1 ] ||
		fail "give either from_ports or from_port_table, not both" 2
	[ "$(count_set "${TNSR_A_TO_PORTS:-}" "${TNSR_A_TO_PORT_TABLE:-}")" -le 1 ] ||
		fail "give either to_ports or to_port_table, not both" 2
	filter_rule_paths "$rs" "$seq"
	exists "$fr_cfg_set" || fail "filter ruleset $rs does not exist; list rulesets with tnsr.vpf_filter_rules" 3
	if exists "$fr_cfg_rule"; then
		fail "rule $seq already exists in ruleset $rs; delete it first or choose a free sequence" 3
	fi
	body in '
	def ep(prefix; table; iface; ports; ptable):
		(if prefix != "" then (if (prefix | index(":")) != null then {"ipv6-prefix": prefix} else {"ipv4-prefix": prefix} end)
		 elif table != "" then {"prefix-table-name": table}
		 elif iface != "" then {"if-name": iface} else {} end)
		+ (if ports != "" then (ports | split("-")) as $p | {"port-min": ($p[0] | tonumber), "port-max": ($p[-1] | tonumber)}
		   elif ptable != "" then {"port-table-name": ptable} else {} end);
	(ep($fp; $ft; $fi; $fports; $fpt)) as $from
	| (ep($tp; $tt; $ti; $tports; $tpt)) as $to
	| {"netgate-vpf:rule": [
		{sequence: ($seq | tonumber)}
		+ opt("description"; $description)
		+ {filter: ({} + (if ($from | length) > 0 then {from: $from} else {} end)
			+ (if ($to | length) > 0 then {to: $to} else {} end)
			+ opt("protocol-set"; $protocols))}
		+ (if $ipv == "any" then {} else {"ip-version": $ipv} end)
		+ (if $action == "pass" then {pass: true} else {} end)
		+ (if $action == "block-return-rst" then {"return-rst": true} else {} end)
		+ (if $action == "block-return-icmp" then {"return-icmp": true} else {} end)
		+ (if $stateful == "true" then {stateful: true} else {} end)
		+ {direction: $direction}
	]}' --arg seq "$seq" --arg description "${TNSR_A_DESCRIPTION:-}" --arg action "$action" \
		--arg direction "$direction" --arg ipv "${TNSR_A_IP_VERSION:-any}" \
		--arg protocols "${TNSR_A_PROTOCOLS:-}" --arg stateful "$stateful" \
		--arg fp "${TNSR_A_FROM_PREFIX:-}" --arg ft "${TNSR_A_FROM_TABLE:-}" --arg fi "${TNSR_A_FROM_INTERFACE:-}" \
		--arg fports "${TNSR_A_FROM_PORTS:-}" --arg fpt "${TNSR_A_FROM_PORT_TABLE:-}" \
		--arg tp "${TNSR_A_TO_PREFIX:-}" --arg tt "${TNSR_A_TO_TABLE:-}" --arg ti "${TNSR_A_TO_INTERFACE:-}" \
		--arg tports "${TNSR_A_TO_PORTS:-}" --arg tpt "${TNSR_A_TO_PORT_TABLE:-}"
	request PUT "$fr_cfg_rule" "$tmp/in"
	get "$fr_state_rule" after empty
	out "$VPF_LIB"'
	([($a[0] | unwrap) | list[]] | first) as $r
	| {ruleset: $rs, sequence: ($seq | tonumber), created: true, applied: ($r != null),
	   rule: (if $r == null then null else ($r | filter_rule) end)}
	' --slurpfile a "$tmp/after" --arg rs "$rs" --arg seq "$seq"
}

cmd_vpf_filter_rule_delete() {
	rs=${TNSR_A_RULESET:-}
	seq=${TNSR_A_SEQUENCE:-}
	[ -n "$rs" ] && [ -n "$seq" ] || fail "ruleset and sequence are required" 2
	case $seq in *[!0-9]*) fail "sequence must be a positive integer" 2 ;; esac
	filter_rule_paths "$rs" "$seq"
	exists "$fr_cfg_set" || fail "filter ruleset $rs does not exist; list rulesets with tnsr.vpf_filter_rules" 3
	get "$fr_cfg_rule" before empty
	if ! jq -e 'length > 0' "$tmp/before" >/dev/null; then
		out '{ruleset: $rs, sequence: ($seq | tonumber), deleted: false, reason: "no rule with this sequence in the ruleset"}' \
			--arg rs "$rs" --arg seq "$seq"
		return 0
	fi
	request DELETE "$fr_cfg_rule"
	exists "$fr_state_rule" && still=true || still=false
	out "$VPF_LIB"'
	([($b[0] | unwrap) | list[]] | first) as $r
	| {ruleset: $rs, sequence: ($seq | tonumber), deleted: true, still_in_state: ($still == "true"),
	   deleted_rule: ($r | filter_rule)}
	' --slurpfile b "$tmp/before" --arg rs "$rs" --arg seq "$seq" --arg still "$still"
}

# ---------------------------------------------------------------------------
# Classic ACLs, DHCP, NTP, PKI
# ---------------------------------------------------------------------------

cmd_acls() {
	get /restconf/data/netgate-acl:acl-state/acl-table acl empty
	get /restconf/data/netgate-interface:interfaces-state ifs empty
	out '
	(($i[0] | unwrap | .interface // []) | list) as $ifs
	| [(($a[0] | unwrap | ."acl-list" // []) | list)[] | select($name == "" or ."acl-name" == $name) | . as $acl | {
		name: ."acl-name", description: (."acl-description"),
		rules: [((."acl-rules"."acl-rule" // []) | list)[] | {
			sequence: (.sequence | num), description: (."acl-rule-description"),
			action: (.action), ip_version: (."ip-version"), protocol: (.protocol),
			source: (."src-ip-prefix"), destination: (."dst-ip-prefix"),
			source_ports: (if ."src-first-port" == null then null else "\(."src-first-port")-\(."src-last-port" // ."src-first-port")" end),
			destination_ports: (if ."dst-first-port" == null then null else "\(."dst-first-port")-\(."dst-last-port" // ."dst-first-port")" end),
			icmp_types: (if ."icmp-first-type" == null then null else "\(."icmp-first-type")-\(."icmp-last-type" // ."icmp-first-type")" end),
			tcp_flags: (if ."tcp-flags-mask" == null then null else {mask: (."tcp-flags-mask" | num), value: (."tcp-flags-value" | num)} end)
		} | with_entries(select(.value != null))],
		bound_to: [$ifs[] | . as $ifrow | (((."access-list".input."acl-list" // []) | list)[] | select(."acl-name" == $acl."acl-name") | {interface: $ifrow.name, direction: "input", sequence: (.sequence | num)}),
			(((."access-list".output."acl-list" // []) | list)[] | select(."acl-name" == $acl."acl-name") | {interface: $ifrow.name, direction: "output", sequence: (.sequence | num)})]
	}] as $acls
	| {acls: $acls, count: ($acls | length)}
	' --slurpfile a "$tmp/acl" --slurpfile i "$tmp/ifs" --arg name "${TNSR_A_NAME:-}"
}

cmd_dhcp_leases() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-200}")
	get /restconf/data/netgate-kea:kea-state/dhcp4-server/leases leases empty
	out '
	[(($l[0] | unwrap | .lease // []) | list)[] | {
		address: ."ip-address", mac: (."hw-address"), hostname: ((.hostname) | clip(120)),
		state: (.state), subnet_id: (."subnet-id" | num),
		valid_lifetime_seconds: (."valid-lifetime" | num), last_transaction: (.cltt | num)
	} | . + {expires_at: (if (.last_transaction | type) == "number" and (.valid_lifetime_seconds | type) == "number"
			then ((.last_transaction + .valid_lifetime_seconds) | todate) else null end)}
	| select($address == "" or .address == $address)
	| select($mac == "" or ((.mac // "") | ascii_downcase) == ($mac | ascii_downcase))
	| select($host == "" or ((.hostname // "") | ascii_downcase | index($host | ascii_downcase)) != null)] as $all
	| {
		leases: $all[:$limit],
		returned: ([$all[:$limit][]] | length),
		total_matching: ($all | length),
		truncated: (($all | length) > $limit)
	}' --slurpfile l "$tmp/leases" --arg address "${TNSR_A_ADDRESS:-}" --arg mac "${TNSR_A_MAC:-}" \
		--arg host "${TNSR_A_HOSTNAME_CONTAINS:-}" --argjson limit "$lim_limit"
}

cmd_ntp_status() {
	get /restconf/data/netgate-ntp:ntp-state ntp empty
	out '
	["srcadr", "srcport", "dstadr", "refid", "stratum", "reach", "unreach", "leap", "offset",
	 "delay", "jitter", "dispersion", "rootdelay", "rootdisp", "hpoll", "ppoll", "rec", "xmt"] as $keep
	| [(($n[0] | unwrap | .peers.peer // []) | list)[] | {
		id: (.id | num),
		reachable: (.status.reachable),
		selection: ((.status.selection) | ident),
		authenticated: (.status.authentic),
		authentication_enabled: (.status."auth-enable"),
		variables: ([((.variables.variable // []) | list)[] | select(.name as $v | $keep | index([$v]) != null)
			| {key: .name, value: ((.decoded // .raw // null) | clip(80))}] | from_entries)
	}] as $peers
	| {
		peers: $peers,
		synchronized: ([$peers[] | select(.selection == "selected" or .selection == "sys.peer")] | length > 0),
		reachable_peers: ([$peers[] | select(.reachable == true)] | length)
	}' --slurpfile n "$tmp/ntp"
}

cmd_certificates() {
	lim_days=$(limit_arg "${TNSR_A_EXPIRING_WITHIN_DAYS:-30}")
	rpc netgate-pki:pki-cert-status-list certs
	rpc netgate-pki:pki-ca-status-list cas
	out '
	def entries(f): [((f | unwrap | .entry // []) | list)[] | {name, not_after: (."not-after"), days_left: (."days-left" | num)}];
	(entries($c[0])) as $certs | (entries($a[0])) as $cas
	| {
		certificates: $certs,
		certificate_authorities: $cas,
		expiring_within_days: $days,
		expiring: [($certs[] | {type: "certificate"} + .), ($cas[] | {type: "ca"} + .)
			| select((.days_left | type) == "number" and .days_left <= $days)] | sort_by(.days_left)
	}' --slurpfile c "$tmp/certs" --slurpfile a "$tmp/cas" --argjson days "$lim_days"
}

# ---------------------------------------------------------------------------
# Services, logs, and diagnostics
# ---------------------------------------------------------------------------

# service_rpc SERVICE — sets svc_rpc and svc_module for the control RPC.
service_rpc() {
	case $1 in
	dataplane) svc_rpc=netgate-dataplane:dataplane-control ;;
	routing) svc_rpc=netgate-frr:frr-control ;;
	ipsec) svc_rpc=netgate-ipsec:ike-control ;;
	dhcp) svc_rpc=netgate-kea:kea-control ;;
	dns) svc_rpc=netgate-unbound:unbound-control ;;
	ntp) svc_rpc=netgate-ntp:ntp-control ;;
	snmp) svc_rpc=netgate-snmp:snmp-control ;;
	ssh) svc_rpc=netgate-ssh-server:ssh-server-control ;;
	*) fail "unsupported service $1" 2 ;;
	esac
	svc_module=${svc_rpc%%:*}
}

# service_call SERVICE OPERATION [NAMESPACE] — run one control operation.
service_call() {
	service_rpc "$1"
	case $1 in
	ntp | snmp | ssh) sc_ns=${3:-} ;;
	*) sc_ns="" ;;
	esac
	body in '{($mod + ":input"): [{operation: $op} + opt("namespace"; $ns)]}' \
		--arg mod "$svc_module" --arg op "$2" --arg ns "$sc_ns"
	rpc "$svc_rpc" res "$tmp/in"
}

cmd_service_status() {
	svc=${TNSR_A_SERVICE:-}
	[ -n "$svc" ] || fail "service is required" 2
	service_call "$svc" status "${TNSR_A_NAMESPACE:-}"
	textout "$tmp/res" 20000
}

cmd_restart_service() {
	svc=${TNSR_A_SERVICE:-}
	case $svc in
	routing | ipsec | dns | ntp | snmp) service_call "$svc" restart "${TNSR_A_NAMESPACE:-}" ;;
	dhcp)
		# kea-control has no restart operation: stop, then start. A start
		# that fails after a successful stop leaves DHCP down; say so.
		service_call dhcp stop
		mv -- "$tmp/res" "$tmp/stop"
		if ! (service_call dhcp start); then
			fail "Kea was stopped but did not start again; the DHCP server is down until tnsr.restart_service or the TNSR CLI starts it"
		fi
		;;
	*) fail "service must be one of routing, ipsec, dhcp, dns, ntp, snmp" 2 ;;
	esac
	out '($r[0] | unwrap | .stdout // "") as $text
	| {service: $svc, operation: (if $svc == "dhcp" then "stop, start" else "restart" end), output: ($text | text_out(4000))}' \
		--slurpfile r "$tmp/res" --arg svc "$svc"
}

cmd_restart_dataplane() {
	service_call dataplane restart
	out '($r[0] | unwrap | .stdout // "") as $text | {service: "dataplane", operation: "restart", output: ($text | text_out(4000))}' \
		--slurpfile r "$tmp/res"
}

cmd_logs() {
	lines=$(limit_arg "${TNSR_A_LINES:-100}")
	since=${TNSR_A_SINCE_MINUTES:-}
	after=""
	if [ -n "$since" ]; then
		case $since in *[!0-9]*) fail "since_minutes must be a positive integer" 2 ;; esac
		after=$(($(date +%s) - since * 60))
	fi
	body in '{"netgate-logging:input": [
		{"recent-lines": $lines, reverse: true}
		+ (if $unit == "" then {} elif $unit == "kernel" then {kernel: true} else {unit: [$unit]} end)
		+ opt("priority"; $priority)
		+ (if $after == "" then {} else {"after-time": ($after | tonumber)} end)
	]}' --argjson lines "$lines" --arg unit "${TNSR_A_SOURCE:-}" --arg priority "${TNSR_A_PRIORITY:-}" --arg after "$after"
	rpc netgate-logging:logging-get-messages res "$tmp/in"
	textout "$tmp/res" 120000
}

cmd_ping() {
	dest=${TNSR_A_DESTINATION:-}
	[ -n "$dest" ] || fail "destination is required" 2
	req_timeout=60
	body in '{"netgate-system:input": [
		{destination: $dest, count: ($count | tonumber), timeout: ($wait | tonumber)}
		+ opt("interface"; $iface) + opt("source"; $source)
		+ (if $size == "" then {} else {"packet-size": ($size | tonumber)} end)
		+ opt("namespace"; $ns)
		+ (if $family == "ipv4" then {"ipv4-only": true} elif $family == "ipv6" then {"ipv6-only": true} else {} end)
	]}' --arg dest "$dest" --arg count "${TNSR_A_COUNT:-3}" --arg wait "${TNSR_A_TIMEOUT_SECONDS:-10}" \
		--arg iface "${TNSR_A_INTERFACE:-}" --arg source "${TNSR_A_SOURCE:-}" --arg size "${TNSR_A_PACKET_SIZE:-}" \
		--arg ns "${TNSR_A_NAMESPACE:-dataplane}" --arg family "${TNSR_A_FAMILY:-any}"
	rpc netgate-system:system-ping res "$tmp/in"
	textout "$tmp/res" 20000
}

cmd_traceroute() {
	dest=${TNSR_A_DESTINATION:-}
	[ -n "$dest" ] || fail "destination is required" 2
	req_timeout=85
	body in '{"netgate-system:input": [
		{destination: $dest, "no-dns": ($nodns == "true"), "wait-time": ($wait | tonumber), ttl: ($ttl | tonumber)}
		+ opt("interface"; $iface) + opt("source"; $source) + opt("namespace"; $ns)
		+ (if $family == "ipv4" then {"ipv4-only": true} elif $family == "ipv6" then {"ipv6-only": true} else {} end)
	]}' --arg dest "$dest" --arg nodns "${TNSR_A_NO_DNS:-true}" --arg wait "${TNSR_A_WAIT_SECONDS:-2}" \
		--arg ttl "${TNSR_A_MAX_HOPS:-20}" --arg iface "${TNSR_A_INTERFACE:-}" --arg source "${TNSR_A_SOURCE:-}" \
		--arg ns "${TNSR_A_NAMESPACE:-dataplane}" --arg family "${TNSR_A_FAMILY:-any}"
	rpc netgate-system:system-traceroute res "$tmp/in"
	textout "$tmp/res" 20000
}

cmd_packet_trace() {
	node=${TNSR_A_NODE:-dpdk-input}
	packets=$(limit_arg "${TNSR_A_PACKETS:-20}")
	wait=$(limit_arg "${TNSR_A_WAIT_SECONDS:-5}")
	body cap '{"netgate-trace:input": [{"node-name": $node, "max-packets": $packets, "pre-clear": true, verbose: ($verbose == "true")}]}' \
		--arg node "$node" --argjson packets "$packets" --arg verbose "${TNSR_A_VERBOSE:-false}"
	rpc netgate-trace:trace-packets-capture capres "$tmp/cap"
	sleep "$wait"
	body get '{"netgate-trace:input": [{"max-packets": $packets}]}' --argjson packets "$packets"
	rpc netgate-trace:trace-packets-get res "$tmp/get"
	jq -r --arg node "$node" --argjson wait "$wait" "$JQ_LIB"'
	[(unwrap | .packets.packet // []) | list[]] as $p
	| if ($p | length) == 0 then
		"No packets were traced on \($node) within \($wait)s. The node may carry no traffic, or the NIC uses another input node."
	  else
		([$p[] | "Packet \(.number | num) (thread \(."thread-id" | num)):\n\(.log // "")"] | join("\n\n")) | text_out(60000)
	  end' "$tmp/res"
}

# ---------------------------------------------------------------------------
# Configuration history, rollback timer, running configuration
# ---------------------------------------------------------------------------

cmd_config_history() {
	lim_limit=$(limit_arg "${TNSR_A_LIMIT:-50}")
	get /restconf/data/netgate-conf-history:conf-history-state hist empty
	rpc netgate-conf-history:conf-history-get-versions versions
	rpc netgate-conf-history:conf-history-get-log log
	out '
	($h[0] | unwrap | ."version-history-config" // {}) as $cfg
	| [(($v[0] | unwrap | .versions.version // []) | list)[] | ."version-name" // empty] as $versions
	| [(($l[0] | unwrap | .logs.log // []) | list)[] | (.commit // empty) | clip(300)] as $log
	| {
		history_enabled: ($cfg."conf-history-enabled"),
		autosave_period: ($cfg."conf-history-autosave-period" | num),
		versions: $versions,
		version_count: ($versions | length),
		log: $log[:$limit],
		log_entries: ($log | length),
		log_truncated: (($log | length) > $limit)
	}' --slurpfile h "$tmp/hist" --slurpfile v "$tmp/versions" --slurpfile l "$tmp/log" \
		--argjson limit "$lim_limit"
}

cmd_config_diff() {
	v1=${TNSR_A_FROM_VERSION:-}
	v2=${TNSR_A_TO_VERSION:-}
	[ -n "$v1" ] && [ -n "$v2" ] || fail "from_version and to_version are required" 2
	body in '{"netgate-conf-history:input": [{version1: $v1, version2: $v2}]}' --arg v1 "$v1" --arg v2 "$v2"
	rpc netgate-conf-history:conf-history-diff-versions res "$tmp/in"
	# Each XML leaf sits on its own line in the configuration database, so a
	# line that opens a secret element is rewritten whole; the value never
	# leaves this filter. output.redact repeats the rule as a backstop.
	jq -r "$JQ_LIB"'
	def redact_line:
		. as $line
		| ([secret_leaves[] | . as $tag
			| select((($line | index("<" + $tag + ">")) != null or ($line | index("<" + $tag + " ")) != null)
				and ($line | index("</" + $tag + ">")) != null)] | first) as $hit
		| if $hit == null then $line
		  else ($line | split("<") | .[0]) + "<" + $hit + ">[REDACTED]</" + $hit + ">"
		  end;
	(unwrap | ."plain-diff" // "") as $diff
	| if $diff == "" then "No differences between the two versions."
	  else ($diff | split("\n") | map(redact_line) | join("\n")) | text_out(120000) end
	' "$tmp/res"
}

running_config_path() {
	case $1 in
	interfaces) rc_path=netgate-interface:interfaces-config ;;
	vpf) rc_path=netgate-vpf:vpf-config ;;
	static_routes) rc_path=netgate-route-table:route-table-config ;;
	dynamic_routing) rc_path=netgate-route:route-config ;;
	ipsec) rc_path=netgate-ipsec:ipsec-config ;;
	dhcp) rc_path=netgate-kea:kea-config ;;
	dns) rc_path=netgate-unbound:unbound-config ;;
	ntp) rc_path=netgate-ntp:ntp-config ;;
	acl) rc_path=netgate-acl:acl-config ;;
	host_acl) rc_path=netgate-host-acl:host-config ;;
	bfd) rc_path=netgate-bfd:bfd-config ;;
	dataplane) rc_path=netgate-dataplane:dataplane-config ;;
	system) rc_path=netgate-system:system ;;
	snmp) rc_path=netgate-snmp:snmp-config ;;
	logging) rc_path=netgate-logging:logging-config ;;
	nacm) rc_path=ietf-netconf-acm:nacm ;;
	*) fail "unsupported section $1" 2 ;;
	esac
}

cmd_running_config() {
	section=${TNSR_A_SECTION:-}
	[ -n "$section" ] || fail "section is required" 2
	running_config_path "$section"
	get "/restconf/data/$rc_path" cfg empty
	jq "$JQ_LIB"'{section: $section, secrets_removed: true, config: strip_secrets}' \
		--arg section "$section" "$tmp/cfg" >"$tmp/clean"
	size=$(wc -c <"$tmp/clean")
	if [ "$size" -gt 400000 ]; then
		fail "section $section is $size bytes after removing secrets, over the 400000-byte limit; use the focused reads (tnsr.vpf_filter_rules, tnsr.vpf_tables, tnsr.static_routes) instead" 3
	fi
	cat -- "$tmp/clean"
}

ROLLBACK_LIB='
def timer: unwrap | ."timer-info" // {} | {
	started: (."is-started" // false),
	expires_in_seconds: (if (."is-started" // false) then (((.time.minutes | num) // 0) * 60 + ((.time.seconds | num) // 0)) else null end),
	config_source: (.["config-source"] // {} | if has("running") then "running" elif has("startup") then "startup" elif has("filename") then ("file " + .filename) else null end),
	initiator: (.username)
} | with_entries(select(.value != null));
'

rollback_status() {
	rpc netgate-conf-rollback:conf-rollback-show-timer timer
}

cmd_rollback_timer_status() {
	rollback_status
	jq "$JQ_LIB$ROLLBACK_LIB"'timer' "$tmp/timer"
}

require_timer() {
	rollback_status
	if ! jq -e "$JQ_LIB$ROLLBACK_LIB"'timer | .started' "$tmp/timer" >/dev/null; then
		fail "no rollback timer is running; start one with tnsr.rollback_timer_start" 3
	fi
}

cmd_rollback_timer_start() {
	minutes=$(limit_arg "${TNSR_A_MINUTES:-}")
	rollback_status
	if jq -e "$JQ_LIB$ROLLBACK_LIB"'timer | .started' "$tmp/timer" >/dev/null; then
		fail "a rollback timer is already running ($(jq -r "$JQ_LIB$ROLLBACK_LIB"'timer | "\(.expires_in_seconds)s left, source \(.config_source)"' "$tmp/timer")); extend or cancel it" 3
	fi
	body in '{"netgate-conf-rollback:input": [{time: {minutes: $minutes}, "config-source": {($source): [null]}}]}' \
		--argjson minutes "$minutes" --arg source "${TNSR_A_SOURCE:-running}"
	rpc netgate-conf-rollback:conf-rollback-start-timer res "$tmp/in"
	rollback_status
	jq "$JQ_LIB$ROLLBACK_LIB"'timer' "$tmp/timer"
}

cmd_rollback_timer_extend() {
	minutes=$(limit_arg "${TNSR_A_MINUTES:-}")
	require_timer
	body in '{"netgate-conf-rollback:input": [{time: {minutes: $minutes}}]}' --argjson minutes "$minutes"
	rpc netgate-conf-rollback:conf-rollback-restart-timer res "$tmp/in"
	rollback_status
	jq "$JQ_LIB$ROLLBACK_LIB"'timer' "$tmp/timer"
}

cmd_rollback_timer_cancel() {
	require_timer
	rpc netgate-conf-rollback:conf-rollback-cancel res
	rollback_status
	jq "$JQ_LIB$ROLLBACK_LIB"'timer + {cancelled: true}' "$tmp/timer"
}

cmd_rollback_now() {
	require_timer
	cp -- "$tmp/timer" "$tmp/before"
	rpc netgate-conf-rollback:conf-rollback-trigger res
	jq "$JQ_LIB$ROLLBACK_LIB"'{rolled_back: true, restored_from: (timer | .config_source // null),
		note: "The saved configuration was committed. Services such as IPsec or the dataplane may need a restart to apply every change."}' "$tmp/before"
}

versions_list() {
	rpc netgate-conf-history:conf-history-get-versions versions
}

cmd_config_save_version() {
	name=${TNSR_A_NAME:-}
	[ -n "$name" ] || fail "name is required" 2
	# Version names are git references in /var/tnsr.
	case $name in
	*..* | *. | *.lock | auto-*) fail "version name $name is not allowed: no '..', no trailing '.' or '.lock', and the auto- prefix is reserved for automatic versions" 2 ;;
	esac
	versions_list
	if jq -e --arg name "$name" "$JQ_LIB"'[(unwrap | .versions.version // []) | list[] | ."version-name"] | index([$name]) != null' "$tmp/versions" >/dev/null; then
		fail "configuration version $name already exists; choose another name" 3
	fi
	body in '{"netgate-conf-history:input": [{"version-name": $name}]}' --arg name "$name"
	rpc netgate-conf-history:conf-history-save-version res "$tmp/in"
	versions_list
	out '
	[(($v[0] | unwrap | .versions.version // []) | list)[] | ."version-name"] as $all
	| {saved: $name, listed: ($all | index([$name]) != null), version_count: ($all | length)}
	' --slurpfile v "$tmp/versions" --arg name "$name"
}

cmd_config_load_version() {
	name=${TNSR_A_NAME:-}
	[ -n "$name" ] || fail "name is required" 2
	versions_list
	if ! jq -e --arg name "$name" "$JQ_LIB"'[(unwrap | .versions.version // []) | list[] | ."version-name"] | index([$name]) != null' "$tmp/versions" >/dev/null; then
		fail "configuration version $name does not exist; list versions with tnsr.config_history" 3
	fi
	body in '{"netgate-conf-history:input": [{"version-name": $name}]}' --arg name "$name"
	rpc netgate-conf-history:conf-history-load-version res "$tmp/in"
	out '{loaded: $name, committed: true,
		note: "The version was committed to the running configuration. IPsec, DHCP, and dataplane settings may need a service restart to take effect."}' \
		--arg name "$name"
}

# ---------------------------------------------------------------------------
# Reboot
# ---------------------------------------------------------------------------

cmd_reboot() {
	minutes=$(limit_arg "${TNSR_A_DELAY_MINUTES:-1}")
	body in '{"netgate-system:input": [{minutes: $minutes}]}' --argjson minutes "$minutes"
	rpc netgate-system:system-reboot res "$tmp/in"
	out '{reboot_scheduled: true, delay_minutes: $minutes, cancel_with: "tnsr.cancel_reboot"}' --argjson minutes "$minutes"
}

cmd_cancel_reboot() {
	body in '{"netgate-system:input": [{cancel: true}]}'
	rpc netgate-system:system-reboot res "$tmp/in"
	out '{reboot_cancelled: true}'
}

# ---------------------------------------------------------------------------

case $cmd in
system_status | license | dataplane_counters | interfaces | interface | bonds | vrrp | \
	clear_interface_counters | interface_set_enabled | neighbors | static_routes | route_lookup | \
	static_route_add | static_route_delete | bgp_summary | bgp_neighbors | bgp_prefix | ospf | ospf6 | \
	bfd_sessions | ipsec_tunnels | wireguard | vpf_status | vpf_filter_rules | vpf_nat_rules | vpf_tables | \
	vpf_connections | vpf_connections_clear | vpf_prefix_add | vpf_prefix_remove | vpf_filter_rule_add | \
	vpf_filter_rule_delete | acls | dhcp_leases | ntp_status | certificates | service_status | \
	restart_service | restart_dataplane | logs | ping | traceroute | packet_trace | config_history | \
	config_diff | running_config | rollback_timer_status | rollback_timer_start | rollback_timer_extend | \
	rollback_timer_cancel | rollback_now | config_save_version | config_load_version | reboot | cancel_reboot)
	"cmd_$cmd"
	;;
bgp_soft_reset) cmd_bgp_reset true ;;
bgp_hard_reset) cmd_bgp_reset false ;;
*) fail "unknown subcommand $cmd" 2 ;;
esac
