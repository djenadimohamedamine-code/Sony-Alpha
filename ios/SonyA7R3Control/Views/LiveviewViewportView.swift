import SwiftUI

struct LiveviewViewportView: View {
    @ObservedObject var controller: SonyWifiController
    @ObservedObject var ndiController: NDIController
    @Binding var monitorSource: MonitorViewSource
    @Binding var isCleanFullscreen: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker("Moniteur", selection: $monitorSource) {
                    ForEach(MonitorViewSource.allCases) { src in
                        Text(src.label).tag(src)
                    }
                }
                .pickerStyle(.segmented)

                if ndiController.state.sendActive {
                    Text("TX")
                        .font(.caption2.bold().monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(BroadcastTheme.afGreen.opacity(0.22))
                        .foregroundColor(BroadcastTheme.afGreen)
                        .cornerRadius(4)
                }

                if ndiController.state.isRecordingMp4 {
                    Text("● MP4")
                        .font(.caption2.bold().monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(BroadcastTheme.tallyRed.opacity(0.25))
                        .foregroundColor(BroadcastTheme.tallyRed)
                        .cornerRadius(4)
                }
            }

            ZStack {
                Color.black

                GeometryReader { outerGeo in
                    let fitted = fit16by9(in: outerGeo.size)
                    ZStack {
                        if monitorSource == .cameraLiveview {
                            if let img = controller.liveviewImage {
                                Image(uiImage: img)
                                    .resizable()
                                    .interpolation(.medium)
                                    .frame(width: fitted.width, height: fitted.height)
                            } else {
                                VStack(spacing: 8) {
                                    ProgressView()
                                        .tint(BroadcastTheme.accentCyan)
                                    Text("En attente du flux Live View...")
                                        .font(.caption.monospaced())
                                        .foregroundColor(.gray)
                                }
                                .frame(width: fitted.width, height: fitted.height)
                                .background(Color(white: 0.08))
                            }

                            BroadcastOverlayCanvas(
                                state: controller.state,
                                guides: controller.guides
                            )
                            .frame(width: fitted.width, height: fitted.height)
                            .allowsHitTesting(false)
                        } else {
                            if let ndiImg = ndiController.receivedImage {
                                Image(uiImage: ndiImg)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: fitted.width, height: fitted.height)
                            } else {
                                VStack(spacing: 8) {
                                    if ndiController.state.receiveActive {
                                        ProgressView()
                                            .tint(BroadcastTheme.accentCyan)
                                    } else {
                                        Image(systemName: "tv")
                                            .font(.title2)
                                            .foregroundColor(BroadcastTheme.accentCyan)
                                    }
                                    Text(ndiController.state.receiveActive
                                         ? "Connexion au flux NDI \(ndiController.state.selectedSource)..."
                                         : "Retour NDI inactif - lancez NDI Receive dans le panneau.")
                                        .font(.caption.monospaced())
                                        .foregroundColor(.gray)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 12)
                                }
                                .frame(width: fitted.width, height: fitted.height)
                                .background(Color(white: 0.08))
                            }

                            if ndiController.state.isRecordingMp4 {
                                VStack {
                                    HStack {
                                        Text("● REC MP4 \(BroadcastTheme.formatDuration(ndiController.state.recordingElapsedSec))")
                                            .font(.caption2.bold().monospaced())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(BroadcastTheme.tallyRed.opacity(0.85))
                                            .foregroundColor(.white)
                                            .cornerRadius(4)
                                        Spacer()
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .frame(width: fitted.width, height: fitted.height)
                                .allowsHitTesting(false)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                guard monitorSource == .cameraLiveview,
                                      fitted.width > 1,
                                      fitted.height > 1 else { return }
                                let normX = max(0.0, min(100.0, (value.location.x / fitted.width) * 100.0))
                                let normY = max(0.0, min(100.0, (value.location.y / fitted.height) * 100.0))
                                controller.setTouchAFPosition(normX: normX, normY: normY)
                            }
                    )
                    .position(x: outerGeo.size.width * 0.5, y: outerGeo.size.height * 0.5)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay(alignment: .bottomTrailing) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isCleanFullscreen = true
                    }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .padding(7)
                        .background(Color.black.opacity(0.48))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Plein ecran")
                .padding(8)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(viewportBorderColor, lineWidth: viewportBorderWidth)
            )

            if monitorSource == .cameraLiveview {
                // Barre de progression Clear Image Zoom (0% -> 100% = 1.00x -> 2.00x)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        let cizMult = 1.0 + (controller.state.zoomPercent / 100.0)
                        Text(String(format: "Clear Image Zoom (HDMI Out): %.0f%% (%.2fx)", controller.state.zoomPercent, cizMult))
                            .font(.caption.monospaced())
                            .foregroundColor(.white.opacity(0.9))
                        Spacer()
                        Text("Touchez l'image : Touch AF")
                            .font(.caption2.monospaced())
                            .foregroundColor(.gray)
                    }

                    ProgressView(value: controller.state.zoomPercent, total: 100.0)
                        .tint(BroadcastTheme.accentCyan)

                    if controller.state.timedZoomRunning {
                        HStack(spacing: 8) {
                            Text(controller.state.timedZoomLabel)
                                .font(.caption2.monospaced())
                                .foregroundColor(BroadcastTheme.amber)
                            ProgressView(value: controller.state.timedZoomProgress, total: 1.0)
                                .tint(BroadcastTheme.amber)
                        }
                    }
                }
                .padding(.horizontal, 4)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(ndiController.state.receiveActive
                             ? "NDI RX: \(ndiController.state.selectedSource)"
                             : "NDI RX inactif")
                            .font(.caption.monospaced())
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(1)
                        Spacer()
                        if !ndiController.state.receivedResolution.isEmpty {
                            Text(String(format: "%@ | %.1f FPS", ndiController.state.receivedResolution, ndiController.state.receivedFps))
                                .font(.caption2.monospaced())
                                .foregroundColor(BroadcastTheme.accentCyan)
                        }
                    }

                    if !ndiController.state.lastRecordingStatus.isEmpty {
                        Text(ndiController.state.lastRecordingStatus)
                            .font(.caption2.monospaced())
                            .foregroundColor(ndiController.state.isRecordingMp4 ? BroadcastTheme.tallyRed : .gray)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(10)
        .background(BroadcastTheme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(BroadcastTheme.border, lineWidth: 1)
        )
    }

    private var viewportBorderColor: Color {
        if monitorSource == .cameraLiveview {
            return controller.state.isRecording ? BroadcastTheme.tallyRed : BroadcastTheme.border
        } else {
            if ndiController.state.isRecordingMp4 {
                return BroadcastTheme.tallyRed
            }
            return ndiController.state.receiveActive ? BroadcastTheme.accentCyan : BroadcastTheme.border
        }
    }

    private var viewportBorderWidth: CGFloat {
        if (monitorSource == .cameraLiveview && controller.state.isRecording)
            || (monitorSource == .ndiReturn && ndiController.state.isRecordingMp4) {
            return 2.5
        }
        return 1.0
    }

    private func fit16by9(in size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        var w = size.width
        var h = w * (9.0 / 16.0)
        if h > size.height {
            h = size.height
            w = h * (16.0 / 9.0)
        }
        return CGSize(width: w, height: h)
    }
}

private struct BroadcastOverlayCanvas: View {
    let state: CameraState
    let guides: BroadcastGuidesConfig

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height

            if guides.showRuleOfThirds {
                var path = Path()
                for i in 1...2 {
                    let x = w * (CGFloat(i) / 3.0)
                    let y = h * (CGFloat(i) / 3.0)
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: h))
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: w, y: y))
                }
                ctx.stroke(path, with: .color(.white.opacity(0.26)), lineWidth: 1)
            }

            if guides.showSafeAction90 {
                let rect = CGRect(x: w * 0.05, y: h * 0.05, width: w * 0.90, height: h * 0.90)
                ctx.stroke(Path(rect), with: .color(BroadcastTheme.accentCyan.opacity(0.55)), lineWidth: 1.2)
            }

            if guides.showSafeTitle80 {
                let rect = CGRect(x: w * 0.10, y: h * 0.10, width: w * 0.80, height: h * 0.80)
                ctx.stroke(Path(rect), with: .color(BroadcastTheme.amber.opacity(0.55)), lineWidth: 1.2)
            }

            if guides.showCenterCrosshair {
                var cross = Path()
                let cx = w * 0.5
                let cy = h * 0.5
                cross.move(to: CGPoint(x: cx - 12, y: cy))
                cross.addLine(to: CGPoint(x: cx + 12, y: cy))
                cross.move(to: CGPoint(x: cx, y: cy - 12))
                cross.addLine(to: CGPoint(x: cx, y: cy + 12))
                ctx.stroke(cross, with: .color(.white.opacity(0.65)), lineWidth: 1.4)
            }

            if state.touchAFSet {
                let px = w * CGFloat(state.touchAFX / 100.0)
                let py = h * CGFloat(state.touchAFY / 100.0)
                let box: CGFloat = 18
                let arm: CGFloat = 7
                let l = px - box
                let r = px + box
                let t = py - box
                let b = py + box

                var afPath = Path()
                afPath.move(to: CGPoint(x: l, y: t + arm))
                afPath.addLine(to: CGPoint(x: l, y: t))
                afPath.addLine(to: CGPoint(x: l + arm, y: t))

                afPath.move(to: CGPoint(x: r - arm, y: t))
                afPath.addLine(to: CGPoint(x: r, y: t))
                afPath.addLine(to: CGPoint(x: r, y: t + arm))

                afPath.move(to: CGPoint(x: l, y: b - arm))
                afPath.addLine(to: CGPoint(x: l, y: b))
                afPath.addLine(to: CGPoint(x: l + arm, y: b))

                afPath.move(to: CGPoint(x: r - arm, y: b))
                afPath.addLine(to: CGPoint(x: r, y: b))
                afPath.addLine(to: CGPoint(x: r, y: b - arm))

                ctx.stroke(afPath, with: .color(BroadcastTheme.afGreen), lineWidth: 2.0)
            }
        }
    }
}

struct CleanFullscreenLiveviewView: View {
    @ObservedObject var controller: SonyWifiController
    @ObservedObject var ndiController: NDIController
    let monitorSource: MonitorViewSource
    @Binding var isPresented: Bool

    @State private var showExitButton: Bool = false
    @State private var revealToken: Int = 0

    private var activeImage: UIImage? {
        monitorSource == .cameraLiveview ? controller.liveviewImage : ndiController.receivedImage
    }

    var body: some View {
        ZStack {
            ZStack {
                Color.black
                    .ignoresSafeArea()

                if let img = activeImage {
                    Image(uiImage: img)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(.white.opacity(0.65))
                        Text("En attente du flux Live View...")
                            .font(.caption.monospaced())
                            .foregroundColor(.gray)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .gesture(
                TapGesture(count: 2)
                    .onEnded {
                        showExitButton = false
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isPresented = false
                        }
                    }
                    .exclusively(before:
                        TapGesture(count: 1)
                            .onEnded {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    showExitButton = true
                                }
                                revealToken &+= 1
                            }
                    )
            )
        }
        .overlay(alignment: .bottomTrailing) {
            if showExitButton {
                Button {
                    showExitButton = false
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isPresented = false
                    }
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(10)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.white.opacity(0.22), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quitter plein ecran")
                .padding(16)
                .transition(.opacity)
            }
        }
        .task(id: revealToken) {
            guard revealToken > 0 else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showExitButton = false
                }
            }
        }
        .onDisappear {
            showExitButton = false
        }
    }
}
