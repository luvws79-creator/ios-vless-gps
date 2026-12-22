import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var proxyManager: ProxyManager
    @EnvironmentObject private var locationController: LocationController

    var body: some View {
        TabView {
            ProxyView()
                .tabItem {
                    Label("代理", systemImage: "network")
                }

            LocationView()
                .tabItem {
                    Label("定位", systemImage: "map.fill")
                }

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
        }
        .task {
            locationController.sendIPC = { [weak proxyManager] request in
                guard let proxyManager else {
                    throw NSError(
                        domain: "ContentView",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "ProxyManager 不可用"]
                    )
                }
                return try await proxyManager.sendTunnelRequest(request)
            }
        }
        .onChange(of: proxyManager.connectionState) { _, newState in
            if newState == .connected {
                Task { await locationController.resumeSimulationIfNeeded() }
            }
        }
    }
}
