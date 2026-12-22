#!/usr/bin/env python3
"""Parse VLESS + TCP + REALITY + Vision share links and emit minimal sing-box 1.12–1.14 JSON."""

from __future__ import annotations

import json
import sys
from dataclasses import dataclass
from urllib.parse import parse_qs, unquote, urlparse

LOOPBACK_TUNNEL_IP = "10.7.1.1"
LOOPBACK_CIDR = "10.7.0.0/24"


@dataclass(frozen=True)
class VlessRealityNode:
    name: str
    host: str
    port: int
    uuid: str
    server_name: str
    fingerprint: str
    public_key: str
    short_id: str = ""
    flow: str = "xtls-rprx-vision"


def parse_vless_link(raw: str) -> VlessRealityNode:
    url = raw.strip()
    parsed = urlparse(url)

    if parsed.scheme.lower() != "vless":
        raise ValueError(f"Unsupported scheme: {parsed.scheme!r} (only 'vless' is supported)")
    if not parsed.username:
        raise ValueError("Missing UUID")
    if not parsed.hostname:
        raise ValueError("Missing server host")

    port = parsed.port if parsed.port is not None else 443
    if not (1 <= port <= 65535):
        raise ValueError(f"Invalid port: {port}")

    params = {k.lower(): (v[0] if v else "") for k, v in parse_qs(parsed.query, keep_blank_values=True).items()}

    transport = (params.get("type") or "tcp").lower()
    if transport != "tcp":
        raise ValueError(f"Unsupported transport: {transport!r} (only 'tcp' is supported)")

    security = (params.get("security") or "").lower()
    if security != "reality":
        raise ValueError(f"Unsupported security: {security!r} (only 'reality' is supported)")

    flow = params.get("flow") or "xtls-rprx-vision"
    if flow != "xtls-rprx-vision":
        raise ValueError(f"Unsupported flow: {flow!r} (only 'xtls-rprx-vision' is supported)")

    sni = params.get("sni", "")
    if not sni:
        raise ValueError("Missing required REALITY parameter: sni")

    pbk = params.get("pbk", "")
    if not pbk:
        raise ValueError("Missing required REALITY parameter: pbk")

    fp = params.get("fp") or "chrome"
    sid = params.get("sid") or ""
    name = unquote(parsed.fragment) if parsed.fragment else f"{parsed.hostname}:{port}"

    return VlessRealityNode(
        name=name,
        host=parsed.hostname,
        port=port,
        uuid=unquote(parsed.username),
        server_name=sni,
        fingerprint=fp,
        public_key=pbk,
        short_id=sid,
        flow=flow,
    )


def build_singbox_config(
    node: VlessRealityNode,
    *,
    tun_mtu: int = 1400,
    tun_stack: str = "gvisor",
    remote_dns_server: str = "1.1.1.1",
    direct_dns_server: str = "223.5.5.5",
    log_level: str = "warn",
    routing_mode: str = "rule",
    rule_default_to_proxy: bool = True,
    custom_rules: list[dict] | None = None,
) -> dict:
    if routing_mode not in ("rule", "global", "direct"):
        raise ValueError(f"Unsupported routing_mode: {routing_mode!r}")

    reality: dict = {
        "enabled": True,
        "public_key": node.public_key,
    }
    if node.short_id:
        reality["short_id"] = node.short_id

    route_rules: list[dict] = [
        {"action": "sniff"},
        {"protocol": "dns", "action": "hijack-dns"},
        {"ip_cidr": [LOOPBACK_CIDR], "outbound": "direct"},
        {"ip_is_private": True, "outbound": "direct"},
    ]
    dns_rules: list[dict] = []

    if routing_mode == "rule":
        for rule in custom_rules or []:
            if not rule.get("enabled", True):
                continue
            value = str(rule.get("value", "")).strip()
            match_type = str(rule.get("match_type", ""))
            action = str(rule.get("action", ""))
            if not value or match_type not in ("domain_suffix", "domain", "domain_keyword", "ip_cidr"):
                continue

            entry: dict = {match_type: [value]}
            if action == "proxy":
                entry["action"] = "route"
                entry["outbound"] = "proxy"
            elif action == "direct":
                entry["action"] = "route"
                entry["outbound"] = "direct"
            elif action == "reject":
                entry["action"] = "reject"
            else:
                continue
            route_rules.append(entry)

            if match_type != "ip_cidr":
                if action == "proxy":
                    dns_rules.append({match_type: [value], "action": "route", "server": "dns_proxy"})
                elif action == "direct":
                    dns_rules.append({match_type: [value], "action": "route", "server": "dns_direct"})
                elif action == "reject":
                    dns_rules.append({match_type: [value], "action": "predefined", "rcode": "REFUSED"})

        route_final = "proxy" if rule_default_to_proxy else "direct"
        dns_final = "dns_proxy" if rule_default_to_proxy else "dns_direct"
    elif routing_mode == "global":
        route_final = "proxy"
        dns_final = "dns_proxy"
    else:
        route_final = "direct"
        dns_final = "dns_direct"

    dns_block: dict = {
        "servers": [
            {
                "type": "https",
                "tag": "dns_proxy",
                "server": remote_dns_server,
                "detour": "proxy",
            },
            {
                "type": "udp",
                "tag": "dns_direct",
                "server": direct_dns_server,
            },
        ],
        "final": dns_final,
        "strategy": "ipv4_only",
    }
    if dns_rules:
        dns_block["rules"] = dns_rules

    return {
        "log": {
            "level": log_level,
            "timestamp": True,
        },
        "dns": dns_block,
        "inbounds": [
            {
                "type": "tun",
                "tag": "tun-in",
                "address": [f"{LOOPBACK_TUNNEL_IP}/24"],
                "mtu": tun_mtu,
                "auto_route": False,
                "strict_route": False,
                "stack": tun_stack,
            }
        ],
        "outbounds": [
            {
                "type": "vless",
                "tag": "proxy",
                "server": node.host,
                "server_port": node.port,
                "uuid": node.uuid,
                "flow": node.flow,
                "packet_encoding": "xudp",
                "tls": {
                    "enabled": True,
                    "server_name": node.server_name,
                    "utls": {
                        "enabled": True,
                        "fingerprint": node.fingerprint,
                    },
                    "reality": reality,
                },
            },
            {
                "type": "direct",
                "tag": "direct",
            },
        ],
        "route": {
            "rules": route_rules,
            "default_domain_resolver": "dns_direct",
            "final": route_final,
            "auto_detect_interface": True,
        },
    }


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("Usage: python3 tools/vless_to_singbox.py '<vless://...>'", file=sys.stderr)
        return 1
    node = parse_vless_link(argv[1])
    config = build_singbox_config(node)
    print(json.dumps(config, indent=2, ensure_ascii=False, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
