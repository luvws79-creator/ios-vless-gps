import Foundation
import NetworkExtension

/// Manages saved VLESS+TCP+REALITY+Vision nodes, generates sing-box JSON,
/// and controls the unified `NEPacketTunnelProvider` (loopback + proxy).
@MainActor
final class ProxyManager: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case disconnecting
        case error(String)

        var title: String {
            switch self {
            case .disconnected: return "未连接"
            case .connecting: return "连接中…"
            case .connected: return "已连接"
            case .disconnecting: return "断开中…"
            case .error: return "连接异常"
            }
        }

        var isActive: Bool {
            switch self {
            case .connecting, .connected: return true
            default: return false
            }
        }
    }

    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published var nodes: [VlessRealityNode] = []
    @Published var selectedNodeID: String?
    @Published var lastGeneratedConfig: String = ""
    @Published var lastError: String?
    @Published var reloadStatusText: String?
    @Published var tunnelReloadCount: Int = 0
    @Published var extensionAvailableMemoryMB: Double?
    @Published var extensionLocationStatus: TunnelLocationStatus?

    // Editable tunnel / DNS settings persisted in UserDefaults.
    @Published var tunMTU: Int = 1400 { didSet { saveSettings(); refreshPreviewIfReady() } }
    @Published var tunStack: String = "gvisor" { didSet { saveSettings(); refreshPreviewIfReady() } }
    @Published var remoteDNSServer: String = "1.1.1.1" { didSet { saveSettings(); refreshPreviewIfReady() } }
    @Published var directDNSServer: String = "223.5.5.5" { didSet { saveSettings(); refreshPreviewIfReady() } }

    // Shadowrocket-style routing mode & custom rules.
    @Published var routingMode: RoutingMode = .rule { didSet { saveSettings(); refreshPreviewIfReady() } }
    @Published var ruleDefaultToProxy: Bool = true { didSet { saveSettings(); refreshPreviewIfReady() } }
    @Published var customRules: [RoutingRule] = [] { didSet { saveRules(); refreshPreviewIfReady() } }

    // Keep VPN alive via iOS On Demand (NEOnDemandRuleConnect) to reduce real-GPS fallback after offline drops.
    @Published var keepAliveOnDemand: Bool = true { didSet { saveSettings(); Task { await syncOnDemandSetting() } } }

    // Node latency testing (TCP / ICMP / Connect).
    @Published var nodeLatencies: [String: LatencyResult] = [:]
    @Published var latencyTestMethod: LatencyTestMethod = .tcp { didSet { saveSettings() } }

    private var tunnelManager: NETunnelProviderManager?
    private var reloadDebounceTask: Task<Void, Never>?
    nonisolated(unsafe) private var statusObserver: NSObjectProtocol?

    private let nodesKey = "saved_vless_nodes_v1"
    private let selectedKey = "selected_vless_node_v1"
    private let settingsKey = "singbox_options_v1"
    private let rulesKey = "routing_rules_v1"
    private var isBootstrapping = true

    init() {
        loadPersistedData()
        isBootstrapping = false
        observeVPNStatus()
        Task { await reloadManager() }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    var selectedNode: VlessRealityNode? {
        guard let id = selectedNodeID else { return nodes.first }
        return nodes.first(where: { nodeID($0) == id }) ?? nodes.first
    }

    func nodeID(_ node: VlessRealityNode) -> String {
        "\(node.host):\(node.port):\(node.uuid)"
    }

    func latency(for node: VlessRealityNode) -> LatencyResult {
        nodeLatencies[nodeID(node)] ?? .idle
    }

    func importLink(_ raw: String) throws {
        let node = try VlessLinkParser.parse(raw)
        let id = nodeID(node)
        if let index = nodes.firstIndex(where: { nodeID($0) == id }) {
            nodes[index] = node
        } else {
            nodes.insert(node, at: 0)
        }
        selectedNodeID = id
        saveNodes()
        lastError = nil
        _ = try? regenerateAndSaveConfig(for: node)
        scheduleHotReload()
    }

    func selectNode(_ node: VlessRealityNode) {
        selectedNodeID = nodeID(node)
        saveNodes()
        _ = try? regenerateAndSaveConfig(for: node)
        scheduleHotReload()
    }

    func updateNode(_ original: VlessRealityNode, with updated: VlessRealityNode) {
        let oldID = nodeID(original)
        let newID = nodeID(updated)
        if let index = nodes.firstIndex(where: { nodeID($0) == oldID }) {
            nodes[index] = updated
        }
        if let oldLatency = nodeLatencies.removeValue(forKey: oldID) {
            nodeLatencies[newID] = oldLatency
        }
        if selectedNodeID == oldID {
            selectedNodeID = newID
            _ = try? regenerateAndSaveConfig(for: updated)
            scheduleHotReload()
        }
        saveNodes()
    }

    func deleteNode(_ node: VlessRealityNode) {
        let id = nodeID(node)
        nodes.removeAll { nodeID($0) == id }
        nodeLatencies.removeValue(forKey: id)
        if selectedNodeID == id {
            selectedNodeID = nodes.first.map(nodeID)
        }
        saveNodes()
    }

    func deleteNodes(at offsets: IndexSet) {
        let removedIDs = offsets.map { nodeID(nodes[$0]) }
        for index in offsets.sorted(by: >) {
            nodes.remove(at: index)
        }
        for id in removedIDs {
            nodeLatencies.removeValue(forKey: id)
        }
        if let current = selectedNodeID, removedIDs.contains(current) {
            selectedNodeID = nodes.first.map(nodeID)
        }
        saveNodes()
    }

    func exportVlessLink(for node: VlessRealityNode) -> String {
        var components = URLComponents()
        components.scheme = "vless"
        components.user = node.uuid
        components.host = node.host
        components.port = node.port
        var items: [URLQueryItem] = [
            URLQueryItem(name: "encryption", value: "none"),
            URLQueryItem(name: "flow", value: node.flow),
            URLQueryItem(name: "security", value: "reality"),
            URLQueryItem(name: "sni", value: node.serverName),
            URLQueryItem(name: "fp", value: node.fingerprint),
            URLQueryItem(name: "pbk", value: node.publicKey),
            URLQueryItem(name: "type", value: "tcp")
        ]
        if !node.shortID.isEmpty {
            items.append(URLQueryItem(name: "sid", value: node.shortID))
        }
        components.queryItems = items
        components.fragment = node.name
        return components.string ?? ""
    }

    @discardableResult
    func runLatencyTest(for node: VlessRealityNode, method: LatencyTestMethod? = nil) async -> LatencyResult {
        let activeMethod = method ?? latencyTestMethod
        let id = nodeID(node)
        nodeLatencies[id] = .testing

        let isActiveAndConnected = (connectionState == .connected && selectedNode.map(nodeID) == id)
        let result = await NodeLatencyTester.test(
            node: node,
            method: activeMethod,
            isActiveAndConnected: isActiveAndConnected
        )
        nodeLatencies[id] = result
        return result
    }

    func testAllNodes(method: LatencyTestMethod? = nil) async {
        let snapshot = nodes
        let activeMethod = method ?? latencyTestMethod
        await withTaskGroup(of: Void.self) { group in
            for node in snapshot {
                group.addTask { @MainActor in
                    _ = await self.runLatencyTest(for: node, method: activeMethod)
                }
            }
        }
    }

    func addRule(_ rule: RoutingRule) {
        customRules.insert(rule, at: 0)
    }

    func deleteRules(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) {
            customRules.remove(at: index)
        }
    }

    func moveRules(from source: IndexSet, to destination: Int) {
        customRules.move(fromOffsets: source, toOffset: destination)
    }

    func loadStarterRules() {
        var existing = Set(customRules.map { "\($0.matchType.rawValue):\($0.value.lowercased())" })
        var added: [RoutingRule] = []
        for preset in RoutingRule.starterPresets {
            let key = "\(preset.matchType.rawValue):\(preset.value.lowercased())"
            if !existing.contains(key) {
                existing.insert(key)
                added.append(preset)
            }
        }
        customRules.append(contentsOf: added)
    }

    func clearRules() {
        customRules.removeAll()
    }

    func regenerateAndSaveConfig(for node: VlessRealityNode) throws -> String {
        let opts = currentOptions()
        let json = try SingBoxConfigBuilder.buildJSON(for: node, options: opts)
        lastGeneratedConfig = json
        try SharedConfig.saveSingBoxConfig(json)
        return json
    }

    private func currentOptions() -> SingBoxConfigBuilder.Options {
        var opts = SingBoxConfigBuilder.Options()
        opts.tunMTU = tunMTU
        opts.tunStack = tunStack
        opts.remoteDNSServer = remoteDNSServer
        opts.directDNSServer = directDNSServer
        opts.routingMode = routingMode
        opts.ruleDefaultToProxy = ruleDefaultToProxy
        opts.customRules = customRules
        return opts
    }

    private func refreshPreviewIfReady() {
        guard !isBootstrapping, let node = selectedNode else { return }
        lastGeneratedConfig = (try? SingBoxConfigBuilder.buildJSON(for: node, options: currentOptions())) ?? ""
        try? SharedConfig.saveSingBoxConfig(lastGeneratedConfig)
        scheduleHotReload()
    }

    /// Debounces rapid edits (e.g. toggling multiple rules or stepping MTU) before sending
    /// a single `.reloadFromGroup` IPC message to the running PacketTunnel extension.
    private func scheduleHotReload() {
        guard connectionState == .connected else { return }
        reloadDebounceTask?.cancel()
        reloadDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.hotReloadNow()
        }
    }

    func hotReloadNow() async {
        guard connectionState == .connected, let node = selectedNode else { return }
        reloadStatusText = "正在热重载配置…"
        do {
            _ = try regenerateAndSaveConfig(for: node)
            let response = try await sendTunnelRequest(.reloadFromGroup)
            tunnelReloadCount = response.reloadCount
            if response.ok {
                lastError = nil
                reloadStatusText = response.message ?? "已热重载 #\(response.reloadCount)"
            } else {
                let msg = response.message ?? "热重载失败"
                lastError = msg
                reloadStatusText = "热重载失败：\(msg)"
            }
        } catch {
            lastError = error.localizedDescription
            reloadStatusText = "热重载失败：\(error.localizedDescription)"
        }
    }

    func fetchTunnelStatus() async {
        guard connectionState == .connected else { return }
        if let response = try? await sendTunnelRequest(.status) {
            tunnelReloadCount = response.reloadCount
            if response.reloadCount > 0 {
                reloadStatusText = "已热重载 #\(response.reloadCount)"
            }
        }
    }

    func sendTunnelRequest(_ request: TunnelRequest) async throws -> TunnelResponse {
        guard let session = tunnelManager?.connection as? NETunnelProviderSession else {
            throw NSError(
                domain: "ProxyManager",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "当前隧道会话不可用，无法发送 IPC 指令。"]
            )
        }
        let payload = try request.encode()
        let decoded: TunnelResponse = try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(payload) { data in
                    guard let data else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "ProxyManager",
                                code: 11,
                                userInfo: [NSLocalizedDescriptionKey: "隧道扩展未返回响应。"]
                            )
                        )
                        return
                    }
                    do {
                        let response = try TunnelResponse.decode(from: data)
                        continuation.resume(returning: response)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        if let mem = decoded.availableMemoryMB {
            extensionAvailableMemoryMB = mem
        }
        if let loc = decoded.locationStatus {
            extensionLocationStatus = loc
        }
        return decoded
    }

    func toggleConnection() async {
        if connectionState.isActive {
            disconnect()
        } else {
            await connect()
        }
    }

    func connect() async {
        guard let node = selectedNode else {
            let msg = "请先导入一个 VLESS + TCP + REALITY + Vision 节点。"
            lastError = msg
            connectionState = .error(msg)
            return
        }

        do {
            lastError = nil
            connectionState = .connecting
            _ = try regenerateAndSaveConfig(for: node)

            let manager = try await ensureManager()
            try manager.connection.startVPNTunnel()
        } catch {
            lastError = error.localizedDescription
            connectionState = .error(error.localizedDescription)
        }
    }

    func disconnect() {
        connectionState = .disconnecting
        guard let manager = tunnelManager else { return }
        if manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            Task {
                try? await manager.saveToPreferences()
                manager.connection.stopVPNTunnel()
            }
        } else {
            manager.connection.stopVPNTunnel()
        }
    }

    private func syncOnDemandSetting() async {
        guard !isBootstrapping, let manager = tunnelManager else { return }
        applyOnDemandRules(to: manager, enabled: keepAliveOnDemand && connectionState.isActive)
        try? await manager.saveToPreferences()
    }

    private func applyOnDemandRules(to manager: NETunnelProviderManager, enabled: Bool) {
        if enabled {
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .any
            manager.onDemandRules = [rule]
            manager.isOnDemandEnabled = true
        } else {
            manager.isOnDemandEnabled = false
        }
    }

    private func reloadManager() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            if let existing = managers.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == SharedConfig.tunnelBundleID
            }) ?? managers.first {
                tunnelManager = existing
                syncState(from: existing.connection.status)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func ensureManager() async throws -> NETunnelProviderManager {
        let manager: NETunnelProviderManager
        if let existing = tunnelManager {
            manager = existing
        } else {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == SharedConfig.tunnelBundleID
            }) ?? NETunnelProviderManager()
        }

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = SharedConfig.tunnelBundleID
        proto.serverAddress = SharedConfig.loopbackDeviceIP

        manager.protocolConfiguration = proto
        manager.localizedDescription = "VLESS + GPS 回环隧道"
        manager.isEnabled = true
        applyOnDemandRules(to: manager, enabled: keepAliveOnDemand)

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        tunnelManager = manager
        return manager
    }

    private func observeVPNStatus() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let conn = notification.object as? NEVPNConnection else {
                return
            }
            Task { @MainActor in
                self.syncState(from: conn.status)
            }
        }
    }

    private func syncState(from status: NEVPNStatus) {
        switch status {
        case .connected:
            connectionState = .connected
            Task { await fetchTunnelStatus() }
        case .connecting, .reasserting:
            connectionState = .connecting
        case .disconnecting:
            reloadDebounceTask?.cancel()
            connectionState = .disconnecting
        case .disconnected, .invalid:
            reloadDebounceTask?.cancel()
            reloadStatusText = nil
            tunnelReloadCount = 0
            extensionAvailableMemoryMB = nil
            extensionLocationStatus = nil
            if case .error = connectionState { return }
            connectionState = .disconnected
        @unknown default:
            reloadDebounceTask?.cancel()
            reloadStatusText = nil
            extensionAvailableMemoryMB = nil
            extensionLocationStatus = nil
            connectionState = .disconnected
        }
    }

    private struct SavedOptions: Codable {
        var tunMTU: Int
        var tunStack: String
        var remoteDNSServer: String
        var directDNSServer: String
        var routingMode: RoutingMode?
        var ruleDefaultToProxy: Bool?
        var keepAliveOnDemand: Bool?
        var latencyTestMethod: LatencyTestMethod?
    }

    private func saveNodes() {
        if let data = try? JSONEncoder().encode(nodes) {
            UserDefaults.standard.set(data, forKey: nodesKey)
        }
        UserDefaults.standard.set(selectedNodeID, forKey: selectedKey)
    }

    private func saveSettings() {
        guard !isBootstrapping else { return }
        let saved = SavedOptions(
            tunMTU: tunMTU,
            tunStack: tunStack,
            remoteDNSServer: remoteDNSServer,
            directDNSServer: directDNSServer,
            routingMode: routingMode,
            ruleDefaultToProxy: ruleDefaultToProxy,
            keepAliveOnDemand: keepAliveOnDemand,
            latencyTestMethod: latencyTestMethod
        )
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    private func saveRules() {
        guard !isBootstrapping else { return }
        if let data = try? JSONEncoder().encode(customRules) {
            UserDefaults.standard.set(data, forKey: rulesKey)
        }
    }

    private func loadPersistedData() {
        if let data = UserDefaults.standard.data(forKey: nodesKey),
           let decoded = try? JSONDecoder().decode([VlessRealityNode].self, from: data) {
            nodes = decoded
        }
        selectedNodeID = UserDefaults.standard.string(forKey: selectedKey)

        if let data = UserDefaults.standard.data(forKey: settingsKey),
           let saved = try? JSONDecoder().decode(SavedOptions.self, from: data) {
            tunMTU = saved.tunMTU
            tunStack = saved.tunStack
            remoteDNSServer = saved.remoteDNSServer
            directDNSServer = saved.directDNSServer
            routingMode = saved.routingMode ?? .rule
            ruleDefaultToProxy = saved.ruleDefaultToProxy ?? true
            keepAliveOnDemand = saved.keepAliveOnDemand ?? true
            latencyTestMethod = saved.latencyTestMethod ?? .tcp
        }

        if let data = UserDefaults.standard.data(forKey: rulesKey),
           let decodedRules = try? JSONDecoder().decode([RoutingRule].self, from: data) {
            customRules = decodedRules
        } else {
            customRules = RoutingRule.starterPresets
        }

        if let node = selectedNode {
            lastGeneratedConfig = (try? SingBoxConfigBuilder.buildJSON(for: node, options: currentOptions())) ?? ""
        }
    }
}
