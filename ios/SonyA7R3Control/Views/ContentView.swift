import SwiftUI

struct ContentView: View {
    @ObservedObject var controller: SonyWifiController
    @State private var didAutoConnect = false

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            VStack(spacing: 8) {
                topStatusBar

                if isLandscape {
                    HStack(alignment: .top, spacing: 10) {
                        LiveviewViewportView(controller: controller)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        BroadcastControlsView(controller: controller)
                            .frame(width: min(390, max(310, geo.size.width * 0.36)))
                    }
                } else {
                    VStack(spacing: 10) {
                        LiveviewViewportView(controller: controller)
                        BroadcastControlsView(controller: controller)
                    }
                }
            }
            .padding(10)
            .background(BroadcastTheme.bgRoot.ignoresSafeArea())
        }
        .onAppear {
            if !didAutoConnect {
                didAutoConnect = true
                controller.connect(ipAddress: "192.168.122.1", port: 8080, autoSimFallback: true, runSsdpFirst: false)
            }
        }
    }

    private var topStatusBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                Text("SONY ILCE-7RM3 | 1080P CLEAN HDMI")
                    .font(.caption.bold().monospaced())
                    .foregroundColor(.white)

                Text("[\(controller.state.connectionState.badgeTitle)]")
                    .font(.caption.bold().monospaced())
                    .foregroundColor(BroadcastTheme.badgeColor(for: controller.state.connectionState))

                Text("[\(controller.state.bleState.badgeTitle)]")
                    .font(.caption.bold().monospaced())
                    .foregroundColor(BroadcastTheme.badgeColor(for: controller.state.bleState))

                Text(String(format: "%.1f ms", controller.state.latencyMs))
                    .font(.caption.monospaced())
                    .foregroundColor(.white.opacity(0.85))

                Text(String(format: "%.1f FPS", controller.state.streamFps))
                    .font(.caption.monospaced())
                    .foregroundColor(.white.opacity(0.85))

                if controller.state.batteryPercent >= 0 {
                    Text("BAT \(controller.state.batteryPercent)%")
                        .font(.caption.monospaced())
                        .foregroundColor(controller.state.batteryPercent > 25 ? .green : .red)
                }

                if controller.state.isRecording {
                    Text("● REC \(BroadcastTheme.formatDuration(controller.state.recordingElapsedSec))")
                        .font(.caption.bold().monospaced())
                        .foregroundColor(BroadcastTheme.tallyRed)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(BroadcastTheme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BroadcastTheme.border, lineWidth: 1)
        )
    }
}
