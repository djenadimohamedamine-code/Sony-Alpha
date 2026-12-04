import CoreBluetooth
import Foundation

/// Protocole Bluetooth BLE Sony RMT-P1BT pour piloter le Clear Image Zoom sur ILCE-7RM3.
/// - Service UUID       : 8000FF00-FF00-FFFF-FFFF-FFFFFFFFFFFF
/// - Write Char UUID    : 0000FF01-0000-1000-8000-00805F9B34FB (write with response)
/// - Zoom + (Push-In)   : 02 45 XX (start, XX = 0x10..0x7F) | 02 44 00 (stop)
/// - Zoom - (Pull-Out)  : 02 47 XX (start, XX = 0x10..0x7F) | 02 46 00 (stop)
final class SonyBleController: NSObject, @unchecked Sendable {
    static let serviceUUID = CBUUID(string: "8000FF00-FF00-FFFF-FFFF-FFFFFFFFFFFF")
    static let writeCharUUID = CBUUID(string: "0000FF01-0000-1000-8000-00805F9B34FB")
    static let notifyCharUUID = CBUUID(string: "0000FF02-0000-1000-8000-00805F9B34FB")

    var onStateChanged: (@Sendable (BleConnectionState, String, String, [BleDiscoveredDevice]) -> Void)?
    var onLog: (@Sendable (String) -> Void)?

    private let bleQueue = DispatchQueue(label: "com.mimo.sonya7r3.ble", qos: .userInitiated)
    private let stateLock = NSLock()

    private var delegateBridge: BleDelegateBridge?
    private var central: CBCentralManager?

    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var discoveredInfos: [UUID: BleDiscoveredDevice] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?

    private var currentState: BleConnectionState = .disconnected
    private var currentStatusText: String = "BLE deconnecte"
    private var currentDeviceName: String = ""
    private var pendingScan = false
    private var didFallbackDiscoverAll = false
    private var scanTimeoutWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        let bridge = BleDelegateBridge(owner: self)
        self.delegateBridge = bridge
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.central = CBCentralManager(delegate: bridge, queue: self.bleQueue)
        }
    }

    var isConnected: Bool {
        stateLock.withBleLock {
            currentState == .connected && activePeripheral != nil && writeCharacteristic != nil
        }
    }

    func startScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.central == nil, let bridge = self.delegateBridge {
                self.central = CBCentralManager(delegate: bridge, queue: self.bleQueue)
            }
            guard let central = self.central else { return }

            switch central.state {
            case .poweredOn:
                self.pendingScan = false
                self.beginDiscovery(central: central)
            case .unknown, .resetting:
                self.pendingScan = true
                self.publishState(.scanning, status: "Initialisation Bluetooth...", deviceName: "")
            case .poweredOff:
                self.pendingScan = false
                self.publishState(.unavailable, status: "Bluetooth desactive sur l'iPhone", deviceName: "")
                self.onLog?("BLE : activez le Bluetooth dans les Reglages iOS.")
            case .unauthorized:
                self.pendingScan = false
                self.publishState(.unavailable, status: "Permission Bluetooth refusee", deviceName: "")
                self.onLog?("BLE : autorisez le Bluetooth dans Reglages > Sony a7R III.")
            case .unsupported:
                self.pendingScan = false
                self.publishState(.unavailable, status: "Bluetooth BLE non supporte", deviceName: "")
            @unknown default:
                self.pendingScan = false
                self.publishState(.unavailable, status: "Etat Bluetooth inconnu", deviceName: "")
            }
        }
    }

    func connectToDevice(id: UUID) {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central else { return }
            let peripheral = self.stateLock.withBleLock { self.discoveredPeripherals[id] }
            guard let peripheral else {
                self.onLog?("BLE : peripherique introuvable, relancez le scan.")
                return
            }
            self.stopScanInternal(central: central)
            self.connectPeripheral(peripheral, central: central)
        }
    }

    func disconnect() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central else { return }
            self.pendingScan = false
            self.stopScanInternal(central: central)

            let oldPeripheral = self.stateLock.withBleLock { () -> CBPeripheral? in
                let p = self.activePeripheral
                self.activePeripheral = nil
                self.writeCharacteristic = nil
                self.didFallbackDiscoverAll = false
                return p
            }

            if let oldPeripheral {
                central.cancelPeripheralConnection(oldPeripheral)
            }
            self.publishState(.disconnected, status: "BLE deconnecte", deviceName: "")
            self.onLog?("BLE deconnecte.")
        }
    }

    @discardableResult
    func sendZoomStart(direction: ZoomDirection, speed: UInt8) -> Bool {
        let clampedSpeed = max(0x10, min(0x7F, speed))
        let opcode: UInt8 = (direction == .in) ? 0x45 : 0x47
        return writeCommand([0x02, opcode, clampedSpeed])
    }

    @discardableResult
    func sendZoomStop(direction: ZoomDirection) -> Bool {
        let opcode: UInt8 = (direction == .in) ? 0x44 : 0x46
        return writeCommand([0x02, opcode, 0x00])
    }

    @discardableResult
    func writeCommand(_ bytes: [UInt8]) -> Bool {
        guard isConnected else { return false }

        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        let payload = Data(bytes)
        bleQueue.async { [weak self] in
            guard let self else { return }
            let target = self.stateLock.withBleLock { () -> (CBPeripheral, CBCharacteristic)? in
                guard self.currentState == .connected,
                      let peripheral = self.activePeripheral,
                      let char = self.writeCharacteristic else {
                    return nil
                }
                return (peripheral, char)
            }
            guard let (peripheral, char) = target else { return }
            peripheral.writeValue(payload, for: char, type: .withResponse)
            self.onLog?("BLE TX [\(hex)]")
        }
        return true
    }

    // MARK: - Logique interne sur bleQueue

    private func beginDiscovery(central: CBCentralManager) {
        stopScanInternal(central: central)

        stateLock.withBleLock {
            discoveredPeripherals.removeAll()
            discoveredInfos.removeAll()
        }

        // 1. Verifie si l'a7R III est deja connectee au niveau iOS (appairage systeme)
        let alreadyConnected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        for peripheral in alreadyConnected {
            let name = peripheral.name ?? "Sony ILCE-7RM3"
            stateLock.withBleLock {
                discoveredPeripherals[peripheral.identifier] = peripheral
                discoveredInfos[peripheral.identifier] = BleDiscoveredDevice(
                    id: peripheral.identifier,
                    name: name,
                    rssi: 0
                )
            }
            onLog?("BLE : camera deja connectee au systeme (\(name)) -> liaison GATT...")
            connectPeripheral(peripheral, central: central)
            return
        }

        // 2. Scan BLE large (l'ILCE-7RM3 annonce son nom + Manufacturer ID Sony 0x012D)
        publishState(.scanning, status: "Recherche BLE Sony a7R III...", deviceName: "")
        onLog?("Scan BLE RMT-P1BT en cours...")
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, let c = self.central else { return }
            c.stopScan()
            let stillScanning = self.stateLock.withBleLock { self.currentState == .scanning }
            if stillScanning {
                let count = self.stateLock.withBleLock { self.discoveredInfos.count }
                let msg = count > 0
                    ? "Scan termine (\(count) appareil(s) trouve(s))"
                    : "Aucune Sony ILCE-7RM3 detectee en BLE"
                self.publishState(.disconnected, status: msg, deviceName: "")
                self.onLog?("BLE : \(msg). Verifiez Menu > Reseau > Fonct. Ctrl Bluetooth = ON.")
            }
        }
        scanTimeoutWorkItem = timeoutWork
        bleQueue.asyncAfter(deadline: .now() + 12.0, execute: timeoutWork)
    }

    private func stopScanInternal(central: CBCentralManager) {
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
        if central.isScanning {
            central.stopScan()
        }
    }

    private func connectPeripheral(_ peripheral: CBPeripheral, central: CBCentralManager) {
        let name = peripheral.name ?? "Sony ILCE-7RM3"
        stateLock.withBleLock {
            activePeripheral = peripheral
            writeCharacteristic = nil
            didFallbackDiscoverAll = false
        }
        peripheral.delegate = delegateBridge
        publishState(.connecting, status: "Connexion BLE a \(name)...", deviceName: name)
        onLog?("BLE : connexion a \(name)...")
        central.connect(peripheral, options: nil)
    }

    private func publishState(_ state: BleConnectionState, status: String, deviceName: String) {
        let devices = stateLock.withBleLock { () -> [BleDiscoveredDevice] in
            currentState = state
            currentStatusText = status
            currentDeviceName = deviceName
            return discoveredInfos.values.sorted { $0.rssi > $1.rssi }
        }
        onStateChanged?(state, status, deviceName, devices)
    }

    // MARK: - Callbacks CoreBluetooth (executes sur bleQueue)

    fileprivate func handleCentralState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            let shouldStart = stateLock.withBleLock { () -> Bool in
                let flag = pendingScan
                pendingScan = false
                return flag
            }
            if shouldStart {
                beginDiscovery(central: central)
            } else {
                let cur = stateLock.withBleLock { currentState }
                if cur == .unavailable {
                    publishState(.disconnected, status: "BLE pret (deconnecte)", deviceName: "")
                }
            }
        case .poweredOff:
            stateLock.withBleLock {
                activePeripheral = nil
                writeCharacteristic = nil
            }
            publishState(.unavailable, status: "Bluetooth desactive", deviceName: "")
        case .unauthorized:
            publishState(.unavailable, status: "Permission Bluetooth refusee", deviceName: "")
        case .unsupported:
            publishState(.unavailable, status: "Bluetooth BLE non supporte", deviceName: "")
        default:
            break
        }
    }

    fileprivate func handleDiscovered(
        central: CBCentralManager,
        peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

        let hasSonyService = serviceUUIDs.contains(Self.serviceUUID)
        let hasSonyName =
            advName.localizedCaseInsensitiveContains("ILCE") ||
            advName.localizedCaseInsensitiveContains("Sony") ||
            advName.localizedCaseInsensitiveContains("a7R") ||
            advName.localizedCaseInsensitiveContains("ZV-") ||
            advName.localizedCaseInsensitiveContains("DSC-")

        let hasSonyMfgId: Bool = {
            guard let mfgData, mfgData.count >= 2 else { return false }
            return mfgData[0] == 0x2D && mfgData[1] == 0x01 // Sony Corp 0x012D little-endian
        }()

        guard hasSonyService || hasSonyName || hasSonyMfgId else { return }

        let displayName = advName.isEmpty ? "Sony Camera (\(peripheral.identifier.uuidString.prefix(6)))" : advName
        let device = BleDiscoveredDevice(
            id: peripheral.identifier,
            name: displayName,
            rssi: rssi.intValue
        )

        let shouldAutoConnect = stateLock.withBleLock { () -> Bool in
            discoveredPeripherals[peripheral.identifier] = peripheral
            discoveredInfos[peripheral.identifier] = device
            return currentState == .scanning && activePeripheral == nil
        }

        onLog?("BLE trouve : \(displayName) (RSSI \(rssi.intValue))")

        // Auto-connexion immediate sur ILCE-7RM3 ou premier boitier Sony compatible
        if shouldAutoConnect && (advName.localizedCaseInsensitiveContains("ILCE-7RM3") || hasSonyService || hasSonyName) {
            stopScanInternal(central: central)
            connectPeripheral(peripheral, central: central)
        } else {
            let snapshotState = stateLock.withBleLock { (currentState, currentStatusText, currentDeviceName) }
            publishState(snapshotState.0, status: snapshotState.1, deviceName: snapshotState.2)
        }
    }

    fileprivate func handleConnected(_ peripheral: CBPeripheral) {
        let name = peripheral.name ?? "Sony ILCE-7RM3"
        publishState(.connecting, status: "Decouverte services BLE (\(name))...", deviceName: name)
        peripheral.discoverServices([Self.serviceUUID])
    }

    fileprivate func handleFailedToConnect(_ peripheral: CBPeripheral, error: Error?) {
        let name = peripheral.name ?? "Sony ILCE-7RM3"
        stateLock.withBleLock {
            if activePeripheral?.identifier == peripheral.identifier {
                activePeripheral = nil
                writeCharacteristic = nil
            }
        }
        let reason = error?.localizedDescription ?? "echec connexion"
        publishState(.disconnected, status: "Echec BLE (\(name))", deviceName: "")
        onLog?("BLE erreur connexion : \(reason)")
    }

    fileprivate func handleDisconnected(_ peripheral: CBPeripheral, error: Error?) {
        let name = peripheral.name ?? "Sony ILCE-7RM3"
        stateLock.withBleLock {
            if activePeripheral?.identifier == peripheral.identifier {
                activePeripheral = nil
                writeCharacteristic = nil
            }
        }
        if let error {
            onLog?("BLE deconnecte (\(name)) : \(error.localizedDescription)")
        } else {
            onLog?("BLE deconnecte (\(name)).")
        }
        publishState(.disconnected, status: "BLE deconnecte", deviceName: "")
    }

    fileprivate func handleDiscoveredServices(_ peripheral: CBPeripheral, error: Error?) {
        if let error {
            onLog?("BLE erreur services : \(error.localizedDescription)")
            publishState(.disconnected, status: "Erreur services BLE", deviceName: "")
            return
        }

        let services = peripheral.services ?? []
        if let sonyService = services.first(where: { $0.uuid == Self.serviceUUID }) {
            peripheral.discoverCharacteristics([Self.writeCharUUID, Self.notifyCharUUID], for: sonyService)
            return
        }

        let shouldFallback = stateLock.withBleLock { () -> Bool in
            if didFallbackDiscoverAll { return false }
            didFallbackDiscoverAll = true
            return true
        }
        if shouldFallback {
            peripheral.discoverServices(nil)
            return
        }

        onLog?("BLE : service RMT-P1BT (8000FF00-...) absent sur \(peripheral.name ?? "camera").")
        publishState(.disconnected, status: "Service Sony BLE introuvable", deviceName: "")
    }

    fileprivate func handleDiscoveredCharacteristics(
        _ peripheral: CBPeripheral,
        service: CBService,
        error: Error?
    ) {
        if let error {
            onLog?("BLE erreur caracteristiques : \(error.localizedDescription)")
            publishState(.disconnected, status: "Erreur caracteristiques BLE", deviceName: "")
            return
        }
        guard let chars = service.characteristics else { return }

        if let notifyChar = chars.first(where: { $0.uuid == Self.notifyCharUUID }),
           notifyChar.properties.contains(.notify) {
            peripheral.setNotifyValue(true, for: notifyChar)
        }

        if let writeChar = chars.first(where: { $0.uuid == Self.writeCharUUID }) {
            let name = peripheral.name ?? "Sony ILCE-7RM3"
            stateLock.withBleLock {
                writeCharacteristic = writeChar
            }
            publishState(.connected, status: "BLE Connecte (\(name))", deviceName: name)
            onLog?("BLE pret sur \(name) — FF01 (write with response) actif.")
        } else {
            onLog?("BLE : caracteristique FF01 introuvable.")
            publishState(.disconnected, status: "Caracteristique FF01 absente", deviceName: "")
        }
    }

    fileprivate func handleDidWriteValue(_ characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?("BLE erreur ecriture FF01 : \(error.localizedDescription) (verifiez appairage Bluetooth sur a7R III)")
        }
    }
}

private final class BleDelegateBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private weak var owner: SonyBleController?

    init(owner: SonyBleController) {
        self.owner = owner
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        owner?.handleCentralState(central)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        owner?.handleDiscovered(central: central, peripheral: peripheral, advertisementData: advertisementData, rssi: RSSI)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        owner?.handleConnected(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        owner?.handleFailedToConnect(peripheral, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        owner?.handleDisconnected(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        owner?.handleDiscoveredServices(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        owner?.handleDiscoveredCharacteristics(peripheral, service: service, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        owner?.handleDidWriteValue(characteristic, error: error)
    }
}

private extension NSLock {
    func withBleLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
