import SwiftUI

struct BroadcastControlsView: View {
    @ObservedObject var controller: SonyWifiController
    @ObservedObject var ndiController: NDIController
    @Binding var monitorSource: MonitorViewSource

    @State private var ipInput: String = "192.168.122.1"
    @State private var portInput: String = "8080"
    @State private var autoSimFallback: Bool = true
    @State private var ndiSendNameInput: String = "SonyA7R3_Control"
    @State private var selectedNdiQuality: NdiQualityPreset = .highest

    @State private var zoomDurationSec: Double = 5.0
    @State private var zoomMode: TimedZoomMode = .continuousSweep
    @State private var pulseOnMs: Int = 90
    @State private var pulseOffMs: Int = 140
    @State private var useTargetPercent: Bool = false
    @State private var targetZoomPercent: Double = 100.0

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                wifiSection
                ndiSection
                zoomSection
                exposureAndRecSection
                guidesSection
                logsSection
            }
            .padding(2)
        }
        .onChange(of: controller.state.cameraIp) { newIp in
            if !newIp.isEmpty {
                ipInput = newIp
            }
        }
        .onChange(of: controller.state.cameraPort) { newPort in
            if newPort > 0 {
                portInput = String(newPort)
            }
        }
    }

    // MARK: - 1. Connexion Wi-Fi & SSDP

    private var wifiSection: some View {
        StudioSectionCard(title: "CONNEXION WI-FI SONY a7R III") {
            HStack(spacing: 8) {
                TextField("IP Camera / Nokia", text: $ipInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(8)
                    .background(BroadcastTheme.bgControl)
                    .cornerRadius(6)
                    .font(.callout.monospaced())

                TextField("Port", text: $portInput)
                    .keyboardType(.numberPad)
                    .frame(width: 68)
                    .padding(8)
                    .background(BroadcastTheme.bgControl)
                    .cornerRadius(6)
                    .font(.callout.monospaced())
            }

            HStack(spacing: 8) {
                Button("Direct a7R III") {
                    ipInput = "192.168.122.1"
                    portInput = "8080"
                }
                .buttonStyle(StudioSmallButtonStyle())

                Button("Routeur Nokia") {
                    ipInput = "192.168.1.1"
                    portInput = "8080"
                }
                .buttonStyle(StudioSmallButtonStyle())

                Spacer()
            }

            HStack(spacing: 8) {
                Button("Connecter") {
                    let p = Int(portInput) ?? 8080
                    controller.connect(ipAddress: ipInput, port: p, autoSimFallback: autoSimFallback, runSsdpFirst: false)
                }
                .disabled(controller.state.connectionState == .connecting)
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.accentCyan))

                Button {
                    let p = Int(portInput) ?? controller.state.cameraPort
                    let ip = ipInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? controller.state.cameraIp
                        : ipInput
                    controller.connect(ipAddress: ip, port: p, autoSimFallback: false, runSsdpFirst: true)
                } label: {
                    HStack(spacing: 6) {
                        if controller.state.connectionState == .connecting {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                                .scaleEffect(0.75)
                        }
                        Text(controller.state.connectionState == .connecting ? "Scan..." : "Scan SSDP")
                    }
                }
                .disabled(controller.state.connectionState == .connecting)
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.bgControl))

                Button("Off") {
                    controller.disconnect()
                }
                .buttonStyle(StudioActionButtonStyle(tint: Color(red: 0.45, green: 0.18, blue: 0.18)))
            }

            Text(controller.state.statusText)
                .font(.caption2.monospaced())
                .foregroundColor(BroadcastTheme.badgeColor(for: controller.state.connectionState))
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Toggle("Auto Simulation", isOn: $autoSimFallback)
                    .font(.caption)
                    .tint(BroadcastTheme.accentCyan)

                Button("Simuler") {
                    controller.startSimulationMode()
                }
                .buttonStyle(StudioSmallButtonStyle())
            }

            if controller.state.batteryPercent >= 0 {
                HStack {
                    Text("Batterie: \(controller.state.batteryPercent)%")
                        .font(.caption.monospaced())
                    ProgressView(value: Double(controller.state.batteryPercent), total: 100.0)
                        .tint(controller.state.batteryPercent > 25 ? .green : .red)
                }
            }
        }
    }

    // MARK: - 2. Zoom Camera (Bluetooth BLE Sony RMT-P1BT)

    private var zoomSection: some View {
        StudioSectionCard(title: "ZOOM CAMERA BLE (SONY RMT-P1BT)") {
            // Statut & Connexion Bluetooth BLE
            HStack(spacing: 8) {
                Circle()
                    .fill(BroadcastTheme.badgeColor(for: controller.state.bleState))
                    .frame(width: 9, height: 9)

                Text(controller.state.bleStatusText)
                    .font(.caption2.monospaced())
                    .foregroundColor(BroadcastTheme.badgeColor(for: controller.state.bleState))
                    .lineLimit(1)

                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    controller.startBleScan()
                } label: {
                    HStack(spacing: 6) {
                        if controller.state.bleState == .scanning || controller.state.bleState == .connecting {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                                .scaleEffect(0.75)
                        }
                        Text(controller.state.bleState == .scanning ? "Scan BLE..." : "Scanner BLE")
                    }
                }
                .disabled(controller.state.bleState == .scanning || controller.state.bleState == .connecting)
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.accentCyan))

                Button("Off BLE") {
                    controller.disconnectBle()
                }
                .buttonStyle(StudioActionButtonStyle(tint: Color(red: 0.45, green: 0.18, blue: 0.18)))
            }

            if controller.state.bleState != .connected && !controller.state.bleDiscoveredDevices.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Boitiers BLE detectes :")
                        .font(.caption2.monospaced())
                        .foregroundColor(.gray)
                    ForEach(controller.state.bleDiscoveredDevices) { dev in
                        Button {
                            controller.connectBleDevice(id: dev.id)
                        } label: {
                            HStack {
                                Text(dev.name)
                                Spacer()
                                Text("\(dev.rssi) dBm")
                                    .foregroundColor(.gray)
                            }
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(BroadcastTheme.bgControl)
                            .cornerRadius(5)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Curseur de vitesse BLE 0x10 (lent) -> 0x7F (rapide)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Vitesse Zoom BLE")
                        .font(.caption)
                    Spacer()
                    let clampedSpeed = Int(max(0x10, min(0x7F, controller.state.bleZoomSpeed)))
                    let speedPct = Int(((Double(clampedSpeed - 0x10) / Double(0x7F - 0x10)) * 100.0).rounded())
                    Text(String(format: "0x%02X (%d%%)", controller.state.bleZoomSpeed, speedPct))
                        .font(.caption.monospaced())
                        .foregroundColor(BroadcastTheme.accentCyan)
                }
                Slider(
                    value: Binding(
                        get: { Double(controller.state.bleZoomSpeed) },
                        set: { controller.setBleZoomSpeed(UInt8($0.rounded())) }
                    ),
                    in: 16...127,
                    step: 1
                )
                .tint(BroadcastTheme.accentCyan)
            }

            HStack(spacing: 10) {
                HoldZoomButton(
                    title: "PULL-OUT (-)",
                    onStart: { controller.actZoom(direction: .out, movement: .start) },
                    onStop: { controller.actZoom(direction: .out, movement: .stop) }
                )

                HoldZoomButton(
                    title: "PUSH-IN (+)",
                    onStart: { controller.actZoom(direction: .in, movement: .start) },
                    onStop: { controller.actZoom(direction: .in, movement: .stop) }
                )
            }

            HStack(spacing: 10) {
                Button("1-Shot (-)") {
                    controller.actZoom(direction: .out, movement: .oneShot)
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.bgControl))

                Button("1-Shot (+)") {
                    controller.actZoom(direction: .in, movement: .oneShot)
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.bgControl))
            }

            Divider().background(BroadcastTheme.border)

            Text("Sequenceur Zoom Fluide (BLE)")
                .font(.caption.bold())
                .foregroundColor(BroadcastTheme.accentCyan)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Duree travelling")
                        .font(.caption)
                    Spacer()
                    Text(String(format: "%.1f s", zoomDurationSec))
                        .font(.caption.monospaced())
                }
                Slider(value: $zoomDurationSec, in: 1.0...10.0, step: 0.5)
                    .tint(BroadcastTheme.accentCyan)
            }

            Picker("Mode", selection: $zoomMode) {
                ForEach(TimedZoomMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if zoomMode == .pulseTrain {
                Stepper("Impulsion ON: \(pulseOnMs) ms", value: $pulseOnMs, in: 35...300, step: 15)
                    .font(.caption.monospaced())
                Stepper("Pause OFF: \(pulseOffMs) ms", value: $pulseOffMs, in: 40...500, step: 20)
                    .font(.caption.monospaced())
            }

            Toggle("Arret sur cible (%)", isOn: $useTargetPercent)
                .font(.caption)
                .tint(BroadcastTheme.accentCyan)

            if useTargetPercent {
                HStack {
                    Text(String(format: "Cible: %.0f%%", targetZoomPercent))
                        .font(.caption.monospaced())
                    Slider(value: $targetZoomPercent, in: 0.0...100.0, step: 5.0)
                        .tint(BroadcastTheme.accentCyan)
                }
            }

            HStack(spacing: 8) {
                Button("Push-In") {
                    controller.startTimedZoom(buildTimedZoomRequest(direction: .in))
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.accentCyan))

                Button("Pull-Out") {
                    controller.startTimedZoom(buildTimedZoomRequest(direction: .out))
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.bgControl))

                Button("STOP") {
                    controller.stopTimedZoom()
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.tallyRed))
            }
        }
    }

    private func buildTimedZoomRequest(direction: ZoomDirection) -> TimedZoomRequest {
        TimedZoomRequest(
            direction: direction,
            mode: zoomMode,
            durationSec: zoomDurationSec,
            useTargetPercent: useTargetPercent,
            targetPercent: targetZoomPercent,
            pulseOnMs: pulseOnMs,
            pulseOffMs: pulseOffMs,
            bleSpeed: controller.state.bleZoomSpeed
        )
    }

    // MARK: - 3. Exposition & Enregistrement REC

    private var exposureAndRecSection: some View {
        StudioSectionCard(title: "EXPOSITION & ENREGISTREMENT") {
            HStack(spacing: 8) {
                ExposureDropdownTile(
                    title: "ISO",
                    currentDisplay: controller.state.currentIso,
                    candidates: controller.state.isoCandidates,
                    itemDisplay: { $0 },
                    onSelect: { controller.setIsoSpeedRate($0) }
                )

                ExposureDropdownTile(
                    title: "OUV. (DIAPH)",
                    currentDisplay: "f/\(controller.state.currentFNumber)",
                    candidates: controller.state.fNumberCandidates,
                    itemDisplay: { "f/\($0)" },
                    onSelect: { controller.setFNumber($0) }
                )

                ExposureDropdownTile(
                    title: "SHUTTER",
                    currentDisplay: controller.state.currentShutterSpeed,
                    candidates: controller.state.shutterSpeedCandidates,
                    itemDisplay: { $0 },
                    onSelect: { controller.setShutterSpeed($0) }
                )
            }

            HStack(spacing: 8) {
                Button("f/ -") {
                    controller.stepFNumber(delta: -1)
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.bgControl))

                Text("OUV. f/\(controller.state.currentFNumber)")
                    .font(.caption.bold().monospaced())
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)

                Button("f/ +") {
                    controller.stepFNumber(delta: 1)
                }
                .buttonStyle(StudioActionButtonStyle(tint: BroadcastTheme.bgControl))
            }

            Button {
                if controller.state.isRecording {
                    controller.stopMovieRec()
                } else {
                    controller.startMovieRec()
                }
            } label: {
                HStack {
                    Image(systemName: controller.state.isRecording ? "stop.fill" : "record.circle.fill")
                    Text(
                        controller.state.isRecording
                        ? "STOP REC  (\(BroadcastTheme.formatDuration(controller.state.recordingElapsedSec)))"
                        : "REC (START MOVIE)"
                    )
                    .font(.headline.monospaced())
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(controller.state.isRecording ? BroadcastTheme.tallyRed : Color(red: 0.62, green: 0.12, blue: 0.12))
                .foregroundColor(.white)
                .cornerRadius(8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 4. Guides Broadcast

    private var guidesSection: some View {
        StudioSectionCard(title: "GUIDES BROADCAST & TOUCH AF") {
            HStack {
                Toggle("Safe Action 90%", isOn: $controller.guides.showSafeAction90)
                Toggle("Safe Title 80%", isOn: $controller.guides.showSafeTitle80)
            }
            .font(.caption)
            .tint(BroadcastTheme.accentCyan)

            HStack {
                Toggle("Regle des tiers", isOn: $controller.guides.showRuleOfThirds)
                Toggle("Croix centrale", isOn: $controller.guides.showCenterCrosshair)
            }
            .font(.caption)
            .tint(BroadcastTheme.accentCyan)

            if controller.state.touchAFSet {
                Button("Annuler Touch AF") {
                    controller.cancelTouchAFPosition()
                }
                .buttonStyle(StudioSmallButtonStyle())
            }
        }
    }

    // MARK: - 1b. NDI Studio (vMix Send / Receive + MP4 REC)

    private var ndiSection: some View {
        StudioSectionCard(title: "NDI STUDIO (vMix SEND / RECEIVE + MP4)") {
            HStack {
                Text("NDI Send (Vers vMix)")
                    .font(.caption2.bold().monospaced())
                    .foregroundColor(.gray)
                Spacer()
                Text(ndiController.state.sendActive ? "TX ACTIF" : "TX OFF")
                    .font(.caption2.bold().monospaced())
                    .foregroundColor(ndiController.state.sendActive ? BroadcastTheme.afGreen : .gray)
            }

            HStack(spacing: 8) {
                TextField("Nom source NDI", text: $ndiSendNameInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
                    .background(BroadcastTheme.bgControl)
                    .cornerRadius(6)
                    .font(.caption.monospaced())

                Button(ndiController.state.sendActive ? "Stop TX" : "Publier NDI") {
                    if ndiController.state.sendActive {
                        ndiController.stopSend()
                    } else {
                        ndiController.startSend(sourceName: ndiSendNameInput)
                    }
                }
                .buttonStyle(StudioActionButtonStyle(
                    tint: ndiController.state.sendActive ? BroadcastTheme.tallyRed : BroadcastTheme.accentCyan
                ))
                .frame(width: 118)
            }

            Text(ndiController.state.sendStatusText)
                .font(.caption2.monospaced())
                .foregroundColor(.gray)

            Divider().background(BroadcastTheme.border)

            HStack {
                Text("NDI Receive (Retour vMix)")
                    .font(.caption2.bold().monospaced())
                    .foregroundColor(.gray)
                Spacer()
                Button("Rafraichir") {
                    ndiController.refreshSources()
                }
                .buttonStyle(StudioSmallButtonStyle())
            }

            if ndiController.state.availableSources.isEmpty {
                Text("Aucune source NDI detectee (verifiez Wi-Fi / mDNS).")
                    .font(.caption2.monospaced())
                    .foregroundColor(.gray)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(BroadcastTheme.bgControl)
                    .cornerRadius(6)
            } else {
                Picker("Source NDI", selection: Binding(
                    get: { ndiController.state.selectedSource },
                    set: { ndiController.selectSource($0) }
                )) {
                    ForEach(ndiController.state.availableSources, id: \.self) { src in
                        Text(src).tag(src)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(BroadcastTheme.bgControl)
                .cornerRadius(6)
                .tint(.white)
            }

            HStack(spacing: 8) {
                Picker("Qualite", selection: $selectedNdiQuality) {
                    ForEach(NdiQualityPreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("Mute", isOn: Binding(
                    get: { ndiController.state.isMuted },
                    set: { ndiController.setMuted($0) }
                ))
                .labelsHidden()
                .tint(BroadcastTheme.amber)

                Text(ndiController.state.isMuted ? "MUTE" : "SON")
                    .font(.caption2.bold().monospaced())
                    .foregroundColor(ndiController.state.isMuted ? BroadcastTheme.amber : BroadcastTheme.afGreen)
            }

            HStack(spacing: 8) {
                Button(ndiController.state.receiveActive ? "Stop RX" : "Recevoir") {
                    if ndiController.state.receiveActive {
                        ndiController.stopReceive()
                    } else {
                        ndiController.startReceive(
                            sourceName: ndiController.state.selectedSource,
                            quality: selectedNdiQuality
                        )
                        monitorSource = .ndiReturn
                    }
                }
                .buttonStyle(StudioActionButtonStyle(
                    tint: ndiController.state.receiveActive ? BroadcastTheme.tallyRed : BroadcastTheme.afGreen
                ))

                Button(monitorSource == .ndiReturn ? "Voir Camera" : "Voir Retour") {
                    monitorSource = (monitorSource == .ndiReturn) ? .cameraLiveview : .ndiReturn
                }
                .buttonStyle(StudioActionButtonStyle(tint: Color.blue.opacity(0.75)))
            }

            Text(ndiController.state.receiveStatusText)
                .font(.caption2.monospaced())
                .foregroundColor(.gray)

            Divider().background(BroadcastTheme.border)

            Button {
                if ndiController.state.isRecordingMp4 {
                    ndiController.stopRecordingMp4()
                } else {
                    ndiController.startRecordingMp4()
                }
            } label: {
                HStack {
                    Image(systemName: ndiController.state.isRecordingMp4 ? "stop.circle.fill" : "record.circle")
                    Text(ndiController.state.isRecordingMp4
                         ? "STOP REC MP4 (\(BroadcastTheme.formatDuration(ndiController.state.recordingElapsedSec)))"
                         : "● REC NDI (.mp4 -> Photos)")
                }
                .font(.caption.bold().monospaced())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    ndiController.state.isRecordingMp4
                    ? BroadcastTheme.tallyRed
                    : (ndiController.state.receiveActive ? Color(red: 0.62, green: 0.12, blue: 0.12) : BroadcastTheme.bgControl)
                )
                .foregroundColor(.white)
                .cornerRadius(7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!ndiController.state.receiveActive && !ndiController.state.isRecordingMp4)

            if !ndiController.state.lastRecordingStatus.isEmpty {
                Text(ndiController.state.lastRecordingStatus)
                    .font(.caption2.monospaced())
                    .foregroundColor(ndiController.state.isRecordingMp4 ? BroadcastTheme.tallyRed : .white.opacity(0.85))
            }

            if !ndiController.state.recentLogs.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(ndiController.state.recentLogs.suffix(8).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundColor(.white.opacity(0.8))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: 68)
                .padding(6)
                .background(Color.black.opacity(0.35))
                .cornerRadius(6)
            }
        }
    }

    // MARK: - 5. Journal JSON-RPC

    private var logsSection: some View {
        StudioSectionCard(title: "JOURNAL JSON-RPC & FLUX") {
            Text("Trames: \(controller.state.framesReceived) | Resyncs: \(controller.state.resyncCount)")
                .font(.caption2.monospaced())
                .foregroundColor(.gray)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(controller.state.recentLogs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2.monospaced())
                            .foregroundColor(.white.opacity(0.85))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(height: 110)
            .padding(6)
            .background(Color.black.opacity(0.35))
            .cornerRadius(6)
        }
    }
}

// MARK: - Composants reutilisables Studio

private struct StudioSectionCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.bold().monospaced())
                .foregroundColor(BroadcastTheme.accentCyan)

            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BroadcastTheme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(BroadcastTheme.border, lineWidth: 1)
        )
    }
}

private struct HoldZoomButton: View {
    let title: String
    let onStart: () -> Void
    let onStop: () -> Void

    @State private var isPressed = false

    var body: some View {
        Text(title)
            .font(.caption.bold().monospaced())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(isPressed ? BroadcastTheme.accentCyan : BroadcastTheme.bgControl)
            .foregroundColor(.white)
            .cornerRadius(7)
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(BroadcastTheme.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isPressed {
                            isPressed = true
                            onStart()
                        }
                    }
                    .onEnded { _ in
                        if isPressed {
                            isPressed = false
                            onStop()
                        }
                    }
            )
            .onDisappear {
                if isPressed {
                    isPressed = false
                    onStop()
                }
            }
    }
}

private struct ExposureDropdownTile: View {
    let title: String
    let currentDisplay: String
    let candidates: [String]
    let itemDisplay: (String) -> String
    let onSelect: (String) -> Void

    private var uniqueCandidates: [String] {
        var seen = Set<String>()
        return candidates.filter {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && seen.insert($0).inserted
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2.bold().monospaced())
                .foregroundColor(.gray)
                .lineLimit(1)

            Menu {
                ForEach(uniqueCandidates, id: \.self) { candidate in
                    Button {
                        onSelect(candidate)
                    } label: {
                        if itemDisplay(candidate) == currentDisplay {
                            Label(itemDisplay(candidate), systemImage: "checkmark")
                        } else {
                            Text(itemDisplay(candidate))
                        }
                    }
                    .buttonStyle(.plain)
                    .id("\(title)_\(candidate)")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(currentDisplay)
                        .font(.callout.bold().monospaced())
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(BroadcastTheme.accentCyan)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .padding(.vertical, 9)
                .background(BroadcastTheme.bgControl)
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(BroadcastTheme.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity)
    }
}

private struct StudioActionButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.bold().monospaced())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(tint.opacity(configuration.isPressed ? 0.72 : 1.0))
            .foregroundColor(.white)
            .cornerRadius(6)
            .contentShape(Rectangle())
    }
}

private struct StudioSmallButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption2.monospaced())
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(BroadcastTheme.bgControl.opacity(configuration.isPressed ? 0.65 : 1.0))
            .foregroundColor(.white)
            .cornerRadius(5)
            .contentShape(Rectangle())
    }
}
