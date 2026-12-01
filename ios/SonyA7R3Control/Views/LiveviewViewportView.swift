import SwiftUI

struct LiveviewViewportView: View {
    @ObservedObject var controller: SonyWifiController

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Color.black

                GeometryReader { outerGeo in
                    let fitted = fit16by9(in: outerGeo.size)
                    ZStack {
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
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                guard fitted.width > 1, fitted.height > 1 else { return }
                                let normX = max(0.0, min(100.0, (value.location.x / fitted.width) * 100.0))
                                let normY = max(0.0, min(100.0, (value.location.y / fitted.height) * 100.0))
                                controller.setTouchAFPosition(normX: normX, normY: normY)
                            }
                    )
                    .position(x: outerGeo.size.width * 0.5, y: outerGeo.size.height * 0.5)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(
                        controller.state.isRecording ? BroadcastTheme.tallyRed : BroadcastTheme.border,
                        lineWidth: controller.state.isRecording ? 2.5 : 1.0
                    )
            )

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
        }
        .padding(10)
        .background(BroadcastTheme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(BroadcastTheme.border, lineWidth: 1)
        )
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
