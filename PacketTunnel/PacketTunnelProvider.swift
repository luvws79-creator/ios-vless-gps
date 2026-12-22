import Foundation
import Network
import NetworkExtension

// Uncomment once Libbox.xcframework is built and linked into the PacketTunnel target:
// import Libbox

/// Unified NEPacketTunnelProvider combining:
/// 1. Local loopback reflection for 10.7.0.1 (so the Main App's idevice FFI can reach RemotePairing/Lockdown)
/// 2. Minimal sing-box (Libbox) tunnel for VLESS + TCP + REALITY + Vision
///
/// IMPORTANT:
/// - Keep Go memory usage under iOS Network Extension's ~50 MB Jetsam limit:
///   set `GOMEMLIMIT=22MiB` (reserving headroom for TunnelLocationKeeper) and keep sing-box rule-sets minimal or empty.
/// - Verify with your pinned `sing-box` version's `Libbox.xcframework` API when uncommenting
///   the Libbox integration hooks below.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let loopbackQueue = DispatchQueue(label: "com.example.vlessgps.loopback", qos: .userInitiated)
    private let reloadQueue = DispatchQueue(label: "com.example.vlessgps.reload", qos: .userInitiated)
    private let pathMonitor = NWPathMonitor()
    private let locationKeeper = TunnelLocationKeeper()
    private var isRunning = false
    private var hasInternetPath = false
    private var reloadCount = 0
    private var lastReloadTimestamp: TimeInterval?

    // TODO: Replace with concrete Libbox types from your pinned sing-box build:
    // private var commandServer: LibboxCommandServer?
    // private var boxService: LibboxBoxService?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // Approach A budget: reserve headroom inside iOS's ~50 MB Jetsam ceiling for the minimal idevice DVT keeper.
        setenv("GOMEMLIMIT", "22MiB", 1)

        do {
            let configJSON = try SharedConfig.loadSingBoxConfig()
            let settings = makeNetworkSettings()

            setTunnelNetworkSettings(settings) { [weak self] error in
                if let error {
                    completionHandler(error)
                    return
                }
                guard let self else {
                    completionHandler(nil)
                    return
                }

                self.reloadQueue.async {
                    self.isRunning = true
                    self.startPathMonitor()

                    do {
                        try self.startLibbox(configJSON: configJSON)
                        self.lastReloadTimestamp = Date().timeIntervalSince1970
                    } catch {
                        self.isRunning = false
                        self.pathMonitor.cancel()
                        completionHandler(error)
                        return
                    }

                    // Start loopback packet loop ONLY for 10.7.0.0/24 traffic if you split at packetFlow level.
                    // NOTE: You must NOT have two competing readers on `packetFlow.readPackets` simultaneously.
                    // Pick ONE architecture when wiring Libbox:
                    //   Option 1 (Recommended): Patch/wrap the TUN fd handoff in a small Go helper inside libbox
                    //     that inspects IPv4 dst == 10.7.0.1 and reflects directly on the utun fd, passing all other
                    //     packets into sing-box's TUN stack.
                    //   Option 2: Read packets from `packetFlow.readPackets` here, pass loopback packets through
                    //     `LoopbackReflector.reflectIfLoopback(packet:)`, and feed remaining packets to a virtual fd/pipe.
                    self.startLoopbackPumpIfStandalone()

                    // Approach A: automatically resume last active simulated GPS coordinate even if Main App is closed.
                    self.locationKeeper.resumeIfNeeded()

                    completionHandler(nil)
                }
            }
        } catch {
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        reloadQueue.async {
            self.isRunning = false
            self.pathMonitor.cancel()
            self.locationKeeper.shutdown()
            self.stopLibbox()
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Keep the tunnel configured across device sleep instead of tearing it down.
        completionHandler()
    }

    override func wake() {
        // When waking back up or regaining network, probe/refresh outbound interfaces inside Libbox if needed.
        locationKeeper.onNetworkRecovered()
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = (path.status == .satisfied)
            self.reloadQueue.async {
                let changed = (satisfied != self.hasInternetPath)
                self.hasInternetPath = satisfied
                // Never stop the tunnel when internet drops: keep 10.7.0.1 loopback alive!
                // When internet returns after being offline, notify Libbox and keep DVT location alive.
                if changed && satisfied && self.isRunning {
                    // TODO: Optionally call Libbox's interface-reset / network-change API here.
                    self.locationKeeper.onNetworkRecovered()
                }
            }
        }
        pathMonitor.start(queue: reloadQueue)
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        reloadQueue.async { [weak self] in
            guard let self else {
                completionHandler?(nil)
                return
            }

            let response: TunnelResponse
            let memMB = TunnelLocationKeeper.availableMemoryMB()
            do {
                let request = try TunnelRequest.decode(from: messageData)
                switch request {
                case .status:
                    response = TunnelResponse(
                        ok: true,
                        running: self.isRunning,
                        reloadCount: self.reloadCount,
                        lastReloadTimestamp: self.lastReloadTimestamp,
                        availableMemoryMB: memMB,
                        locationStatus: self.locationKeeper.status()
                    )

                case .reloadFromGroup:
                    guard self.isRunning else {
                        response = TunnelResponse(
                            ok: false,
                            running: false,
                            reloadCount: self.reloadCount,
                            lastReloadTimestamp: self.lastReloadTimestamp,
                            availableMemoryMB: memMB,
                            locationStatus: self.locationKeeper.status(),
                            message: "隧道未处于运行状态"
                        )
                        break
                    }
                    let newConfigJSON = try SharedConfig.loadSingBoxConfig()
                    try self.reloadLibbox(configJSON: newConfigJSON)
                    self.reloadCount += 1
                    self.lastReloadTimestamp = Date().timeIntervalSince1970
                    response = TunnelResponse(
                        ok: true,
                        running: true,
                        reloadCount: self.reloadCount,
                        lastReloadTimestamp: self.lastReloadTimestamp,
                        availableMemoryMB: TunnelLocationKeeper.availableMemoryMB(),
                        locationStatus: self.locationKeeper.status(),
                        message: "已热重载配置 #\(self.reloadCount)（回环与定位保持连接）"
                    )

                case .setLocation(let coord):
                    let locStatus = self.locationKeeper.setLocation(coord)
                    response = TunnelResponse(
                        ok: locStatus.active,
                        running: self.isRunning,
                        reloadCount: self.reloadCount,
                        lastReloadTimestamp: self.lastReloadTimestamp,
                        availableMemoryMB: TunnelLocationKeeper.availableMemoryMB(),
                        locationStatus: locStatus,
                        message: locStatus.message
                    )

                case .startRoute(let points, let intervalSeconds):
                    let locStatus = self.locationKeeper.startRoute(points: points, intervalSeconds: intervalSeconds)
                    response = TunnelResponse(
                        ok: locStatus.active,
                        running: self.isRunning,
                        reloadCount: self.reloadCount,
                        lastReloadTimestamp: self.lastReloadTimestamp,
                        availableMemoryMB: TunnelLocationKeeper.availableMemoryMB(),
                        locationStatus: locStatus,
                        message: locStatus.message
                    )

                case .stopLocation:
                    let locStatus = self.locationKeeper.stopLocation()
                    response = TunnelResponse(
                        ok: true,
                        running: self.isRunning,
                        reloadCount: self.reloadCount,
                        lastReloadTimestamp: self.lastReloadTimestamp,
                        availableMemoryMB: TunnelLocationKeeper.availableMemoryMB(),
                        locationStatus: locStatus,
                        message: locStatus.message
                    )
                }
            } catch {
                response = TunnelResponse(
                    ok: false,
                    running: self.isRunning,
                    reloadCount: self.reloadCount,
                    lastReloadTimestamp: self.lastReloadTimestamp,
                    availableMemoryMB: memMB,
                    locationStatus: self.locationKeeper.status(),
                    message: error.localizedDescription
                )
            }

            completionHandler?(try? response.encode())
        }
    }

    private func makeNetworkSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: SharedConfig.loopbackDeviceIP)
        settings.mtu = NSNumber(value: 1400)

        let ipv4 = NEIPv4Settings(
            addresses: [SharedConfig.loopbackTunnelIP],
            subnetMasks: [SharedConfig.loopbackSubnetMask]
        )
        // Route all IPv4 traffic (including 10.7.0.0/24) through this single PacketTunnel.
        ipv4.includedRoutes = [NEIPv4Route.default()]

        // Exclude private LAN subnets to avoid breaking local AirPlay / Wi-Fi devices.
        // Do NOT exclude 10.7.0.0/24 because loopback packets must enter the tunnel to be reflected.
        ipv4.excludedRoutes = [
            NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
            NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0")
        ]
        settings.ipv4Settings = ipv4

        let dns = NEDNSSettings(servers: ["1.1.1.1"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        return settings
    }

    private func startLibbox(configJSON: String) throws {
        // TODO: Wire up Libbox.xcframework according to the exact sing-box tag you build:
        // Example pattern in sing-box-for-apple:
        //   let service = try LibboxNewService(configJSON, platformInterface)
        //   try service.start()
        //   self.boxService = service
        //
        // In your PlatformInterface implementation:
        // - `openTun(options:)` returns the utun file descriptor from `packetFlow`
        //   (or your Go-side split wrapper that reflects 10.7.0.1 first).
        // - `autoDetectInterfaceControl(fd:)` protects outbound sockets from routing loops.
        _ = configJSON
    }

    private func reloadLibbox(configJSON: String) throws {
        // Hot-reloads only the sing-box service instance while keeping NEPacketTunnelNetworkSettings
        // and the 10.7.0.1 loopback path alive so active idevice DVT GPS sessions stay intact.
        //
        // TODO: Replace with your pinned Libbox reload sequence:
        //   Option A: If your Libbox exposes `commandServer.serviceReload()`, call it after saving config.
        //   Option B: Validate new config first (`LibboxCheckConfig(configJSON)`), then:
        //     stopLibbox()
        //     try startLibbox(configJSON: configJSON)
        //   Always validate before stopping the running service so bad configs do not break connectivity.
        _ = configJSON
    }

    private func stopLibbox() {
        // TODO:
        // try? boxService?.close()
        // boxService = nil
    }

    private func startLoopbackPumpIfStandalone() {
        // Active only in standalone loopback-test mode (Step 1 MVP before attaching Libbox to packetFlow).
        // Once Libbox owns the utun fd, move loopback reflection into the fd splitter so there is a single reader.
        guard isRunning else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.isRunning else { return }
            self.loopbackQueue.async {
                var outPackets: [Data] = []
                var outProtocols: [NSNumber] = []

                for (index, packet) in packets.enumerated() {
                    if let reflected = LoopbackReflector.reflectIfLoopback(packet: packet) {
                        outPackets.append(reflected)
                        outProtocols.append(protocols[index])
                    }
                }

                if !outPackets.isEmpty {
                    self.packetFlow.writePackets(outPackets, withProtocols: outProtocols)
                }

                self.startLoopbackPumpIfStandalone()
            }
        }
    }
}
