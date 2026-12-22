import Foundation
import os
import os.proc

/// Resident minimal DVT location keeper running inside `PacketTunnelProvider` (Approach A).
///
/// Why it lives inside `PacketTunnel`:
/// - `PacketTunnel` is the only iOS extension that stays active indefinitely in the background
///   even after the Main App is suspended or swiped away.
///
/// How it stays within iOS's ~50 MB Jetsam ceiling:
/// - Keep `GOMEMLIMIT=22MiB` on `sing-box` so `idevice` has comfortable headroom.
/// - Keep DDI download/caching and MapKit UI strictly in the Main App.
/// - Compile `idevice-ffi` with minimal features (`remote_pairing`, `tunnel_tcp_stack`, `dvt`,
///   location simulation only — strip screenshot/AFC/backup/WDA).
/// - Check `os_proc_available_memory()` before opening new DVT sessions or starting route timers.
final class TunnelLocationKeeper {
    private let queue = DispatchQueue(label: "com.example.vlessgps.locationkeeper", qos: .utility)
    private let ideviceSession = IdeviceTunnelSession()

    /// Refuse starting new DVT allocations if remaining Jetsam headroom drops below this threshold.
    private let minimumHeadroomBytes: Int = 8 * 1024 * 1024

    private let activeKey = "gps_resume_active_v1"
    private let latKey = "gps_last_lat_v1"
    private let lonKey = "gps_last_lon_v1"

    private var isActive = false
    private var dvtConnected = false
    private var lastPairingPath: String?
    private var currentCoordinate: TunnelCoordinate?
    private var routePoints: [TunnelCoordinate] = []
    private var routeIndex = 0
    private var routeTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?
    private var lastMessage: String?

    /// Returns the OS-reported remaining memory budget before Jetsam kills this extension (in MB).
    static func availableMemoryMB() -> Double {
        let bytes = os_proc_available_memory()
        return (Double(bytes) / (1024.0 * 1024.0) * 10.0).rounded() / 10.0
    }

    func status() -> TunnelLocationStatus {
        queue.sync {
            makeStatusLocked()
        }
    }

    /// Restores the last active simulated location automatically when the extension starts or restarts.
    func resumeIfNeeded() {
        queue.async {
            guard let coord = self.loadSavedCoordinateLocked() else { return }
            self.applyCoordinateLocked(coord, message: "隧道启动后已自动恢复模拟坐标")
        }
    }

    func setLocation(_ coordinate: TunnelCoordinate) -> TunnelLocationStatus {
        queue.sync {
            stopRouteTimerLocked()
            routePoints.removeAll()
            routeIndex = 0
            applyCoordinateLocked(coordinate, message: "已由扩展常驻下发坐标")
            return makeStatusLocked()
        }
    }

    func startRoute(points: [TunnelCoordinate], intervalSeconds: TimeInterval) -> TunnelLocationStatus {
        queue.sync {
            stopRouteTimerLocked()
            guard !points.isEmpty else {
                lastMessage = "路线点为空"
                return makeStatusLocked()
            }
            guard checkMemoryHeadroomLocked() else {
                return makeStatusLocked()
            }

            routePoints = points
            routeIndex = 0
            let safeInterval = max(0.5, intervalSeconds)

            applyCoordinateLocked(points[0], message: "扩展后台路线播放中（1/\(points.count)）")
            routeIndex = 1

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + safeInterval, repeating: safeInterval)
            timer.setEventHandler { [weak self] in
                guard let self, self.routeIndex < self.routePoints.count else {
                    self?.stopRouteTimerLocked()
                    return
                }
                guard self.checkMemoryHeadroomLocked() else {
                    self.stopRouteTimerLocked()
                    return
                }
                let next = self.routePoints[self.routeIndex]
                self.routeIndex += 1
                self.applyCoordinateLocked(
                    next,
                    message: "扩展后台路线播放中（\(self.routeIndex)/\(self.routePoints.count)）"
                )
                if self.routeIndex >= self.routePoints.count {
                    self.stopRouteTimerLocked()
                }
            }
            routeTimer = timer
            timer.resume()
            return makeStatusLocked()
        }
    }

    func stopLocation() -> TunnelLocationStatus {
        queue.sync {
            stopRouteTimerLocked()
            stopHeartbeatTimerLocked()
            routePoints.removeAll()
            routeIndex = 0
            isActive = false
            currentCoordinate = nil
            saveCoordinateLocked(nil, active: false)
            clearDVTLocationLocked()
            lastMessage = "已停止模拟并恢复真实定位（代理保持连接）"
            return makeStatusLocked()
        }
    }

    func shutdown() {
        queue.sync {
            stopRouteTimerLocked()
            stopHeartbeatTimerLocked()
            disconnectDVTLocked()
        }
    }

    func onNetworkRecovered() {
        queue.async {
            // Re-send coordinate if the loopback / DVT channel was disturbed while offline.
            guard self.isActive, let coord = self.currentCoordinate else { return }
            guard self.checkMemoryHeadroomLocked() else { return }
            self.applyCoordinateLocked(coord, message: "网络恢复后已重连并维持模拟坐标")
        }
    }

    // MARK: - Internal helpers (queue-isolated)

    private func applyCoordinateLocked(_ coord: TunnelCoordinate, message: String) {
        guard checkMemoryHeadroomLocked() else { return }

        guard let pairingURL = SharedConfig.pairingFileURL,
              FileManager.default.fileExists(atPath: pairingURL.path) else {
            isActive = false
            dvtConnected = false
            lastMessage = "未找到 pairingFile.plist，请先在主 App 完成自配对/导入"
            return
        }

        currentCoordinate = coord
        isActive = true
        saveCoordinateLocked(coord, active: true)

        do {
            try ensureDVTConnectionLocked(pairingURL: pairingURL)
            try sendDVTCoordinateLocked(coord)
            startHeartbeatTimerLocked()
            lastMessage = message
        } catch {
            dvtConnected = false
            lastMessage = "DVT 连接异常：\(error.localizedDescription)"
        }
    }

    private func checkMemoryHeadroomLocked() -> Bool {
        let available = os_proc_available_memory()
        if available > 0 && available < minimumHeadroomBytes {
            let mb = (Double(available) / (1024.0 * 1024.0) * 10.0).rounded() / 10.0
            lastMessage = "扩展剩余内存偏低（\(mb) MB），已暂停新增定位操作以防 Jetsam 强杀"
            return false
        }
        return true
    }

    private func ensureDVTConnectionLocked(pairingURL: URL) throws {
        if dvtConnected && ideviceSession.isActive { return }
        // DVT session opens lazily on first `setLocation`, reusing the tunnel across heartbeats.
        // We validate the pairing file exists here; `sendDVTCoordinateLocked` performs the actual connect/set.
        guard FileManager.default.fileExists(atPath: pairingURL.path) else {
            throw IdeviceBridgeError.pairingRead("pairingFile.plist 不存在")
        }
        lastPairingPath = pairingURL.path
    }

    private func sendDVTCoordinateLocked(_ coord: TunnelCoordinate) throws {
        guard let pairingPath = lastPairingPath ?? SharedConfig.pairingFileURL?.path else {
            throw IdeviceBridgeError.pairingRead("未找到 pairingFile.plist")
        }
        try ideviceSession.setLocation(
            latitude: coord.latitude,
            longitude: coord.longitude,
            pairingPath: pairingPath
        )
        dvtConnected = true
    }

    private func clearDVTLocationLocked() {
        if ideviceSession.isActive {
            try? ideviceSession.clearLocation()
        }
        disconnectDVTLocked()
    }

    private func disconnectDVTLocked() {
        ideviceSession.disconnect()
        dvtConnected = false
    }

    private func startHeartbeatTimerLocked() {
        guard heartbeatTimer == nil else { return }
        // Lightweight periodic heartbeat/re-assert every 25s while active.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 25.0, repeating: 25.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.isActive, let coord = self.currentCoordinate else { return }
            guard self.checkMemoryHeadroomLocked() else { return }
            try? self.sendDVTCoordinateLocked(coord)
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeatTimerLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func stopRouteTimerLocked() {
        routeTimer?.cancel()
        routeTimer = nil
    }

    private func makeStatusLocked() -> TunnelLocationStatus {
        TunnelLocationStatus(
            active: isActive,
            coordinate: currentCoordinate,
            dvtConnected: dvtConnected,
            routePointCount: routePoints.count,
            message: lastMessage
        )
    }

    private func saveCoordinateLocked(_ coord: TunnelCoordinate?, active: Bool) {
        let defaults = SharedConfig.sharedDefaults
        defaults.set(active, forKey: activeKey)
        if let coord {
            defaults.set(coord.latitude, forKey: latKey)
            defaults.set(coord.longitude, forKey: lonKey)
        } else {
            defaults.removeObject(forKey: latKey)
            defaults.removeObject(forKey: lonKey)
        }
    }

    private func loadSavedCoordinateLocked() -> TunnelCoordinate? {
        let defaults = SharedConfig.sharedDefaults
        guard defaults.bool(forKey: activeKey),
              defaults.object(forKey: latKey) != nil,
              defaults.object(forKey: lonKey) != nil else {
            return nil
        }
        return TunnelCoordinate(
            latitude: defaults.double(forKey: latKey),
            longitude: defaults.double(forKey: lonKey)
        )
    }
}
