import Combine
import Foundation
import NetworkExtension
import UIKit

/// Gestionnaire RCP 6 cameras iOS :
/// - Sauvegarde permanente des 6 emplacements (CAM 1..6) dans Documents/cameras_config.json
/// - Basculement Wi-Fi via NEHotspotConfigurationManager (si profil signe avec HotspotConfiguration)
///   avec repli fluide vers IP routeur ou Reglages Wi-Fi + reprise auto au retour dans l'app
/// - Reconnexion automatique SSDP/HTTP, listes Diaph/ISO/Shutter et flux Liveview (et NDI Send)
@MainActor
final class RcpCameraManager: ObservableObject {
    @Published private(set) var slots: [RcpCameraSlot] = RcpCameraSlot.makeDefaultSlots()
    @Published private(set) var runtimeStates: [RcpSlotRuntimeStatus] = []
    @Published private(set) var activeSlotIndex: Int?
    @Published private(set) var switchingSlotIndex: Int?
    @Published private(set) var isSwitching: Bool = false
    @Published private(set) var statusBanner: String = "Mode RCP pret (CAM 1..6)"
    @Published private(set) var wifiEntitlementHintVisible: Bool = false

    private weak var controller: SonyWifiController?
    private var stateCancellable: AnyCancellable?
    private var foregroundCancellable: AnyCancellable?
    private var switchTask: Task<Void, Never>?
    private var switchGeneration: UInt64 = 0
    private var awaitingManualWifiSlotIndex: Int?
    private var awaitingManualWifiAutoSim: Bool = true

    private struct PersistedRcpConfig: Codable {
        var version: Int = 1
        var lastActiveSlot: Int?
        var cameras: [RcpCameraSlot]
    }

    private enum WifiSwitchOutcome: Sendable {
        case connected
        case alreadyAssociated
        case manualSettingsRequired(String)
        case failed(String)
    }

    init() {
        loadConfig()
        refreshIdleRuntimeStates()

        foregroundCancellable = NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleAppDidBecomeActive()
            }
    }

    func attach(controller: SonyWifiController) {
        guard self.controller !== controller else { return }
        self.controller = controller

        stateCancellable = controller.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] camState in
                self?.syncActiveSlotWithCameraState(camState)
            }
    }

    func updateSlots(_ updatedSlots: [RcpCameraSlot]) {
        var normalized = RcpCameraSlot.makeDefaultSlots()
        for i in 0..<min(6, updatedSlots.count) {
            var s = updatedSlots[i]
            s.slotNumber = i + 1
            let trimmedName = s.customName.trimmingCharacters(in: .whitespacesAndNewlines)
            s.customName = trimmedName.isEmpty ? "CAM \(i + 1)" : trimmedName
            s.ssid = s.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedIp = s.ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            s.ipAddress = trimmedIp.isEmpty ? "192.168.122.1" : trimmedIp
            s.port = max(1, min(65535, s.port))
            normalized[i] = s
        }
        slots = normalized
        refreshIdleRuntimeStates()
        statusBanner = "Configuration 6 cameras sauvegardee."
        saveConfig()
    }

    func switchToSlot(_ slotIndex: Int, autoSimFallback: Bool) {
        guard slotIndex >= 0, slotIndex < slots.count else { return }
        guard let controller else { return }

        switchTask?.cancel()
        switchGeneration &+= 1
        let myGen = switchGeneration
        awaitingManualWifiSlotIndex = nil
        wifiEntitlementHintVisible = false

        let slot = slots[slotIndex]
        switchingSlotIndex = slotIndex
        isSwitching = true
        statusBanner = "Basculement vers \(slot.customName)..."

        for idx in 0..<runtimeStates.count {
            if idx == slotIndex {
                runtimeStates[idx] = RcpSlotRuntimeStatus(state: .connecting, detail: "Connexion en cours...")
            } else if idx == activeSlotIndex {
                let s = slots[idx]
                runtimeStates[idx] = RcpSlotRuntimeStatus(
                    state: s.ssid.isEmpty ? .unconfigured : .offline,
                    detail: "Hors ligne"
                )
            }
        }

        switchTask = Task { @MainActor [weak self, weak controller] in
            guard let self, let controller else { return }
            await self.performSwitch(
                slotIndex: slotIndex,
                slot: slot,
                autoSimFallback: autoSimFallback,
                generation: myGen,
                controller: controller
            )
        }
    }

    func openIosWifiSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - Execution du basculement

    private func performSwitch(
        slotIndex: Int,
        slot: RcpCameraSlot,
        autoSimFallback: Bool,
        generation: UInt64,
        controller: SonyWifiController
    ) async {
        func isCancelled() -> Bool {
            Task.isCancelled || self.switchGeneration != generation
        }

        // 1. Deconnexion propre de la camera precedente
        runtimeStates[slotIndex] = RcpSlotRuntimeStatus(state: .connecting, detail: "Arret session en cours...")
        statusBanner = "\(slot.customName) : arret camera precedente..."
        controller.logExternal("[RCP] Basculement vers \(slot.customName) -> deconnexion session en cours.")
        controller.disconnect()

        try? await Task.sleep(nanoseconds: 200_000_000)
        if isCancelled() { return }

        // 2. Basculement Wi-Fi iOS via NEHotspotConfigurationManager si un SSID est configure
        if !slot.ssid.isEmpty {
            runtimeStates[slotIndex] = RcpSlotRuntimeStatus(state: .connecting, detail: "Wi-Fi -> \(slot.ssid)")
            statusBanner = "\(slot.customName) : Wi-Fi \(slot.ssid)..."
            controller.logExternal("[RCP Wi-Fi] Tentative basculement vers \(slot.ssid)...")

            let wifiOutcome = await Self.applyWifiHotspot(ssid: slot.ssid, password: slot.password)
            if isCancelled() { return }

            switch wifiOutcome {
            case .connected:
                controller.logExternal("[RCP Wi-Fi] Associe a \(slot.ssid), attente DHCP \(slot.ipAddress)...")
                runtimeStates[slotIndex] = RcpSlotRuntimeStatus(
                    state: .connecting,
                    detail: "Attente IP \(slot.ipAddress)..."
                )
                statusBanner = "\(slot.customName) : attente DHCP \(slot.ipAddress)..."
                _ = await Self.waitForCameraIpReachable(host: slot.ipAddress, port: slot.port, timeoutSec: 4.5)

            case .alreadyAssociated:
                controller.logExternal("[RCP Wi-Fi] Deja associe a \(slot.ssid).")
                _ = await Self.waitForCameraIpReachable(host: slot.ipAddress, port: slot.port, timeoutSec: 2.0)

            case .manualSettingsRequired(let msg):
                wifiEntitlementHintVisible = true
                awaitingManualWifiSlotIndex = slotIndex
                awaitingManualWifiAutoSim = autoSimFallback
                statusBanner = msg
                controller.logExternal("[RCP Wi-Fi] \(msg)")
                // Teste tout de meme si la camera repond deja (ex: routeur multi-IP ou switch manuel)
                _ = await Self.waitForCameraIpReachable(host: slot.ipAddress, port: slot.port, timeoutSec: 1.5)

            case .failed(let msg):
                controller.logExternal("[RCP Wi-Fi] \(msg)")
                if !autoSimFallback {
                    runtimeStates[slotIndex] = RcpSlotRuntimeStatus(state: .error, detail: msg)
                    activeSlotIndex = slotIndex
                    switchingSlotIndex = nil
                    isSwitching = false
                    statusBanner = "\(slot.customName) : \(msg)"
                    return
                }
            }
        } else {
            controller.logExternal("[RCP] \(slot.customName) : SSID vide, connexion IP directe \(slot.ipAddress):\(slot.port).")
        }

        if isCancelled() { return }

        // 3. Relance SSDP + scan HTTP local + listes Diaph/ISO/Shutter + flux Liveview
        runtimeStates[slotIndex] = RcpSlotRuntimeStatus(state: .connecting, detail: "SSDP + API Sony...")
        statusBanner = "\(slot.customName) : connexion Sony & Liveview..."
        controller.connect(
            ipAddress: slot.ipAddress,
            port: slot.port,
            autoSimFallback: autoSimFallback,
            runSsdpFirst: true
        )

        // 4. Attend la stabilisation de la connexion (max 10s)
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if isCancelled() { return }
            let st = controller.state.connectionState
            if st == .connected {
                awaitingManualWifiSlotIndex = nil
                wifiEntitlementHintVisible = false
                runtimeStates[slotIndex] = RcpSlotRuntimeStatus(
                    state: .active,
                    detail: "Active (\(controller.state.cameraIp))"
                )
                activeSlotIndex = slotIndex
                switchingSlotIndex = nil
                isSwitching = false
                statusBanner = "\(slot.customName) ACTIVE (\(controller.state.cameraIp))"
                saveConfig()
                return
            } else if st == .simulated {
                runtimeStates[slotIndex] = RcpSlotRuntimeStatus(state: .active, detail: "Active (Sim)")
                activeSlotIndex = slotIndex
                switchingSlotIndex = nil
                isSwitching = false
                statusBanner = "\(slot.customName) ACTIVE (Simulation)"
                saveConfig()
                return
            } else if st == .disconnected {
                runtimeStates[slotIndex] = RcpSlotRuntimeStatus(state: .offline, detail: "Hors ligne")
                activeSlotIndex = slotIndex
                switchingSlotIndex = nil
                isSwitching = false
                statusBanner = "\(slot.customName) hors ligne"
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        activeSlotIndex = slotIndex
        switchingSlotIndex = nil
        isSwitching = false
        statusBanner = "\(slot.customName) : connexion en cours"
    }

    private func handleAppDidBecomeActive() {
        guard let pendingIdx = awaitingManualWifiSlotIndex,
              pendingIdx >= 0, pendingIdx < slots.count,
              !isSwitching,
              let controller else {
            return
        }
        // Quand l'utilisateur revient des Reglages Wi-Fi iOS, relance la decouverte sur le slot cible
        if controller.state.connectionState != .connected {
            let slot = slots[pendingIdx]
            awaitingManualWifiSlotIndex = nil
            statusBanner = "Retour app -> reconnexion \(slot.customName)..."
            controller.connect(
                ipAddress: slot.ipAddress,
                port: slot.port,
                autoSimFallback: awaitingManualWifiAutoSim,
                runSsdpFirst: true
            )
        }
    }

    private func syncActiveSlotWithCameraState(_ camState: CameraState) {
        guard !isSwitching, let activeIdx = activeSlotIndex, activeIdx >= 0, activeIdx < runtimeStates.count else {
            return
        }
        switch camState.connectionState {
        case .connected:
            wifiEntitlementHintVisible = false
            runtimeStates[activeIdx] = RcpSlotRuntimeStatus(state: .active, detail: "Active (\(camState.cameraIp))")
        case .simulated:
            runtimeStates[activeIdx] = RcpSlotRuntimeStatus(state: .active, detail: "Active (Sim)")
        case .connecting:
            runtimeStates[activeIdx] = RcpSlotRuntimeStatus(state: .connecting, detail: "Connexion...")
        case .disconnected:
            runtimeStates[activeIdx] = RcpSlotRuntimeStatus(state: .offline, detail: "Hors ligne")
        }
    }

    private func refreshIdleRuntimeStates() {
        if runtimeStates.count != slots.count {
            runtimeStates = Array(repeating: RcpSlotRuntimeStatus(), count: slots.count)
        }
        for i in 0..<slots.count {
            if i != activeSlotIndex && i != switchingSlotIndex {
                let s = slots[i]
                runtimeStates[i] = RcpSlotRuntimeStatus(
                    state: s.ssid.isEmpty ? .unconfigured : .offline,
                    detail: s.ssid.isEmpty ? "SSID non configure" : "Pret (\(s.ssid))"
                )
            }
        }
    }

    // MARK: - Persistance JSON (Documents/cameras_config.json)

    private var configFileUrl: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("cameras_config.json")
    }

    private func saveConfig() {
        guard let url = configFileUrl else { return }
        let payload = PersistedRcpConfig(
            version: 1,
            lastActiveSlot: activeSlotIndex,
            cameras: slots
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func loadConfig() {
        guard let url = configFileUrl,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedRcpConfig.self, from: data) else {
            slots = RcpCameraSlot.makeDefaultSlots()
            saveConfig()
            return
        }

        var normalized = RcpCameraSlot.makeDefaultSlots()
        for i in 0..<min(6, decoded.cameras.count) {
            var s = decoded.cameras[i]
            s.slotNumber = i + 1
            if s.customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                s.customName = "CAM \(i + 1)"
            }
            if s.ipAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                s.ipAddress = "192.168.122.1"
            }
            s.port = max(1, min(65535, s.port))
            normalized[i] = s
        }
        slots = normalized
    }

    // MARK: - Helpers reseau Wi-Fi iOS (hors @MainActor)

    private nonisolated static func applyWifiHotspot(
        ssid: String,
        password: String
    ) async -> WifiSwitchOutcome {
        let config: NEHotspotConfiguration
        if password.isEmpty {
            config = NEHotspotConfiguration(ssid: ssid)
        } else {
            config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        }
        config.joinOnce = false

        return await withCheckedContinuation { continuation in
            NEHotspotConfigurationManager.shared.apply(config) { error in
                guard let nsErr = error as NSError? else {
                    continuation.resume(returning: .connected)
                    return
                }

                if nsErr.domain == NEHotspotConfigurationErrorDomain {
                    switch nsErr.code {
                    case NEHotspotConfigurationError.alreadyAssociated.rawValue:
                        continuation.resume(returning: .alreadyAssociated)
                        return
                    case NEHotspotConfigurationError.userDenied.rawValue:
                        continuation.resume(returning: .manualSettingsRequired("Wi-Fi refuse -> utilisez Reglages Wi-Fi pour \(ssid)."))
                        return
                    case NEHotspotConfigurationError.invalidWPAPassphrase.rawValue:
                        continuation.resume(returning: .failed("Mot de passe Wi-Fi invalide (8+ caracteres) pour \(ssid)."))
                        return
                    case NEHotspotConfigurationError.internal.rawValue,
                         NEHotspotConfigurationError.invalid.rawValue,
                         NEHotspotConfigurationError.unknown.rawValue:
                        continuation.resume(returning: .manualSettingsRequired("Auto-switch iOS bloque (entitlement Hotspot requis) -> Reglages Wi-Fi ou IP routeur."))
                        return
                    default:
                        break
                    }
                }

                let lower = nsErr.localizedDescription.lowercased()
                if lower.contains("entitle") || lower.contains("internal") || lower.contains("permission") {
                    continuation.resume(returning: .manualSettingsRequired("Auto-switch iOS non signe (HotspotConfiguration) -> Reglages Wi-Fi."))
                } else {
                    continuation.resume(returning: .failed("Wi-Fi iOS : \(nsErr.localizedDescription)"))
                }
            }
        }
    }

    private nonisolated static func waitForCameraIpReachable(
        host: String,
        port: Int,
        timeoutSec: Double
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.55
        cfg.timeoutIntervalForResource = 0.75
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let portsToTry = (port == 10000) ? [10000] : [port, 10000]
        while Date() < deadline {
            if Task.isCancelled { return false }
            for p in portsToTry {
                if let url = URL(string: "http://\(host):\(p)/sony/camera") {
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    req.timeoutInterval = 0.5
                    do {
                        _ = try await session.data(for: req)
                        return true
                    } catch {
                        // Continue polling until DHCP assigns 192.168.122.x
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        return false
    }
}
