import SwiftUI

@main
struct SonyA7R3ControlApp: App {
    @StateObject private var controller = SonyWifiController()
    @StateObject private var ndiController = NDIController()

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller, ndiController: ndiController)
                .preferredColorScheme(.dark)
        }
    }
}
