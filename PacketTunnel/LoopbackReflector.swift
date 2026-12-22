import Foundation

/// Reflects IPv4 packets addressed to the virtual loopback device IP (e.g. 10.7.0.1)
/// back to the local device IP (e.g. 10.7.1.1) so iOS RemotePairing / Lockdown sees
/// on-device traffic as coming from an external developer host.
///
/// NOTE:
/// - Swapping src and dst IPv4 addresses keeps the 16-bit one's-complement sum identical
///   for both IPv4 header checksum AND TCP/UDP pseudo-header checksum!
/// - When rewriting to a *different* IP pair (if needed), recompute checksums accordingly.
public enum LoopbackReflector {
    /// Returns a reflected packet if `packet` is an IPv4 packet targeting `loopbackDeviceIP`
    /// or coming from `loopbackDeviceIP` (in which case it should be bounced back to `loopbackTunnelIP`).
    /// Returns `nil` for normal internet traffic so it can be forwarded to sing-box.
    public static func reflectIfLoopback(
        packet: Data,
        tunnelIP: String = SharedConfig.loopbackTunnelIP,
        deviceIP: String = SharedConfig.loopbackDeviceIP
    ) -> Data? {
        guard packet.count >= 20 else { return nil }
        guard let tunnelBytes = parseIPv4(tunnelIP),
              let deviceBytes = parseIPv4(deviceIP) else {
            return nil
        }

        // Check IP version == 4 and header length >= 20 bytes
        let versionIHL = packet[packet.startIndex]
        let version = versionIHL >> 4
        let ihlBytes = Int(versionIHL & 0x0F) * 4
        guard version == 4, ihlBytes >= 20, packet.count >= ihlBytes else {
            return nil
        }

        let srcStart = packet.startIndex + 12
        let dstStart = packet.startIndex + 16
        let src = [packet[srcStart], packet[srcStart + 1], packet[srcStart + 2], packet[srcStart + 3]]
        let dst = [packet[dstStart], packet[dstStart + 1], packet[dstStart + 2], packet[dstStart + 3]]

        // Match traffic between tunnelIP (10.7.1.1) and deviceIP (10.7.0.1) in either direction
        let isToDevice = (dst == deviceBytes)
        let isFromDevice = (src == deviceBytes && dst == tunnelBytes)
        guard isToDevice || isFromDevice else {
            return nil
        }

        var reflected = packet
        let base = reflected.startIndex
        // Swap source IP and destination IP bytes.
        // Because addition is commutative, both IPv4 header checksum and TCP/UDP checksum remain valid.
        for i in 0..<4 {
            reflected[base + 12 + i] = dst[i]
            reflected[base + 16 + i] = src[i]
        }
        return reflected
    }

    private static func parseIPv4(_ ip: String) -> [UInt8]? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(4)
        for p in parts {
            guard let v = UInt8(p) else { return nil }
            bytes.append(v)
        }
        return bytes
    }
}
