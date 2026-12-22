import Foundation

/// Minimal node model supporting strictly VLESS + TCP + REALITY + Vision.
public struct VlessRealityNode: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let host: String
    public let port: Int
    public let uuid: String
    public let serverName: String
    public let fingerprint: String
    public let publicKey: String
    public let shortID: String
    public let flow: String

    public var uniqueID: String { "\(host):\(port):\(uuid)" }
    public var id: String { uniqueID }

    public init(
        name: String,
        host: String,
        port: Int,
        uuid: String,
        serverName: String,
        fingerprint: String = "chrome",
        publicKey: String,
        shortID: String = "",
        flow: String = "xtls-rprx-vision"
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.uuid = uuid
        self.serverName = serverName
        self.fingerprint = fingerprint
        self.publicKey = publicKey
        self.shortID = shortID
        self.flow = flow
    }
}

public enum VlessParseError: LocalizedError, Equatable {
    case invalidURL
    case unsupportedScheme(String)
    case missingUUID
    case missingHost
    case invalidPort
    case unsupportedTransport(String)
    case unsupportedSecurity(String)
    case unsupportedFlow(String)
    case missingSNI
    case missingPublicKey

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "无效的 vless:// 链接格式"
        case .unsupportedScheme(let s): return "不支持的协议头: \(s)（仅支持 vless）"
        case .missingUUID: return "缺少 UUID"
        case .missingHost: return "缺少服务器地址"
        case .invalidPort: return "端口无效（需为 1-65535）"
        case .unsupportedTransport(let t): return "仅支持 TCP 传输（当前: \(t)）"
        case .unsupportedSecurity(let s): return "仅支持 REALITY 安全层（当前: \(s)）"
        case .unsupportedFlow(let f): return "仅支持 xtls-rprx-vision 流控（当前: \(f)）"
        case .missingSNI: return "REALITY 缺少 sni 参数"
        case .missingPublicKey: return "REALITY 缺少 pbk (public_key) 参数"
        }
    }
}

public enum VlessLinkParser {
    /// Parses a share link such as:
    /// vless://<uuid>@<host>:<port>?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.example.com&fp=chrome&pbk=<pub>&sid=<sid>&type=tcp#<name>
    public static func parse(_ raw: String) throws -> VlessRealityNode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else {
            throw VlessParseError.invalidURL
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "vless" else {
            throw VlessParseError.unsupportedScheme(components.scheme ?? "")
        }
        guard let uuid = components.user, !uuid.isEmpty else {
            throw VlessParseError.missingUUID
        }
        guard let host = components.host, !host.isEmpty else {
            throw VlessParseError.missingHost
        }
        let port = components.port ?? 443
        guard (1...65535).contains(port) else {
            throw VlessParseError.invalidPort
        }

        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            params[item.name.lowercased()] = item.value ?? ""
        }

        let transport = (params["type"]?.isEmpty == false ? params["type"]! : "tcp").lowercased()
        guard transport == "tcp" else {
            throw VlessParseError.unsupportedTransport(transport)
        }

        let security = (params["security"] ?? "").lowercased()
        guard security == "reality" else {
            throw VlessParseError.unsupportedSecurity(security)
        }

        let flow = params["flow"] ?? "xtls-rprx-vision"
        guard flow == "xtls-rprx-vision" else {
            throw VlessParseError.unsupportedFlow(flow)
        }

        guard let sni = params["sni"], !sni.isEmpty else {
            throw VlessParseError.missingSNI
        }
        guard let pbk = params["pbk"], !pbk.isEmpty else {
            throw VlessParseError.missingPublicKey
        }

        let fp = (params["fp"]?.isEmpty == false ? params["fp"]! : "chrome")
        let sid = params["sid"] ?? ""
        let name = (components.fragment?.isEmpty == false ? components.fragment! : "\(host):\(port)")

        return VlessRealityNode(
            name: name,
            host: host,
            port: port,
            uuid: uuid,
            serverName: sni,
            fingerprint: fp,
            publicKey: pbk,
            shortID: sid,
            flow: flow
        )
    }
}
