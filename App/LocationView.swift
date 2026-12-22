import MapKit
import SwiftUI

struct LocationView: View {
    @EnvironmentObject private var locationController: LocationController

    @State private var cameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 35.6812, longitude: 139.7671),
            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
        )
    )
    @State private var targetCoordinate = CLLocationCoordinate2D(latitude: 35.6812, longitude: 139.7671)
    @State private var searchQuery = ""
    @State private var routePoints: [MapWaypoint] = []
    @State private var routeMode = false
    @State private var showJoystick = false
    @State private var speedMetersPerSecond: Double = 5.0
    @State private var joystickVector: (Double, Double) = (0, 0)
    @State private var joystickTimer: Timer?
    @State private var searchError: String?

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                MapReader { proxy in
                    Map(position: $cameraPosition) {
                        Annotation("目标位置", coordinate: targetCoordinate) {
                            Image(systemName: "mappin.circle.fill")
                                .font(.title)
                                .foregroundStyle(.red)
                                .background(Circle().fill(.white).padding(3))
                        }

                        if routePoints.count >= 2 {
                            MapPolyline(coordinates: routePoints.map(\.coordinate))
                                .stroke(.blue, lineWidth: 3)
                        }

                        ForEach(Array(routePoints.enumerated()), id: \.element.id) { index, point in
                            Annotation("\(index + 1)", coordinate: point.coordinate) {
                                Text("\(index + 1)")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(.blue))
                            }
                        }
                    }
                    .onTapGesture { screenPoint in
                        guard let coord = proxy.convert(screenPoint, from: .local) else { return }
                        if routeMode {
                            routePoints.append(MapWaypoint(coordinate: coord))
                        }
                        targetCoordinate = coord
                    }
                }
                .ignoresSafeArea(edges: .bottom)

                VStack(spacing: 12) {
                    if showJoystick {
                        HStack {
                            Spacer()
                            JoystickPad { dx, dy in
                                joystickVector = (dx, dy)
                                updateJoystickLoop(active: abs(dx) > 0.05 || abs(dy) > 0.05)
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    controlPanel
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .navigationTitle("定位模拟")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: "搜索地点或地址")
            .onSubmit(of: .search) {
                Task { await performSearch() }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle("路线打点模式", isOn: $routeMode)
                        Toggle("显示虚拟摇杆", isOn: $showJoystick)
                        if !routePoints.isEmpty {
                            Button("清空路线点", role: .destructive) {
                                routePoints.removeAll()
                            }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
            }
            .onDisappear {
                stopJoystickTimer()
            }
        }
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(locationController.statusText)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Spacer()
            }

            if let searchError {
                Text(searchError)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "纬度 %.5f  经度 %.5f", targetCoordinate.latitude, targetCoordinate.longitude))
                        .font(.system(.caption, design: .monospaced))
                    if routeMode {
                        Text("已打点 \(routePoints.count) 个路点 · 轻点地图继续添加")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                    }
                }
                Spacer()
            }

            if showJoystick || routeMode {
                HStack {
                    Text("速度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $speedMetersPerSecond, in: 1...30, step: 1)
                    Text("\(Int(speedMetersPerSecond)) m/s")
                        .font(.caption.monospacedDigit())
                        .frame(width: 52, alignment: .trailing)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await locationController.setSimulatedLocation(targetCoordinate) }
                } label: {
                    Label("传送到此处", systemImage: "location.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                if routeMode && routePoints.count >= 2 {
                    Button {
                        locationController.startRoutePlayback(
                            points: routePoints.map(\.coordinate),
                            intervalSeconds: 1.0
                        )
                    } label: {
                        Label("开始路线", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                    }
                    .buttonStyle(.bordered)
                }

                Button(role: .destructive) {
                    stopJoystickTimer()
                    locationController.stopSimulation()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.title3)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("停止模拟并恢复真实定位")
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private var statusColor: Color {
        switch locationController.state {
        case .simulating, .tunnelReady: return .green
        case .connectingDVT, .waitingForTunnel: return .orange
        case .unpaired: return .secondary
        case .failed: return .red
        }
    }

    private func performSearch() async {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        searchError = nil
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query

        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else {
                searchError = "未找到匹配地点"
                return
            }
            let coord = item.placemark.coordinate
            targetCoordinate = coord
            cameraPosition = .region(
                MKCoordinateRegion(
                    center: coord,
                    span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
                )
            )
        } catch {
            searchError = "搜索失败：\(error.localizedDescription)"
        }
    }

    private func updateJoystickLoop(active: Bool) {
        if active {
            guard joystickTimer == nil else { return }
            let tickInterval = 0.5
            joystickTimer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { _ in
                let (dx, dy) = joystickVector
                guard abs(dx) > 0.05 || abs(dy) > 0.05 else { return }

                let meters = speedMetersPerSecond * tickInterval
                let metersPerDegreeLat = 111_320.0
                let deltaLat = (dy * meters) / metersPerDegreeLat
                let cosLat = max(0.01, cos(targetCoordinate.latitude * .pi / 180.0))
                let deltaLon = (dx * meters) / (metersPerDegreeLat * cosLat)

                let next = CLLocationCoordinate2D(
                    latitude: min(max(targetCoordinate.latitude + deltaLat, -89.9), 89.9),
                    longitude: targetCoordinate.longitude + deltaLon
                )
                targetCoordinate = next
                Task { await locationController.setSimulatedLocation(next) }
            }
        } else {
            stopJoystickTimer()
        }
    }

    private func stopJoystickTimer() {
        joystickTimer?.invalidate()
        joystickTimer = nil
    }
}

private struct MapWaypoint: Identifiable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
}
