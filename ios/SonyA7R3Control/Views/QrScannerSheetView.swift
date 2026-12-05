import AVFoundation
import SwiftUI
import UIKit

struct WifiQrCredentials: Equatable, Sendable {
    let ssid: String
    let password: String
}

enum WifiQrParser {
    /// Parse les QR Codes Wi-Fi standard (`WIFI:S:<SSID>;T:WPA;P:<PASSWORD>;;`)
    /// et Sony Alpha (`W01:S:<SSID>;P:<PASSWORD>;...`) tout en preservant les `:`
    /// presents dans les SSID Sony (`DIRECT-xxxx:ILCE-7RM3`).
    static func parse(_ rawPayload: String) -> WifiQrCredentials? {
        let trimmed = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var body = trimmed
        let upper = body.uppercased()
        if upper.hasPrefix("WIFI:") {
            body = String(body.dropFirst(5))
        } else if upper.hasPrefix("W01:") {
            body = String(body.dropFirst(4))
        } else if let sRange = body.range(of: "S:", options: .caseInsensitive) {
            body = String(body[sRange.lowerBound...])
        } else {
            return nil
        }

        var ssid: String?
        var password = ""

        for token in splitUnescapedSemicolons(body) {
            guard !token.isEmpty, let colonIdx = token.firstIndex(of: ":") else { continue }
            let key = token[..<colonIdx].uppercased()
            let rawValue = String(token[token.index(after: colonIdx)...])
            let value = unescapeQrValue(rawValue)

            switch key {
            case "S":
                ssid = value
            case "P":
                password = value
            default:
                break
            }
        }

        guard let finalSsid = ssid, !finalSsid.isEmpty else {
            return nil
        }
        return WifiQrCredentials(ssid: finalSsid, password: password)
    }

    private static func splitUnescapedSemicolons(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var escaped = false

        for ch in text {
            if escaped {
                current.append("\\")
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == ";" {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func unescapeQrValue(_ value: String) -> String {
        var out = ""
        var escaped = false
        for ch in value {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped {
            out.append("\\")
        }
        return out
    }
}

struct QrScannerSheetView: View {
    let slotNumber: Int
    let customName: String
    let onScannedCredentials: (WifiQrCredentials) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var feedbackMessage = "Visez le QR Code Wi-Fi sur l'ecran de la Sony a7R III (Menu Reseau -> Ctrl avec smartphone)."
    @State private var isWarning = false
    @State private var permissionDenied = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                QrCameraCaptureView(
                    onCodeDetected: { rawValue in
                        if let creds = WifiQrParser.parse(rawValue) {
                            onScannedCredentials(creds)
                            dismiss()
                        } else {
                            isWarning = true
                            feedbackMessage = "QR detecte mais format Wi-Fi/Sony non reconnu (\(rawValue.prefix(24))...)."
                        }
                    },
                    onError: { errMsg, denied in
                        isWarning = true
                        permissionDenied = denied
                        feedbackMessage = errMsg
                    }
                )
                .ignoresSafeArea()

                // Cadre de visee QR
                RoundedRectangle(cornerRadius: 16)
                    .stroke(isWarning ? BroadcastTheme.amber : BroadcastTheme.accentCyan, lineWidth: 2.5)
                    .frame(width: 240, height: 240)
                    .allowsHitTesting(false)

                VStack {
                    Spacer()

                    VStack(spacing: 10) {
                        Text(feedbackMessage)
                            .font(.caption.monospaced())
                            .foregroundColor(isWarning ? BroadcastTheme.amber : .white)
                            .multilineTextAlignment(.center)

                        if permissionDenied {
                            Button("Ouvrir Reglages Camera") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .font(.caption.bold().monospaced())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(BroadcastTheme.accentCyan)
                            .foregroundColor(.black)
                            .cornerRadius(6)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity)
                    .background(Color.black.opacity(0.72))
                }
            }
            .navigationTitle("Scanner QR - \(customName) (CAM \(slotNumber))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") {
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct QrCameraCaptureView: UIViewRepresentable {
    let onCodeDetected: (String) -> Void
    let onError: (String, Bool) -> Void

    func makeCoordinator() -> QrCaptureCoordinator {
        QrCaptureCoordinator()
    }

    func makeUIView(context: Context) -> QrPreviewContainerView {
        let view = QrPreviewContainerView()
        view.backgroundColor = .black
        let coordinator = context.coordinator
        coordinator.onCodeDetected = { raw in
            Task { @MainActor in
                onCodeDetected(raw)
            }
        }
        coordinator.onError = { msg, denied in
            Task { @MainActor in
                onError(msg, denied)
            }
        }
        coordinator.attachAndStart(in: view)
        return view
    }

    func updateUIView(_ uiView: QrPreviewContainerView, context: Context) {
    }

    static func dismantleUIView(_ uiView: QrPreviewContainerView, coordinator: QrCaptureCoordinator) {
        coordinator.stop()
    }
}

private final class QrPreviewContainerView: UIView {
    var previewLayer: AVCaptureVideoPreviewLayer?

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer?.frame = bounds
    }
}

private final class QrCaptureCoordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    var onCodeDetected: (@Sendable (String) -> Void)?
    var onError: (@Sendable (String, Bool) -> Void)?

    private let sessionQueue = DispatchQueue(label: "com.mimo.sonya7r3.qr.session")
    private let session = AVCaptureSession()
    private var isConfigured = false
    private var consumedValidScan = false
    private var lastInvalidCode = ""
    private var lastInvalidTime: CFTimeInterval = 0

    func attachAndStart(in containerView: QrPreviewContainerView) {
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = containerView.bounds
        containerView.layer.addSublayer(layer)
        containerView.previewLayer = layer

        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            startSessionAsync()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.startSessionAsync()
                } else {
                    self.onError?("Acces Camera refuse pour scanner le QR Code.", true)
                }
            }
        default:
            onError?("Autorisez la Camera dans Reglages iOS pour scanner le QR Code.", true)
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func startSessionAsync() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                        ?? AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device) else {
                    self.onError?("Camera arriere indisponible sur cet appareil.", false)
                    return
                }

                self.session.beginConfiguration()
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                } else {
                    self.session.commitConfiguration()
                    self.onError?("Impossible d'ouvrir l'entree video Camera.", false)
                    return
                }

                let output = AVCaptureMetadataOutput()
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
                    if output.availableMetadataObjectTypes.contains(.qr) {
                        output.metadataObjectTypes = [.qr]
                    }
                } else {
                    self.session.commitConfiguration()
                    self.onError?("Impossible d'activer le lecteur QR AVFoundation.", false)
                    return
                }

                self.session.commitConfiguration()
                self.isConfigured = true
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !consumedValidScan,
              let codeObj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              codeObj.type == .qr,
              let raw = codeObj.stringValue else {
            return
        }

        if WifiQrParser.parse(raw) != nil {
            consumedValidScan = true
            stop()
            onCodeDetected?(raw)
        } else {
            let now = CFAbsoluteTimeGetCurrent()
            if raw != lastInvalidCode || (now - lastInvalidTime) > 1.5 {
                lastInvalidCode = raw
                lastInvalidTime = now
                onCodeDetected?(raw)
            }
        }
    }
}
