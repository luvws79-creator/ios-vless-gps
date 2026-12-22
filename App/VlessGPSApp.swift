import SwiftUI

@main
struct VlessGPSApp: App {
    @StateObject private var proxyManager = ProxyManager()
    @StateObject private var locationController = LocationController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(proxyManager)
                .environmentObject(locationController)
        }
    }
}
