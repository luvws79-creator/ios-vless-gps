import Foundation

/// Builds a minimal, low-memory sing-box JSON config suitable for iOS PacketTunnel (~50MB Jetsam limit).
/// Contains only: TUN inbound, VLESS+TCP+REALITY+Vision outbound, direct outbound, minimal DNS,
/// and bypass rules for private/loopback subnets (10.7.0.0/16 is reflected at the NEPacketTunnelFlow layer).
public enum SingBoxConfigBuilder {
    public struct Options: Sendable {
        public var tunMTU: Int = 1400
        public var tunStack: String = "gvisor" // "system" or "gvisor" (1.15+ defaults to sing-tun stack)
        public var remoteDNSServer: String = "1.1.1.1"
        public var directDNSServer: String = "223.5.5.5"
        public var logLevel: String = "warn"
        public var routingMode: RoutingMode = .rule
        public var ruleDefaultToProxy: Bool = true
        public var customRules: [RoutingRule] = []

        public init() {}
    }

    public static func buildJSON(for node: VlessRealityNode, options: Options = Options()) throws -> String {
        var realityDict: [String: Any] = [
            "enabled": true,
            "public_key": node.publicKey
        ]
        if !node.shortID.isEmpty {
            realityDict["short_id"] = node.shortID
        }

        // Always keep sniff, DNS hijack, loopback (10.7.0.0/24), and private LAN bypass highest priority.
        var routeRules: [[String: Any]] = [
            ["action": "sniff"],
            ["protocol": "dns", "action": "hijack-dns"],
            ["ip_cidr": [SharedConfig.loopbackCIDR], "outbound": "direct"],
            ["ip_is_private": true, "outbound": "direct"]
        ]

        var dnsRules: [[String: Any]] = []
        let routeFinal: String
        let dnsFinal: String

        switch options.routingMode {
        case .rule:
            for rule in options.customRules where rule.enabled {
                let value = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { continue }

                var entry: [String: Any] = [rule.matchType.rawValue: [value]]
                switch rule.action {
                case .proxy:
                    entry["action"] = "route"
                    entry["outbound"] = "proxy"
                case .direct:
                    entry["action"] = "route"
                    entry["outbound"] = "direct"
                case .reject:
                    // sing-box 1.13+ removed the legacy `block` outbound in favor of `action: reject`.
                    entry["action"] = "reject"
                }
                routeRules.append(entry)

                // Mirror domain-based rules in DNS to reduce remote DNS latency and leaks.
                if rule.matchType != .ipCIDR {
                    switch rule.action {
                    case .proxy:
                        dnsRules.append([
                            rule.matchType.rawValue: [value],
                            "action": "route",
                            "server": "dns_proxy"
                        ])
                    case .direct:
                        dnsRules.append([
                            rule.matchType.rawValue: [value],
                            "action": "route",
                            "server": "dns_direct"
                        ])
                    case .reject:
                        dnsRules.append([
                            rule.matchType.rawValue: [value],
                            "action": "predefined",
                            "rcode": "REFUSED"
                        ])
                    }
                }
            }
            routeFinal = options.ruleDefaultToProxy ? "proxy" : "direct"
            dnsFinal = options.ruleDefaultToProxy ? "dns_proxy" : "dns_direct"

        case .global:
            routeFinal = "proxy"
            dnsFinal = "dns_proxy"

        case .direct:
            routeFinal = "direct"
            dnsFinal = "dns_direct"
        }

        var dnsDict: [String: Any] = [
            "servers": [
                [
                    "type": "https",
                    "tag": "dns_proxy",
                    "server": options.remoteDNSServer,
                    "detour": "proxy"
                ],
                [
                    "type": "udp",
                    "tag": "dns_direct",
                    "server": options.directDNSServer
                ]
            ],
            "final": dnsFinal,
            "strategy": "ipv4_only"
        ]
        if !dnsRules.isEmpty {
            dnsDict["rules"] = dnsRules
        }

        // Uses sing-box 1.12–1.14 typed DNS server schema (legacy `address` removed in 1.14).
        let config: [String: Any] = [
            "log": [
                "level": options.logLevel,
                "timestamp": true
            ],
            "dns": dnsDict,
            "inbounds": [
                [
                    "type": "tun",
                    "tag": "tun-in",
                    "address": ["\(SharedConfig.loopbackTunnelIP)/24"],
                    "mtu": options.tunMTU,
                    "auto_route": false, // Routing is explicitly managed by NEPacketTunnelNetworkSettings
                    "strict_route": false,
                    "stack": options.tunStack
                ]
            ],
            "outbounds": [
                [
                    "type": "vless",
                    "tag": "proxy",
                    "server": node.host,
                    "server_port": node.port,
                    "uuid": node.uuid,
                    "flow": node.flow,
                    "packet_encoding": "xudp",
                    "tls": [
                        "enabled": true,
                        "server_name": node.serverName,
                        "utls": [
                            "enabled": true,
                            "fingerprint": node.fingerprint
                        ],
                        "reality": realityDict
                    ]
                ],
                [
                    "type": "direct",
                    "tag": "direct"
                ]
            ],
            "route": [
                "rules": routeRules,
                "default_domain_resolver": "dns_direct",
                "final": routeFinal,
                "auto_detect_interface": true
            ]
        ]

        let data = try JSONSerialization.data(
            withJSONObject: config,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        guard let json = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "SingBoxConfigBuilder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "JSON 编码失败"]
            )
        }
        return json
    }

    /// Builds a minimal headless config (no TUN inbound) for true end-to-end VLESS+REALITY+Vision
    /// latency testing via `VlesscoreTestNodeURL` even when the VPN tunnel is disconnected.
    public static func buildHeadlessJSON(
        for node: VlessRealityNode,
        directDNSServer: String = "223.5.5.5"
    ) throws -> String {
        var realityDict: [String: Any] = [
            "enabled": true,
            "public_key": node.publicKey
        ]
        if !node.shortID.isEmpty {
            realityDict["short_id"] = node.shortID
        }

        let config: [String: Any] = [
            "log": [
                "level": "error",
                "timestamp": false
            ],
            "dns": [
                "servers": [
                    [
                        "type": "udp",
                        "tag": "dns_direct",
                        "server": directDNSServer
                    ]
                ],
                "final": "dns_direct",
                "strategy": "ipv4_only"
            ],
            "outbounds": [
                [
                    "type": "vless",
                    "tag": "proxy",
                    "server": node.host,
                    "server_port": node.port,
                    "uuid": node.uuid,
                    "flow": node.flow,
                    "packet_encoding": "xudp",
                    "tls": [
                        "enabled": true,
                        "server_name": node.serverName,
                        "utls": [
                            "enabled": true,
                            "fingerprint": node.fingerprint
                        ],
                        "reality": realityDict
                    ]
                ],
                [
                    "type": "direct",
                    "tag": "direct"
                ]
            ],
            "route": [
                "default_domain_resolver": "dns_direct",
                "final": "proxy"
            ]
        ]

        let data = try JSONSerialization.data(
            withJSONObject: config,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        guard let json = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "SingBoxConfigBuilder",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "无头测试 JSON 编码失败"]
            )
        }
        return json
    }
}
