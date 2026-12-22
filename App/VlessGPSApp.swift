import SwiftUI

@main
struct VlessGPSApp: App {
    @StateObject private var proxyManager = ProxyManager()
    @StateObject private var locationController = LocationController()
    @StateObject private var pairService = PairOnDeviceService()
    @StateObject private var ddiManager = DDIManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(proxyManager)
                .environmentObject(locationController)
                .environmentObject(pairService)
                .environmentObject(ddiManager)
        }
    }
}
