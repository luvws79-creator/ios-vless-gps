import Foundation
import Network
import NetworkExtension
import VlessCore

/// Unified NEPacketTunnelProvider combining:
/// 1. Local loopback reflection for 10.7.0.1 <-> 10.7.1.1 inside `go-core`'s single `utun` reader
/// 2. Minimal sing-box (`VlessCore.xcframework`) tunnel strictly for VLESS + TCP + REALITY + Vision
/// 3. Resident minimal `idevice-ffi` DVT location keeper (Approach A)
///
/// Memory budget (iOS Network Extension ~50 MB Jetsam ceiling):
/// - `GOMEMLIMIT=22MiB` + `debug.SetGCPercent(50)` via `VlesscoreSetMemoryLimit(22)`
/// - Minimal `go-core` registry (only `tun`, `vless`, `direct`, `block`, `udp`/`https`/`local` DNS)
/// - Minimal `idevice-ffi` features (no screenshot/AFC/backup/WDA; DDI download stays in Main App)
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let reloadQueue = DispatchQueue(label: "com.example.vlessgps.reload", qos: .userInitiated)
    private let pathMonitor = NWPathMonitor()
    private let locationKeeper = TunnelLocationKeeper()
    private var isRunning = false
    private var hasInternetPath = false
    private var reloadCount = 0
    private var lastReloadTimestamp: TimeInterval?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // Approach A budget: reserve headroom inside iOS's ~50 MB Jetsam ceiling for the minimal idevice DVT keeper.
        setenv("GOMEMLIMIT", "22MiB", 1)
        VlesscoreSetMemoryLimit(22)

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

                    do {
                        try self.startCore(configJSON: configJSON)
                        self.lastReloadTimestamp = Date().timeIntervalSince1970
                    } catch {
                        self.isRunning = false
                        completionHandler(error)
                        return
                    }

                    // Start path monitor after VlessCore is initialized so interface updates land immediately.
                    self.startPathMonitor()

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
            self.stopCore()
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Keep the tunnel configured across device sleep instead of tearing it down.
        completionHandler()
    }

    override func wake() {
        reloadQueue.async {
            if self.isRunning {
                VlesscoreResetNetwork()
            }
            self.locationKeeper.onNetworkRecovered()
        }
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = (path.status == .satisfied)
            let primaryIf = path.availableInterfaces.first(where: { !$0.name.hasPrefix("utun") })

            self.reloadQueue.async {
                if self.isRunning {
                    if let primaryIf, satisfied {
                        VlesscoreUpdateDefaultInterface(primaryIf.name, Int32(primaryIf.index))
                    } else {
                        VlesscoreUpdateDefaultInterface("", -1)
                    }
                }

                let changed = (satisfied != self.hasInternetPath)
                self.hasInternetPath = satisfied
                // Never stop the tunnel when internet drops: keep 10.7.0.1 loopback alive!
                // When internet returns after being offline, refresh sing-box and keep DVT location alive.
                if changed && satisfied && self.isRunning {
                    VlesscoreResetNetwork()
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
                    try self.reloadCore(configJSON: newConfigJSON)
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

    private func resolveTunnelFD() -> Int32 {
        if let fd = packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, fd >= 0 {
            return fd
        }
        return VlesscoreGetTunnelFileDescriptor()
    }

    private func startCore(configJSON: String) throws {
        let tunFd = resolveTunnelFD()
        guard tunFd >= 0 else {
            throw NSError(
                domain: "PacketTunnelProvider",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法获取 utun 文件描述符"]
            )
        }
        try VlesscoreStart(configJSON, tunFd)
    }

    private func reloadCore(configJSON: String) throws {
        // Validates config first, then swaps sing-box on the same utun fd without resetting
        // NEPacketTunnelNetworkSettings or tearing down 10.7.0.1 loopback / DVT GPS sessions.
        try VlesscoreReload(configJSON)
    }

    private func stopCore() {
        VlesscoreStop()
    }
}
