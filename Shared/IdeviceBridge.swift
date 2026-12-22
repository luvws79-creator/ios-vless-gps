import Darwin
import Foundation
import idevice

public enum IdeviceBridgeError: LocalizedError {
    case invalidIP
    case pairingRead(String)
    case tunnelCreate(String)
    case remoteServer(String)
    case simulationCreate(String)
    case locationSet(String)
    case locationClear(String)
    case ddiCheck(String)
    case ddiLoad(String)
    case ddiInstall(String)
    case notActive

    public var errorDescription: String? {
        switch self {
        case .invalidIP: return "无效的回环隧道 IP 地址（默认 10.7.0.1）"
        case .pairingRead(let m): return "读取 RPPairing 配对文件失败：\(m)"
        case .tunnelCreate(let m): return "建立 RemotePairing 开发者隧道失败：\(m)"
        case .remoteServer(let m): return "RemoteXPC/RSD 握手失败：\(m)"
        case .simulationCreate(let m): return "打开 DVT 定位模拟服务失败：\(m)"
        case .locationSet(let m): return "设置模拟坐标失败：\(m)"
        case .locationClear(let m): return "清除模拟坐标失败：\(m)"
        case .ddiCheck(let m): return "检查 Cryptex1 DDI 状态失败：\(m)"
        case .ddiLoad(let m): return "加载本地 Cryptex1 DDI 资源失败：\(m)"
        case .ddiInstall(let m): return "安装 Cryptex1 DDI 失败：\(m)"
        case .notActive: return "当前无活跃的模拟定位会话"
        }
    }
}

/// Real C-FFI wrapper around `jkcoxson/idevice` (pinned commit 49e95846aede47a819177fcd51fcfbf92f1087a1).
/// Handles the full chain:
///   rp_pairing_file_read -> tunnel_create_rppairing -> remote_server_connect_rsd
///   -> location_simulation_new -> location_simulation_set / location_simulation_clear
/// plus iOS 26.4+ / iOS 27+ Cryptex1 DDI check & install via `cryptexd`.
public final class IdeviceTunnelSession {
    private let queue = DispatchQueue(label: "com.example.vlessgps.idevice", qos: .userInitiated)

    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var remoteServer: OpaquePointer?
    private var locationSimulation: OpaquePointer?

    public init() {}

    deinit {
        disconnect()
    }

    public var isActive: Bool {
        queue.sync { locationSimulation != nil }
    }

    public func setLocation(
        latitude: Double,
        longitude: Double,
        pairingPath: String,
        deviceIP: String = SharedConfig.loopbackDeviceIP
    ) throws {
        try queue.sync {
            // Fast path: reuse existing DVT LocationSimulation channel.
            if let locationSimulation {
                if let err = location_simulation_set(locationSimulation, latitude, longitude) {
                    let msg = Self.consumeError(err)
                    cleanupLocked()
                    // Fall through to reconnect once before surfacing error.
                    NSLog("[IdeviceBridge] reuse failed (%@), reconnecting", msg)
                } else {
                    return
                }
            }

            try openTunnelLocked(pairingPath: pairingPath, deviceIP: deviceIP)

            var rs: OpaquePointer?
            if let err = remote_server_connect_rsd(adapter, handshake, &rs) {
                let msg = Self.consumeError(err)
                cleanupLocked()
                throw IdeviceBridgeError.remoteServer(msg)
            }
            remoteServer = rs

            var sim: OpaquePointer?
            if let err = location_simulation_new(remoteServer, &sim) {
                let msg = Self.consumeError(err)
                cleanupLocked()
                throw IdeviceBridgeError.simulationCreate(msg)
            }
            // location_simulation_new consumes/owns remoteServer lifecycle.
            remoteServer = nil
            locationSimulation = sim

            if let err = location_simulation_set(locationSimulation, latitude, longitude) {
                let msg = Self.consumeError(err)
                cleanupLocked()
                throw IdeviceBridgeError.locationSet(msg)
            }
        }
    }

    public func clearLocation() throws {
        try queue.sync {
            guard let locationSimulation else {
                throw IdeviceBridgeError.notActive
            }
            let err = location_simulation_clear(locationSimulation)
            cleanupLocked()
            if let err {
                throw IdeviceBridgeError.locationClear(Self.consumeError(err))
            }
        }
    }

    public func disconnect() {
        queue.sync {
            cleanupLocked()
        }
    }

    /// Checks whether the iOS 26.4+ / iOS 27+ Cryptex1 DeveloperDiskImage is installed,
    /// and if missing, installs it from the staged App Group directory (`ddiDir`).
    /// Run this from the Main App before starting `TunnelLocationKeeper` to avoid peak RAM inside `PacketTunnel`.
    public static func ensureCryptexDDIMounted(
        pairingPath: String,
        ddiDir: URL,
        deviceIP: String = SharedConfig.loopbackDeviceIP
    ) throws -> String {
        let session = IdeviceTunnelSession()
        return try session.queue.sync {
            try session.openTunnelLocked(pairingPath: pairingPath, deviceIP: deviceIP)
            defer { session.cleanupLocked() }

            var installedPtr: UnsafeMutablePointer<InstalledCryptexC>?
            if let err = cryptexd_installed_ddi(session.adapter, session.handshake, &installedPtr) {
                throw IdeviceBridgeError.ddiCheck(consumeError(err))
            }
            if let existing = installedPtr {
                let version = existing.pointee.version.map { String(cString: $0) } ?? "unknown"
                cryptexd_free_installed_cryptex(existing)
                return "DDI 已挂载（\(version)）"
            }

            var assets: OpaquePointer?
            if let err = ddiDir.path.withCString({ cryptex1_assets_load($0, &assets) }) {
                throw IdeviceBridgeError.ddiLoad(consumeError(err))
            }
            guard let assets else {
                throw IdeviceBridgeError.ddiLoad("未返回 Cryptex1 assets 句柄")
            }
            defer { cryptex1_assets_free(assets) }

            var newInstalledPtr: UnsafeMutablePointer<InstalledCryptexC>?
            if let err = cryptexd_install_ddi(session.adapter, session.handshake, assets, &newInstalledPtr) {
                throw IdeviceBridgeError.ddiInstall(consumeError(err))
            }
            if let installed = newInstalledPtr {
                let version = installed.pointee.version.map { String(cString: $0) } ?? "unknown"
                cryptexd_free_installed_cryptex(installed)
                return "DDI 安装成功（\(version)）"
            }
            return "DDI 安装完成"
        }
    }

    private func openTunnelLocked(pairingPath: String, deviceIP: String) throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(SharedConfig.remotePairingDefaultPort).bigEndian
        let inetResult = deviceIP.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        guard inetResult == 1 else { throw IdeviceBridgeError.invalidIP }

        var pairingHandle: OpaquePointer?
        if let err = pairingPath.withCString({ rp_pairing_file_read($0, &pairingHandle) }) {
            throw IdeviceBridgeError.pairingRead(Self.consumeError(err))
        }
        guard let pairingHandle else {
            throw IdeviceBridgeError.pairingRead("未返回配对文件句柄")
        }
        defer { rp_pairing_file_free(pairingHandle) }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        let tunnelErr = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                tunnel_create_rppairing(
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.stride),
                    "VlessGPSHost",
                    pairingHandle,
                    nil,
                    nil,
                    &newAdapter,
                    &newHandshake
                )
            }
        }
        if let tunnelErr {
            throw IdeviceBridgeError.tunnelCreate(Self.consumeError(tunnelErr))
        }
        adapter = newAdapter
        handshake = newHandshake
    }

    private func cleanupLocked() {
        if let locationSimulation {
            location_simulation_free(locationSimulation)
            self.locationSimulation = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
    }

    static func consumeError(_ err: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let msg: String
        if let cMsg = err.pointee.message {
            msg = String(cString: cMsg)
        } else {
            msg = "code \(err.pointee.code)"
        }
        idevice_error_free(err)
        return msg
    }
}
