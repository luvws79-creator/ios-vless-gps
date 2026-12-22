import Darwin
import Foundation
import Network
import VlessCore

public enum LatencyTestMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case tcp
    case icmp
    case connect

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .tcp: return "TCP"
        case .icmp: return "ICMP"
        case .connect: return "Connect"
        }
    }

    public var description: String {
        switch self {
        case .tcp: return "TCP 握手耗时（TCPing）"
        case .icmp: return "ICMP Echo Ping（部分节点可能禁 Ping）"
        case .connect: return "真实 VLESS+REALITY+Vision 连通性（请求 Google 204）"
        }
    }
}

public enum LatencyResult: Equatable, Sendable {
    case idle
    case testing
    case ms(Int)
    case timeout
    case failed(String)

    public var displayText: String {
        switch self {
        case .idle: return "—"
        case .testing: return "…"
        case .ms(let value): return "\(value) ms"
        case .timeout: return "超时"
        case .failed: return "失败"
        }
    }
}

/// Performs node latency checks for TCP, ICMP (non-privileged Darwin datagram socket),
/// and Connect (HTTP 204 via active tunnel, or headless sing-box URLTest via VlessCore).
public enum NodeLatencyTester {
    public static let connectTestURL = "https://www.gstatic.com/generate_204"

    public static func test(
        node: VlessRealityNode,
        method: LatencyTestMethod,
        isActiveAndConnected: Bool,
        timeoutSeconds: TimeInterval = 4.0
    ) async -> LatencyResult {
        switch method {
        case .tcp:
            return await testTCP(host: node.host, port: node.port, timeoutSeconds: timeoutSeconds)
        case .icmp:
            return await Task.detached(priority: .userInitiated) {
                testICMP(host: node.host, timeoutSeconds: timeoutSeconds)
            }.value
        case .connect:
            if isActiveAndConnected {
                return await testHTTP204(timeoutSeconds: timeoutSeconds)
            } else {
                return await Task.detached(priority: .userInitiated) {
                    testViaVlessCore(node: node, timeoutSeconds: timeoutSeconds)
                }.value
            }
        }
    }

    /// TCP handshake latency using Network.framework (no raw socket entitlement required).
    public static func testTCP(host: String, port: Int, timeoutSeconds: TimeInterval = 4.0) async -> LatencyResult {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return .failed("端口无效")
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let connection = NWConnection(to: endpoint, using: .tcp)
        return await measureConnection(connection, timeoutSeconds: timeoutSeconds)
    }

    /// Headless sing-box end-to-end VLESS+TCP+REALITY+Vision URLTest against Google 204.
    private static func testViaVlessCore(node: VlessRealityNode, timeoutSeconds: TimeInterval) -> LatencyResult {
        do {
            let headlessJSON = try SingBoxConfigBuilder.buildHeadlessJSON(for: node)
            let timeoutMs = Int32(max(1000, timeoutSeconds * 1000.0))
            guard let result = VlesscoreTestNodeURL(headlessJSON, connectTestURL, timeoutMs) else {
                return .failed("核心未返回结果")
            }
            if !result.error.isEmpty || result.delayMs < 0 {
                if result.error.localizedCaseInsensitiveContains("deadline")
                    || result.error.localizedCaseInsensitiveContains("timeout") {
                    return .timeout
                }
                return .failed(result.error.isEmpty ? "测试失败" : result.error)
            }
            return .ms(max(1, Int(result.delayMs)))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// End-to-end HTTP 204 test through the currently connected VPN tunnel.
    private static func testHTTP204(timeoutSeconds: TimeInterval) async -> LatencyResult {
        guard let url = URL(string: "https://www.gstatic.com/generate_204") else {
            return .failed("URL 无效")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.httpMethod = "GET"

        let start = CFAbsoluteTimeGetCurrent()
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let elapsedMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
            if let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode) {
                return .ms(elapsedMs)
            }
            return .failed("响应异常")
        } catch let err as URLError where err.code == .timedOut {
            return .timeout
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Non-privileged IPv4 ICMP Echo Request/Reply using Darwin `SOCK_DGRAM` + `IPPROTO_ICMP`.
    /// Works on iOS without root/raw-socket privileges, though firewalls/CDNs may drop ICMP.
    public static func testICMP(host: String, timeoutSeconds: TimeInterval = 4.0) -> LatencyResult {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_ICMP

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let gaiStatus = getaddrinfo(host, nil, &hints, &resultPtr)
        guard gaiStatus == 0, let addrInfo = resultPtr else {
            return .failed("DNS 解析失败")
        }
        defer { freeaddrinfo(resultPtr) }

        var destAddr = addrInfo.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard sock >= 0 else {
            return .failed("ICMP socket 不可用")
        }
        defer { close(sock) }

        var tv = timeval(
            tv_sec: Int(timeoutSeconds),
            tv_usec: Int32((timeoutSeconds.truncatingRemainder(dividingBy: 1.0)) * 1_000_000)
        )
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let identifier = UInt16.random(in: 1...UInt16.max)
        let sequence: UInt16 = 1

        // 8-byte ICMP Echo Request header + 8-byte payload
        var packet = [UInt8](repeating: 0, count: 16)
        packet[0] = 8 // Type: Echo Request
        packet[1] = 0 // Code
        // bytes 2..3 checksum filled below
        packet[4] = UInt8((identifier >> 8) & 0xFF)
        packet[5] = UInt8(identifier & 0xFF)
        packet[6] = UInt8((sequence >> 8) & 0xFF)
        packet[7] = UInt8(sequence & 0xFF)
        for i in 8..<16 { packet[i] = UInt8(i) }

        let checksum = icmpChecksum(packet)
        packet[2] = UInt8((checksum >> 8) & 0xFF)
        packet[3] = UInt8(checksum & 0xFF)

        let start = CFAbsoluteTimeGetCurrent()
        let sent = packet.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &destAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else {
            return .failed("发送失败")
        }

        var recvBuf = [UInt8](repeating: 0, count: 128)
        let n = recvfrom(sock, &recvBuf, recvBuf.count, 0, nil, nil)
        guard n >= 20 else {
            return .timeout
        }
        let elapsedMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))

        // Darwin SOCK_DGRAM ICMP replies include the 20-byte IPv4 header.
        let ipHeaderLen = Int(recvBuf[0] & 0x0F) * 4
        guard n >= ipHeaderLen + 8 else { return .failed("回包异常") }
        let icmpType = recvBuf[ipHeaderLen]
        guard icmpType == 0 else { return .failed("非 Echo Reply") }

        return .ms(elapsedMs)
    }

    private static func icmpChecksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var idx = 0
        while idx + 1 < bytes.count {
            sum &+= UInt32(bytes[idx]) << 8 | UInt32(bytes[idx + 1])
            idx += 2
        }
        if idx < bytes.count {
            sum &+= UInt32(bytes[idx]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) &+ (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }

    private static func measureConnection(_ connection: NWConnection, timeoutSeconds: TimeInterval) async -> LatencyResult {
        final class CompletionFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryComplete() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }

        let start = CFAbsoluteTimeGetCurrent()
        let queue = DispatchQueue(label: "com.example.vlessgps.latency")
        let flag = CompletionFlag()

        return await withCheckedContinuation { continuation in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                guard flag.tryComplete() else { return }
                connection.cancel()
                continuation.resume(returning: .timeout)
            }
            timer.resume()

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard flag.tryComplete() else { return }
                    timer.cancel()
                    let elapsedMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
                    connection.cancel()
                    continuation.resume(returning: .ms(elapsedMs))
                case .failed(let error):
                    guard flag.tryComplete() else { return }
                    timer.cancel()
                    connection.cancel()
                    continuation.resume(returning: .failed(error.localizedDescription))
                case .cancelled:
                    break
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }
}
