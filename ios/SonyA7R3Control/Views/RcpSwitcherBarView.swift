import SwiftUI

struct RcpSwitcherBarView: View {
    @ObservedObject var rcpManager: RcpCameraManager
    let autoSimFallback: Bool

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showingConfigSheet = false

    private var gridColumns: [GridItem] {
        let isWide = (verticalSizeClass == .compact || horizontalSizeClass == .regular)
        let count = isWide ? 6 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 6), count: count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("RCP 6 CAMERAS")
                    .font(.caption2.bold().monospaced())
                    .foregroundColor(BroadcastTheme.accentCyan)

                Text(rcpManager.statusBanner)
                    .font(.caption2.monospaced())
                    .foregroundColor(rcpManager.isSwitching ? BroadcastTheme.amber : .gray)
                    .lineLimit(1)

                Spacer()

                if rcpManager.wifiEntitlementHintVisible {
                    Button("Reglages Wi-Fi") {
                        rcpManager.openIosWifiSettings()
                    }
                    .font(.caption2.bold().monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(BroadcastTheme.amber.opacity(0.22))
                    .foregroundColor(BroadcastTheme.amber)
                    .cornerRadius(5)
                    .buttonStyle(.plain)
                }

                Button {
                    showingConfigSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 11))
                        Text("Config 6 Cam")
                            .font(.caption2.bold().monospaced())
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.32))
                    .foregroundColor(.white)
                    .cornerRadius(5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(BroadcastTheme.accentCyan.opacity(0.45), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            LazyVGrid(columns: gridColumns, spacing: 6) {
                ForEach(0..<rcpManager.slots.count, id: \.self) { index in
                    let slot = rcpManager.slots[index]
                    let runtime = index < rcpManager.runtimeStates.count
                        ? rcpManager.runtimeStates[index]
                        : RcpSlotRuntimeStatus()

                    Button {
                        rcpManager.switchToSlot(index, autoSimFallback: autoSimFallback)
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(dotColor(for: runtime.state))
                                .frame(width: 7, height: 7)

                            Text(slot.customName)
                                .font(.caption2.bold().monospaced())
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)

                            Spacer(minLength: 2)

                            Text(runtime.state.shortTag)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(tagColor(for: runtime.state))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(backgroundColor(for: runtime.state))
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(borderColor(for: runtime.state), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id("rcp_slot_btn_\(index)")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(BroadcastTheme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BroadcastTheme.border, lineWidth: 1)
        )
        .sheet(isPresented: $showingConfigSheet) {
            RcpConfigSheetView(rcpManager: rcpManager, autoSimFallback: autoSimFallback)
        }
    }

    private func dotColor(for st: RcpSlotState) -> Color {
        switch st {
        case .active:       return BroadcastTheme.afGreen
        case .connecting:   return BroadcastTheme.amber
        case .error:        return BroadcastTheme.tallyRed
        case .offline:      return .gray
        case .unconfigured: return .gray.opacity(0.45)
        }
    }

    private func tagColor(for st: RcpSlotState) -> Color {
        switch st {
        case .active:       return BroadcastTheme.afGreen
        case .connecting:   return BroadcastTheme.amber
        case .error:        return BroadcastTheme.tallyRed
        case .offline:      return .white.opacity(0.65)
        case .unconfigured: return .gray
        }
    }

    private func backgroundColor(for st: RcpSlotState) -> Color {
        switch st {
        case .active:       return BroadcastTheme.afGreen.opacity(0.18)
        case .connecting:   return BroadcastTheme.amber.opacity(0.20)
        case .error:        return BroadcastTheme.tallyRed.opacity(0.20)
        case .offline:      return BroadcastTheme.bgControl
        case .unconfigured: return BroadcastTheme.bgControl.opacity(0.55)
        }
    }

    private func borderColor(for st: RcpSlotState) -> Color {
        switch st {
        case .active:       return BroadcastTheme.afGreen.opacity(0.75)
        case .connecting:   return BroadcastTheme.amber
        case .error:        return BroadcastTheme.tallyRed.opacity(0.75)
        case .offline, .unconfigured:
            return BroadcastTheme.border
        }
    }
}

private struct QrScanTarget: Identifiable {
    let id: Int
}

private struct RcpConfigSheetView: View {
    @ObservedObject var rcpManager: RcpCameraManager
    let autoSimFallback: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var editableSlots: [RcpCameraSlot] = RcpCameraSlot.makeDefaultSlots()
    @State private var showPasswords: Bool = false
    @State private var qrScanTarget: QrScanTarget?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Configurez jusqu'a 6 Sony a7R III (sauvegarde permanente dans cameras_config.json).")
                        .font(.caption.monospaced())
                        .foregroundColor(.gray)

                    Toggle("Afficher mots de passe Wi-Fi", isOn: $showPasswords)
                        .font(.caption)
                        .tint(BroadcastTheme.accentCyan)

                    ForEach(0..<editableSlots.count, id: \.self) { idx in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text("CAM \(idx + 1)")
                                    .font(.caption.bold().monospaced())
                                    .foregroundColor(BroadcastTheme.accentCyan)
                                Spacer()
                                Button {
                                    qrScanTarget = QrScanTarget(id: idx)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "qrcode.viewfinder")
                                            .font(.system(size: 11, weight: .semibold))
                                        Text("Scanner QR")
                                    }
                                    .font(.caption2.bold().monospaced())
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(BroadcastTheme.accentCyan.opacity(0.22))
                                    .foregroundColor(BroadcastTheme.accentCyan)
                                    .cornerRadius(5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button("Activer") {
                                    rcpManager.updateSlots(editableSlots)
                                    rcpManager.switchToSlot(idx, autoSimFallback: autoSimFallback)
                                    dismiss()
                                }
                                .font(.caption2.bold().monospaced())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(BroadcastTheme.afGreen.opacity(0.25))
                                .foregroundColor(BroadcastTheme.afGreen)
                                .cornerRadius(5)
                                .buttonStyle(.plain)
                            }

                            TextField("Nom personnalise", text: $editableSlots[idx].customName)
                                .padding(8)
                                .background(BroadcastTheme.bgControl)
                                .cornerRadius(6)
                                .font(.callout.monospaced())

                            TextField("SSID Wi-Fi (ex: DIRECT-xxxx:ILCE-7RM3)", text: $editableSlots[idx].ssid)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(8)
                                .background(BroadcastTheme.bgControl)
                                .cornerRadius(6)
                                .font(.callout.monospaced())

                            if showPasswords {
                                TextField("Mot de passe Wi-Fi", text: $editableSlots[idx].password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .padding(8)
                                    .background(BroadcastTheme.bgControl)
                                    .cornerRadius(6)
                                    .font(.callout.monospaced())
                            } else {
                                SecureField("Mot de passe Wi-Fi", text: $editableSlots[idx].password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .padding(8)
                                    .background(BroadcastTheme.bgControl)
                                    .cornerRadius(6)
                                    .font(.callout.monospaced())
                            }

                            HStack(spacing: 8) {
                                TextField("IP (192.168.122.1)", text: $editableSlots[idx].ipAddress)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                    .padding(8)
                                    .background(BroadcastTheme.bgControl)
                                    .cornerRadius(6)
                                    .font(.callout.monospaced())

                                TextField("Port", value: $editableSlots[idx].port, format: .number)
                                    .keyboardType(.numberPad)
                                    .frame(width: 78)
                                    .padding(8)
                                    .background(BroadcastTheme.bgControl)
                                    .cornerRadius(6)
                                    .font(.callout.monospaced())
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
                }
                .padding(12)
            }
            .background(BroadcastTheme.bgRoot.ignoresSafeArea())
            .navigationTitle("Config 6 Cameras RCP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sauvegarder") {
                        rcpManager.updateSlots(editableSlots)
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            editableSlots = rcpManager.slots
        }
        .sheet(item: $qrScanTarget) { target in
            if target.id >= 0, target.id < editableSlots.count {
                QrScannerSheetView(
                    slotNumber: target.id + 1,
                    customName: editableSlots[target.id].customName
                ) { creds in
                    editableSlots[target.id].ssid = creds.ssid
                    if !creds.password.isEmpty {
                        editableSlots[target.id].password = creds.password
                    }
                }
            }
        }
    }
}
