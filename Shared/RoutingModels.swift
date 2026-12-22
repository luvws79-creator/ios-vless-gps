import Foundation

/// Global routing switch matching Shadowrocket-style modes.
public enum RoutingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case rule
    case global
    case direct

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rule: return "规则"
        case .global: return "全局"
        case .direct: return "直连"
        }
    }

    public var subtitle: String {
        switch self {
        case .rule: return "按自定义规则分流，未命中流量走默认策略"
        case .global: return "除局域网与 10.7.0.0/24 回环外全部走代理"
        case .direct: return "仅保留 GPS 回环隧道，公网流量全部直连"
        }
    }
}

public enum RuleMatchType: String, Codable, CaseIterable, Identifiable, Sendable {
    case domainSuffix = "domain_suffix"
    case domain = "domain"
    case domainKeyword = "domain_keyword"
    case ipCIDR = "ip_cidr"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .domainSuffix: return "域名后缀"
        case .domain: return "完整域名"
        case .domainKeyword: return "关键词"
        case .ipCIDR: return "IP CIDR"
        }
    }

    public var placeholder: String {
        switch self {
        case .domainSuffix: return "例如 apple.com 或 cn"
        case .domain: return "例如 api.example.com"
        case .domainKeyword: return "例如 google"
        case .ipCIDR: return "例如 10.0.0.0/8 或 1.2.3.4/32"
        }
    }
}

public enum RuleAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case proxy
    case direct
    case reject

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .proxy: return "代理"
        case .direct: return "直连"
        case .reject: return "拦截"
        }
    }
}

public struct RoutingRule: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var enabled: Bool
    public var matchType: RuleMatchType
    public var value: String
    public var action: RuleAction

    public init(
        id: UUID = UUID(),
        enabled: Bool = true,
        matchType: RuleMatchType,
        value: String,
        action: RuleAction
    ) {
        self.id = id
        self.enabled = enabled
        self.matchType = matchType
        self.value = value
        self.action = action
    }

    /// Lightweight starter rules that avoid bundling multi-MB rule-sets inside the 50 MB PacketTunnel.
    public static let starterPresets: [RoutingRule] = [
        RoutingRule(matchType: .domainSuffix, value: "cn", action: .direct),
        RoutingRule(matchType: .domainSuffix, value: "qq.com", action: .direct),
        RoutingRule(matchType: .domainSuffix, value: "weixin.com", action: .direct),
        RoutingRule(matchType: .domainSuffix, value: "taobao.com", action: .direct),
        RoutingRule(matchType: .domainSuffix, value: "apple.com", action: .direct),
        RoutingRule(matchType: .domainSuffix, value: "icloud.com", action: .direct)
    ]
}
