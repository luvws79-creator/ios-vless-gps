import Foundation

/// Coordinate payload that is `Codable` and `Sendable` for IPC between Main App and PacketTunnel.
public struct TunnelCoordinate: Codable, Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Snapshot of the resident DVT location keeper running inside `PacketTunnelProvider` (Approach A).
public struct TunnelLocationStatus: Codable, Equatable, Sendable {
    public let active: Bool
    public let coordinate: TunnelCoordinate?
    public let dvtConnected: Bool
    public let routePointCount: Int
    public let message: String?

    public init(
        active: Bool = false,
        coordinate: TunnelCoordinate? = nil,
        dvtConnected: Bool = false,
        routePointCount: Int = 0,
        message: String? = nil
    ) {
        self.active = active
        self.coordinate = coordinate
        self.dvtConnected = dvtConnected
        self.routePointCount = routePointCount
        self.message = message
    }
}

/// Typed IPC messages exchanged between the Main App (`NETunnelProviderSession.sendProviderMessage`)
/// and `PacketTunnelProvider.handleAppMessage`.
///
/// Approach A design:
/// - Main App handles UI, map, search, pairing, and DDI download/caching (avoiding large peak allocations).
/// - `PacketTunnelProvider` owns the minimal resident `TunnelLocationKeeper` (heartbeat + coordinate push)
///   so simulated GPS stays alive when the Main App is suspended or even swiped away.
public enum TunnelRequest: Codable, Sendable {
    case status
    case reloadFromGroup
    case setLocation(TunnelCoordinate)
    case startRoute(points: [TunnelCoordinate], intervalSeconds: TimeInterval)
    case stopLocation

    public func encode() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(from data: Data) throws -> TunnelRequest {
        try JSONDecoder().decode(TunnelRequest.self, from: data)
    }
}

public struct TunnelResponse: Codable, Sendable {
    public let ok: Bool
    public let running: Bool
    public let loopbackIP: String
    public let reloadCount: Int
    public let lastReloadTimestamp: TimeInterval?
    public let availableMemoryMB: Double?
    public let locationStatus: TunnelLocationStatus?
    public let message: String?

    public init(
        ok: Bool,
        running: Bool,
        loopbackIP: String = SharedConfig.loopbackDeviceIP,
        reloadCount: Int = 0,
        lastReloadTimestamp: TimeInterval? = nil,
        availableMemoryMB: Double? = nil,
        locationStatus: TunnelLocationStatus? = nil,
        message: String? = nil
    ) {
        self.ok = ok
        self.running = running
        self.loopbackIP = loopbackIP
        self.reloadCount = reloadCount
        self.lastReloadTimestamp = lastReloadTimestamp
        self.availableMemoryMB = availableMemoryMB
        self.locationStatus = locationStatus
        self.message = message
    }

    public func encode() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(from data: Data) throws -> TunnelResponse {
        try JSONDecoder().decode(TunnelResponse.self, from: data)
    }
}
