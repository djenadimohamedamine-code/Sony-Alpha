import SwiftUI

@main
struct SonyA7R3ControlApp: App {
    @StateObject private var controller = SonyWifiController()

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .preferredColorScheme(.dark)
        }
    }
}
