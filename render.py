#!/usr/bin/env python3
"""Render deployment bundles for the REALITY + rathole + sing-box TUN design.

Usage:
    python3 render.py inventory.json build

The output directory must not exist or must be empty. It receives:

    build/hub/                    complete hub bundle (maps to hub /)
    build/nodes/<name>/           complete, self-contained bundle per node

Hub bundles include the read-only tunnel-clients status command and its
5-second sampler units. Firewall/tuning files are still emitted for legacy
reference only; OPERATIONS_MANUAL.md forbids installing or applying them.
No service is started and no file on this machine is installed or modified.
Switching to the generated configs is an explicit operator action described
in OPERATIONS_MANUAL.md.
"""
from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import sys
import uuid
from pathlib import Path
from typing import Any

VIRTUAL_NET = ipaddress.IPv4Network("10.0.0.0/24")
VIRTUAL_GATEWAY = "10.0.0.1"
RATHOLE_CONTROL = "127.0.0.1:7000"
RATHOLE_CONTROL_PORT = 7000
RATHOLE_PORT_BASE = 20000  # port = 20000 + last_octet(virtual_ip) - 1
NODE_LOCAL_SOCKS_PORT = 1080
NODE_LOCAL_SOCKS = f"127.0.0.1:{NODE_LOCAL_SOCKS_PORT}"
NODE_LOCAL_RATHOLE_PORT = 17000
NODE_LOCAL_RATHOLE = f"127.0.0.1:{NODE_LOCAL_RATHOLE_PORT}"
REALITY_PORT = 8443  # tunnel listener port on hub (443 occupied by nginx on this deployment)
REALITY_TARGET_PORT = 443  # REALITY target site always uses 443
XRAY_API_PORT = 10085  # hub-local StatsService API for tunnel-clients
XRAY_API_LISTEN = f"127.0.0.1:{XRAY_API_PORT}"
TUN_INTERFACE = "tun0"

DOC_NETS = [
    ipaddress.IPv4Network("192.0.2.0/24"),
    ipaddress.IPv4Network("198.51.100.0/24"),
    ipaddress.IPv4Network("203.0.113.0/24"),
]

ALLOWED_TOP = {
    "hub_public_ip",
    "hub_ssh_port",
    "hub_ssh_allow_cidrs",
    "reality",
    "nodes",
}
ALLOWED_REALITY = {
    "server_name",
    "target",
    "private_key",
    "public_key",
    "short_id",
    "spider_x",
}
ALLOWED_NODE = {
    "name",
    "virtual_ip",
    "uuid",
    "rathole_token",
    "socks_username",
    "socks_password",
    "ssh_port",
    "ssh_allow_cidrs",
}

HOSTNAME_RE = re.compile(
    r"^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$"
)
NAME_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$")
KEY_RE = re.compile(r"^[A-Za-z0-9_-]{43}$")
SHORT_ID_RE = re.compile(r"^(?:[0-9a-f]{2}){1,8}$")
SECRET_RE = re.compile(r"^[A-Za-z0-9._~+/=-]+$")


class InventoryError(ValueError):
    """Raised when the inventory is malformed or unsafe to deploy."""


def _fail(message: str) -> None:
    raise InventoryError(message)


def _check_keys(obj: dict[str, Any], allowed: set[str], where: str) -> None:
    unknown = sorted(set(obj) - allowed)
    if unknown:
        _fail(f"{where}: unknown field(s): {', '.join(unknown)}")


def _text(obj: dict[str, Any], key: str, where: str) -> str:
    value = obj.get(key)
    if not isinstance(value, str) or not value or value != value.strip():
        _fail(f"{where}.{key} must be a non-empty string without surrounding whitespace")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in value):
        _fail(f"{where}.{key} must not contain control characters")
    return value


def _port(obj: dict[str, Any], key: str, where: str, default: int = 22) -> int:
    value = obj.get(key, default)
    if isinstance(value, bool) or not isinstance(value, int) or not 1 <= value <= 65535:
        _fail(f"{where}.{key} must be an integer in 1..65535")
    return value


def _cidrs(value: Any, where: str) -> list[str]:
    if not isinstance(value, list) or not value:
        _fail(f"{where} must be a non-empty array of IPv4 CIDRs")
    result: list[str] = []
    for i, item in enumerate(value):
        if not isinstance(item, str) or not item:
            _fail(f"{where}[{i}] must be a non-empty IPv4 CIDR string")
        try:
            net = ipaddress.IPv4Network(item, strict=False)
        except ValueError as exc:
            _fail(f"{where}[{i}] is not a valid IPv4 CIDR: {exc}")
        text = str(net)
        if text not in result:
            result.append(text)
    return result


def _secret(value: str, where: str, minimum: int, maximum: int = 256) -> str:
    if not minimum <= len(value) <= maximum or not SECRET_RE.fullmatch(value):
        _fail(
            f"{where} must be {minimum}..{maximum} characters from "
            "[A-Za-z0-9._~+/=-] (generate it with init_inventory.py)"
        )
    return value


def _public_ipv4(value: str, where: str) -> str:
    try:
        ip = ipaddress.IPv4Address(value)
    except ValueError:
        _fail(f"{where} is not a valid IPv4 address")
    if ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_unspecified:
        _fail(f"{where} must be a unicast address reachable by the nodes")
    if not ip.is_global:
        doc = any(ip in net for net in DOC_NETS)
        if not doc:
            _fail(f"{where} must be a public IPv4 address (private/benchmark ranges are not routable)")
    return str(ip)


def normalize_inventory(raw: Any) -> tuple[dict[str, Any], list[str]]:
    """Validate an inventory object. Returns (normalized copy, warnings)."""
    if not isinstance(raw, dict):
        _fail("inventory root must be a JSON object")
    _check_keys(raw, ALLOWED_TOP, "inventory")

    warnings: list[str] = []
    hub_ip = _public_ipv4(_text(raw, "hub_public_ip", "inventory"), "hub_public_ip")
    if any(ipaddress.IPv4Address(hub_ip) in net for net in DOC_NETS):
        warnings.append("hub_public_ip is a documentation range; replace it with the real hub IP")
    hub_ssh_port = _port(raw, "hub_ssh_port", "inventory", 22)
    hub_reserved_ports = {REALITY_PORT, RATHOLE_CONTROL_PORT, XRAY_API_PORT} | set(
        range(RATHOLE_PORT_BASE + 1, RATHOLE_PORT_BASE + 254)
    )
    if hub_ssh_port in hub_reserved_ports:
        _fail(
            f"hub_ssh_port conflicts with a tunnel listener or monitor API "
            f"({REALITY_PORT}, 7000, {XRAY_API_PORT}, or 20001..20253); choose a different SSH port"
        )
    hub_ssh_cidrs = _cidrs(raw.get("hub_ssh_allow_cidrs"), "hub_ssh_allow_cidrs")

    reality_raw = raw.get("reality")
    if not isinstance(reality_raw, dict):
        _fail("reality must be an object")
    _check_keys(reality_raw, ALLOWED_REALITY, "reality")
    server_name = _text(reality_raw, "server_name", "reality").lower()
    if not HOSTNAME_RE.fullmatch(server_name) or server_name.replace(".", "").isdigit():
        _fail("reality.server_name must be a DNS hostname, not an IP address")
    target = reality_raw.get("target", f"{server_name}:{REALITY_TARGET_PORT}")
    if not isinstance(target, str) or not target:
        _fail("reality.target must be a non-empty host:port string")
    target = target.lower()
    if target.count(":") != 1:
        _fail("reality.target must be a single host:port value, e.g. www.example.com:443")
    target_host, target_port = target.rsplit(":", 1)
    if target_host != server_name:
        _fail("reality.target host must equal reality.server_name (REALITY SNI must match the target certificate)")
    if target_port != str(REALITY_TARGET_PORT):
        _fail("reality.target must use port 443 for the approved design")
    private_key = _text(reality_raw, "private_key", "reality")
    public_key = _text(reality_raw, "public_key", "reality")
    if not KEY_RE.fullmatch(private_key):
        _fail("reality.private_key must be a 43-character base64url X25519 private key")
    if not KEY_RE.fullmatch(public_key):
        _fail("reality.public_key must be a 43-character base64url X25519 public key")
    if private_key == public_key:
        _fail("reality.private_key and reality.public_key must be different")
    short_id = _text(reality_raw, "short_id", "reality")
    if not SHORT_ID_RE.fullmatch(short_id):
        _fail("reality.short_id must be 2..16 lowercase hex characters (even length)")
    spider_x = reality_raw.get("spider_x", "/")
    if not isinstance(spider_x, str) or not spider_x.startswith("/"):
        _fail("reality.spider_x must be a path starting with '/', e.g. /")
    if any(ord(ch) < 33 or ord(ch) == 127 for ch in spider_x):
        _fail("reality.spider_x must not contain whitespace or control characters")
    if server_name.endswith(".example") or server_name == "example.com" or server_name.endswith(".example.com"):
        warnings.append("reality.server_name looks like a documentation domain; use the real TLS 1.3 + H2 target")
    if private_key == "eNM4_sl2nRYIMDJjCsS1yukHB8V3_Bmz0pC_eLEhnEY":
        warnings.append("reality keypair is a public test vector; generate a fresh keypair")

    nodes_raw = raw.get("nodes")
    if not isinstance(nodes_raw, list) or not nodes_raw:
        _fail("nodes must be a non-empty array")
    if len(nodes_raw) > 253:
        _fail("nodes supports at most 253 entries (10.0.0.2..10.0.0.254)")

    nodes: list[dict[str, Any]] = []
    seen_names: set[str] = set()
    seen_ips: set[str] = set()
    seen_uuids: set[str] = set()
    seen_tokens: set[str] = set()
    seen_usernames: set[str] = set()
    for i, node_raw in enumerate(nodes_raw):
        where = f"nodes[{i}]"
        if not isinstance(node_raw, dict):
            _fail(f"{where} must be an object")
        _check_keys(node_raw, ALLOWED_NODE, where)
        name = _text(node_raw, "name", where)
        if not NAME_RE.fullmatch(name):
            _fail(f"{where}.name must match [a-z0-9][a-z0-9-]{{0,31}} and end with a letter or digit")
        if name in seen_names:
            _fail(f"duplicate node name: {name}")
        seen_names.add(name)

        vip_text = _text(node_raw, "virtual_ip", where)
        try:
            vip = ipaddress.IPv4Address(vip_text)
        except ValueError:
            _fail(f"{where}.virtual_ip is not a valid IPv4 address")
        if vip not in VIRTUAL_NET or vip == ipaddress.IPv4Address(VIRTUAL_GATEWAY):
            _fail(f"{where}.virtual_ip must be in 10.0.0.2..10.0.0.254 (not 10.0.0.1)")
        if str(vip) in seen_ips:
            _fail(f"duplicate virtual_ip: {vip}")
        seen_ips.add(str(vip))

        node_uuid = _text(node_raw, "uuid", where)
        try:
            parsed_uuid = uuid.UUID(node_uuid)
        except ValueError:
            _fail(f"{where}.uuid is not a valid UUID")
        if str(parsed_uuid) != node_uuid.lower():
            _fail(f"{where}.uuid must be in canonical hyphenated form")
        node_uuid = str(parsed_uuid)
        if node_uuid in seen_uuids:
            _fail(f"duplicate uuid: {node_uuid}")
        seen_uuids.add(node_uuid)

        token = _secret(_text(node_raw, "rathole_token", where), f"{where}.rathole_token", 16)
        if token in seen_tokens:
            _fail("rathole_token must be unique per node")
        seen_tokens.add(token)

        username = _secret(_text(node_raw, "socks_username", where), f"{where}.socks_username", 1, 64)
        if username in seen_usernames:
            _fail("socks_username must be unique per node")
        seen_usernames.add(username)
        password = _secret(_text(node_raw, "socks_password", where), f"{where}.socks_password", 12)

        ssh_port = _port(node_raw, "ssh_port", where, 22)
        node_reserved_ports = {
            REALITY_PORT,
            RATHOLE_CONTROL_PORT,
            NODE_LOCAL_SOCKS_PORT,
            NODE_LOCAL_RATHOLE_PORT,
        } | set(range(RATHOLE_PORT_BASE + 1, RATHOLE_PORT_BASE + 254))
        if ssh_port in node_reserved_ports:
            _fail(
                f"{where}.ssh_port conflicts with a tunnel listener or node-local Xray listener "
                f"({REALITY_PORT}, 7000, 20001..20253, 1080, 17000)"
            )
        ssh_cidrs = _cidrs(node_raw.get("ssh_allow_cidrs"), f"{where}.ssh_allow_cidrs")

        nodes.append(
            {
                "name": name,
                "virtual_ip": str(vip),
                "uuid": node_uuid,
                "rathole_token": token,
                "socks_username": username,
                "socks_password": password,
                "ssh_port": ssh_port,
                "ssh_allow_cidrs": ssh_cidrs,
            }
        )

    all_ssh_cidrs = hub_ssh_cidrs + [c for n in nodes for c in n["ssh_allow_cidrs"]]
    if any(ipaddress.IPv4Network(c).prefixlen == 0 for c in all_ssh_cidrs):
        warnings.append("SSH is allowed from 0.0.0.0/0; restrict *_ssh_allow_cidrs to the admin network where possible")

    normalized = {
        "hub_public_ip": hub_ip,
        "hub_ssh_port": hub_ssh_port,
        "hub_ssh_allow_cidrs": hub_ssh_cidrs,
        "reality": {
            "server_name": server_name,
            "target": f"{server_name}:{REALITY_TARGET_PORT}",
            "private_key": private_key,
            "public_key": public_key,
            "short_id": short_id,
            "spider_x": spider_x,
        },
        "nodes": nodes,
    }
    return normalized, warnings


def _write(path: Path, text: str, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    os.chmod(path, mode)


def _write_json(path: Path, data: dict[str, Any], mode: int) -> None:
    _write(path, json.dumps(data, ensure_ascii=False, indent=2) + "\n", mode)


def _toml_string(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _service_key(name: str) -> str:
    return "node_" + name.replace("-", "_")


def _socks_tag(name: str) -> str:
    return "node-" + name


def node_rathole_port(node: dict[str, Any]) -> int:
    """Deterministic loopback port: 10.0.0.2 -> 20001, 10.0.0.3 -> 20002, ..."""
    octet = int(ipaddress.IPv4Address(node["virtual_ip"])) - int(VIRTUAL_NET.network_address)
    return RATHOLE_PORT_BASE + octet - 1


def _nft_set(items: list[str]) -> str:
    return items[0] if len(items) == 1 else "{ " + ", ".join(items) + " }"


def _nft_table(ssh_cidrs: list[str], ssh_port: int, role: str) -> str:
    ssh_allow = _nft_set(ssh_cidrs)
    if role == "hub":
        header = (
            f"# Hub firewall: public listeners are TCP {REALITY_PORT} (REALITY) and the restricted admin SSH port.\n"
            "# No UDP listener is opened. Forwarding is disabled (the virtual IP plane is host-local)."
        )
    else:
        header = (
            "# Node firewall: no tunnel port is opened. Only the restricted admin SSH port is reachable.\n"
            "# All proxy/listener ports bind 127.0.0.1; forwarding is disabled."
        )
    return f"""{header}
# The loader runs "nft add table inet tunnel_filter" first, so this batch can
# flush and rebuild the table atomically on every reload.
flush table inet tunnel_filter
table inet tunnel_filter {{
  chain input {{
    type filter hook input priority 0; policy drop;
    iif lo accept
    ct state established,related accept
    ip saddr {ssh_allow} tcp dport {ssh_port} accept
    tcp dport {REALITY_PORT} accept
    ip protocol icmp icmp type echo-request limit rate 5/second accept
    ip6 nexthdr icmpv6 icmpv6 type {{ destination-unreachable, packet-too-big, time-exceeded, parameter-problem, echo-request, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert }} accept
    counter drop
  }}
  chain forward {{
    type filter hook forward priority 0; policy drop;
  }}
  chain output {{
    type filter hook output priority 0; policy accept;
  }}
}}
"""


def _nft_table_node(ssh_cidrs: list[str], ssh_port: int) -> str:
    ssh_allow = _nft_set(ssh_cidrs)
    return f"""# Node firewall: no tunnel port is opened. Only the restricted admin SSH port is reachable.
# All proxy/listener ports bind 127.0.0.1; forwarding is disabled.
# The loader runs "nft add table inet tunnel_filter" first, so this batch can
# flush and rebuild the table atomically on every reload.
flush table inet tunnel_filter
table inet tunnel_filter {{
  chain input {{
    type filter hook input priority 0; policy drop;
    iif lo accept
    ct state established,related accept
    ip saddr {ssh_allow} tcp dport {ssh_port} accept
    ip protocol icmp icmp type echo-request limit rate 5/second accept
    ip6 nexthdr icmpv6 icmpv6 type {{ destination-unreachable, packet-too-big, time-exceeded, parameter-problem, echo-request, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert }} accept
    counter drop
  }}
  chain forward {{
    type filter hook forward priority 0; policy drop;
  }}
  chain output {{
    type filter hook output priority 0; policy accept;
  }}
}}
"""


def _xray_hub_config(inv: dict[str, Any]) -> dict[str, Any]:
    reality = inv["reality"]
    users = [
        {"id": n["uuid"], "email": n["name"], "flow": "xtls-rprx-vision"}
        for n in inv["nodes"]
    ]
    return {
        "log": {"loglevel": "warning"},
        # Local-only StatsService API for `tunnel-clients` (traffic and source IP).
        "stats": {},
        "api": {
            "tag": "api",
            "listen": XRAY_API_LISTEN,
            "services": ["StatsService"],
        },
        # rathole keeps idle pooled data channels open between visitors. Xray's
        # default connIdle (300 s) would close them; keep them alive for a year.
        # Note: connIdle=0 means "close immediately", not "unlimited".
        "policy": {
            "levels": {
                "0": {
                    "connIdle": 31536000,
                    "statsUserUplink": True,
                    "statsUserDownlink": True,
                    "statsUserOnline": True,
                }
            }
        },
        "inbounds": [
            {
                "tag": "vless-in",
                "listen": "0.0.0.0",
                "port": REALITY_PORT,
                "protocol": "vless",
                "settings": {"users": users, "decryption": "none"},
                "streamSettings": {
                    "network": "raw",
                    "security": "reality",
                    "realitySettings": {
                        "show": False,
                        "target": reality["target"],
                        "xver": 0,
                        "serverNames": [reality["server_name"]],
                        "privateKey": reality["private_key"],
                        "shortIds": [reality["short_id"]],
                    },
                },
                "sniffing": {"enabled": False},
            }
        ],
        "outbounds": [
            {
                "tag": "to-rathole",
                "protocol": "freedom",
                "settings": {
                    "domainStrategy": "AsIs",
                    # Xray 26.x blocks private destinations for freedom outbounds reached
                    # from a VLESS inbound. Explicitly allow only the rathole listener.
                    "firewall": [
                        {"action": "allow", "ip": ["127.0.0.1/32"], "port": str(RATHOLE_CONTROL_PORT)}
                    ],
                },
            },
            {"tag": "block", "protocol": "blackhole", "settings": {}},
        ],
        "routing": {
            "domainStrategy": "AsIs",
            "rules": [
                {
                    "type": "field",
                    "inboundTag": ["vless-in"],
                    "ip": ["127.0.0.1/32"],
                    "port": str(RATHOLE_CONTROL_PORT),
                    "outboundTag": "to-rathole",
                },
                {"type": "field", "inboundTag": ["vless-in"], "outboundTag": "block"},
            ],
        },
    }


def _xray_node_config(inv: dict[str, Any], node: dict[str, Any]) -> dict[str, Any]:
    reality = inv["reality"]
    return {
        "log": {"loglevel": "warning"},
        # Node VLESS outbound carries rathole's long-lived control channel and
        # idle pooled data channels; do not let Xray's default 300 s connIdle
        # close them (connIdle=0 would close immediately, so use a large value).
        "policy": {"levels": {"0": {"connIdle": 31536000}}},
        "inbounds": [
            {
                "tag": "rathole-in",
                "listen": "127.0.0.1",
                "port": NODE_LOCAL_RATHOLE_PORT,
                "protocol": "dokodemo-door",
                "settings": {
                    "address": "127.0.0.1",
                    "port": RATHOLE_CONTROL_PORT,
                    "network": "tcp",
                    "followRedirect": False,
                },
            },
            {
                "tag": "socks-in",
                "listen": "127.0.0.1",
                "port": 1080,
                "protocol": "socks",
                "settings": {
                    "auth": "password",
                    "accounts": [
                        {"user": node["socks_username"], "pass": node["socks_password"]}
                    ],
                    "udp": False,
                },
            },
        ],
        "outbounds": [
            {
                "tag": "vless-out",
                "protocol": "vless",
                "settings": {
                    "address": inv["hub_public_ip"],
                    "port": REALITY_PORT,
                    "id": node["uuid"],
                    "encryption": "none",
                    "flow": "xtls-rprx-vision",
                    "level": 0,
                },
                "streamSettings": {
                    "network": "raw",
                    "security": "reality",
                    "realitySettings": {
                        "serverName": reality["server_name"],
                        "fingerprint": "chrome",
                        "password": reality["public_key"],
                        "shortId": reality["short_id"],
                        "spiderX": reality["spider_x"],
                    },
                },
            },
            {"tag": "direct", "protocol": "freedom", "settings": {"domainStrategy": "AsIs"}},
            {"tag": "block", "protocol": "blackhole", "settings": {}},
        ],
        "routing": {
            "domainStrategy": "AsIs",
            "rules": [
                {"type": "field", "inboundTag": ["rathole-in"], "outboundTag": "vless-out"},
                {
                    "type": "field",
                    "inboundTag": ["socks-in"],
                    "ip": [f"{node['virtual_ip']}/32"],
                    "outboundTag": "direct",
                },
                {"type": "field", "inboundTag": ["socks-in"], "outboundTag": "block"},
            ],
        },
    }


def _rathole_server_config(inv: dict[str, Any]) -> str:
    lines = [
        "[server]",
        f"bind_addr = {_toml_string(RATHOLE_CONTROL)}",
        "heartbeat_interval = 30",
        "",
        "[server.transport]",
        'type = "tcp"',
        "",
        "[server.transport.tcp]",
        "nodelay = false",
        "keepalive_secs = 20",
        "keepalive_interval = 8",
        "",
    ]
    for node in inv["nodes"]:
        lines += [
            f"[server.services.{_service_key(node['name'])}]",
            f"bind_addr = {_toml_string('127.0.0.1:' + str(node_rathole_port(node)))}",
            f"token = {_toml_string(node['rathole_token'])}",
            "nodelay = false",
            "",
        ]
    return "\n".join(lines)


def _rathole_client_config(node: dict[str, Any]) -> str:
    return (
        "[client]\n"
        f"remote_addr = {_toml_string(NODE_LOCAL_RATHOLE)}\n"
        "heartbeat_timeout = 40\n"
        "retry_interval = 1\n"
        "\n"
        "[client.transport]\n"
        'type = "tcp"\n'
        "\n"
        "[client.transport.tcp]\n"
        "nodelay = false\n"
        "keepalive_secs = 20\n"
        "keepalive_interval = 8\n"
        "\n"
        f"[client.services.{_service_key(node['name'])}]\n"
        f"local_addr = {_toml_string(NODE_LOCAL_SOCKS)}\n"
        f"token = {_toml_string(node['rathole_token'])}\n"
        "nodelay = false\n"
    )


def _sing_box_config(inv: dict[str, Any]) -> dict[str, Any]:
    outbounds: list[dict[str, Any]] = []
    rules: list[dict[str, Any]] = []
    for node in inv["nodes"]:
        outbounds.append(
            {
                "type": "socks",
                "tag": _socks_tag(node["name"]),
                "server": "127.0.0.1",
                "server_port": node_rathole_port(node),
                "version": "5",
                "username": node["socks_username"],
                "password": node["socks_password"],
                "network": "tcp",
            }
        )
        rules.append(
            {
                "action": "route",
                "ip_cidr": [f"{node['virtual_ip']}/32"],
                "outbound": _socks_tag(node["name"]),
            }
        )
    outbounds.append({"type": "block", "tag": "block"})
    # The virtual IP plane is TCP-only: drop UDP and ICMP before they can reach a
    # SOCKS outbound. sing-tun's gVisor stack would otherwise answer ICMP echo for
    # routed VIPs on its own; method=drop makes ping silently time out.
    rules.insert(
        0,
        {
            "inbound": ["tun-in"],
            "network": ["udp", "icmp"],
            "action": "reject",
            "method": "drop",
        },
    )
    rules.append({"inbound": ["tun-in"], "action": "reject", "method": "drop"})
    return {
        "log": {"level": "warn", "timestamp": True},
        "inbounds": [
            {
                "type": "tun",
                "tag": "tun-in",
                "interface_name": TUN_INTERFACE,
                "address": [f"{VIRTUAL_GATEWAY}/24"],
                "mtu": 1500,
                "auto_route": False,
                "strict_route": False,
                "dns_mode": "disabled",
                # Tested on Linux: with auto_route=false, the system/mixed stacks
                # do not hand intercepted TCP flows to the socks outbound; gvisor does.
                "stack": "gvisor",
            }
        ],
        "outbounds": outbounds,
        "route": {
            "rules": rules,
            "auto_detect_interface": False,
            "final": "block",
        },
    }


def _xray_unit(env: str | None = None) -> str:
    lines = [
        "[Unit]",
        f"Description=Xray VLESS REALITY {env or 'node client'}",
        "Wants=network-online.target tunnel-firewall.service",
        "After=network-online.target tunnel-firewall.service",
    ]
    if env != "hub":
        lines.append("Requires=tunnel-address.service")
        lines.append("After=tunnel-address.service")
    lines += [
        "",
        "[Service]",
        "Type=simple",
        "User=tunnel",
        "Group=tunnel",
        "NoNewPrivileges=true",
        "ProtectSystem=strict",
        "ProtectHome=true",
        "PrivateTmp=true",
        "LimitNOFILE=1048576",
        "ExecStartPre=/usr/local/bin/xray run -test -config /etc/xray/config.json",
        "ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json",
        "Restart=always",
        "RestartSec=3",
    ]
    if env == "hub":
        # Insert capability settings before ExecStartPre for readability.
        idx = lines.index("ExecStartPre=/usr/local/bin/xray run -test -config /etc/xray/config.json")
        lines[idx:idx] = [
            "AmbientCapabilities=CAP_NET_BIND_SERVICE",
            "CapabilityBoundingSet=CAP_NET_BIND_SERVICE",
        ]
    lines += ["", "[Install]", "WantedBy=multi-user.target", ""]
    return "\n".join(lines)


RATHOLE_SERVER_UNIT = """[Unit]
Description=rathole reverse tunnel server
Wants=network-online.target tunnel-firewall.service
After=network-online.target tunnel-firewall.service

[Service]
Type=simple
User=tunnel
Group=tunnel
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
LimitNOFILE=1048576
ExecStart=/usr/local/bin/rathole /etc/rathole/server.toml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
"""

RATHOLE_CLIENT_UNIT = """[Unit]
Description=rathole reverse tunnel client
Wants=network-online.target tunnel-firewall.service
After=network-online.target xray.service tunnel-firewall.service
Requires=xray.service

[Service]
Type=simple
User=tunnel
Group=tunnel
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
LimitNOFILE=1048576
ExecStart=/usr/local/bin/rathole /etc/rathole/client.toml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
"""

SING_BOX_UNIT = """[Unit]
Description=sing-box TUN virtual IP router
Wants=network-online.target rathole-server.service tunnel-firewall.service
After=network-online.target rathole-server.service tunnel-firewall.service

[Service]
Type=simple
User=root
Group=root
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
LimitNOFILE=1048576
ExecStartPre=/usr/local/bin/sing-box check -c /etc/sing-box/config.json
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
"""

FIREWALL_UNIT = """[Unit]
Description=Apply tunnel nftables filter
Wants=network-online.target
After=network-online.target
Before=xray.service rathole-server.service rathole-client.service sing-box.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tunnel-firewall-apply.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
"""

FIREWALL_SCRIPT = """#!/usr/bin/env bash
set -euo pipefail
# "add table" is a no-op when the table already exists and creates an empty
# table otherwise, so the following batch can always start with flush table.
/usr/sbin/nft add table inet tunnel_filter
exec /usr/sbin/nft -f /etc/nftables.d/tunnel-filter.nft
"""

TUNNEL_ADDRESS_UNIT = """[Unit]
Description=Assign virtual IP {vip}/32 to loopback
After=local-fs.target
Before=network-online.target xray.service rathole-client.service

[Service]
Type=oneshot
ExecStart=/usr/sbin/ip addr replace {vip}/32 dev lo
ExecStop=/usr/sbin/ip addr del {vip}/32 dev lo
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
"""

TUNNEL_CLIENTS_WRAPPER = r'''#!/usr/bin/env bash
set -euo pipefail
if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 not found. Stop and ask a human before installing packages." >&2
  exit 2
fi
exec python3 /usr/local/lib/tunnel-clients/tunnel-clients.py "$@"
'''

TUNNEL_CLIENTS_PY = r'''#!/usr/bin/env python3
"""Read-only status for tunnel clients on the hub.

Run as root on the hub:
    sudo tunnel-clients

The internal --sample mode is called by tunnel-clients-sampler.timer.
No secrets are printed; state contains only IPs, timestamps and byte counters.
"""

import argparse
import ipaddress
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

SING_BOX_CONFIG = Path(os.environ.get("TUNNEL_CLIENTS_SING_BOX_CONFIG", "/etc/sing-box/config.json"))
STATE_DIR = Path(os.environ.get("TUNNEL_CLIENTS_STATE_DIR", "/run/tunnel-clients"))
STATE_FILE = STATE_DIR / "state.json"
XRAY_BIN = os.environ.get("TUNNEL_CLIENTS_XRAY_BIN", "/usr/local/bin/xray")
SS_BIN = os.environ.get("TUNNEL_CLIENTS_SS_BIN", "ss")
API_SERVER = os.environ.get("TUNNEL_CLIENTS_API_SERVER", "127.0.0.1:10085")
ACTIVE_TRAFFIC_DELTA = 1024  # bytes per sample; ignores tiny rathole heartbeats


def _run_text(args: List[str], timeout: float = 5.0) -> str:
    try:
        result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=timeout)
    except FileNotFoundError as exc:
        raise RuntimeError("missing command: " + args[0]) from exc
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError("command timed out: " + " ".join(args[:2])) from exc
    if result.returncode != 0:
        lines = (result.stderr or result.stdout).strip().splitlines()
        detail = lines[0] if lines else "exit " + str(result.returncode)
        raise RuntimeError("command failed: " + " ".join(args[:2]) + ": " + detail)
    return result.stdout


def _run_json(args: List[str], timeout: float = 5.0) -> Any:
    out = _run_text(args, timeout).strip()
    if not out:
        return {}
    try:
        return json.loads(out)
    except json.JSONDecodeError as exc:
        raise RuntimeError("invalid JSON from " + " ".join(args[:2]) + ": " + str(exc)) from exc


def load_clients() -> List[Dict[str, Any]]:
    """Build the name -> VIP/port map from the hub's non-secret sing-box routing."""
    try:
        data = json.loads(SING_BOX_CONFIG.read_text(encoding="utf-8"))
    except OSError as exc:
        raise RuntimeError("cannot read " + str(SING_BOX_CONFIG) + ": " + str(exc) + " (run with sudo?)") from exc
    except json.JSONDecodeError as exc:
        raise RuntimeError("invalid JSON in " + str(SING_BOX_CONFIG) + ": " + str(exc)) from exc
    if not isinstance(data, dict):
        raise RuntimeError("unexpected sing-box config shape")
    outbounds = data.get("outbounds")
    route = data.get("route")
    if not isinstance(outbounds, list) or not isinstance(route, dict):
        raise RuntimeError("sing-box config lacks outbounds/route")

    by_tag: Dict[str, Dict[str, Any]] = {}
    for ob in outbounds:
        if not isinstance(ob, dict) or ob.get("type") != "socks":
            continue
        tag = ob.get("tag")
        if not isinstance(tag, str) or not tag.startswith("node-"):
            continue
        name = tag[5:]
        port = ob.get("server_port")
        if not name or not isinstance(port, int) or isinstance(port, bool) or not 1 <= port <= 65535:
            raise RuntimeError("invalid socks outbound in sing-box config: " + repr(tag))
        if name in {c["name"] for c in by_tag.values()}:
            raise RuntimeError("duplicate client name in sing-box config: " + name)
        by_tag[tag] = {"name": name, "port": port}

    rules = route.get("rules")
    if not isinstance(rules, list):
        raise RuntimeError("sing-box config lacks route.rules")
    clients: Dict[str, Dict[str, Any]] = {}
    routed_tags: Set[str] = set()
    for rule in rules:
        if not isinstance(rule, dict) or rule.get("action") != "route":
            continue
        tag = rule.get("outbound")
        if tag not in by_tag:
            continue
        cidrs = rule.get("ip_cidr")
        if not isinstance(cidrs, list) or len(cidrs) != 1:
            raise RuntimeError("client route must contain exactly one ip_cidr: " + repr(tag))
        try:
            net = ipaddress.IPv4Network(cidrs[0], strict=True)
        except ValueError as exc:
            raise RuntimeError("invalid client vip route: " + repr(cidrs)) from exc
        if net.prefixlen != 32:
            raise RuntimeError("client route must be a /32: " + repr(cidrs))
        name = by_tag[tag]["name"]
        if name in clients:
            raise RuntimeError("duplicate client route: " + name)
        clients[name] = {"name": name, "vip": str(net.network_address), "port": by_tag[tag]["port"]}
        routed_tags.add(tag)

    missing = set(by_tag) - routed_tags
    if missing:
        raise RuntimeError("socks outbound(s) without a client route: " + ", ".join(sorted(missing)))
    if not clients:
        raise RuntimeError("no tunnel clients found in " + str(SING_BOX_CONFIG))
    if len({c["vip"] for c in clients.values()}) != len(clients):
        raise RuntimeError("duplicate client virtual IP in sing-box config")
    if len({c["port"] for c in clients.values()}) != len(clients):
        raise RuntimeError("duplicate client rathole port in sing-box config")
    return sorted(clients.values(), key=lambda c: int(ipaddress.IPv4Address(c["vip"])))


def query_traffic() -> Dict[str, Dict[str, int]]:
    data = _run_json([
        XRAY_BIN, "api", "statsquery",
        "--server=" + API_SERVER, "-timeout=2", "-pattern", "user>>>",
    ])
    stats: Dict[str, Dict[str, int]] = {}
    if not isinstance(data, dict):
        raise RuntimeError("unexpected statsquery response")
    for item in data.get("stat") or []:
        if not isinstance(item, dict):
            continue
        name = item.get("name", "")
        value = item.get("value", 0)
        match = re.fullmatch(r"user>>>(.+)>>>traffic>>>(uplink|downlink)", str(name))
        if not match:
            continue
        try:
            number = int(value)
        except (TypeError, ValueError):
            number = 0
        stats.setdefault(match.group(1), {"uplink": 0, "downlink": 0})[match.group(2)] = number
    return stats


def query_online_ips() -> Dict[str, List[str]]:
    data = _run_json([
        XRAY_BIN, "api", "statsonlineiplist",
        "--server=" + API_SERVER, "-timeout=2", "-all",
    ])
    if not isinstance(data, dict):
        raise RuntimeError("unexpected statsonlineiplist response")
    result: Dict[str, List[str]] = {}
    for user in data.get("users") or []:
        if not isinstance(user, dict):
            continue
        email = user.get("email")
        if not isinstance(email, str):
            continue
        entries = [x for x in (user.get("ips") or []) if isinstance(x, dict) and isinstance(x.get("ip"), str)]
        try:
            entries.sort(key=lambda x: int(x.get("lastSeen", 0) or 0), reverse=True)
        except (TypeError, ValueError):
            pass
        ips: List[str] = []
        for entry in entries:
            if entry["ip"] not in ips:
                ips.append(entry["ip"])
        if ips:
            result[email] = ips
    return result


def _port_of(address: str) -> Optional[int]:
    try:
        port = int(address.rsplit(":", 1)[1])
    except (IndexError, ValueError):
        return None
    return port if 1 <= port <= 65535 else None


def query_sockets(ports: Set[int]) -> Tuple[Set[int], Dict[int, int]]:
    listening: Set[int] = set()
    connections = {port: 0 for port in ports}
    for line in _run_text([SS_BIN, "-Hltn"]).splitlines():
        fields = line.split()
        if len(fields) < 2:
            continue
        port = _port_of(fields[-2])
        if port in ports:
            listening.add(port)
    for line in _run_text([SS_BIN, "-Htn", "state", "established"]).splitlines():
        fields = line.split()
        if len(fields) < 2:
            continue
        # Count the rathole server-side local socket (local port = rathole port)
        # once; the sing-box client-side socket has the same port as peer.
        port = _port_of(fields[-2])
        if port in connections:
            connections[port] += 1
    return listening, connections


def load_state() -> Dict[str, Any]:
    if not STATE_FILE.exists():
        return {"updated": 0, "clients": {}}
    try:
        data = json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError("cannot read state " + str(STATE_FILE) + ": " + str(exc)) from exc
    if not isinstance(data, dict) or not isinstance(data.get("clients"), dict):
        raise RuntimeError("invalid state file: " + str(STATE_FILE))
    return data


def save_state(data: Dict[str, Any]) -> None:
    STATE_DIR.mkdir(parents=True, mode=0o700, exist_ok=True)
    tmp = STATE_FILE.with_name(".state." + str(os.getpid()) + ".tmp")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp, STATE_FILE)
    finally:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass


def collect(clients: List[Dict[str, Any]]) -> Tuple[Dict[str, Dict[str, Any]], int]:
    traffic = query_traffic()
    online_ips = query_online_ips()
    ports = {c["port"] for c in clients}
    listening, connections = query_sockets(ports)
    now = int(time.time())
    live: Dict[str, Dict[str, Any]] = {}
    for client in clients:
        name = client["name"]
        port = client["port"]
        t = traffic.get(name, {})
        online = port in listening
        live[name] = {
            "online": online,
            "conns": connections.get(port, 0) if online else 0,
            "uplink": int(t.get("uplink", 0)),
            "downlink": int(t.get("downlink", 0)),
            "source_ips": online_ips.get(name, []),
        }
    return live, now


def sample() -> int:
    clients = load_clients()
    live, now = collect(clients)
    state = load_state()
    previous = state.get("clients") if isinstance(state.get("clients"), dict) else {}
    updated: Dict[str, Any] = {}
    for client in clients:
        name = client["name"]
        cur = live[name]
        old = previous.get(name) if isinstance(previous.get(name), dict) else {}
        entry = dict(old)
        old_up = old.get("uplink")
        old_down = old.get("downlink")
        delta: Optional[int] = None
        if (isinstance(old_up, int) and not isinstance(old_up, bool)
                and isinstance(old_down, int) and not isinstance(old_down, bool)):
            up_delta = cur["uplink"] - old_up
            down_delta = cur["downlink"] - old_down
            if up_delta >= 0 and down_delta >= 0:
                delta = up_delta + down_delta
        if cur["online"] and (cur["conns"] > 0 or (delta is not None and delta >= ACTIVE_TRAFFIC_DELTA)):
            entry["last_active"] = now
        if cur["source_ips"]:
            entry["source_ips"] = cur["source_ips"]
        entry["online"] = cur["online"]
        entry["conns"] = cur["conns"]
        entry["uplink"] = cur["uplink"]
        entry["downlink"] = cur["downlink"]
        entry["last_sample"] = now
        updated[name] = entry
    save_state({"updated": now, "clients": updated})
    return 0


def human_bytes(value: int) -> str:
    size = float(max(0, int(value)))
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            if unit == "B":
                return str(int(size)) + " B"
            return f"{size:.1f} {unit}"
        size /= 1024
    return str(int(value)) + " B"


def human_age(seconds: int) -> str:
    seconds = max(0, int(seconds))
    if seconds < 60:
        return f"{seconds}s"
    if seconds < 3600:
        return f"{seconds // 60}m"
    if seconds < 86400:
        return f"{seconds // 3600}h"
    return f"{seconds // 86400}d"


def display() -> int:
    clients = load_clients()
    live, now = collect(clients)
    state = load_state()
    previous = state.get("clients") if isinstance(state.get("clients"), dict) else {}
    headers = ["CLIENT", "VIRTUAL IP", "SOURCE IP", "STATE", "CONNS", "UPLOAD↑", "DOWNLOAD↓", "LAST ACTIVE (UTC)"]
    rows: List[List[str]] = []
    for client in clients:
        name = client["name"]
        cur = live[name]
        old = previous.get(name) if isinstance(previous.get(name), dict) else {}
        last_active = old.get("last_active") if isinstance(old.get("last_active"), int) else 0
        if cur["online"] and cur["conns"] > 0:
            last_active = max(last_active, now)
        saved_ips = old.get("source_ips") if isinstance(old.get("source_ips"), list) else []
        ips = cur["source_ips"] or [ip for ip in saved_ips if isinstance(ip, str)]
        source = ",".join(ips) if ips else "-"
        if cur["online"]:
            status = "ACTIVE" if cur["conns"] > 0 else "IDLE"
        else:
            status = "OFFLINE"
        if last_active:
            stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(last_active))
            active_text = stamp + " (" + human_age(now - last_active) + " ago)"
        else:
            active_text = "-"
        rows.append([
            name,
            client["vip"],
            source,
            status,
            str(cur["conns"]),
            human_bytes(cur["uplink"]),
            human_bytes(cur["downlink"]),
            active_text,
        ])
    widths = [len(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], len(cell))
    print("  ".join(h.ljust(widths[i]) for i, h in enumerate(headers)))
    for row in rows:
        print("  ".join(cell.ljust(widths[i]) for i, cell in enumerate(row)))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        prog="tunnel-clients",
        description="Show hub-side status for every tunnel client (run with sudo).",
        epilog="STATE: ACTIVE = online with active TCP flows; IDLE = online, no active flows; OFFLINE = no rathole listener. UPLOAD = client->hub, DOWNLOAD = hub->client (Xray counters since xray start, including tunnel overhead). LAST ACTIVE is sampled every 5s; source IP is the node's NAT/public egress IP as seen by Xray.",
    )
    parser.add_argument("--sample", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    try:
        if args.sample:
            return sample()
        return display()
    except KeyboardInterrupt:
        return 130
    except BrokenPipeError:
        return 0
    except Exception as exc:
        print("ERROR: " + str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
'''

TUNNEL_CLIENTS_SAMPLER_SERVICE = """[Unit]
Description=Sample tunnel client status for tunnel-clients
After=xray.service rathole-server.service sing-box.service

[Service]
Type=oneshot
User=root
Group=root
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
RuntimeDirectory=tunnel-clients
RuntimeDirectoryMode=0700
RuntimeDirectoryPreserve=yes
TimeoutStartSec=4
ExecStart=/usr/local/bin/tunnel-clients --sample
"""

TUNNEL_CLIENTS_SAMPLER_TIMER = """[Unit]
Description=Sample tunnel client status every 5 seconds

[Timer]
OnBootSec=5s
OnUnitActiveSec=5s
AccuracySec=1s
Unit=tunnel-clients-sampler.service

[Install]
WantedBy=timers.target
"""

SYSCTL = """# BBR + fq, large socket buffers, connection backlogs, no forwarding.
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.ipv4.tcp_mtu_probing = 1
net.core.somaxconn = 4096
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.ip_forward = 0
net.ipv6.conf.all.forwarding = 0
fs.file-max = 2097152
"""

MODULES = """tun
tcp_bbr
sch_fq
"""

LIMITS = """* soft nofile 1048576
* hard nofile 1048576
"""


def _common_files(bundle: Path) -> None:
    _write(bundle / "etc/sysctl.d/99-tunnel-tuning.conf", SYSCTL, 0o644)
    _write(bundle / "etc/modules-load.d/99-tunnel.conf", MODULES, 0o644)
    _write(bundle / "etc/security/limits.d/99-tunnel.conf", LIMITS, 0o644)
    _write(bundle / "usr/local/sbin/tunnel-firewall-apply.sh", FIREWALL_SCRIPT, 0o755)
    _write(bundle / "etc/systemd/system/tunnel-firewall.service", FIREWALL_UNIT, 0o644)


def build_hub(inv: dict[str, Any], out: Path) -> None:
    bundle = out / "hub"
    _common_files(bundle)
    _write(bundle / "etc/systemd/system/xray.service", _xray_unit("hub"), 0o644)
    _write(bundle / "etc/systemd/system/rathole-server.service", RATHOLE_SERVER_UNIT, 0o644)
    _write(bundle / "etc/systemd/system/sing-box.service", SING_BOX_UNIT, 0o644)
    _write(bundle / "etc/systemd/system/tunnel-clients-sampler.service", TUNNEL_CLIENTS_SAMPLER_SERVICE, 0o644)
    _write(bundle / "etc/systemd/system/tunnel-clients-sampler.timer", TUNNEL_CLIENTS_SAMPLER_TIMER, 0o644)
    _write(bundle / "usr/local/bin/tunnel-clients", TUNNEL_CLIENTS_WRAPPER, 0o755)
    _write(bundle / "usr/local/lib/tunnel-clients/tunnel-clients.py", TUNNEL_CLIENTS_PY, 0o644)
    _write(bundle / "etc/nftables.d/tunnel-filter.nft", _nft_table(inv["hub_ssh_allow_cidrs"], inv["hub_ssh_port"], "hub"), 0o644)
    _write_json(bundle / "etc/xray/config.json", _xray_hub_config(inv), 0o600)
    _write(bundle / "etc/rathole/server.toml", _rathole_server_config(inv), 0o600)
    _write_json(bundle / "etc/sing-box/config.json", _sing_box_config(inv), 0o600)


def build_node(inv: dict[str, Any], out: Path, node: dict[str, Any]) -> None:
    bundle = out / "nodes" / node["name"]
    _common_files(bundle)
    _write(bundle / "etc/systemd/system/xray.service", _xray_unit(), 0o644)
    _write(bundle / "etc/systemd/system/rathole-client.service", RATHOLE_CLIENT_UNIT, 0o644)
    _write(
        bundle / "etc/systemd/system/tunnel-address.service",
        TUNNEL_ADDRESS_UNIT.format(vip=node["virtual_ip"]),
        0o644,
    )
    _write(bundle / "etc/nftables.d/tunnel-filter.nft", _nft_table_node(node["ssh_allow_cidrs"], node["ssh_port"]), 0o644)
    _write_json(bundle / "etc/xray/config.json", _xray_node_config(inv, node), 0o600)
    _write(bundle / "etc/rathole/client.toml", _rathole_client_config(node), 0o600)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("inventory", type=Path, help="inventory JSON (schema in OPERATIONS_MANUAL.md)")
    parser.add_argument("out", type=Path, help="empty or non-existent output directory")
    args = parser.parse_args()

    try:
        raw = json.loads(args.inventory.read_text(encoding="utf-8"))
    except OSError as exc:
        print(f"ERROR: cannot read {args.inventory}: {exc}", file=sys.stderr)
        return 1
    except json.JSONDecodeError as exc:
        print(f"ERROR: {args.inventory} is not valid JSON: {exc}", file=sys.stderr)
        return 1

    try:
        inv, warnings = normalize_inventory(raw)
    except InventoryError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    out: Path = args.out
    if out.exists():
        if not out.is_dir():
            print(f"ERROR: output path exists and is not a directory: {out}", file=sys.stderr)
            return 1
        if any(out.iterdir()):
            print(f"ERROR: output directory must be empty: {out}", file=sys.stderr)
            return 1
    out.mkdir(parents=True, exist_ok=True)
    os.chmod(out, 0o700)  # bundles contain secrets; keep the build root private

    try:
        build_hub(inv, out)
        for node in inv["nodes"]:
            build_node(inv, out, node)
    except OSError as exc:
        print(f"ERROR: failed while writing bundles: {exc}", file=sys.stderr)
        return 1

    for warning in warnings:
        print(f"WARNING: {warning}")
    print(f"Rendered hub bundle:  {out / 'hub'}")
    for node in inv["nodes"]:
        print(f"Rendered node bundle: {out / 'nodes' / node['name']}")
    print("")
    print("Allocation plan (deterministic, no secrets):")
    print(
        f"  hub       {inv['hub_public_ip']}:{REALITY_PORT}  ssh tcp/{inv['hub_ssh_port']}"
        f" from {_nft_set(inv['hub_ssh_allow_cidrs'])}"
    )
    print("  control   rathole 127.0.0.1:7000 -> hub Xray only")
    print(f"  status    tunnel API {XRAY_API_LISTEN} -> hub Xray StatsService only")
    for node in inv["nodes"]:
        print(
            f"  {node['name']:<9} vip {node['virtual_ip']:<10} -> rathole 127.0.0.1:{node_rathole_port(node)}"
            f"  ssh tcp/{node['ssh_port']} from {_nft_set(node['ssh_allow_cidrs'])}"
        )
    print("")
    print("Next: follow OPERATIONS_MANUAL.md. Copy bundles as root, fix config ownership,")
    print("validate configs, and NEVER install/apply generated firewall or tuning files.")
    print("Run 'sudo tunnel-clients' on the hub after the tunnel services are up.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
