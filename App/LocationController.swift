import CoreLocation
import Darwin
import Foundation

/// State machine for on-device iOS GPS simulation via the Main App process
/// (kept OUT of the 50 MB PacketTunnel extension!).
///
/// Pipeline:
///   1. User enables Developer Mode & completes iOS 27 self-pairing (writes `pairingFile.plist` into App Group).
///   2. Unified PacketTunnel connects (reflecting 10.7.0.1 while proxying internet traffic via sing-box).
///   3. Main App probes TCP `10.7.0.1:49152` to confirm RemotePairing is reachable.
///   4. Main App uses `jkcoxson/idevice` FFI to open RemotePairing tunnel -> RSD -> mount DDI -> DVT LocationSimulation.
public final class LocationController: ObservableObject {
    public enum State: Equatable {
        case unpaired
        case waitingForTunnel
        case tunnelReady
        case connectingDVT
        case simulating(CLLocationCoordinate2D)
        case failed(String)

        public static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.unpaired, .unpaired),
                 (.waitingForTunnel, .waitingForTunnel),
                 (.tunnelReady, .tunnelReady),
                 (.connectingDVT, .connectingDVT):
                return true
            case let (.simulating(a), .simulating(b)):
                return a.latitude == b.latitude && a.longitude == b.longitude
            case let (.failed(a), .failed(b)):
                return a == b
            default:
                return false
            }
        }
    }

    @Published public private(set) var state: State = .unpaired

    /// Approach A (default): keep DVT heartbeat & route timer inside `PacketTunnelProvider`
    /// so virtual GPS survives Main App suspension or swipe-quit.
    /// Set to `false` to compare against Main App execution if testing memory limits.
    @Published public var keepInTunnelExtension: Bool = true {
        didSet {
            SharedConfig.sharedDefaults.set(keepInTunnelExtension, forKey: keeperModeKey)
        }
    }

    /// Bridged by ContentView to `ProxyManager.sendTunnelRequest(_:)`.
    public var sendIPC: ((TunnelRequest) async throws -> TunnelResponse)?

    private let keeperModeKey = "gps_keep_in_tunnel_v1"

    public var pairingFileExists: Bool {
        guard let url = SharedConfig.pairingFileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public var statusText: String {
        switch state {
        case .unpaired: return "未配对（需在设置中完成 iOS 27 自配对或导入配对文件）"
        case .waitingForTunnel: return "已配对，等待内置 VPN 开启"
        case .tunnelReady: return "回环隧道已连通"
        case .connectingDVT: return "正在连接 DVT 定位服务…"
        case let .simulating(coord):
            let suffix = keepInTunnelExtension ? "（扩展常驻）" : "（主 App）"
            return String(format: "正在模拟%@：%.5f, %.5f", suffix, coord.latitude, coord.longitude)
        case let .failed(msg):
            return "定位异常：\(msg)"
        }
    }

    private var routeTimer: Timer?
    private let localSession = IdeviceTunnelSession()

    public init() {
        if SharedConfig.sharedDefaults.object(forKey: keeperModeKey) != nil {
            keepInTunnelExtension = SharedConfig.sharedDefaults.bool(forKey: keeperModeKey)
        }
        refreshPairingState()
    }

    public func refreshPairingState() {
        if pairingFileExists {
            state = .waitingForTunnel
        } else {
            state = .unpaired
        }
    }

    /// Copies a user-selected pairing file (.plist / .mobiledevicepairing) into the shared App Group.
    public func importPairingFile(from sourceURL: URL) throws {
        guard let destination = SharedConfig.pairingFileURL else {
            throw NSError(
                domain: "LocationController",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "App Group 容器不可用，请检查签名配置。"]
            )
        }
        let secured = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if secured { sourceURL.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: sourceURL)
        try data.write(to: destination, options: .atomic)
        refreshPairingState()
    }

    /// Checks whether the loopback endpoint (10.7.0.1:49152) is reachable and updates UI state.
    public func checkTunnelHealth() async {
        guard pairingFileExists else {
            await MainActor.run { self.state = .unpaired }
            return
        }
        let ok = await Task.detached(priority: .userInitiated) { [weak self] in
            self?.probeLoopbackTunnel() ?? false
        }.value
        await MainActor.run {
            self.state = ok ? .tunnelReady : .waitingForTunnel
        }
    }

    /// Probes whether the loopback tunnel is active and RemotePairing is accepting connections.
    /// Call this on a background queue after NEPacketTunnelProvider reports `.connected`.
    public func probeLoopbackTunnel(
        host: String = SharedConfig.loopbackDeviceIP,
        port: UInt16 = SharedConfig.remotePairingDefaultPort,
        timeoutSeconds: Double = 2.0
    ) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if result == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = poll(&pfd, 1, Int32(timeoutSeconds * 1000))
        guard pollRes > 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }

    /// Starts simulating a single coordinate.
    /// Under Approach A, delegates to `TunnelLocationKeeper` inside `PacketTunnelProvider` via IPC
    /// so it survives Main App suspension or swipe-quit.
    public func setSimulatedLocation(_ coordinate: CLLocationCoordinate2D) async {
        guard pairingFileExists else {
            await MainActor.run { self.state = .unpaired }
            return
        }

        if keepInTunnelExtension, let sendIPC {
            await MainActor.run { self.state = .connectingDVT }
            saveLastCoordinate(coordinate, active: true)
            do {
                let response = try await sendIPC(
                    .setLocation(TunnelCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude))
                )
                await MainActor.run {
                    if response.ok {
                        self.state = .simulating(coordinate)
                    } else {
                        self.state = .failed(response.message ?? "扩展定位启动失败")
                    }
                }
            } catch {
                await MainActor.run {
                    self.state = .failed("无法发送定位指令到隧道扩展：\(error.localizedDescription)")
                }
            }
            return
        }

        // Fallback Approach B: Main App local DVT session.
        let reachable = await Task.detached(priority: .userInitiated) { [weak self] in
            self?.probeLoopbackTunnel() ?? false
        }.value

        guard reachable else {
            await MainActor.run {
                self.state = .failed("无法连接到 \(SharedConfig.loopbackDeviceIP):\(SharedConfig.remotePairingDefaultPort)，请确认内置 VPN 已开启且处于 Wi-Fi 环境。")
            }
            return
        }

        await MainActor.run { self.state = .connectingDVT }
        saveLastCoordinate(coordinate, active: true)

        guard let pairingPath = SharedConfig.pairingFileURL?.path else {
            await MainActor.run { self.state = .unpaired }
            return
        }

        do {
            let session = self.localSession
            try await Task.detached(priority: .userInitiated) {
                try session.setLocation(
                    latitude: coordinate.latitude,
                    longitude: coordinate.longitude,
                    pairingPath: pairingPath
                )
            }.value
            await MainActor.run { self.state = .simulating(coordinate) }
        } catch {
            await MainActor.run { self.state = .failed(error.localizedDescription) }
        }
    }

    /// Syncs status from the resident extension or re-applies last saved coordinate after reconnect.
    public func resumeSimulationIfNeeded() async {
        if keepInTunnelExtension, let sendIPC, let response = try? await sendIPC(.status) {
            if let loc = response.locationStatus, loc.active, let c = loc.coordinate {
                await MainActor.run {
                    self.state = .simulating(CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude))
                }
                return
            }
        }
        guard let coord = loadLastCoordinateIfActive() else { return }
        await setSimulatedLocation(coord)
    }

    public func stopSimulation() {
        routeTimer?.invalidate()
        routeTimer = nil
        saveLastCoordinate(nil, active: false)

        if keepInTunnelExtension, let sendIPC {
            Task {
                _ = try? await sendIPC(.stopLocation)
                await MainActor.run { self.refreshPairingState() }
            }
            return
        }

        let session = self.localSession
        Task.detached(priority: .userInitiated) {
            if session.isActive {
                try? session.clearLocation()
            } else {
                session.disconnect()
            }
        }
        refreshPairingState()
    }

    private func saveLastCoordinate(_ coord: CLLocationCoordinate2D?, active: Bool) {
        let defaults = SharedConfig.sharedDefaults
        defaults.set(active, forKey: "gps_resume_active_v1")
        if let coord {
            defaults.set(coord.latitude, forKey: "gps_last_lat_v1")
            defaults.set(coord.longitude, forKey: "gps_last_lon_v1")
        } else {
            defaults.removeObject(forKey: "gps_last_lat_v1")
            defaults.removeObject(forKey: "gps_last_lon_v1")
        }
    }

    private func loadLastCoordinateIfActive() -> CLLocationCoordinate2D? {
        let defaults = SharedConfig.sharedDefaults
        guard defaults.bool(forKey: "gps_resume_active_v1"),
              defaults.object(forKey: "gps_last_lat_v1") != nil,
              defaults.object(forKey: "gps_last_lon_v1") != nil else {
            return nil
        }
        return CLLocationCoordinate2D(
            latitude: defaults.double(forKey: "gps_last_lat_v1"),
            longitude: defaults.double(forKey: "gps_last_lon_v1")
        )
    }

    /// Steps along a sequence of coordinates for route playback.
    /// Under Approach A, hands off the route array to `TunnelLocationKeeper` so it keeps advancing in background.
    public func startRoutePlayback(points: [CLLocationCoordinate2D], intervalSeconds: TimeInterval = 1.0) {
        routeTimer?.invalidate()
        guard !points.isEmpty else { return }

        if keepInTunnelExtension, let sendIPC {
            let payload = points.map { TunnelCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
            Task {
                do {
                    let response = try await sendIPC(.startRoute(points: payload, intervalSeconds: intervalSeconds))
                    await MainActor.run {
                        if response.ok, let c = response.locationStatus?.coordinate {
                            self.state = .simulating(CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude))
                        } else if !response.ok {
                            self.state = .failed(response.message ?? "后台路线启动失败")
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.state = .failed("发送路线指令失败：\(error.localizedDescription)")
                    }
                }
            }
            return
        }

        var index = 0
        routeTimer = Timer.scheduledTimer(withTimeInterval: intervalSeconds, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let coord = points[index]
            index += 1
            Task { await self.setSimulatedLocation(coord) }
            if index >= points.count {
                timer.invalidate()
            }
        }
    }
}
