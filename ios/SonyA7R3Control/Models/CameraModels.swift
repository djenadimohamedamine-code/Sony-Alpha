import Foundation

enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case simulated

    var badgeTitle: String {
        switch self {
        case .disconnected: return "HORS LIGNE"
        case .connecting:   return "CONNEXION..."
        case .connected:    return "WI-FI ACTIF"
        case .simulated:    return "SIMULATION"
        }
    }
}

enum BleConnectionState: Equatable, Sendable {
    case disconnected
    case scanning
    case connecting
    case connected
    case unavailable

    var badgeTitle: String {
        switch self {
        case .disconnected: return "BLE OFF"
        case .scanning:     return "BLE SCAN..."
        case .connecting:   return "BLE CONNEXION"
        case .connected:    return "BLE OK"
        case .unavailable:  return "BLE INDISPO"
        }
    }
}

struct BleDiscoveredDevice: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int
}

enum ZoomDirection: String, Sendable {
    case `in` = "in"
    case out = "out"
}

enum ZoomMovement: String, Sendable {
    case start = "start"
    case stop = "stop"
    case oneShot = "1shot"
}

enum TimedZoomMode: Int, CaseIterable, Identifiable, Sendable {
    case continuousSweep = 0
    case pulseTrain = 1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .continuousSweep: return "Balayage Continu"
        case .pulseTrain:      return "Train d'Impulsions"
        }
    }
}

struct TimedZoomRequest: Sendable {
    var direction: ZoomDirection = .in
    var mode: TimedZoomMode = .continuousSweep
    var durationSec: Double = 5.0
    var useTargetPercent: Bool = false
    var targetPercent: Double = 100.0
    var pulseOnMs: Int = 90
    var pulseOffMs: Int = 140
    var bleSpeed: UInt8 = 0x30 // 0x10 (lent) a 0x7F (rapide)
}

struct SsdpDiscoveryResult: Sendable {
    var ipAddress: String
    var port: Int
    var cameraServiceUrl: String
    var friendlyName: String
}

struct BroadcastGuidesConfig {
    var showSafeAction90: Bool = true
    var showSafeTitle80: Bool = true
    var showRuleOfThirds: Bool = true
    var showCenterCrosshair: Bool = true
}

enum NdiQualityPreset: Int, CaseIterable, Identifiable, Sendable {
    case highest = 0
    case proxy480p = 1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .highest:   return "Haute Qualite"
        case .proxy480p: return "Proxy 480p"
        }
    }
}

enum MonitorViewSource: Int, CaseIterable, Identifiable, Sendable {
    case cameraLiveview = 0
    case ndiReturn = 1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .cameraLiveview: return "Camera a7R III"
        case .ndiReturn:      return "Retour NDI (vMix)"
        }
    }
}

struct NdiState {
    var isInitialized: Bool = false
    var sendActive: Bool = false
    var sendSourceName: String = "SonyA7R3_Control"
    var sendStatusText: String = "NDI Send inactif"

    var availableSources: [String] = []
    var selectedSource: String = ""
    var receiveActive: Bool = false
    var receiveQuality: NdiQualityPreset = .highest
    var receiveStatusText: String = "NDI Receive inactif"
    var receivedResolution: String = ""
    var receivedFps: Double = 0.0
    var isMuted: Bool = false

    var isRecordingMp4: Bool = false
    var recordingElapsedSec: Double = 0.0
    var lastRecordingStatus: String = ""
    var recentLogs: [String] = []
}

struct CameraState {
    var connectionState: ConnectionState = .disconnected
    var statusText: String = "Non connecte"
    var cameraIp: String = "192.168.122.1"
    var cameraPort: Int = 8080
    var cameraEndpointUrl: String = ""
    var liveviewUrl: String = ""
    var cameraModel: String = "Sony ILCE-7RM3 (a7R III)"

    // Etat Bluetooth BLE (protocole Sony RMT-P1BT pour Clear Image Zoom)
    var bleState: BleConnectionState = .disconnected
    var bleStatusText: String = "BLE deconnecte"
    var bleDeviceName: String = ""
    var bleDiscoveredDevices: [BleDiscoveredDevice] = []
    var bleZoomSpeed: UInt8 = 0x30 // 0x10 (lent) .. 0x7F (rapide)

    var latencyMs: Double = 0.0
    var batteryPercent: Int = -1
    var cameraStatus: String = "IDLE"
    var isRecording: Bool = false
    var recordingElapsedSec: Double = 0.0
    var liveviewActive: Bool = false

    // Clear Image Zoom (0% = 1.00x -> 100% = 2.00x)
    var zoomPercent: Double = 0.0
    var timedZoomRunning: Bool = false
    var timedZoomProgress: Double = 0.0
    var timedZoomLabel: String = ""

    // Exposition
    var currentIso: String = "800"
    var currentFNumber: String = "2.8"
    var currentShutterSpeed: String = "1/100"
    var isoCandidates: [String] = ["AUTO", "100", "200", "400", "800", "1600", "3200", "6400", "12800"]
    var fNumberCandidates: [String] = ["1.4", "1.8", "2.0", "2.8", "4.0", "5.6", "8.0", "11", "16"]
    var shutterSpeedCandidates: [String] = ["1/50", "1/60", "1/100", "1/125", "1/250", "1/500", "1/1000", "1/2000"]

    // Touch AF (coordonnees normalisees 0..100)
    var touchAFSet: Bool = false
    var touchAFX: Double = 50.0
    var touchAFY: Double = 50.0

    // Metriques flux Liveview
    var streamFps: Double = 0.0
    var framesReceived: UInt64 = 0
    var resyncCount: UInt64 = 0

    // Journal recent
    var recentLogs: [String] = []
}

enum RcpSlotState: Sendable {
    case unconfigured
    case offline
    case connecting
    case active
    case error

    var shortTag: String {
        switch self {
        case .unconfigured: return "CONF"
        case .offline:      return "OFF"
        case .connecting:   return "CONN..."
        case .active:       return "ACTIF"
        case .error:        return "ERR"
        }
    }
}

struct RcpCameraSlot: Identifiable, Codable, Equatable, Sendable {
    var slotNumber: Int
    var customName: String
    var ssid: String
    var password: String
    var ipAddress: String
    var port: Int

    var id: Int { slotNumber }

    static func makeDefaultSlots() -> [RcpCameraSlot] {
        (1...6).map { num in
            RcpCameraSlot(
                slotNumber: num,
                customName: "CAM \(num)",
                ssid: "",
                password: "",
                ipAddress: "192.168.122.1",
                port: 8080
            )
        }
    }
}

struct RcpSlotRuntimeStatus: Equatable, Sendable {
    var state: RcpSlotState = .offline
    var detail: String = "Pret"
}
