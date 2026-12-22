import Foundation

/// Shared identifiers and tunnel addresses between the Main App and PacketTunnel Extension.
/// Replace `group.com.example.vlessgps` and bundle IDs with your own Apple Developer Team IDs.
public enum SharedConfig {
    public static let appGroupID = "group.com.example.vlessgps"
    public static let tunnelBundleID = "com.example.vlessgps.PacketTunnel"

    /// Local loopback tunnel addresses matching LocalDevVPN conventions.
    /// Packets from iOS apps sent to `loopbackDeviceIP` are reflected back to the device
    /// so iOS treats them as an external developer host (RemotePairing / Lockdown).
    public static let loopbackTunnelIP = "10.7.1.1"
    public static let loopbackDeviceIP = "10.7.0.1"
    public static let loopbackSubnetMask = "255.255.255.0"
    public static let loopbackCIDR = "10.7.0.0/24"
    public static let remotePairingDefaultPort: UInt16 = 49152

    private static let singBoxConfigFilename = "singbox-config.json"
    private static let pairingFilename = "pairingFile.plist"

    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    public static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    public static var singBoxConfigURL: URL? {
        containerURL?.appendingPathComponent(singBoxConfigFilename)
    }

    public static var pairingFileURL: URL? {
        containerURL?.appendingPathComponent(pairingFilename)
    }

    public static var ddiCryptexDirectoryURL: URL? {
        containerURL?.appendingPathComponent("DDI/Cryptex", isDirectory: true)
    }

    public static func saveSingBoxConfig(_ json: String) throws {
        guard let url = singBoxConfigURL else {
            throw NSError(
                domain: "SharedConfig",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "App Group 容器不可用，请检查 \(appGroupID) 签名配置。"]
            )
        }
        try json.write(to: url, atomically: true, encoding: .utf8)
    }

    public static func loadSingBoxConfig() throws -> String {
        guard let url = singBoxConfigURL else {
            throw NSError(
                domain: "SharedConfig",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "App Group 容器不可用，请检查 \(appGroupID) 签名配置。"]
            )
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}
