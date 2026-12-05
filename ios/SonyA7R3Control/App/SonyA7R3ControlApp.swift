import SwiftUI

@main
struct SonyA7R3ControlApp: App {
    @StateObject private var controller = SonyWifiController()
    @StateObject private var ndiController = NDIController()
    @StateObject private var rcpManager = RcpCameraManager()

    var body: some Scene {
        WindowGroup {
            ContentView(
                controller: controller,
                ndiController: ndiController,
                rcpManager: rcpManager
            )
            .preferredColorScheme(.dark)
        }
    }
}
