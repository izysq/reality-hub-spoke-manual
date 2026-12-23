#!/usr/bin/env python3
"""Create a complete, validated inventory with freshly generated secrets.

Usage example:
    python3 init_inventory.py \\
      --hub-ip 203.0.113.10 \\
      --server-name www.example.com \\
      --hub-ssh-cidr 198.51.100.0/24 \\
      --node-ssh-cidr 198.51.100.0/24 \\
      --node node-a --node node-b \\
      --out inventory.json

The X25519 implementation is pure Python (RFC 7748), so this script has no
third-party dependencies. Every invocation generates new keys, UUIDs, tokens
and SOCKS credentials. The output file is written with mode 0600 and is
validated by render.py before it is saved.
"""
from __future__ import annotations

import argparse
import base64
import ipaddress
import json
import os
import secrets
import sys
import uuid
from pathlib import Path

from render import InventoryError, node_rathole_port, normalize_inventory

P = 2**255 - 19
A24 = 121665
BASE_POINT = bytes([9]) + bytes(31)


def _cswap(swap: int, x2: int, x3: int) -> tuple[int, int]:
    dummy = (-swap) & (x2 ^ x3)
    return x2 ^ dummy, x3 ^ dummy


def x25519(scalar: bytes, u_coordinate: bytes) -> bytes:
    """RFC 7748 X25519 scalar multiplication, little-endian inputs/outputs."""
    if len(scalar) != 32 or len(u_coordinate) != 32:
        raise ValueError("X25519 inputs must be 32 bytes")
    k = bytearray(scalar)
    k[0] &= 248
    k[31] &= 127
    k[31] |= 64
    k_int = int.from_bytes(k, "little")
    u = int.from_bytes(u_coordinate, "little") & ((1 << 255) - 1)
    x_1 = u
    x_2, z_2 = 1, 0
    x_3, z_3 = u, 1
    swap = 0
    for t in range(254, -1, -1):
        k_t = (k_int >> t) & 1
        swap ^= k_t
        x_2, x_3 = _cswap(swap, x_2, x_3)
        z_2, z_3 = _cswap(swap, z_2, z_3)
        swap = k_t
        a = (x_2 + z_2) % P
        aa = (a * a) % P
        b = (x_2 - z_2) % P
        bb = (b * b) % P
        e = (aa - bb) % P
        c = (x_3 + z_3) % P
        d = (x_3 - z_3) % P
        da = (d * a) % P
        cb = (c * b) % P
        x_3 = pow(da + cb, 2, P)
        z_3 = (x_1 * pow(da - cb, 2, P)) % P
        x_2 = (aa * bb) % P
        z_2 = (e * (aa + A24 * e)) % P
    x_2, x_3 = _cswap(swap, x_2, x_3)
    z_2, z_3 = _cswap(swap, z_2, z_3)
    return ((x_2 * pow(z_2, P - 2, P)) % P).to_bytes(32, "little")


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def x25519_keypair() -> tuple[str, str]:
    """Return (private_key, public_key) in Xray's unpadded base64url encoding."""
    raw = bytearray(os.urandom(32))
    raw[0] &= 248
    raw[31] &= 127
    raw[31] |= 64
    private_bytes = bytes(raw)
    public_bytes = x25519(private_bytes, BASE_POINT)
    return _b64url(private_bytes), _b64url(public_bytes)


def _cidr(value: str) -> str:
    return str(ipaddress.IPv4Network(value, strict=False))


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--hub-ip", required=True, help="public IPv4 address of the hub")
    parser.add_argument("--server-name", required=True, help="REALITY target hostname / SNI")
    parser.add_argument("--target", help="REALITY target host:port (default: <server-name>:443)")
    parser.add_argument("--spider-x", default="/", help="REALITY spiderX path (default: /)")
    parser.add_argument(
        "--hub-ssh-cidr",
        action="append",
        required=True,
        help="IPv4 CIDR allowed to reach hub admin SSH (repeatable)",
    )
    parser.add_argument(
        "--node-ssh-cidr",
        action="append",
        required=True,
        help="IPv4 CIDR allowed to reach node admin SSH (repeatable, applied to all nodes)",
    )
    parser.add_argument("--hub-ssh-port", type=int, default=22)
    parser.add_argument("--node-ssh-port", type=int, default=22)
    parser.add_argument(
        "--node",
        action="append",
        required=True,
        help="node name, repeatable; virtual IPs are assigned as 10.88.0.2, .3, ... in this order",
    )
    parser.add_argument("--out", required=True, type=Path, help="inventory output JSON path")
    parser.add_argument("--force", action="store_true", help="overwrite an existing output file")
    args = parser.parse_args()

    if args.out.exists() and not args.force:
        print(f"ERROR: {args.out} exists; choose another path or pass --force", file=sys.stderr)
        return 1
    if len(args.node) > 253:
        print("ERROR: at most 253 nodes are supported", file=sys.stderr)
        return 1

    private_key, public_key = x25519_keypair()
    reality = {
        "server_name": args.server_name,
        "private_key": private_key,
        "public_key": public_key,
        "short_id": secrets.token_hex(8),
        "spider_x": args.spider_x,
    }
    if args.target:
        reality["target"] = args.target

    nodes = []
    for index, name in enumerate(args.node):
        nodes.append(
            {
                "name": name,
                "virtual_ip": f"10.88.0.{index + 2}",
                "uuid": str(uuid.uuid4()),
                "rathole_token": secrets.token_hex(32),
                # Keep the username pure ASCII without '=' padding.
                "socks_username": "node-" + name,
                "socks_password": secrets.token_hex(24),
                "ssh_port": args.node_ssh_port,
                "ssh_allow_cidrs": [_cidr(c) for c in args.node_ssh_cidr],
            }
        )

    inventory = {
        "hub_public_ip": args.hub_ip,
        "hub_ssh_port": args.hub_ssh_port,
        "hub_ssh_allow_cidrs": [_cidr(c) for c in args.hub_ssh_cidr],
        "reality": reality,
        "nodes": nodes,
    }

    try:
        normalized, warnings = normalize_inventory(inventory)
    except InventoryError as exc:
        print(f"ERROR: generated inventory failed validation: {exc}", file=sys.stderr)
        return 1

    try:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(normalized, indent=2) + "\n", encoding="utf-8")
        os.chmod(args.out, 0o600)
    except OSError as exc:
        print(f"ERROR: cannot write {args.out}: {exc}", file=sys.stderr)
        return 1

    for warning in warnings:
        print(f"WARNING: {warning}")
    print(f"Wrote {args.out} (mode 0600, contains secrets).")
    for node in normalized["nodes"]:
        print(f"  {node['name']}: virtual_ip={node['virtual_ip']} rathole_port={node_rathole_port(node)}")
    print("Next: python3 render.py <inventory.json> <empty-build-dir>")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
