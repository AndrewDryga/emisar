"""Deterministic TNSR RESTCONF contract model, not a TNSR backend.

The paths, leaf names, RPC inputs and error shapes follow Netgate's published
YANG models (github.com/netgate/tnsr-yang-models, TNSR-YANG-25.10 through
TNSR-YANG-26.10) and the RESTCONF behaviour Netgate documents for Clixon:
RFC 7951 JSON with 64-bit values as strings, module-qualified augment nodes,
404 "Instance does not exist" for an absent instance, PUT of a list entry
whose key must match the URL, and RPC input as {"<module>:input":[{...}]}.

Every credential, key and secret in this file is PUBLIC TEST DATA. The
packtest-canary-* values sit in the secret-bearing leaves TNSR really returns
(WireGuard state private-key, IPsec psk, memif secret, BGP password, user
password hash, SNMP community, license phrase) so behavior cases can prove the
pack never emits them.
"""
import copy
import ipaddress
import json
import ssl
import time
from base64 import b64decode
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlsplit

OPS_PASSWORD = "packtest-canary-tnsr-ops-password-71c3"
DIAGNOSTICS_PASSWORD = "packtest-canary-tnsr-diagnostics-password-4d71"
READER_PASSWORD = "packtest-canary-tnsr-reader-password-3d9e"
CERT_USER = "emisar-cert"

WG_PRIVATE = "packtest-canary-tnsr-wg-private-5b17"
IPSEC_PSK = "packtest-canary-tnsr-ipsec-psk-82d0"
ESP_KEY = "packtest-canary-tnsr-esp-key-4a61"
MEMIF_SECRET = "packtest-canary-tnsr-memif-secret-19fe"
BGP_PASSWORD = "packtest-canary-tnsr-bgp-password-6e2a"
USER_HASH = "packtest-canary-tnsr-user-hash-0c7d"
SNMP_COMMUNITY = "packtest-canary-tnsr-snmp-community-ae53"
LICENSE_PHRASE = "packtest-canary-tnsr-license-phrase-77b4"
LICENSE_TEXT = "packtest-canary-tnsr-license-text-3f09"
LDAP_BIND = "packtest-canary-tnsr-ldap-bind-5e88"
ISIS_CLEAR = "packtest-canary-tnsr-isis-clear-2b4c"

# List key leaves, by list name (RFC 8040 section 3.5.3 key order).
KEYS = {
    "interface": ["name"], "bond": ["instance"], "lacp-entry": ["slave-if-name"],
    "route-table": ["name"], "route": ["destination-prefix"], "hop": ["hop-id"],
    "ruleset": ["name"], "rule": ["sequence"], "table": ["name"], "prefix": ["ip-prefix"],
    "port": ["port-value"], "acl-list": ["acl-name"], "acl-rule": ["sequence"],
    "tunnel": ["instance"], "lease": ["ip-address"], "peer": ["id"],
    "bfd-session": ["session-number"], "memif-entry": ["socket-id", "memif-id"],
}
# Lists whose key differs from KEYS[name] in a specific parent.
PARENT_KEYS = {("peers", "peer"): ["peer-id"], ("ports", "port"): ["port-value"]}

CAPTURE_RPC = "netgate-trace:trace-packets-capture"

MUTATING_RPCS = {
    CAPTURE_RPC,
    "netgate-interface:clear-interface-counters", "netgate-bgp:bgp-clear",
    "netgate-vpf:vpf-connections-clear", "netgate-system:system-reboot",
    "netgate-dataplane:dataplane-control", "netgate-frr:frr-control", "netgate-ipsec:ike-control",
    "netgate-kea:kea-control", "netgate-unbound:unbound-control", "netgate-ntp:ntp-control",
    "netgate-snmp:snmp-control", "netgate-ssh-server:ssh-server-control",
    "netgate-conf-rollback:conf-rollback-start-timer", "netgate-conf-rollback:conf-rollback-restart-timer",
    "netgate-conf-rollback:conf-rollback-cancel", "netgate-conf-rollback:conf-rollback-trigger",
    "netgate-conf-history:conf-history-save-version", "netgate-conf-history:conf-history-load-version",
}

CONN_INPUT_COMMON = {
    "thread-index", "limit", "invert", "filter-only", "nat-only", "source-prefix", "source-address",
    "destination-prefix", "destination-address", "translation-prefix", "translation-address",
    "source-id", "destination-id", "translation-id", "protocol", "source-route-table",
    "destination-route-table",
}
CONN_INPUT_2610 = CONN_INPUT_COMMON | {
    "not-thread-index", "interface-bound-only", "route-table-bound-only", "post-nat-only", "block-only",
    "not-source-prefix", "not-source-address", "not-destination-prefix", "not-destination-address",
    "not-translation-prefix", "not-translation-address", "not-source-id", "not-destination-id",
    "not-translation-id", "not-protocol", "not-source-route-table", "not-destination-route-table",
    "bound-to-interface", "bound-to-route-table", "not-bound-to-interface", "not-bound-to-route-table",
}
CONN_INPUT_2510 = CONN_INPUT_COMMON | {"owner-interface", "owner-route-table"}

RPC_INPUTS = {
    "netgate-license:license-get": set(),
    "netgate-interface:packet-counters": set(),
    "netgate-interface:clear-interface-counters": {"interface"},
    "netgate-route-table:route-lookup": {"table-name", "prefix", "exact"},
    "netgate-bgp:bgp-show": {"vrf-id", "request", "peer", "net", "param", "param2", "family"},
    "netgate-bgp:bgp-clear": {"vrf-id", "peer", "soft"},
    "netgate-ospf:ospf-show": {"vrf-id", "request", "param"},
    "netgate-ospf6:ospf6-show": {"vrf-id", "request", "param"},
    "netgate-vpf:vpf-connection-statistics-get": set(),
    "netgate-vpf:vpf-connections-get": CONN_INPUT_2610,
    "netgate-vpf:vpf-connections-clear": CONN_INPUT_2610,
    "netgate-pki:pki-cert-status-list": set(),
    "netgate-pki:pki-ca-status-list": set(),
    "netgate-logging:logging-get-messages": {"unit", "kernel", "priority", "facility", "identifier",
                                             "recent-lines", "after-time", "before-time", "reverse"},
    "netgate-system:system-ping": {"destination", "interface", "source", "count", "interval", "ipv4-only",
                                   "ipv6-only", "packet-size", "ttl", "timeout", "namespace"},
    "netgate-system:system-traceroute": {"destination", "interface", "source", "ipv4-only", "ipv6-only",
                                         "packet-size", "ttl", "no-dns", "wait-time", "namespace"},
    "netgate-system:system-reboot": {"minutes", "cancel"},
    "netgate-trace:trace-packets-capture": {"node-name", "max-packets", "filter", "verbose", "pre-clear"},
    "netgate-trace:trace-packets-get": {"max-packets"},
    "netgate-conf-history:conf-history-get-versions": set(),
    "netgate-conf-history:conf-history-get-log": {"commit-header"},
    "netgate-conf-history:conf-history-save-version": {"version-name"},
    "netgate-conf-history:conf-history-load-version": {"version-name"},
    "netgate-conf-history:conf-history-diff-versions": {"version1", "version2"},
    "netgate-conf-rollback:conf-rollback-start-timer": {"time", "config-source"},
    "netgate-conf-rollback:conf-rollback-restart-timer": {"time"},
    "netgate-conf-rollback:conf-rollback-show-timer": set(),
    "netgate-conf-rollback:conf-rollback-cancel": set(),
    "netgate-conf-rollback:conf-rollback-trigger": set(),
    "netgate-dataplane:dataplane-control": {"operation"},
    "netgate-frr:frr-control": {"operation", "option", "frr-service"},
    "netgate-ipsec:ike-control": {"operation"},
    "netgate-kea:kea-control": {"operation", "kea-service"},
    "netgate-unbound:unbound-control": {"operation"},
    "netgate-ntp:ntp-control": {"operation", "namespace"},
    "netgate-snmp:snmp-control": {"operation", "namespace"},
    "netgate-ssh-server:ssh-server-control": {"operation", "namespace"},
}
SERVICE_OPS = {
    "netgate-kea:kea-control": {"start", "stop", "reload", "status"},
    "netgate-unbound:unbound-control": {"start", "stop", "restart", "reload", "status"},
}


def counters(rx_bytes, rx_pkts, tx_bytes, tx_pkts, rx_err=0, tx_err=0, drop=0, rx_miss=0, no_buf=0, punt=0):
    s = str
    return {
        "collect-time": s(int(time.time())), "reset-time": "0", "detailed-counters": False,
        "rx-bytes": s(rx_bytes), "rx-packets": s(rx_pkts), "tx-bytes": s(tx_bytes), "tx-packets": s(tx_pkts),
        "rx-unicast-bytes": s(rx_bytes), "rx-unicast-packets": s(rx_pkts),
        "tx-unicast-bytes": s(tx_bytes), "tx-unicast-packets": s(tx_pkts),
        "rx-error": s(rx_err), "tx-error": s(tx_err), "drop": s(drop), "punt": s(punt),
        "rx-miss": s(rx_miss), "rx-no-buffer": s(no_buf),
        "rx-bits-average": s(rx_bytes // 50000), "tx-bits-average": s(tx_bytes // 60000),
        "rx-packets-average": s(rx_pkts // 50000), "tx-packets-average": s(tx_pkts // 60000),
    }


def initial(release="26.10"):
    ifs_state = [
        {"name": "WAN", "description": "Transit uplink", "admin-status": "up", "link-status": "up",
         "link-speed": 1000000, "link-duplex": "full", "link-mtu": 1500, "if-index": 1,
         "mac-address": "00:08:a2:0c:41:10", "vrf": "default",
         "ipv4": {"address": {"ip": ["203.0.113.2/24"]}},
         "counters": counters(981237712398, 881233101, 412991827341, 512331928, drop=1203, rx_miss=4821, punt=17),
         "access-list": {"input": {"acl-list": [{"sequence": 10, "acl-name": "mgmt-protect"}]}}},
        {"name": "LAN", "description": "Office LAN", "admin-status": "up", "link-status": "up",
         "link-speed": 10000000, "link-duplex": "full", "link-mtu": 1500, "if-index": 2,
         "mac-address": "00:08:a2:0c:41:11", "vrf": "default",
         "ipv4": {"address": {"ip": ["10.10.0.1/24"]},
                  "netgate-vrrp:vrrp": {"vrrp-instance": [{
                      "vrid": 10, "version": "netgate-vrrp:vrrp-v3", "preempt": {"enabled": True},
                      "priority": 110, "accept-mode": False, "advertise-interval-centi-sec": 100,
                      "virtual-ipv4-addresses": {"virtual-ipv4-address": [{"ipv4-address": "10.10.0.254"}]},
                      "track": {"interfaces": {"interface": [{"interface": "WAN", "priority-decrement": 20}]}},
                      "state": "netgate-vrrp:master", "is-owner": False, "master-down-interval": 357,
                      "skew-time": 57, "virtual-mac": "00:00:5e:00:01:0a"}]}},
         "ipv6": {"address": {"ip": ["2001:db8:10::1/64"]}},
         "counters": counters(412991827341, 512331928, 981237712398, 881233101)},
        {"name": "LAN.100", "description": "Voice VLAN", "admin-status": "up", "link-status": "up",
         "link-speed": 10000000, "link-mtu": 1500, "if-index": 3, "vrf": "default",
         "ipv4": {"address": {"ip": ["10.100.0.1/24"]}},
         "subif": {"subid": 100, "dot1ad": False, "exact-match": True, "number-of-tags": 1, "outer-vlan-id": 100},
         "counters": counters(2201923, 18233, 1928331, 17221)},
        {"name": "GigabitEthernet0/14/2", "description": "DMZ", "admin-status": "up", "link-status": "down",
         "link-speed": 0, "link-mtu": 1500, "if-index": 4, "mac-address": "00:08:a2:0c:41:12",
         "ipv4": {"address": {"ip": ["192.0.2.1/28"]},
                  "netgate-vrrp:vrrp": {"vrrp-instance": [{
                      "vrid": 20, "priority": 100, "preempt": {"enabled": True},
                      "virtual-ipv4-addresses": {"virtual-ipv4-address": [{"ipv4-address": "192.0.2.14"}]},
                      "state": "netgate-vrrp:interface-down", "is-owner": False}]}},
         "counters": counters(0, 0, 0, 0)},
        {"name": "BondEthernet0", "description": "Core LAG", "admin-status": "up", "link-status": "up",
         "link-speed": 20000000, "link-mtu": 9000, "if-index": 5, "ipv4": {"address": {"ip": ["10.20.0.1/30"]}},
         "counters": counters(91238123, 82133, 81231233, 71234, rx_err=12)},
        {"name": "GigabitEthernet0/14/3", "admin-status": "up", "link-status": "up", "link-speed": 10000000,
         "link-mtu": 9000, "if-index": 6, "bond": {"if-name": "BondEthernet0"}, "counters": counters(1, 1, 1, 1)},
        {"name": "GigabitEthernet0/14/4", "admin-status": "up", "link-status": "up", "link-speed": 10000000,
         "link-mtu": 9000, "if-index": 7, "bond": {"if-name": "BondEthernet0"}, "counters": counters(1, 1, 1, 1)},
        {"name": "loop0", "admin-status": "up", "link-status": "up", "link-mtu": 9000, "if-index": 8,
         "ipv4": {"address": {"ip": ["10.255.0.1/32"]}}, "counters": counters(0, 0, 0, 0)},
        {"name": "wg0", "description": "Remote office tunnel", "admin-status": "up", "link-status": "up",
         "link-mtu": 1420, "if-index": 9, "ipv4": {"address": {"ip": ["172.31.0.1/24"]}},
         "counters": counters(77123412, 99121, 66312341, 81212)},
        {"name": "ipip0", "admin-status": "up", "link-status": "up", "link-mtu": 1480, "if-index": 10,
         "ipv4": {"address": {"ip": ["10.255.255.1/30"]}}, "counters": counters(1231, 22, 2331, 31)},
    ]
    ifs_config = [
        {"name": "WAN", "description": "Transit uplink", "enabled": True, "rx-mode": "polling",
         "ipv4": {"address": {"ip": ["203.0.113.2/24"]}, "tcp": {"mss": {"value": 1400, "directions": "both"}}},
         "access-list": {"input": {"acl-list": [{"acl-name": "mgmt-protect", "sequence": 10}]}}},
        {"name": "LAN", "description": "Office LAN", "enabled": True,
         "ipv4": {"address": {"ip": ["10.10.0.1/24"]}}, "ipv6": {"address": {"ip": ["2001:db8:10::1/64"]}}},
        {"name": "GigabitEthernet0/14/2", "description": "DMZ", "enabled": True,
         "ipv4": {"address": {"ip": ["192.0.2.1/28"]}}},
        {"name": "loop0", "enabled": True, "ipv4": {"address": {"ip": ["10.255.0.1/32"]}}},
    ]
    wg_state = {"interface": [{
        "instance": 0, "if-name": "wg0", "description": "Remote office tunnel",
        "source-address": "203.0.113.2", "port": 51820, "private-key": WG_PRIVATE,
        "public-key": "ytPublicTnsrKeyFixtureAAAAAAAAAAAAAAAAAAAAA=",
        "peers": {"peer": [
            {"peer-id": 1, "description": "Branch 1", "endpoint-address": "198.51.100.20", "port": 51820,
             "allowed-prefixes": {"prefix": ["172.31.1.0/24", "10.60.0.0/16"]},
             "public-key": "BranchOnePublicKeyFixtureAAAAAAAAAAAAAAAAA=", "flags": 0},
            {"peer-id": 2, "description": "Roaming laptop", "port": 0,
             "allowed-prefixes": {"prefix": ["172.31.2.10/32"]},
             "public-key": "LaptopPublicKeyFixtureAAAAAAAAAAAAAAAAAAAA=", "flags": 0}]}}]}
    state = {
        "release": release,
        "log": [],
        "netgate-system:system-state": {
            "object-id": "1.3.6.1.4.1.13644", "uptime": "123456789",
            "total-ram": "16679948288", "free-ram": "9213882368", "shared-ram": "12288",
            "buffer-ram": "412231680", "total-swap": "0", "free-swap": "0",
            "product": {"product-vendor": "Netgate", "product-name": "TNSR", "product-model": "8300",
                        "product-version": release + "-5", "product-serial": "NG8300-FIXTURE-0001"},
            "platform": {"os-name": "Ubuntu", "os-release": "24.04", "os-version": "6.8.0-87-generic",
                         "machine": "x86_64"}},
        "netgate-dataplane:dataplane-state": {"cpu": {"threads": {"thread": [
            {"id": 0, "name": "vpp_main", "type": "", "pid": 1201, "cpu-id": 1, "core": 1, "cpu-socket": 0},
            {"id": 1, "name": "vpp_wk_0", "type": "workers", "pid": 1203, "cpu-id": 2, "core": 2, "cpu-socket": 0},
            {"id": 2, "name": "vpp_wk_1", "type": "workers", "pid": 1204, "cpu-id": 3, "core": 3, "cpu-socket": 0}]}}},
        "netgate-interface:interfaces-state": {
            "interface": ifs_state,
            "netgate-wireguard:wireguard-interfaces": wg_state,
            "bond-table": {"bond": [{
                "instance": 0, "if-name": "BondEthernet0", "mode": "lacp", "load-balance": "l34",
                "mac-address": "00:08:a2:0c:41:20", "active-slaves": 1, "slaves": 2,
                "slave-if-table": {"slave-if": [
                    {"if-name": "GigabitEthernet0/14/3", "passive": False, "long-timeout": False},
                    {"if-name": "GigabitEthernet0/14/4", "passive": False, "long-timeout": False}]}}]},
            "lacp-table": {"lacp-entry": [
                {"slave-if-name": "GigabitEthernet0/14/3", "bond-if-name": "BondEthernet0",
                 "rx-state": "current", "tx-state": "periodic", "mux-state": "collecting-distributing",
                 "ptx-state": "slow-periodic",
                 "actor": {"system-priority": 65535, "system": "00:08:a2:0c:41:20", "key": 15, "port-priority": 255, "port-number": 1, "state": 61},
                 "partner": {"system-priority": 32768, "system": "3c:fd:fe:11:22:33", "key": 9, "port-priority": 32768, "port-number": 17, "state": 63}},
                {"slave-if-name": "GigabitEthernet0/14/4", "bond-if-name": "BondEthernet0",
                 "rx-state": "defaulted", "tx-state": "periodic", "mux-state": "attached",
                 "ptx-state": "fast-periodic",
                 "actor": {"system-priority": 65535, "system": "00:08:a2:0c:41:20", "key": 15, "port-priority": 255, "port-number": 2, "state": 69},
                 "partner": {"system-priority": 65535, "system": "00:00:00:00:00:00", "key": 0, "port-priority": 255, "port-number": 1, "state": 2}}]},
        },
        "netgate-interface:interfaces-config": {
            "interface": ifs_config,
            "memif-table": {"memif-entry": [{"socket-id": 0, "memif-id": 1, "mode": "ethernet", "secret": MEMIF_SECRET}]},
            "netgate-wireguard:wireguard-interfaces": {"interface": [{
                "instance": 0, "source-address": "203.0.113.2", "port": 51820,
                "private-key": {"base64": WG_PRIVATE},
                "peers": {"peer": [{"peer-id": 1, "public-key": "BranchOnePublicKeyFixtureAAAAAAAAAAAAAAAAA=",
                                    "endpoint-address": "198.51.100.20", "port": 51820,
                                    "allowed-prefixes": {"prefix": ["172.31.1.0/24"]}}]}}]},
        },
        "netgate-neighbor:neighbor-state": {"neighbor-table": {"interface": [
            {"if-name": "WAN", "neighbors": {"neighbor-entry": [
                {"ip-address": "203.0.113.1", "mac-address": "3c:fd:fe:aa:bb:01", "is-static": False, "age": 41}]}},
            {"if-name": "LAN", "neighbors": {"neighbor-entry": [
                {"ip-address": "10.10.0.20", "mac-address": "52:54:00:12:34:20", "is-static": False, "age": 12},
                {"ip-address": "10.10.0.21", "mac-address": "52:54:00:12:34:21", "is-static": False, "age": 88},
                {"ip-address": "10.10.0.2", "mac-address": "00:08:a2:0c:99:02", "is-static": True, "age": 0}]}}]}},
        "netgate-route-table:route-table-config": {"static-routes": {"route-table": [
            {"name": "default", "id": 0, "ipv4-routes": {"route": [
                {"destination-prefix": "0.0.0.0/0", "description": "Transit default",
                 "next-hop": {"hop": [{"hop-id": 0, "ipv4-address": "203.0.113.1", "if-name": "WAN"}]}},
                {"destination-prefix": "10.50.0.0/16", "description": "Datacenter over IPIP",
                 "next-hop": {"hop": [{"hop-id": 0, "ipv4-address": "10.255.255.2", "if-name": "ipip0"}]}},
                {"destination-prefix": "198.51.100.0/24", "description": "Null route",
                 "next-hop": {"hop": [{"hop-id": 0, "drop": True}]}}]},
             "ipv6-routes": {"route": [
                 {"destination-prefix": "::/0", "next-hop": {"hop": [{"hop-id": 0, "ipv6-address": "2001:db8:ffff::1", "if-name": "WAN"}]}}]}},
            {"name": "mgmt", "id": 10, "description": "Out-of-band", "ipv4-routes": {"route": [
                {"destination-prefix": "0.0.0.0/0", "next-hop": {"hop": [{"hop-id": 0, "ipv4-address": "192.168.255.1"}]}}]}}]}},
        "netgate-route:route-config": {"dynamic": {"netgate-bgp:bgp": {"routers": {"router": [{
            "asn": 64512, "router-id": "10.255.0.1",
            "neighbors": {"neighbor": [{"peer": "203.0.113.1", "remote-as": 64496, "password": BGP_PASSWORD}]}}]}},
            "netgate-isis:isis": {"area-password": {"clear": ISIS_CLEAR}}}},
        "netgate-bfd:bfd-state": {"bfd-table": {"bfd-session": [
            {"session-number": 0, "session-name": "transit", "interface": "WAN", "local-ip-address": "203.0.113.2",
             "peer-ip-address": "203.0.113.1", "state": "up", "authenticated": False,
             "desired-min-tx": 300000, "required-min-rx": 300000, "detect-multiplier": 3},
            {"session-number": 1, "session-name": "dc-ipip", "interface": "ipip0", "local-ip-address": "10.255.255.1",
             "peer-ip-address": "10.255.255.2", "state": "down", "authenticated": True, "conf-key-id": 7,
             "desired-min-tx": 300000, "required-min-rx": 300000, "detect-multiplier": 3}]}},
        "netgate-ipsec:ipsec-config": {"tunnel": [
            {"instance": 0, "description": "HQ to datacenter", "tunnel-enable": True, "remote-type": "ipv4",
             "crypto": {"config-type": "ike", "ike": {
                 "version": 2, "role": "initiator", "lifetime": 28800,
                 "identity": [{"peer": "local", "type": "address", "value": "203.0.113.2"},
                              {"peer": "remote", "type": "address", "value": "198.51.100.7"}],
                 "authentication": [{"peer": "local", "round": [{"number": 1, "psk": IPSEC_PSK}]},
                                    {"peer": "remote", "round": [{"number": 1, "psk": IPSEC_PSK}]}],
                 "child-sa": [{"name": "dc-nets", "mode": "tunnel",
                               "traffic-selector": [{"ts-number": 1, "local": "10.10.0.0/16", "remote": "10.50.0.0/16"}]}]}}},
            {"instance": 1, "description": "Partner VPN", "tunnel-enable": True, "remote-type": "ipv4",
             "crypto": {"config-type": "ike", "ike": {
                 "version": 2, "authentication": [{"peer": "local", "round": [{"number": 1, "psk": IPSEC_PSK}]}]}}},
            {"instance": 2, "description": "Legacy manual SA", "tunnel-enable": False,
             "crypto": {"config-type": "manual", "manual": {
                 "encryption": {"algorithm": "aes-cbc-256", "key": ESP_KEY},
                 "integrity": {"algorithm": "sha-256", "key": ESP_KEY}, "protocol": "esp"}}}]},
        "netgate-ipsec:ipsec-state": {"tunnel": [{
            "instance": 0, "description": "HQ to datacenter",
            "ike-sa": [{"ike-unique-id": 14, "name": "ipsec0", "local-addr": "203.0.113.2", "local-port": 500,
                        "remote-addr": "198.51.100.7", "remote-port": 500, "version": 2,
                        "status": {"state": "ESTABLISHED", "age": 7012, "rekey-time": 21788, "reauth-time": 0},
                        "crypto": {"local-id": "203.0.113.2", "remote-id": "198.51.100.7", "initiator": True,
                                   "initiator-spi": "1234567890123", "responder-spi": "9876543210987",
                                   "encryption-algorithm": "AES_GCM_16", "encryption-keylen": 256,
                                   "prf-algorithm": "PRF_HMAC_SHA2_256", "dh-group": "CURVE_25519"},
                        "child-sa": [{"name": "dc-nets", "sa": [{
                            "unique-id": 31,
                            "crypto": {"inbound-spi": "c1a2b3c4", "outbound-spi": "d4c3b2a1",
                                       "encryption-algorithm": "AES_GCM_16", "encryption-keylen": 256},
                            "status": {"state": "INSTALLED", "bytes-received": "8123312", "packets-received": "9123",
                                       "bytes-sent": "7123312", "packets-sent": "8123", "age": 3012,
                                       "rekey-time": 2711, "expire-time": 3412, "udp-encapsulation": False}}]}]}]}]},
        "netgate-kea:kea-state": {"dhcp4-server": {"leases": {"lease": [
            {"ip-address": "10.10.0.50", "hw-address": "52:54:00:aa:00:50", "valid-lifetime": 86400,
             "cltt": 1795950000, "subnet-id": 1, "hostname": "printer-2f", "state": "default"},
            {"ip-address": "10.10.0.51", "hw-address": "52:54:00:aa:00:51", "valid-lifetime": 86400,
             "cltt": 1795960000, "subnet-id": 1, "hostname": "ws-0451", "state": "default"},
            {"ip-address": "10.10.0.52", "hw-address": "52:54:00:aa:00:52", "valid-lifetime": 3600,
             "cltt": 1795900000, "subnet-id": 1, "state": "expired"}]}}},
        "netgate-ntp:ntp-state": {"peers": {"peer": [
            {"id": 101, "status": {"raw": 38170, "auth-enable": False, "authentic": False, "reachable": True,
                                   "selection": "netgate-ntp:selected"},
             "variables": {"variable": [{"name": "srcadr", "raw": "time1.example.net", "decoded": "192.0.2.123"},
                                        {"name": "stratum", "raw": "2"}, {"name": "offset", "raw": "-0.217"},
                                        {"name": "delay", "raw": "12.402"}, {"name": "jitter", "raw": "0.311"},
                                        {"name": "reach", "raw": "377"}, {"name": "flash", "raw": "00 ok"}]}},
            {"id": 102, "status": {"raw": 36884, "reachable": False, "selection": "netgate-ntp:unselected"},
             "variables": {"variable": [{"name": "srcadr", "raw": "198.51.100.123"}, {"name": "reach", "raw": "0"}]}}]}},
        "netgate-acl:acl-state": {"acl-table": {"acl-list": [{
            "acl-name": "mgmt-protect", "acl-description": "Keep management off the WAN",
            "acl-rules": {"acl-rule": [
                {"sequence": 10, "action": "permit", "ip-version": "ipv4", "src-ip-prefix": "192.0.2.10/32",
                 "dst-ip-prefix": "203.0.113.2/32", "protocol": "tcp", "dst-first-port": 22, "dst-last-port": 22},
                {"sequence": 20, "action": "deny", "ip-version": "ipv4", "dst-ip-prefix": "203.0.113.2/32",
                 "protocol": "tcp", "dst-first-port": 22, "dst-last-port": 22,
                 "acl-rule-description": "Block SSH from everyone else"},
                {"sequence": 100, "action": "permit", "ip-version": "ipv4"}]}}]}},
        "netgate-system:system": {"auth": {"user": [{"user-name": "tnsr", "user-password": USER_HASH,
                                                     "user-keys": [{"key-name": "ops", "key-data": "ssh-ed25519 AAAAfixture ops"}]}]}},
        "netgate-snmp:snmp-config": {"community": [{"community-name": SNMP_COMMUNITY, "source": "10.10.0.0/24"}]},
        "netgate-system:ldap": {"bind-password": LDAP_BIND},
        "vpf": vpf_initial(release),
        "conf-history": {
            "enabled": True, "autosave": 1,
            "versions": ["auto-2026-11-29_10-15-02", "auto-2026-11-30_08-41-17", "before-maintenance"],
            "log": ["user-2026-11-30_08-41-17 committed by tnsr", "user-2026-11-29_10-15-02 committed by tnsr",
                    "startup-2026-11-28_04-00-12", "Initial-2026-09-01_12-00-00"]},
        "rollback": {"started": False},
        "reboot": None,
        "trace": [],
        "connections": connections_initial(),
    }
    if release == "25.10":
        state["netgate-system:system-state"]["product"]["product-version"] = "25.10-2"
    else:
        state["netgate-dataplane:dataplane-state"]["config-synced"] = True
    return state


def vpf_initial(release):
    nat_xlat_range = ({"translation-range": {"port-min": 443, "port-max": 443}} if release == "26.10"
                      else {"port-min": 443, "port-max": 443})
    return {
        "enable": True,
        "prefix-tables": {"table": [
            {"name": "blocklist", "description": "Hostile sources",
             "prefixes": {"prefix": [{"ip-prefix": "198.51.100.66/32", "description": "scanner"},
                                     {"ip-prefix": "203.0.113.128/25", "description": "botnet range"}]}},
            {"name": "trusted_admins", "prefixes": {"prefix": [{"ip-prefix": "192.0.2.10/32"}]}},
            {"name": "geo_block", "description": "Country block",
             "mmdb-file": {"file": "/var/lib/tnsr/geo/ng_geo.mmdb", "field": "alpha2code",
                           "comparison": "eq", "match-string": "ZZ"}}]},
        "port-tables": {"table": [{"name": "web", "ports": {"port": [{"port-value": 80, "description": "HTTP"},
                                                                     {"port-value": 443, "description": "HTTPS"}]}}]},
        "filter-rulesets": {"ruleset": [
            {"name": "wan-in", "description": "Internet edge", "rules": {"rule": [
                {"sequence": 10, "description": "Web to the DMZ VIP", "direction": "in", "pass": True, "stateful": True,
                 "filter": {"to": {"port-table-name": "web"}, "protocol-set": "tcp"}},
                {"sequence": 20, "description": "Drop the blocklist", "direction": "in",
                 "filter": {"from": {"prefix-table-name": "blocklist"}}},
                {"sequence": 30, "description": "Admin SSH", "direction": "in", "pass": True, "stateful": True,
                 "filter": {"from": {"prefix-table-name": "trusted_admins"}, "to": {"port-min": 22, "port-max": 22},
                            "protocol-set": "tcp"}},
                {"sequence": 100, "description": "Outbound", "direction": "out", "pass": True, "stateful": True,
                 "filter": {}}]}},
            {"name": "lan-in", "rules": {"rule": [
                {"sequence": 10, "description": "LAN out", "pass": True, "stateful": True, "filter": {}}]}}]},
        "nat-rulesets": {"ruleset": [{"name": "wan-nat", "rules": {"rule": [
            {"sequence": 10, "description": "Outbound PAT", "direction": "out", "dynamic": True,
             "algorithm": "src-ip-hash", "match": {"from": {"ipv4-prefix": "10.0.0.0/8"}},
             "translation": {"if-name": "WAN"}},
            {"sequence": 20, "description": "Web server port forward", "direction": "in",
             "match": {"to": {"ipv4-prefix": "203.0.113.2/32", "port-min": 443, "port-max": 443}, "protocol-set": "tcp"},
             "translation": dict({"prefix": "10.10.0.20/32"}, **nat_xlat_range)}]}}]},
        "options": {
            "startup": {"max-connections-per-thread": {"ip4": 1048576, "ip6": 262144},
                        "port-mapping": {"min-port": 1024, "max-port": 65535}},
            "runtime": {"timeouts": {"generic": {"new": 30, "established": 60},
                                     "tcp": {"new": 30, "established": 86400, "time-wait": 120}}},
            "interfaces": {"interface": [{"if-name": "WAN", "filter-ruleset": "wan-in", "nat-ruleset": "wan-nat"},
                                         {"if-name": "LAN", "filter-ruleset": "lan-in"}]}},
        "ha": {"exporter": [{"local-address": "10.20.0.1", "local-port": 4420, "remote-address": "10.20.0.2",
                             "remote-port": 4420, "mtu": 1500, "last-sent-ago": "0.12", "last-heard-ago": "0.37"}]},
        "stats": {("wan-in", 10): (182331, 120412311), ("wan-in", 20): (99123, 5912331), ("wan-in", 30): (812, 99123),
                  ("wan-in", 100): (9123123, 7123123123), ("lan-in", 10): (9124331, 7231231231),
                  ("wan-nat", 10): (8812331, 6123123123), ("wan-nat", 20): (18233, 9123123)},
    }


def connections_initial():
    return [
        {"thread-index": 1, "is-pass": True, "protocol": "tcp", "tcp-state": "established",
         "iface": "WAN", "last-heard-ago": "0.4", "expires-in": "86399.6", "translation-address": "203.0.113.2",
         "translation-id": 40112, "forward-key": {"direction": "out", "source-address": "10.10.0.51",
                                                  "destination-address": "142.250.190.14", "source-id": 53112,
                                                  "destination-id": 443},
         "packets-fw": "1233", "bytes-fw": "123312", "packets-bk": "2211", "bytes-bk": "2992331"},
        {"thread-index": 2, "is-pass": True, "protocol": "udp", "generic-state": "established", "iface": "WAN",
         "last-heard-ago": "3.1", "expires-in": "56.9", "translation-address": "203.0.113.2", "translation-id": 40113,
         "forward-key": {"direction": "out", "source-address": "10.10.0.50", "destination-address": "192.0.2.53",
                         "source-id": 41000, "destination-id": 53},
         "packets-fw": "2", "bytes-fw": "140", "packets-bk": "2", "bytes-bk": "312"},
        {"thread-index": 1, "is-pass": False, "is-block": True, "protocol": "tcp", "tcp-state": "syn-received",
         "iface": "WAN", "last-heard-ago": "1.0", "expires-in": "29.0",
         "forward-key": {"direction": "in", "source-address": "198.51.100.66", "destination-address": "203.0.113.2",
                         "source-id": 61234, "destination-id": 22},
         "packets-fw": "3", "bytes-fw": "180", "packets-bk": "0", "bytes-bk": "0"},
    ]


STATE = initial()


def err(status, tag, message, path=None):
    error = {"error-type": "application", "error-tag": tag, "error-severity": "error", "error-message": message}
    if path:
        error["error-path"] = path
    return status, {"ietf-restconf:errors": {"error": [error]}}


def not_found():
    return err(404, "invalid-value", "Instance does not exist")


def split_segments(path):
    segs = []
    for raw in [s for s in path.split("/") if s]:
        name, _, keys = raw.partition("=")
        segs.append((unquote(name), [unquote(k) for k in keys.split(",")] if keys else None))
    return segs


def find_child(node, name):
    if not isinstance(node, dict):
        return None, None
    if name in node:
        return name, node[name]
    for key, value in node.items():
        if key.split(":")[-1] == name and ":" not in name:
            return key, value
    return None, None


def list_keys(parent_name, name):
    return PARENT_KEYS.get((parent_name, name)) or KEYS.get(name.split(":")[-1], ["name"])


def entry_matches(entry, key_names, key_values):
    return all(str(entry.get(k)) == v for k, v in zip(key_names, key_values))


def walk(root_name, root, segs):
    """Return (qualified_name, value, parent, container_key) for a data path."""
    qname, node = root_name, root
    parent, parent_name = None, None
    for name, keys in segs:
        key, value = find_child(node, name)
        if key is None:
            return None
        if keys is None:
            parent, parent_name, qname, node = node, key, key, value
            continue
        if not isinstance(value, list):
            return None
        names = list_keys(parent_name or "", key)
        match = [e for e in value if entry_matches(e, names, keys)]
        if not match:
            return None
        parent, parent_name, qname, node = value, key, key, match[0]
    return qname, node


# ----------------------------------------------------------------------------- derived state


def vpf_state():
    vpf = STATE["vpf"]
    release = STATE["release"]
    stats = vpf["stats"]

    def with_stats(kind_sets):
        result = copy.deepcopy(kind_sets)
        for rs in result.get("ruleset", []):
            for rule in rs.get("rules", {}).get("rule", []):
                packets, octets = stats.get((rs["name"], rule["sequence"]), (0, 0))
                rule["match-statistics"] = {"packets": str(packets), "bytes": str(octets)}
        return result

    prefix_tables = copy.deepcopy(vpf["prefix-tables"])
    for table in prefix_tables["table"]:
        table.pop("mmdb-file", None)
        table.setdefault("prefixes", {"prefix": []})
        table["hash-buckets"] = {"ip4": 64, "ip6": 64}
    out = {"prefix-tables": prefix_tables, "port-tables": copy.deepcopy(vpf["port-tables"]),
           "filter-rulesets": with_stats(vpf["filter-rulesets"]), "nat-rulesets": with_stats(vpf["nat-rulesets"]),
           "options": copy.deepcopy(vpf["options"]), "ha": copy.deepcopy(vpf["ha"]), "enable": vpf["enable"]}
    if release == "25.10":
        for exporter in out["ha"]["exporter"]:
            exporter.pop("last-sent-ago", None)
            exporter.pop("last-heard-ago", None)
    return out


def route_state():
    cfg = copy.deepcopy(STATE["netgate-route-table:route-table-config"])
    for table in cfg["static-routes"]["route-table"]:
        for fam in ("ipv4-routes", "ipv6-routes"):
            for route in table.get(fam, {}).get("route", []):
                route["class"] = "static"
    return cfg


def datastore():
    data = {k: v for k, v in STATE.items() if ":" in k}
    data["netgate-vpf:vpf-state"] = vpf_state()
    data["netgate-vpf:vpf-config"] = {k: v for k, v in STATE["vpf"].items() if k != "stats"}
    data["netgate-route-table:route-table-state"] = route_state()
    data["netgate-conf-history:conf-history-state"] = {"version-history-config": {
        "conf-history-enabled": STATE["conf-history"]["enabled"],
        "conf-history-autosave-period": STATE["conf-history"]["autosave"]}}
    return data


# ----------------------------------------------------------------------------- RPCs


def rpc_input(body, rpc):
    module = rpc.split(":")[0]
    if not body:
        return {}
    doc = json.loads(body)
    if list(doc) != [module + ":input"]:
        raise ValueError("Top-level JSON object %s is not qualified with namespace which is a MUST according to RFC 7951"
                         % ",".join(doc))
    value = doc[module + ":input"]
    if isinstance(value, list):
        if len(value) != 1:
            raise ValueError("input must hold one element")
        value = value[0]
    return value


def text_output(module, stdout):
    return 200, {module + ":output": {"stdout": stdout}}


BGP_SUMMARY = """IPv4 Unicast Summary (VRF default):
BGP router identifier 10.255.0.1, local AS number 64512 vrf-id 0
BGP table version 912331
RIB entries 1823312, using 334 MiB of memory
Peers 2, using 1446 KiB of memory

Neighbor        V         AS   MsgRcvd   MsgSent   TblVer  InQ OutQ  Up/Down State/PfxRcd   PfxSnt Desc
203.0.113.1     4      64496  91233123     812331   912331    0    0 3d04h11m       981233        2 Transit
198.51.100.9    4      64497       112        98        0    0    0 00:04:12       Active        0 IX peer

Total number of neighbors 2
"""

BGP_NEIGHBOR = """BGP neighbor is 203.0.113.1, remote AS 64496, local AS 64512, external link
  Description: Transit
  BGP version 4, remote router ID 198.51.100.1, local router ID 10.255.0.1
  BGP state = Established, up for 3d04h11m
  Last read 00:00:02, Last write 00:00:01
  Hold time is 90, keepalive interval is 30 seconds
  Message statistics:
    Inq depth is 0
    Outq depth is 0
                         Sent       Rcvd
    Updates:              2   91232123
    Keepalives:      812329       9123
  For address family: IPv4 Unicast
    981233 accepted prefixes
"""

OSPF_NEIGHBOR = """Neighbor ID     Pri State           Up Time         Dead Time Address         Interface                        RXmtL RqstL DBsmL
10.255.0.2        1 Full/DR         2d01h12m          36.112s 10.20.0.2       BondEthernet0:10.20.0.1              0     0     0
"""

PACKET_COUNTERS = """   Count                  Node                              Reason               Severity
    526275            vrrp4-input                   VRRP packets processed         info
      4821             dpdk-input                        rx miss                    error
       137            vrrp4-input            VRRP message does not match known V   error
     99123        vpf4-input-feature                  block - rule                 info
        16        vpf4-output-feature                  block - default             info
       152        vpf4-output-feature                    pass - rule               info
        12            ip4-input                     ip4 ttl <= 1                  error
"""

LOG_LINES = [
    ("ipsec", "err", "Nov 30 08:40:01 tnsr charon[2211]: 14[IKE] received AUTHENTICATION_FAILED notify error for Partner VPN"),
    ("routing", "notice", "Nov 30 08:41:20 tnsr bgpd[1910]: %ADJCHANGE: neighbor 198.51.100.9(IX peer) in vrf default Down Peer closed the session"),
    ("dataplane", "warning", "Nov 30 08:42:11 tnsr vpp[1201]: dpdk: GigabitEthernet0/14/2 link down"),
    ("dhcp", "info", "Nov 30 08:43:12 tnsr kea-dhcp4[1550]: DHCP4_LEASE_ALLOC [hwtype=1 52:54:00:aa:00:51] lease 10.10.0.51 has been allocated"),
    ("backend", "info", "Nov 30 08:44:00 tnsr clixon_backend[900]: commit by tnsr"),
]
PRIORITIES = ["emerg", "alert", "crit", "err", "warning", "notice", "info", "debug"]


def conn_filter(inp):
    def addr_match(value, prefix=None, address=None):
        if prefix:
            return value is not None and ipaddress.ip_address(value) in ipaddress.ip_network(prefix, strict=False)
        if address:
            return value == address
        return True

    def keep(c):
        fk = c["forward-key"]
        if not addr_match(fk["source-address"], inp.get("source-prefix"), inp.get("source-address")):
            return False
        if not addr_match(fk["destination-address"], inp.get("destination-prefix"), inp.get("destination-address")):
            return False
        if (inp.get("translation-prefix") or inp.get("translation-address")) and not addr_match(
                c.get("translation-address"), inp.get("translation-prefix"), inp.get("translation-address")):
            return False
        for key, field in (("source-id", fk["source-id"]), ("destination-id", fk["destination-id"]),
                           ("translation-id", c.get("translation-id"))):
            if key in inp and field != inp[key]:
                return False
        if "protocol" in inp and str(inp["protocol"]) not in (c["protocol"], {"tcp": "6", "udp": "17", "icmp": "1"}.get(c["protocol"])):
            return False
        if inp.get("nat-only") and "translation-address" not in c:
            return False
        if inp.get("filter-only") and "translation-address" in c:
            return False
        return True

    return keep


def conn_view(c):
    out = {k: v for k, v in c.items() if k != "iface"}
    if STATE["release"] == "26.10":
        out["bound-to-interface"] = c["iface"]
    else:
        out["owner-interface"] = c["iface"]
        for key in ("is-block", "is-post-nat", "packets-fw", "bytes-fw", "packets-bk", "bytes-bk"):
            out.pop(key, None)
        out["last-heard"] = out.pop("last-heard-ago")
    return out


def conn_stats():
    release = STATE["release"]
    threads = []
    for t in (1, 2):
        conns = [c for c in STATE["connections"] if c["thread-index"] == t]
        def count(proto, nat):
            return sum(1 for c in conns if c["protocol"] == proto and (("translation-address" in c) == nat))
        if release == "25.10":
            threads.append({"thread-index": t, "ip4-tcp-active": sum(1 for c in conns if c["protocol"] == "tcp"),
                            "ip4-udp-active": sum(1 for c in conns if c["protocol"] == "udp"),
                            "ip4-icmp-active": 0, "ip4-other-active": 0, "ip4-tcp-expired": 1,
                            "ip4-udp-expired": 0, "ip4-icmp-expired": 0, "ip4-other-expired": 0,
                            "ip6-tcp-active": 0, "ip6-udp-active": 0, "ip6-icmp-active": 0, "ip6-other-active": 0})
        else:
            zero = {"tcp": 0, "udp": 0, "icmp": 0, "other": 0}
            threads.append({"thread-index": t, "ip4": {
                "active": {"filter": {"tcp": count("tcp", False), "udp": count("udp", False), "icmp": 0, "other": 0},
                           "nat-endpoint-dependent": {"tcp": count("tcp", True), "udp": count("udp", True), "icmp": 0, "other": 0},
                           "nat-endpoint-independent": dict(zero)},
                "expired": {"filter": {"tcp": 1, "udp": 0, "icmp": 0, "other": 0},
                            "nat-endpoint-dependent": dict(zero), "nat-endpoint-independent": dict(zero)}},
                "ip6": {"active": {"filter": dict(zero), "nat-endpoint-dependent": dict(zero),
                                   "nat-endpoint-independent": dict(zero)},
                        "expired": {"filter": dict(zero), "nat-endpoint-dependent": dict(zero),
                                    "nat-endpoint-independent": dict(zero)}}})
    return threads


def handle_rpc(rpc, inp, user):
    module = rpc.split(":")[0]
    allowed = RPC_INPUTS.get(rpc)
    if allowed is None:
        return err(400, "operation-not-supported", "No such rpc " + rpc)
    if rpc in ("netgate-vpf:vpf-connections-get", "netgate-vpf:vpf-connections-clear"):
        allowed = CONN_INPUT_2610 if STATE["release"] == "26.10" else CONN_INPUT_2510
        if rpc.endswith("clear"):
            allowed = allowed - {"limit"}
    unknown = sorted(set(inp) - allowed)
    if unknown:
        return err(400, "unknown-element", "Unrecognized input element: " + unknown[0])
    if user != "emisar-ops" and rpc in MUTATING_RPCS and not (user == "emisar-diagnostics" and rpc == CAPTURE_RPC):
        return err(403, "access-denied", "access denied")
    STATE["log"].append({"rpc": rpc, "input": inp, "user": user})

    if rpc == "netgate-license:license-get":
        return 200, {"netgate-license:output": {
            "license-phrase": LICENSE_PHRASE, "name": "Example Networks Ops", "email": "noc@example.net",
            "text": "-----BEGIN CERTIFICATE-----\n" + LICENSE_TEXT + "\n-----END CERTIFICATE-----",
            "extensions": {"extension": [
                {"oid": "1.3.6.1.4.1.13644.1.1", "name": "expires", "value": "2027-03-31"},
                {"oid": "1.3.6.1.4.1.13644.1.2", "name": "throughput", "value": "10G"}]}}}
    if rpc == "netgate-interface:packet-counters":
        return text_output(module, PACKET_COUNTERS)
    if rpc == "netgate-interface:clear-interface-counters":
        name = inp.get("interface")
        for iface in STATE["netgate-interface:interfaces-state"]["interface"]:
            if name in (None, iface["name"]):
                iface["counters"] = counters(0, 0, 0, 0)
                iface["counters"]["reset-time"] = str(int(time.time()))
        return 204, None
    if rpc == "netgate-route-table:route-lookup":
        return route_lookup(inp)
    if rpc == "netgate-bgp:bgp-show":
        request = inp.get("request")
        if request == "config":
            return text_output(module, "router bgp 64512\n neighbor 203.0.113.1 password " + BGP_PASSWORD)
        if request == "summary":
            return text_output(module, BGP_SUMMARY)
        if request == "neighbors":
            if inp.get("param") and not (inp.get("peer") and inp.get("family")):
                return err(400, "invalid-value", "param requires peer and family")
            if inp.get("param") == "received-routes":
                return text_output(module, "% Inbound soft reconfiguration not enabled for 203.0.113.1\n")
            if inp.get("param") == "advertised-routes":
                return text_output(module, "   Network          Next Hop   Metric LocPrf Weight Path\n*> 10.10.0.0/16     0.0.0.0         0         32768 i\n")
            return text_output(module, BGP_NEIGHBOR)
        if request == "network":
            return text_output(module, "BGP routing table entry for %s, version 81231\nPaths: (1 available, best #1)\n  64496 15169\n    203.0.113.1 from 203.0.113.1 (198.51.100.1)\n      Origin IGP, valid, external, best (First path received)\n" % inp.get("net"))
        return text_output(module, "")
    if rpc == "netgate-bgp:bgp-clear":
        return text_output(module, "")
    if rpc in ("netgate-ospf:ospf-show", "netgate-ospf6:ospf6-show"):
        request = inp.get("request")
        if request == "neighbor":
            return text_output(module, OSPF_NEIGHBOR)
        return text_output(module, "OSPF %s view (%s)\n" % (request, inp.get("param", "all")))
    if rpc == "netgate-vpf:vpf-connection-statistics-get":
        return 200, {"netgate-vpf:output": {"per-thread": conn_stats()}}
    if rpc == "netgate-vpf:vpf-connections-get":
        keep = conn_filter(inp)
        limit = inp.get("limit", 100)
        rows = [conn_view(c) for c in STATE["connections"] if keep(c)][:limit]
        return 200, {"netgate-vpf:output": {"connection": rows}} if rows else (200, {"netgate-vpf:output": {}})[1]
    if rpc == "netgate-vpf:vpf-connections-clear":
        keep = conn_filter(inp)
        before = len(STATE["connections"])
        STATE["connections"] = [c for c in STATE["connections"] if not keep(c)]
        return 200, {"netgate-vpf:output": {"ip4-connections-cleared": before - len(STATE["connections"]),
                                            "ip6-connections-cleared": 0}}
    if rpc == "netgate-pki:pki-cert-status-list":
        return 200, {"netgate-pki:output": {"entry": [
            {"name": "restconf-server", "not-after": "Dec 19 12:00:00 2026 GMT", "days-left": 19, "seconds-left": 1641600},
            {"name": "vpn-hq", "not-after": "Oct 27 12:00:00 2027 GMT", "days-left": 331, "seconds-left": 28598400}]}}
    if rpc == "netgate-pki:pki-ca-status-list":
        return 200, {"netgate-pki:output": {"entry": [
            {"name": "tnsr-ca", "not-after": "Sep 01 12:00:00 2035 GMT", "days-left": 3197, "seconds-left": 276220800}]}}
    if rpc == "netgate-logging:logging-get-messages":
        units = inp.get("unit") or []
        rows = [line for unit, prio, line in LOG_LINES
                if (not units or unit in units) and (not inp.get("kernel"))
                and PRIORITIES.index(prio) <= PRIORITIES.index(inp.get("priority", "debug"))]
        if inp.get("kernel"):
            rows = ["Nov 30 08:39:00 tnsr kernel: [ 9123.112] vfio-pci 0000:03:00.0: enabling device"]
        rows = rows[-inp.get("recent-lines", 100):]
        if inp.get("reverse"):
            rows = list(reversed(rows))
        return text_output(module, "\n".join(rows) + ("\n" if rows else ""))
    if rpc == "netgate-system:system-ping":
        return text_output(module, "PING %s 56(84) bytes of data.\n64 bytes from %s: icmp_seq=1 ttl=58 time=11.9 ms\n\n--- %s ping statistics ---\n%d packets transmitted, %d received, 0%% packet loss\n"
                           % (inp["destination"], inp["destination"], inp["destination"], inp.get("count", 3), inp.get("count", 3)))
    if rpc == "netgate-system:system-traceroute":
        return text_output(module, "traceroute to %s, %d hops max\n 1  203.0.113.1  0.512 ms\n 2  %s  9.110 ms\n"
                           % (inp["destination"], inp.get("ttl", 30), inp["destination"]))
    if rpc == "netgate-system:system-reboot":
        STATE["reboot"] = None if inp.get("cancel") else inp.get("minutes", 0)
        return 204, None
    if rpc == "netgate-trace:trace-packets-capture":
        node = inp.get("node-name", "")
        STATE["trace"] = [] if node != "dpdk-input" else [
            {"number": n, "thread-id": 1, "log": "00:00:0%d:123456: dpdk-input\n  WAN rx queue 0\n  IP4: 3c:fd:fe:aa:bb:01 -> 00:08:a2:0c:41:10\n  TCP: 198.51.100.66 -> 203.0.113.2\n00:00:0%d:123499: vpf4-input-feature\n  block - rule ruleset wan-in rule 20\n00:00:0%d:123512: error-drop\n  vpf4-input-feature: block - rule" % (n, n, n)}
            for n in range(min(inp.get("max-packets", 50), 3))]
        return 204, None
    if rpc == "netgate-trace:trace-packets-get":
        return 200, {"netgate-trace:output": {"packets": {"packet": STATE["trace"][: inp.get("max-packets", 50)]}}}
    if rpc.startswith("netgate-conf-history:"):
        return conf_history(rpc, inp)
    if rpc.startswith("netgate-conf-rollback:"):
        return conf_rollback(rpc, inp, user)
    if rpc in SERVICE_OPS or rpc.endswith("-control"):
        op = inp.get("operation")
        valid = SERVICE_OPS.get(rpc, {"start", "stop", "restart", "status"})
        if op not in valid:
            return err(400, "invalid-value", "Invalid operation " + str(op))
        if rpc == "netgate-kea:kea-control" and op == "start" and STATE.get("kea_start_fails"):
            STATE.setdefault("services", []).append((rpc, "start-failed", None))
            return err(500, "operation-failed", "keactrl start failed: kea-dhcp4 exited")
        STATE.setdefault("services", []).append((rpc, op, inp.get("namespace")))
        name = rpc.split(":")[1].replace("-control", "")
        if op == "status":
            return text_output(module, "* %s.service - active (running) since Fri 2026-11-27 04:00:11 UTC\nNov 30 08:41:20 tnsr %s[1910]: last log line for %s\n" % (name, name, name))
        return text_output(module, "%s %s: ok\n" % (name, op))
    return err(400, "operation-not-supported", "unhandled rpc " + rpc)


def route_lookup(inp):
    tables = STATE["netgate-route-table:route-table-config"]["static-routes"]["route-table"]
    table = next((t for t in tables if t["name"] == inp.get("table-name")), None)
    if table is None:
        return err(400, "invalid-value", "Route table not found")
    target = ipaddress.ip_network(inp["prefix"], strict=False)
    fam = "ipv6-routes" if target.version == 6 else "ipv4-routes"
    best = None
    for route in table.get(fam, {}).get("route", []):
        net = ipaddress.ip_network(route["destination-prefix"])
        if inp.get("exact") and net != target:
            continue
        if target.subnet_of(net) and (best is None or net.prefixlen > ipaddress.ip_network(best["destination-prefix"]).prefixlen):
            best = route
    if best is None:
        return 200, {"netgate-route-table:output": {}}
    paths = []
    for i, hop in enumerate(best["next-hop"]["hop"]):
        path = {"path-id": i, "weight": 1}
        if "ipv4-address" in hop or "ipv6-address" in hop:
            path["ip-address"] = hop.get("ipv4-address", hop.get("ipv6-address"))
        if "if-name" in hop:
            path["if-name"] = hop["if-name"]
        if hop.get("drop"):
            path["drop"] = True
        paths.append(path)
    return 200, {"netgate-route-table:output": {"route": {
        "table-name": table["name"], "table-id": table["id"], "destination-prefix": best["destination-prefix"],
        "priority": 1, "paths": {"path": paths}}}}


DIFF_TEXT = """diff --git a/running_db b/running_db
--- a/running_db
+++ b/running_db
@@ -40,7 +40,9 @@
       <tunnel>
         <instance>1</instance>
-        <description>Partner VPN old</description>
+        <description>Partner VPN</description>
-                  <psk>%(psk)s</psk>
+                  <psk>%(psk)s-rotated</psk>
@@ -88,4 +90,6 @@
+      <private-key>
+        <base64>%(wg)s</base64>
+      </private-key>
-      <user-password>%(hash)s</user-password>
+      <community-name xmlns="urn:ietf:params:xml:ns:yang:netgate-snmp">%(community)s</community-name>
+      <bind-password>%(ldap)s</bind-password>
+          <clear>%(isis)s</clear>
+        <prefix><ip-prefix>198.51.100.77/32</ip-prefix></prefix>
""" % {"psk": IPSEC_PSK, "wg": WG_PRIVATE, "hash": USER_HASH, "community": SNMP_COMMUNITY, "ldap": LDAP_BIND,
       "isis": ISIS_CLEAR}


def conf_history(rpc, inp):
    hist = STATE["conf-history"]
    name = rpc.split(":")[1]
    if name == "conf-history-get-versions":
        return 200, {"netgate-conf-history:output": {"versions": {"version": [{"version-name": v} for v in hist["versions"]]}}}
    if name == "conf-history-get-log":
        return 200, {"netgate-conf-history:output": {"logs": {"log": [{"commit": c} for c in hist["log"]]}}}
    if name == "conf-history-save-version":
        hist["versions"].append(inp["version-name"])
        hist["versions"].sort()
        return 204, None
    if name == "conf-history-load-version":
        if inp.get("version-name") not in hist["versions"]:
            return err(400, "invalid-value", "unknown version")
        hist["loaded"] = inp["version-name"]
        hist["log"].insert(0, "user-load-%s" % inp["version-name"])
        return 204, None
    if name == "conf-history-diff-versions":
        if inp.get("version1") not in hist["versions"] or inp.get("version2") not in hist["versions"]:
            return err(400, "invalid-value", "unknown version")
        return 200, {"netgate-conf-history:output": {"plain-diff": DIFF_TEXT}}
    return err(400, "operation-not-supported", rpc)


def conf_rollback(rpc, inp, user):
    timer = STATE["rollback"]
    name = rpc.split(":")[1]
    if name == "conf-rollback-show-timer":
        if not timer["started"]:
            return 200, {"netgate-conf-rollback:output": {"timer-info": {"is-started": False}}}
        left = max(0, int(timer["expires"] - time.time()))
        return 200, {"netgate-conf-rollback:output": {"timer-info": {
            "is-started": True, "time": {"minutes": left // 60, "seconds": left % 60},
            "config-source": {timer["source"]: [None]}, "username": timer["user"]}}}
    if name == "conf-rollback-start-timer":
        source = list(inp.get("config-source", {}))
        minutes = inp.get("time", {}).get("minutes")
        if source not in (["running"], ["startup"]) or inp["config-source"][source[0]] != [None]:
            return err(400, "invalid-value", "config-source must be running or startup")
        if not isinstance(minutes, int) or not 1 <= minutes <= 120:
            return err(400, "invalid-value", "minutes out of range 1..120")
        STATE["rollback"] = {"started": True, "expires": time.time() + minutes * 60, "source": source[0], "user": user}
        return 204, None
    if not timer["started"]:
        return err(400, "operation-failed", "rollback timer is not started")
    if name == "conf-rollback-restart-timer":
        timer["expires"] = time.time() + inp["time"]["minutes"] * 60
        return 204, None
    if name == "conf-rollback-cancel":
        STATE["rollback"] = {"started": False}
        return 204, None
    if name == "conf-rollback-trigger":
        STATE["rollback"] = {"started": False, "triggered": True}
        return 204, None
    return err(400, "operation-not-supported", rpc)


# ----------------------------------------------------------------------------- data writes

VPF_RULE_KEYS = {"sequence", "description", "filter", "ip-version", "pass", "tentative", "stateful",
                 "vrf-bound", "return-rst", "return-icmp", "direction"}
VPF_EP_KEYS = {"inverted", "ipv4-prefix", "ipv6-prefix", "prefix-table-name", "if-name", "port-min",
               "port-max", "port-table-name"}
VPF_FILTER_KEYS = {"from", "to", "protocol-set", "tcp-flags-mask", "tcp-flags-value", "icmp-type", "icmp-code",
                   "dest-route-table"}
ROUTE_KEYS = {"destination-prefix", "description", "priority", "dataplane-only", "next-hop"}
HOP_KEYS = {"hop-id", "ipv4-address", "ipv6-address", "drop", "local", "null-send-unreach", "null-send-prohibit",
            "classify-table-name", "if-name", "weight", "resolve-host", "resolve-attached", "next-hop-table-name"}


def validate_entry(list_name, entry):
    def unknown(keys, allowed):
        extra = sorted(set(keys) - allowed)
        return extra[0] if extra else None

    if list_name == "rule":
        bad = unknown(entry, VPF_RULE_KEYS) or unknown(entry.get("filter", {}), VPF_FILTER_KEYS)
        for side in ("from", "to"):
            bad = bad or unknown(entry.get("filter", {}).get(side, {}), VPF_EP_KEYS)
        if entry.get("direction") not in (None, "in", "out"):
            return "Invalid direction"
        if entry.get("ip-version") not in (None, "ipv4", "ipv6"):
            return "Invalid ip-version"
        for side in ("from", "to"):
            ep = entry.get("filter", {}).get(side, {})
            if len({"ipv4-prefix", "ipv6-prefix", "prefix-table-name", "if-name"} & set(ep)) > 1:
                return "choice type: more than one case given"
            table = ep.get("prefix-table-name")
            if table and table not in [t["name"] for t in STATE["vpf"]["prefix-tables"]["table"]]:
                return "leafref validation failed: prefix-table-name " + table
        return ("Unknown element: " + bad) if bad else None
    if list_name == "route":
        bad = unknown(entry, ROUTE_KEYS)
        for hop in entry.get("next-hop", {}).get("hop", []):
            bad = bad or unknown(hop, HOP_KEYS)
            if len({"ipv4-address", "ipv6-address", "drop", "local"} & set(hop)) > 1:
                return "choice next-hop-choice: more than one case given"
        return ("Unknown element: " + bad) if bad else None
    if list_name == "prefix":
        bad = unknown(entry, {"ip-prefix", "description"})
        return ("Unknown element: " + bad) if bad else None
    if list_name == "interface":
        bad = unknown(entry, {"name", "enabled", "description", "mtu"})
        return ("Unknown element: " + bad) if bad else None
    return "writes to %s are not modelled" % list_name


CONFIG_ROOTS = {"netgate-vpf:vpf-config": lambda: STATE["vpf"],
                "netgate-route-table:route-table-config": lambda: STATE["netgate-route-table:route-table-config"],
                "netgate-interface:interfaces-config": lambda: STATE["netgate-interface:interfaces-config"]}


def write(method, root_name, segs, body, user):
    if user != "emisar-ops":
        return err(403, "access-denied", "access denied")
    if root_name not in CONFIG_ROOTS or not segs or segs[-1][1] is None:
        return err(400, "operation-not-supported", "write path not modelled")
    root = CONFIG_ROOTS[root_name]()
    parent_found = walk(root_name, root, segs[:-1])
    if parent_found is None:
        return err(400, "data-missing", "parent does not exist") if method != "DELETE" else not_found()
    parent = parent_found[1]
    list_name, key_values = segs[-1]
    key_names = list_keys(segs[-2][0] if len(segs) > 1 else "", list_name)
    entries = parent.setdefault(list_name, []) if method == "PUT" else parent.get(list_name, [])
    existing = [e for e in entries if entry_matches(e, key_names, key_values)]
    if method == "DELETE":
        if not existing:
            return not_found()
        entries.remove(existing[0])
        sync_after_write(root_name, segs, None)
        return 204, None
    doc = json.loads(body)
    module = root_name.split(":")[0]
    top = list(doc)
    if len(top) != 1 or top[0].split(":")[-1] != list_name or ":" not in top[0]:
        return err(400, "malformed-message",
                   "Top-level JSON object %s is not qualified with namespace which is a MUST according to RFC 7951" % ",".join(top))
    if top[0].split(":")[0] != module:
        return err(400, "unknown-namespace", "No such yang module prefix")
    values = doc[top[0]]
    if not isinstance(values, list) or len(values) != 1:
        return err(400, "malformed-message", "expected one list entry")
    entry = values[0]
    if not entry_matches(entry, key_names, [str(v) for v in key_values]):
        return err(400, "operation-failed", "api-path keys do not match data keys")
    if method == "PATCH":
        if not existing:
            return not_found()
        problem = validate_entry(list_name, {k: v for k, v in entry.items()})
        if problem:
            return err(400, "invalid-value", problem)
        existing[0].update(entry)
        sync_after_write(root_name, segs, existing[0])
        return 204, None
    problem = validate_entry(list_name, entry)
    if problem:
        return err(400, "invalid-value", problem)
    if existing:
        entries[entries.index(existing[0])] = entry
        sync_after_write(root_name, segs, entry)
        return 204, None
    entries.append(entry)
    sync_after_write(root_name, segs, entry)
    return 201, None


def sync_after_write(root_name, segs, entry):
    if root_name == "netgate-interface:interfaces-config" and entry is not None and "enabled" in entry:
        for iface in STATE["netgate-interface:interfaces-state"]["interface"]:
            if iface["name"] == entry["name"]:
                iface["admin-status"] = "up" if entry["enabled"] else "down"
                if not entry["enabled"]:
                    iface["link-status"] = "down"
    STATE["log"].append({"write": root_name, "path": [s for s in segs], "entry": entry})


# ----------------------------------------------------------------------------- HTTP


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def send(self, status, data=None):
        body = json.dumps(data).encode() if data is not None else b""
        self.send_response(status)
        if data is not None:
            self.send_header("Content-Type", "application/yang-data+json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def user(self):
        try:
            cert = self.connection.getpeercert()
        except (AttributeError, ValueError):
            cert = None
        if cert:
            for rdn in cert.get("subject", ()):
                for key, value in rdn:
                    if key == "commonName":
                        return value
        header = self.headers.get("Authorization", "")
        if header.startswith("Basic "):
            try:
                user, _, password = b64decode(header[6:]).decode().partition(":")
            except ValueError:
                return None
            if (user, password) in (("emisar-ops", OPS_PASSWORD), ("emisar-reader", READER_PASSWORD),
                                    ("emisar-diagnostics", DIAGNOSTICS_PASSWORD)):
                return user
        return None

    def do_GET(self): self.dispatch("GET")
    def do_POST(self): self.dispatch("POST")
    def do_PUT(self): self.dispatch("PUT")
    def do_PATCH(self): self.dispatch("PATCH")
    def do_DELETE(self): self.dispatch("DELETE")

    def dispatch(self, method):
        global STATE
        path = urlsplit(self.path).path
        body = self.rfile.read(int(self.headers.get("Content-Length", "0") or 0))
        if path == "/health":
            return self.send(200, {})
        if path == "/__fixture/control" and method == "POST":
            value = json.loads(body or b"{}")
            STATE = initial(value.get("release", "26.10"))
            for name in value.get("empty", []):
                STATE[name] = {}
            STATE["kea_start_fails"] = bool(value.get("kea_start_fails"))
            if value.get("rollback"):
                STATE["rollback"] = {"started": True, "expires": time.time() + 600, "source": "running", "user": "tnsr"}
            return self.send(200, {})
        if path == "/__fixture/state":
            snapshot = {k: v for k, v in STATE.items() if k != "vpf"}
            snapshot["vpf-config"] = {k: v for k, v in STATE["vpf"].items() if k != "stats"}
            return self.send(200, json.loads(json.dumps(snapshot, default=str)))
        user = self.user()
        if user is None:
            return self.send(*err(401, "access-denied", "The requested URL was unauthorized"))
        if method in ("PUT", "PATCH", "POST") and body and \
                self.headers.get("Content-Type", "").split(";")[0].strip() != "application/yang-data+json":
            return self.send(415, None)
        try:
            if path.startswith("/restconf/operations/"):
                if method != "POST":
                    return self.send(*err(405, "operation-not-supported", "use POST"))
                rpc = unquote(path[len("/restconf/operations/"):])
                try:
                    inp = rpc_input(body, rpc)
                except ValueError as exc:
                    return self.send(*err(400, "malformed-message", str(exc)))
                return self.send(*handle_rpc(rpc, inp, user))
            if not path.startswith("/restconf/data/"):
                return self.send(*err(404, "invalid-value", "Not Found"))
            segs = split_segments(path[len("/restconf/data/"):])
            if not segs or ":" not in segs[0][0]:
                return self.send(*err(400, "malformed-message", "'%s': Expected prefix:name" % (segs[0][0] if segs else "")))
            root_name = segs[0][0]
            if method != "GET":
                return self.send(*write(method, root_name, segs[1:], body, user))
            data = datastore()
            if root_name not in data:
                module = root_name.split(":")[0]
                if not any(k.startswith(module + ":") for k in data) and module not in (
                        "netgate-vpf", "netgate-bfd", "netgate-kea", "netgate-unbound", "netgate-ntp",
                        "netgate-acl", "netgate-host-acl", "netgate-dataplane", "netgate-logging",
                        "ietf-netconf-acm", "netgate-route", "netgate-snmp", "netgate-system"):
                    return self.send(*err(400, "unknown-element", "No such yang module prefix"))
                return self.send(*not_found())
            root = data[root_name]
            found = walk(root_name, root, segs[1:]) if segs[1:] else (root_name, root)
            if found is None or found[1] in ({}, [], None):
                return self.send(*not_found())
            qname, value = found
            if root_name == "netgate-interface:interfaces-state" and not segs[1:]:
                # TNSR [5399]: the container read omits the *-table children.
                value = {k: v for k, v in value.items() if not k.endswith("-table")}
            if ":" not in qname:
                qname = root_name.split(":")[0] + ":" + qname
            if segs[1:] and segs[-1][1] is not None:
                value = [value]
            return self.send(200, {qname: value})
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
            return self.send(*err(400, "malformed-message", "fixture rejected request: %s" % type(exc).__name__))


def main():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/fixture/server.crt", "/fixture/server-key.fixture")
    context.load_verify_locations("/fixture/client.crt")
    context.verify_mode = ssl.CERT_OPTIONAL
    server = ThreadingHTTPServer(("0.0.0.0", 8443), Handler)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
