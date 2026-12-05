import SwiftUI

struct ContentView: View {
    @ObservedObject var controller: SonyWifiController
    @ObservedObject var ndiController: NDIController
    @ObservedObject var rcpManager: RcpCameraManager
    @State private var didAutoConnect = false
    @State private var monitorSource: MonitorViewSource = .cameraLiveview
    @State private var isCleanFullscreen = false
    @State private var autoSimFallback = true

    var body: some View {
        ZStack {
            mainInterface
                .opacity(isCleanFullscreen ? 0 : 1)
                .allowsHitTesting(!isCleanFullscreen)
                .accessibilityHidden(isCleanFullscreen)

            if isCleanFullscreen {
                CleanFullscreenLiveviewView(
                    controller: controller,
                    ndiController: ndiController,
                    monitorSource: monitorSource,
                    isPresented: $isCleanFullscreen
                )
                .zIndex(10)
                .transition(.opacity)
            }
        }
        .statusBarHidden(isCleanFullscreen)
        .persistentSystemOverlays(isCleanFullscreen ? .hidden : .automatic)
        .onAppear {
            rcpManager.attach(controller: controller)
            controller.onLiveviewCGImage = { [weak ndiController] cgImg in
                ndiController?.pushLiveviewFrame(cgImg)
            }
            if !didAutoConnect {
                didAutoConnect = true
                controller.connect(ipAddress: "192.168.122.1", port: 8080, autoSimFallback: true, runSsdpFirst: false)
            }
        }
    }

    private var mainInterface: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            VStack(spacing: 8) {
                topStatusBar
                RcpSwitcherBarView(rcpManager: rcpManager, autoSimFallback: autoSimFallback)

                if isLandscape {
                    HStack(alignment: .top, spacing: 10) {
                        LiveviewViewportView(
                            controller: controller,
                            ndiController: ndiController,
                            monitorSource: $monitorSource,
                            isCleanFullscreen: $isCleanFullscreen
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        BroadcastControlsView(
                            controller: controller,
                            ndiController: ndiController,
                            monitorSource: $monitorSource,
                            autoSimFallback: $autoSimFallback
                        )
                        .frame(width: min(390, max(310, geo.size.width * 0.36)))
                    }
                } else {
                    VStack(spacing: 10) {
                        LiveviewViewportView(
                            controller: controller,
                            ndiController: ndiController,
                            monitorSource: $monitorSource,
                            isCleanFullscreen: $isCleanFullscreen
                        )
                        BroadcastControlsView(
                            controller: controller,
                            ndiController: ndiController,
                            monitorSource: $monitorSource,
                            autoSimFallback: $autoSimFallback
                        )
                    }
                }
            }
            .padding(10)
            .background(BroadcastTheme.bgRoot.ignoresSafeArea())
        }
    }

    private var topStatusBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                Text("MIMO_ALPHA | SONY ILCE-7RM3 | 1080P CLEAN HDMI")
                    .font(.caption.bold().monospaced())
                    .foregroundColor(.white)

                if let activeIdx = rcpManager.activeSlotIndex, activeIdx < rcpManager.slots.count {
                    Text("[\(rcpManager.slots[activeIdx].customName)]")
                        .font(.caption.bold().monospaced())
                        .foregroundColor(BroadcastTheme.accentCyan)
                }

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

                if ndiController.state.sendActive {
                    Text("[NDI TX]")
                        .font(.caption.bold().monospaced())
                        .foregroundColor(BroadcastTheme.afGreen)
                }

                if ndiController.state.receiveActive {
                    Text("[NDI RX]")
                        .font(.caption.bold().monospaced())
                        .foregroundColor(BroadcastTheme.accentCyan)
                }

                if ndiController.state.isRecordingMp4 {
                    Text("● MP4 \(BroadcastTheme.formatDuration(ndiController.state.recordingElapsedSec))")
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
