import Darwin
import Foundation
import UIKit

/// Parametre JSON-RPC Sendable pour la file de commandes reseau.
private enum RpcParam: Sendable {
    case string(String)
    case double(Double)
    case bool(Bool)

    var jsonValue: Any {
        switch self {
        case .string(let s): return s
        case .double(let d): return d
        case .bool(let b):   return b
        }
    }
}

private struct RpcResponse: Sendable {
    var ok: Bool = false
    var latencyMs: Double = 0.0
    var rawData: Data?
    var error: String = ""

    func parsedJson() -> [String: Any]? {
        guard let rawData else { return nil }
        return (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any]
    }
}

private final class RpcResultBox: @unchecked Sendable {
    var value = RpcResponse()
}

/// Etat de session et simulation partage entre threads hors de l'isolation @MainActor.
private final class SessionStorage: @unchecked Sendable {
    private let lock = NSLock()

    private var sessionActive = false
    private var stopRequested = false
    private var simActive = false
    private var simZoomMoving = false
    private var simZoomDirection = 0 // -1 out, 0 idle, +1 in
    private var simZoomPercent = 0.0
    private var latestRealZoomPercent = 0.0
    private var simIso = "800"
    private var simIsRecording = false
    private var simTouchAFSet = false
    private var simTouchAFX = 50.0
    private var simTouchAFY = 50.0
    private var bleZoomSpeed: UInt8 = 0x30

    private var activeHost = "192.168.122.1"
    private var activePort = 8080
    private var activeRpcPath = "/sony/camera"
    private var rpcRequestId = 1
    private var connectGeneration: UInt64 = 0

    func beginConnect() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        connectGeneration += 1
        stopRequested = false
        return connectGeneration
    }

    func isConnectCancelled(gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested || (gen != connectGeneration)
    }

    func beginDisconnect() {
        lock.lock()
        defer { lock.unlock() }
        connectGeneration += 1
        sessionActive = false
        stopRequested = true
        simActive = false
        simZoomMoving = false
        simZoomDirection = 0
    }

    func beginStopWorkers() {
        lock.lock()
        defer { lock.unlock() }
        sessionActive = false
        stopRequested = true
        simActive = false
        simZoomMoving = false
        simZoomDirection = 0
    }

    func finishStopWorkers() {
        lock.lock()
        defer { lock.unlock() }
        stopRequested = false
    }

    func setEndpoint(host: String, port: Int, path: String) {
        lock.lock()
        defer { lock.unlock() }
        activeHost = host
        activePort = port
        activeRpcPath = path
    }

    func nextRpcEndpointAndId() -> (host: String, port: Int, path: String, reqId: Int) {
        lock.lock()
        defer { lock.unlock() }
        rpcRequestId += 1
        return (activeHost, activePort, activeRpcPath, rpcRequestId)
    }

    func activateRealSessionIfNotCancelled(gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopRequested || gen != connectGeneration {
            return false
        }
        sessionActive = true
        simActive = false
        return true
    }

    func activateSimulation(
        zoomPercent: Double,
        iso: String,
        isRecording: Bool,
        touchAFSet: Bool,
        touchAFX: Double,
        touchAFY: Double
    ) {
        lock.lock()
        defer { lock.unlock() }
        sessionActive = true
        stopRequested = false
        simActive = true
        simZoomMoving = false
        simZoomDirection = 0
        simZoomPercent = zoomPercent
        simIso = iso
        simIsRecording = isRecording
        simTouchAFSet = touchAFSet
        simTouchAFX = touchAFX
        simTouchAFY = touchAFY
    }

    func stepSimulationFrame(dt: Double) -> (
        active: Bool,
        zoomPercent: Double,
        iso: String,
        isRecording: Bool,
        touchAFSet: Bool,
        touchAFX: Double,
        touchAFY: Double
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard simActive && !stopRequested else {
            return (false, 0, "800", false, false, 50, 50)
        }
        if simZoomMoving && simZoomDirection != 0 {
            let speedNorm = Double(max(0x10, min(0x7F, bleZoomSpeed)) - 0x10) / Double(0x7F - 0x10)
            let ratePerSec = 14.0 + speedNorm * 48.0
            simZoomPercent = max(0.0, min(100.0, simZoomPercent + Double(simZoomDirection) * dt * ratePerSec))
        }
        return (true, simZoomPercent, simIso, simIsRecording, simTouchAFSet, simTouchAFX, simTouchAFY)
    }

    func isSessionAndCommandAllowed() -> (active: Bool, isSim: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (sessionActive && !stopRequested, simActive)
    }

    func applySimZoom(direction: ZoomDirection, movement: ZoomMovement) -> Double {
        lock.lock()
        defer { lock.unlock() }
        switch movement {
        case .start:
            simZoomDirection = (direction == .in) ? 1 : -1
            simZoomMoving = true
        case .stop:
            simZoomMoving = false
            simZoomDirection = 0
        case .oneShot:
            let delta = (direction == .in) ? 3.5 : -3.5
            simZoomPercent = max(0.0, min(100.0, simZoomPercent + delta))
        }
        return simZoomPercent
    }

    func updateRealZoom(_ zoom: Double) {
        lock.lock()
        defer { lock.unlock() }
        latestRealZoomPercent = zoom
    }

    func currentZoom() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return simActive ? simZoomPercent : latestRealZoomPercent
    }

    func setTouchAF(set: Bool, x: Double, y: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        simTouchAFSet = set
        simTouchAFX = x
        simTouchAFY = y
        return simActive
    }

    func setSimIso(_ iso: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        simIso = iso
        return simActive
    }

    func setSimRecording(_ rec: Bool) {
        lock.lock()
        defer { lock.unlock() }
        simIsRecording = rec
    }

    func isSimActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return simActive
    }

    func setBleZoomSpeed(_ speed: UInt8) -> UInt8 {
        lock.lock()
        defer { lock.unlock() }
        bleZoomSpeed = max(0x10, min(0x7F, speed))
        return bleZoomSpeed
    }

    func getBleZoomSpeed() -> UInt8 {
        lock.lock()
        defer { lock.unlock() }
        return bleZoomSpeed
    }
}

/// Etat du sequenceur de zoom programme protege par son propre NSLock hors de @MainActor.
private final class SequencerStorage: @unchecked Sendable {
    private let lock = NSLock()

    private var zoomSeqGeneration: UInt64 = 0
    private var zoomSeqRunning = false
    private var zoomSeqMotorActive = false
    private var lastZoomDir: ZoomDirection = .in
    private var zoomSeqSemaphore: DispatchSemaphore?

    func setLastDirection(_ dir: ZoomDirection) {
        lock.lock()
        defer { lock.unlock() }
        lastZoomDir = dir
    }

    func beginSequence(direction: ZoomDirection, semaphore: DispatchSemaphore) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        zoomSeqGeneration += 1
        zoomSeqRunning = true
        zoomSeqMotorActive = false
        lastZoomDir = direction
        zoomSeqSemaphore = semaphore
        return zoomSeqGeneration
    }

    func cancelAndInspectStop() -> (semaphore: DispatchSemaphore?, shouldSendStop: Bool, dirToStop: ZoomDirection) {
        lock.lock()
        defer { lock.unlock() }
        zoomSeqGeneration += 1
        let sem = zoomSeqSemaphore
        let shouldSendStop = zoomSeqMotorActive
        let dir = lastZoomDir
        zoomSeqRunning = false
        zoomSeqMotorActive = false
        return (sem, shouldSendStop, dir)
    }

    func isSequenceCancelled(sequenceId: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return zoomSeqGeneration != sequenceId
    }

    func markMotorStarted(direction: ZoomDirection) {
        lock.lock()
        defer { lock.unlock() }
        lastZoomDir = direction
        zoomSeqMotorActive = true
    }

    func takeMotorActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasActive = zoomSeqMotorActive
        zoomSeqMotorActive = false
        return wasActive
    }

    func finishIfCurrent(sequenceId: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard zoomSeqGeneration == sequenceId else { return false }
        zoomSeqRunning = false
        return true
    }
}

/// Parseur XML leger pour extraire friendlyName et l'URL ScalarWebAPI camera
/// depuis la description UPnP renvoyee par SSDP.
private final class ScalarWebXmlParser: NSObject, XMLParserDelegate {
    private var currentText = ""
    private var insideService = false
    private var currentServiceType = ""
    private var currentActionUrl = ""

    private(set) var friendlyName = ""
    private(set) var cameraActionListUrl = ""

    func parse(data: Data) {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        if elementName.hasSuffix("X_ScalarWebAPI_Service") {
            insideService = true
            currentServiceType = ""
            currentActionUrl = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if elementName == "friendlyName" && friendlyName.isEmpty {
            friendlyName = trimmed
        } else if insideService && elementName.hasSuffix("X_ScalarWebAPI_ServiceType") {
            currentServiceType = trimmed
        } else if insideService && elementName.hasSuffix("X_ScalarWebAPI_ActionList_URL") {
            currentActionUrl = trimmed
        } else if elementName.hasSuffix("X_ScalarWebAPI_Service") {
            if currentServiceType == "camera" && !currentActionUrl.isEmpty {
                cameraActionListUrl = currentActionUrl
            }
            insideService = false
        } else if elementName.hasSuffix("X_ScalarWebAPI_ActionList_URL") && cameraActionListUrl.isEmpty {
            cameraActionListUrl = trimmed
        }
    }
}

/// Controleur Wi-Fi natif Sony Camera Remote API (SSDP + HTTP JSON-RPC + Liveview binaire)
/// avec bascule automatique en Mode Simulation / Camera Virtuelle 16:9.
@MainActor
final class SonyWifiController: ObservableObject {
    @Published private(set) var state = CameraState()
    @Published private(set) var liveviewImage: UIImage?
    @Published var guides = BroadcastGuidesConfig()

    // Hook leger utilise par NDI Send pour diffuser le flux Live View vers vMix
    nonisolated(unsafe) var onLiveviewCGImage: (@Sendable (CGImage) -> Void)?

    private nonisolated let liveviewParser = LiveviewBinaryParser()
    private nonisolated let bleController = SonyBleController()
    private nonisolated let commandQueue = DispatchQueue(label: "com.mimo.sonya7r3.rpc.commands")
    private nonisolated let sessionStorage = SessionStorage()
    private nonisolated let sequencerStorage = SequencerStorage()

    private var recStartTime: Date?
    private var recTimer: Timer?
    private var simTimer: DispatchSourceTimer?
    private var pollingTask: Task<Void, Never>?

    init() {
        setupLiveviewCallbacks()
        setupBleCallbacks()
        appendLog("Controleur iOS Sony ILCE-7RM3 initialise (Wi-Fi + BLE RMT-P1BT).")
    }

    private nonisolated func setupBleCallbacks() {
        bleController.onStateChanged = { [weak self] bleState, statusText, deviceName, devices in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.bleState = bleState
                self.state.bleStatusText = statusText
                self.state.bleDeviceName = deviceName
                self.state.bleDiscoveredDevices = devices
            }
        }

        bleController.onLog = { [weak self] msg in
            self?.logFromBackground(msg)
        }
    }

    func startBleScan() {
        bleController.startScan()
    }

    func connectBleDevice(id: UUID) {
        bleController.connectToDevice(id: id)
    }

    func disconnectBle() {
        if state.timedZoomRunning {
            stopTimedZoom()
        }
        bleController.disconnect()
    }

    func setBleZoomSpeed(_ speed: UInt8) {
        let clamped = sessionStorage.setBleZoomSpeed(speed)
        state.bleZoomSpeed = clamped
    }

    private nonisolated func setupLiveviewCallbacks() {
        liveviewParser.onFrameDecoded = { [weak self] cgImage, metrics in
            self?.onLiveviewCGImage?(cgImage)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.liveviewImage = UIImage(cgImage: cgImage)
                self.state.streamFps = metrics.fps
                self.state.framesReceived = metrics.framesReceived
                self.state.resyncCount = metrics.resyncCount
            }
        }

        liveviewParser.onStreamConnected = { [weak self] connected in
            Task { @MainActor [weak self] in
                self?.state.liveviewActive = connected
            }
        }
    }

    // MARK: - Helpers nonisolated (delegues a SessionStorage / SequencerStorage)

    private nonisolated func isConnectCancelled(gen: UInt64) -> Bool {
        sessionStorage.isConnectCancelled(gen: gen)
    }

    private nonisolated func isSessionAndCommandAllowed() -> (active: Bool, isSim: Bool) {
        sessionStorage.isSessionAndCommandAllowed()
    }

    private nonisolated func setEndpoint(host: String, port: Int, path: String) {
        sessionStorage.setEndpoint(host: host, port: port, path: path)
    }

    private nonisolated func nextRpcEndpointAndId() -> (host: String, port: Int, path: String, reqId: Int) {
        sessionStorage.nextRpcEndpointAndId()
    }

    private nonisolated func extractPath(from urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        return url.path.isEmpty ? "/sony/camera" : url.path
    }

    private nonisolated func logFromBackground(_ msg: String) {
        Task { @MainActor [weak self] in
            self?.appendLog(msg)
        }
    }

    // MARK: - Connexion, SSDP & Simulation

    func connect(
        ipAddress: String,
        port: Int = 8080,
        autoSimFallback: Bool = true,
        runSsdpFirst: Bool = false
    ) {
        stopAllWorkers()

        let trimmedIp = ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetIp = trimmedIp.isEmpty ? "192.168.122.1" : trimmedIp
        let targetPort = max(1, min(65535, port))

        state.connectionState = .connecting
        state.cameraIp = targetIp
        state.cameraPort = targetPort
        state.statusText = runSsdpFirst ? "Scan SSDP + HTTP en cours..." : "Connexion a \(targetIp)..."

        let myGen = sessionStorage.beginConnect()

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            if runSsdpFirst {
                if let discovered = await self.discoverCamera(timeoutSeconds: 2) {
                    if self.isConnectCancelled(gen: myGen) { return }
                    let path = self.extractPath(from: discovered.cameraServiceUrl) ?? "/sony/camera"
                    if await self.initializeRealSession(
                        host: discovered.ipAddress,
                        port: discovered.port,
                        rpcPath: path,
                        gen: myGen
                    ) {
                        return
                    }
                }
            }

            if self.isConnectCancelled(gen: myGen) { return }
            if await self.initializeRealSession(host: targetIp, port: targetPort, rpcPath: "/sony/camera", gen: myGen) {
                return
            }

            if targetPort != 10000 && !self.isConnectCancelled(gen: myGen) {
                if await self.initializeRealSession(host: targetIp, port: 10000, rpcPath: "/sony/camera", gen: myGen) {
                    return
                }
            }

            if self.isConnectCancelled(gen: myGen) { return }

            if autoSimFallback {
                await MainActor.run {
                    self.activateSimulation(reason: "Simulation Active (a7R III non detectee)")
                }
            } else {
                await MainActor.run {
                    self.state.connectionState = .disconnected
                    self.state.statusText = runSsdpFirst
                        ? "Aucune camera trouvee (SSDP + HTTP)"
                        : "Echec connexion (\(targetIp):\(targetPort))"
                    self.appendLog("Echec connexion vers \(targetIp):\(targetPort).")
                }
            }
        }
    }

    func startSimulationMode(reason: String = "Mode Simulation force par operateur") {
        stopAllWorkers()
        activateSimulation(reason: reason)
    }

    func disconnect() {
        let wasConnected = (state.connectionState == .connected)

        sessionStorage.beginDisconnect()

        if wasConnected {
            Task.detached { [weak self] in
                _ = await self?.sendJsonRpc(method: "stopLiveview", params: [], timeoutSec: 0.8)
            }
        }

        stopAllWorkers()

        state.connectionState = .disconnected
        state.statusText = "Deconnecte"
        state.liveviewActive = false
        state.isRecording = false
        stopRecTimer()
        appendLog("Deconnexion propre effectuee.")
    }

    private func stopAllWorkers() {
        sessionStorage.beginStopWorkers()

        stopTimedZoom()
        pollingTask?.cancel()
        pollingTask = nil
        liveviewParser.stop()

        simTimer?.cancel()
        simTimer = nil
        stopRecTimer()

        sessionStorage.finishStopWorkers()
    }

    // MARK: - Decouverte SSDP (239.255.255.250:1900) + Fallback Scan HTTP local

    func discoverCamera(timeoutSeconds: Int = 2) async -> SsdpDiscoveryResult? {
        await Task.detached(priority: .userInitiated) { [weak self] () -> SsdpDiscoveryResult? in
            guard let self else { return nil }
            self.logFromBackground("Scan reseau : SSDP UDP (1.2 s) puis fallback HTTP local...")

            if let ssdpResult = await self.discoverViaSsdpUdp(timeoutNs: 1_200_000_000) {
                return ssdpResult
            }

            self.logFromBackground("SSDP sans reponse -> lancement du scan HTTP local...")
            return await self.discoverViaHttpSubnetScan()
        }.value
    }

    private nonisolated func discoverViaSsdpUdp(timeoutNs: UInt64) async -> SsdpDiscoveryResult? {
        await withTaskGroup(of: SsdpDiscoveryResult?.self) { group in
            group.addTask { [weak self] in
                let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard sock >= 0 else {
                    self?.logFromBackground("SSDP erreur : creation socket UDP impossible.")
                    return nil
                }
                defer { Darwin.close(sock) }

                var timeout = timeval(tv_sec: 1, tv_usec: 200_000)
                _ = Darwin.setsockopt(
                    sock,
                    SOL_SOCKET,
                    SO_RCVTIMEO,
                    &timeout,
                    socklen_t(MemoryLayout<timeval>.size)
                )

                var ttl: CInt = 2
                _ = Darwin.setsockopt(
                    sock,
                    IPPROTO_IP,
                    IP_MULTICAST_TTL,
                    &ttl,
                    socklen_t(MemoryLayout<CInt>.size)
                )

                var mcastAddr = sockaddr_in()
                mcastAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                mcastAddr.sin_family = sa_family_t(AF_INET)
                mcastAddr.sin_port = UInt16(1900).bigEndian
                _ = "239.255.255.250".withCString { cstr in
                    inet_pton(AF_INET, cstr, &mcastAddr.sin_addr)
                }

                let msearch =
                    "M-SEARCH * HTTP/1.1\r\n" +
                    "HOST: 239.255.255.250:1900\r\n" +
                    "MAN: \"ssdp:discover\"\r\n" +
                    "MX: 1\r\n" +
                    "ST: urn:schemas-sony-com:service:ScalarWebAPI:1\r\n\r\n"

                let sentBytes: Int = msearch.withCString { cstr in
                    withUnsafePointer(to: &mcastAddr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            Darwin.sendto(
                                sock,
                                cstr,
                                Int(strlen(cstr)),
                                0,
                                sockPtr,
                                socklen_t(MemoryLayout<sockaddr_in>.size)
                            )
                        }
                    }
                }

                guard sentBytes > 0 else {
                    self?.logFromBackground("SSDP : envoi multicast bloque (build sans entitlement multicast).")
                    return nil
                }

                var buffer = [CChar](repeating: 0, count: 4096)
                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)

                let received = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.recvfrom(sock, &buffer, buffer.count - 1, 0, sockPtr, &senderLen)
                    }
                }

                guard received > 0 else {
                    self?.logFromBackground("SSDP : aucune reponse UDP sous 1.2 s.")
                    return nil
                }

                let response = String(cString: buffer)
                var locationUrl = ""
                for rawLine in response.components(separatedBy: .newlines) {
                    if rawLine.lowercased().hasPrefix("location:") {
                        locationUrl = rawLine
                            .dropFirst("location:".count)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        break
                    }
                }

                guard let descUrl = URL(string: locationUrl), let descHost = descUrl.host else {
                    return nil
                }

                var result = SsdpDiscoveryResult(
                    ipAddress: descHost,
                    port: 8080,
                    cameraServiceUrl: "http://\(descHost):8080/sony/camera",
                    friendlyName: "Sony ILCE-7RM3"
                )

                var req = URLRequest(url: descUrl)
                req.timeoutInterval = 1.2
                if let (xmlData, _) = try? await URLSession.shared.data(for: req) {
                    let parser = ScalarWebXmlParser()
                    parser.parse(data: xmlData)
                    if !parser.friendlyName.isEmpty {
                        result.friendlyName = parser.friendlyName
                    }
                    if !parser.cameraActionListUrl.isEmpty,
                       let svcUrl = URL(string: parser.cameraActionListUrl),
                       let svcHost = svcUrl.host {
                        let svcPort = svcUrl.port ?? 8080
                        var svcPath = svcUrl.path
                        if svcPath.hasSuffix("/") { svcPath.removeLast() }
                        result.ipAddress = svcHost
                        result.port = svcPort
                        result.cameraServiceUrl = "http://\(svcHost):\(svcPort)\(svcPath)/camera"
                    }
                }

                self?.logFromBackground("SSDP : camera trouvee -> \(result.cameraServiceUrl)")
                return result
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private nonisolated func localWiFiIPv4() -> (ip: String, prefix: String)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let ifName = String(cString: current.pointee.ifa_name)
            guard ifName == "en0" else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if status == 0 {
                let ip = String(cString: hostBuffer)
                let parts = ip.split(separator: ".")
                if parts.count == 4 {
                    return (ip, "\(parts[0]).\(parts[1]).\(parts[2])")
                }
            }
        }
        return nil
    }

    private nonisolated func probeSonyCamera(ip: String, port: Int, session: URLSession) async -> SsdpDiscoveryResult? {
        guard let url = URL(string: "http://\(ip):\(port)/sony/camera") else { return nil }
        let body: [String: Any] = [
            "method": "getVersions",
            "params": [],
            "id": 1,
            "version": "1.0"
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.timeoutInterval = 0.45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["result"] != nil else {
            return nil
        }

        return SsdpDiscoveryResult(
            ipAddress: ip,
            port: port,
            cameraServiceUrl: "http://\(ip):\(port)/sony/camera",
            friendlyName: "Sony ILCE-7RM3"
        )
    }

    private nonisolated func discoverViaHttpSubnetScan() async -> SsdpDiscoveryResult? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.45
        cfg.timeoutIntervalForResource = 0.65
        let scanSession = URLSession(configuration: cfg)
        defer { scanSession.finishTasksAndInvalidate() }

        await MainActor.run {
            self.state.statusText = "Scan HTTP : 192.168.122.1..."
        }
        for port in [8080, 10000] {
            if let direct = await probeSonyCamera(ip: "192.168.122.1", port: port, session: scanSession) {
                logFromBackground("Scan HTTP : Sony trouvee sur \(direct.ipAddress):\(direct.port)")
                await MainActor.run {
                    self.state.statusText = "Trouvee : \(direct.ipAddress):\(direct.port)"
                }
                return direct
            }
        }

        guard let wifi = localWiFiIPv4() else {
            logFromBackground("Scan HTTP : interface Wi-Fi en0 indisponible.")
            return nil
        }

        await MainActor.run {
            self.state.statusText = "Scan HTTP \(wifi.prefix).1-254..."
        }
        logFromBackground("Scan HTTP : iPhone \(wifi.ip) (en0) -> scan \(wifi.prefix).1-254 sur 8080/10000")

        var targets: [(String, Int)] = []
        targets.reserveCapacity(508)
        for host in 1...254 {
            let ip = "\(wifi.prefix).\(host)"
            if ip == wifi.ip || ip == "192.168.122.1" { continue }
            targets.append((ip, 8080))
            targets.append((ip, 10000))
        }

        let batchSize = 40
        var offset = 0
        while offset < targets.count {
            let end = min(offset + batchSize, targets.count)
            let slice = targets[offset..<end]
            offset = end

            let found = await withTaskGroup(of: SsdpDiscoveryResult?.self) { group -> SsdpDiscoveryResult? in
                for (ip, port) in slice {
                    group.addTask { [weak self] in
                        await self?.probeSonyCamera(ip: ip, port: port, session: scanSession)
                    }
                }
                for await result in group {
                    if let hit = result {
                        group.cancelAll()
                        return hit
                    }
                }
                return nil
            }
            if let found {
                await MainActor.run {
                    self.state.statusText = "Trouvee : \(found.ipAddress):\(found.port)"
                }
                logFromBackground("Scan HTTP : Sony trouvee -> \(found.cameraServiceUrl)")
                return found
            }
        }

        logFromBackground("Scan HTTP : aucune Sony trouvee sur \(wifi.prefix).1-254.")
        return nil
    }

    // MARK: - Initialisation Session Sony HTTP JSON-RPC

    private nonisolated func initializeRealSession(
        host: String,
        port: Int,
        rpcPath: String,
        gen: UInt64
    ) async -> Bool {
        setEndpoint(host: host, port: port, path: rpcPath)
        logFromBackground("Tentative JSON-RPC sur http://\(host):\(port)\(rpcPath)")

        let recRes = await sendJsonRpc(method: "startRecMode", params: [], timeoutSec: 1.3)
        if !recRes.ok {
            let verRes = await sendJsonRpc(method: "getVersions", params: [], timeoutSec: 1.3)
            if !verRes.ok {
                return false
            }
        }

        if isConnectCancelled(gen: gen) { return false }

        let lvRes = await sendJsonRpc(method: "startLiveview", params: [], timeoutSec: 2.0)
        var streamUrl = "http://\(host):\(port)/liveview/liveviewstream"
        if lvRes.ok,
           let json = lvRes.parsedJson(),
           let resultArr = json["result"] as? [Any],
           let first = resultArr.first as? String,
           !first.isEmpty {
            streamUrl = first
        }

        guard sessionStorage.activateRealSessionIfNotCancelled(gen: gen) else {
            return false
        }

        let finalStreamUrl = streamUrl
        await MainActor.run {
            self.state.connectionState = .connected
            self.state.cameraIp = host
            self.state.cameraPort = port
            self.state.cameraEndpointUrl = "http://\(host):\(port)\(rpcPath)"
            self.state.liveviewUrl = finalStreamUrl
            self.state.liveviewActive = true
            self.state.statusText = "Connecte Wi-Fi (\(host):\(port))"
            self.state.latencyMs = lvRes.ok ? lvRes.latencyMs : recRes.latencyMs
            self.appendLog("Session Sony active. Liveview: \(finalStreamUrl)")
            self.startEventPollingLoop(gen: gen)
        }

        await refreshExposureCandidates()
        liveviewParser.start(urlString: finalStreamUrl)
        return true
    }

    private nonisolated func refreshExposureCandidates() async {
        let fRes = await sendJsonRpc(method: "getAvailableFNumber", params: [], timeoutSec: 1.2)
        if fRes.ok, let json = fRes.parsedJson(), let result = json["result"] as? [Any] {
            let current = result.first as? String
            let candidates = (result.count > 1 ? result[1] as? [String] : nil) ?? []
            await MainActor.run {
                if let current, !current.isEmpty { self.state.currentFNumber = current }
                if !candidates.isEmpty { self.state.fNumberCandidates = candidates }
                self.appendLog("Ouvertures objectif (\(candidates.count)): \(candidates.joined(separator: ", "))")
            }
        } else {
            logFromBackground("getAvailableFNumber refuse (\(fRes.error)) — molette pas en mode A/M ou objectif manuel.")
        }

        let isoRes = await sendJsonRpc(method: "getAvailableIsoSpeedRate", params: [], timeoutSec: 1.2)
        if isoRes.ok, let json = isoRes.parsedJson(), let result = json["result"] as? [Any] {
            let current = result.first as? String
            let candidates = (result.count > 1 ? result[1] as? [String] : nil) ?? []
            await MainActor.run {
                if let current, !current.isEmpty { self.state.currentIso = current }
                if !candidates.isEmpty { self.state.isoCandidates = candidates }
                self.appendLog("ISO disponibles (\(candidates.count)) charges.")
            }
        } else {
            logFromBackground("getAvailableIsoSpeedRate refuse (\(isoRes.error)) — verifiez le mode exposition.")
        }

        let spdRes = await sendJsonRpc(method: "getAvailableShutterSpeed", params: [], timeoutSec: 1.2)
        if spdRes.ok, let json = spdRes.parsedJson(), let result = json["result"] as? [Any] {
            let current = result.first as? String
            let candidates = (result.count > 1 ? result[1] as? [String] : nil) ?? []
            await MainActor.run {
                if let current, !current.isEmpty { self.state.currentShutterSpeed = current }
                if !candidates.isEmpty { self.state.shutterSpeedCandidates = candidates }
                self.appendLog("Vitesses disponibles (\(candidates.count)) chargees.")
            }
        } else {
            logFromBackground("getAvailableShutterSpeed refuse (\(spdRes.error)) — molette pas en mode S/M.")
        }
    }

    private func startEventPollingLoop(gen: UInt64) {
        pollingTask?.cancel()
        pollingTask = Task.detached(priority: .utility) { [weak self] in
            var firstSnapshot = true
            var consecutiveFailures = 0

            while let self, !Task.isCancelled {
                if self.isConnectCancelled(gen: gen) { break }

                let timeout = firstSnapshot ? 2.5 : 12.0
                let res = await self.sendJsonRpc(
                    method: "getEvent",
                    params: [.bool(!firstSnapshot)],
                    timeoutSec: timeout
                )
                if Task.isCancelled || self.isConnectCancelled(gen: gen) { break }

                if res.ok, let rawData = res.rawData {
                    firstSnapshot = false
                    consecutiveFailures = 0
                    let lat = res.latencyMs
                    await MainActor.run {
                        if let json = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] {
                            self.applyGetEvent(json: json, latencyMs: lat)
                        }
                    }
                } else {
                    consecutiveFailures += 1
                    if consecutiveFailures >= 3 {
                        await MainActor.run {
                            self.state.connectionState = .connecting
                            self.state.statusText = "Reconnexion Wi-Fi..."
                            self.appendLog("Perte signal getEvent -> tentative reconnexion...")
                        }
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        firstSnapshot = true
                    }
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func applyGetEvent(json: [String: Any], latencyMs: Double) {
        state.latencyMs = latencyMs
        if state.connectionState != .connected {
            state.connectionState = .connected
            state.statusText = "Connecte Wi-Fi (\(state.cameraIp))"
        }

        guard let resultArray = json["result"] as? [Any] else { return }
        for rawItem in resultArray {
            guard let item = rawItem as? [String: Any],
                  let type = item["type"] as? String else {
                continue
            }

            switch type {
            case "cameraStatus":
                if let status = item["cameraStatus"] as? String {
                    state.cameraStatus = status
                    let recordingNow = (status == "MovieRecording")
                    if recordingNow && !state.isRecording {
                        startRecTimer()
                    } else if !recordingNow && state.isRecording {
                        stopRecTimer()
                    }
                    state.isRecording = recordingNow
                }

            case "liveviewStatus":
                if let active = item["liveviewStatus"] as? Bool {
                    state.liveviewActive = active
                }

            case "zoomInformation", "zoomPosition":
                if let z = item["zoomPosition"] as? Double {
                    let clamped = max(0.0, min(100.0, z))
                    state.zoomPercent = clamped
                    sessionStorage.updateRealZoom(clamped)
                } else if let zInt = item["zoomPosition"] as? Int {
                    let clamped = max(0.0, min(100.0, Double(zInt)))
                    state.zoomPercent = clamped
                    sessionStorage.updateRealZoom(clamped)
                }

            case "batteryInfo":
                if let list = item["batteryInfo"] as? [[String: Any]], let first = list.first {
                    if let num = first["levelNumer"] as? Double,
                       let den = first["levelDenom"] as? Double, den > 0 {
                        state.batteryPercent = Int(((num / den) * 100.0).rounded())
                    } else if let pct = first["percent"] as? Int {
                        state.batteryPercent = pct
                    }
                }

            case "isoSpeedRate":
                if let cur = item["currentIsoSpeedRate"] as? String { state.currentIso = cur }
                if let list = item["isoSpeedRateCandidates"] as? [String], !list.isEmpty {
                    state.isoCandidates = list
                }

            case "fNumber":
                if let cur = item["currentFNumber"] as? String { state.currentFNumber = cur }
                if let list = item["fNumberCandidates"] as? [String], !list.isEmpty {
                    state.fNumberCandidates = list
                }

            case "shutterSpeed":
                if let cur = item["currentShutterSpeed"] as? String { state.currentShutterSpeed = cur }
                if let list = item["shutterSpeedCandidates"] as? [String], !list.isEmpty {
                    state.shutterSpeedCandidates = list
                }

            case "touchAFPosition":
                if let isSet = item["currentSet"] as? Bool { state.touchAFSet = isSet }
                if let coords = item["currentTouchCoordinates"] as? [Double], coords.count >= 2 {
                    state.touchAFX = coords[0]
                    state.touchAFY = coords[1]
                }

            default:
                break
            }
        }
    }

    // MARK: - Simulation / Camera Virtuelle 16:9

    private func activateSimulation(reason: String) {
        sessionStorage.activateSimulation(
            zoomPercent: state.zoomPercent,
            iso: state.currentIso,
            isRecording: state.isRecording,
            touchAFSet: state.touchAFSet,
            touchAFX: state.touchAFX,
            touchAFY: state.touchAFY
        )

        state.connectionState = .simulated
        state.statusText = reason
        state.cameraEndpointUrl = "virtual://ilce-7rm3/sony/camera"
        state.liveviewUrl = "virtual://ilce-7rm3/liveview"
        state.liveviewActive = true
        state.batteryPercent = 86
        state.cameraStatus = "IDLE"
        state.latencyMs = 9.5
        appendLog(reason)

        let storage = sessionStorage
        let timer = Self.makeSimulationTimer(storage: storage) { [weak self] cgImg, zPct, lat, fps, count in
            self?.onLiveviewCGImage?(cgImg)
            Task { @MainActor [weak self] in
                guard let self, self.state.connectionState == .simulated else { return }
                self.liveviewImage = UIImage(cgImage: cgImg)
                self.state.zoomPercent = zPct
                self.state.latencyMs = lat
                self.state.streamFps = fps
                self.state.framesReceived = count
            }
        }
        simTimer = timer
        timer.resume()
    }

    private nonisolated static func makeSimulationTimer(
        storage: SessionStorage,
        onFrame: @escaping @Sendable (CGImage, Double, Double, Double, UInt64) -> Void
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))

        var animTime = 0.0
        var lastTick = CFAbsoluteTimeGetCurrent()
        var frameCount: UInt64 = 0
        var fpsWindowCount: UInt64 = 0
        var fpsWindowStart = CFAbsoluteTimeGetCurrent()
        var measuredFps = 30.0

        timer.setEventHandler {
            let now = CFAbsoluteTimeGetCurrent()
            let dt = max(0.001, min(0.1, now - lastTick))
            lastTick = now
            animTime += dt

            let snap = storage.stepSimulationFrame(dt: dt)
            guard snap.active else { return }

            guard let img = SimulationFrameRenderer.renderFrame(
                animTime: animTime,
                zoomPercent: snap.zoomPercent,
                iso: snap.iso,
                isRecording: snap.isRecording,
                touchAFSet: snap.touchAFSet,
                touchAFX: snap.touchAFX,
                touchAFY: snap.touchAFY
            ) else {
                return
            }

            frameCount += 1
            fpsWindowCount += 1
            if now - fpsWindowStart >= 1.0 {
                measuredFps = Double(fpsWindowCount) / (now - fpsWindowStart)
                fpsWindowCount = 0
                fpsWindowStart = now
            }

            let lat = 9.0 + 2.4 * sin(animTime * 1.7)
            onFrame(img, snap.zoomPercent, lat, measuredFps, frameCount)
        }
        return timer
    }

    // MARK: - Commandes Zoom BLE (Sony RMT-P1BT) & Sequenceur

    private nonisolated func canControlZoom() -> (allowed: Bool, bleConnected: Bool, isSim: Bool) {
        let bleOk = bleController.isConnected
        let simOk = sessionStorage.isSimActive()
        return (bleOk || simOk, bleOk, simOk)
    }

    func actZoom(direction: ZoomDirection, movement: ZoomMovement) {
        let status = canControlZoom()
        guard status.allowed else {
            appendLog("Zoom BLE requis : appuyez sur Scanner BLE ou activez la Simulation.")
            return
        }

        sequencerStorage.setLastDirection(direction)
        let speed = sessionStorage.getBleZoomSpeed()

        if status.bleConnected {
            switch movement {
            case .start:
                _ = bleController.sendZoomStart(direction: direction, speed: speed)
            case .stop:
                _ = bleController.sendZoomStop(direction: direction)
            case .oneShot:
                if bleController.sendZoomStart(direction: direction, speed: speed) {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                        _ = self?.bleController.sendZoomStop(direction: direction)
                    }
                }
            }
            return
        }

        // Simulation : simule le comportement visuel Clear Image Zoom + log trame RMT-P1BT
        let zNow = sessionStorage.applySimZoom(direction: direction, movement: movement)
        state.zoomPercent = zNow
        let speedHex = String(format: "%02X", speed)
        switch movement {
        case .start:
            let opcode = (direction == .in) ? "45" : "47"
            appendLog("SIM BLE TX [02 \(opcode) \(speedHex)]")
        case .stop:
            let opcode = (direction == .in) ? "44" : "46"
            appendLog("SIM BLE TX [02 \(opcode) 00]")
        case .oneShot:
            let startOp = (direction == .in) ? "45" : "47"
            let stopOp = (direction == .in) ? "44" : "46"
            appendLog("SIM BLE 1-Shot [02 \(startOp) \(speedHex)] -> [02 \(stopOp) 00]")
        }
    }

    func startTimedZoom(_ request: TimedZoomRequest) {
        guard canControlZoom().allowed else {
            appendLog("Sequenceur BLE : connectez la camera en Bluetooth BLE ou activez la Simulation.")
            return
        }

        stopTimedZoom()

        var adjustedReq = request
        adjustedReq.bleSpeed = sessionStorage.setBleZoomSpeed(request.bleSpeed)
        state.bleZoomSpeed = adjustedReq.bleSpeed

        let semaphore = DispatchSemaphore(value: 0)
        let seqId = sequencerStorage.beginSequence(direction: adjustedReq.direction, semaphore: semaphore)

        state.timedZoomRunning = true
        state.timedZoomProgress = 0.0
        state.timedZoomLabel =
            (adjustedReq.direction == .in ? "BLE Push-In " : "BLE Pull-Out ") +
            String(format: "[0x%02X] ", adjustedReq.bleSpeed) +
            (adjustedReq.mode == .pulseTrain ? "(Impulsions)" : "(Continu)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runTimedZoomWorker(request: adjustedReq, sequenceId: seqId, semaphore: semaphore)
        }
    }

    func stopTimedZoom() {
        let stopInfo = sequencerStorage.cancelAndInspectStop()
        stopInfo.semaphore?.signal()

        state.timedZoomRunning = false
        state.timedZoomProgress = 0.0
        state.timedZoomLabel = ""

        if stopInfo.shouldSendStop && canControlZoom().allowed {
            actZoom(direction: stopInfo.dirToStop, movement: .stop)
        }
    }

    private nonisolated func runTimedZoomWorker(
        request: TimedZoomRequest,
        sequenceId: UInt64,
        semaphore: DispatchSemaphore
    ) {
        let totalSec = max(0.5, min(15.0, request.durationSec))
        let startTime = CFAbsoluteTimeGetCurrent()

        func shouldAbort() -> Bool {
            !canControlZoom().allowed || sequencerStorage.isSequenceCancelled(sequenceId: sequenceId)
        }

        func sendZoom(movement: ZoomMovement) {
            let status = canControlZoom()
            guard status.allowed else { return }

            if status.bleConnected {
                switch movement {
                case .start:
                    _ = bleController.sendZoomStart(direction: request.direction, speed: request.bleSpeed)
                case .stop:
                    _ = bleController.sendZoomStop(direction: request.direction)
                case .oneShot:
                    break
                }
            } else if status.isSim {
                let zNow = sessionStorage.applySimZoom(direction: request.direction, movement: movement)
                Task { @MainActor [weak self] in
                    self?.state.zoomPercent = zNow
                }
            }
        }

        func stopMotorIfActive() {
            let wasMotorActive = sequencerStorage.takeMotorActive()
            if wasMotorActive && canControlZoom().allowed {
                sendZoom(movement: .stop)
            }
        }

        let dirTxt = request.direction == .in ? "Push-In" : "Pull-Out"
        logFromBackground(String(format: "Sequenceur BLE demarre : %@ %.1fs (vitesse 0x%02X)", dirTxt, totalSec, request.bleSpeed))

        if request.mode == .continuousSweep {
            if !shouldAbort() {
                sequencerStorage.markMotorStarted(direction: request.direction)
                sendZoom(movement: .start)
            }

            while !shouldAbort() {
                let progress = max(0.0, min(1.0, (CFAbsoluteTimeGetCurrent() - startTime) / totalSec))
                Task { @MainActor [weak self] in
                    self?.state.timedZoomProgress = progress
                }
                if progress >= 1.0 { break }

                if sessionStorage.isSimActive() && !bleController.isConnected {
                    let z = sessionStorage.currentZoom()
                    if request.useTargetPercent {
                        if request.direction == .in && z >= request.targetPercent { break }
                        if request.direction == .out && z <= request.targetPercent { break }
                    } else {
                        if request.direction == .in && z >= 99.8 { break }
                        if request.direction == .out && z <= 0.2 { break }
                    }
                }

                _ = semaphore.wait(timeout: .now() + .milliseconds(25))
            }
            stopMotorIfActive()
        } else {
            let onMs = max(30, min(500, request.pulseOnMs))
            let offMs = max(30, min(1000, request.pulseOffMs))

            while !shouldAbort() {
                let progress = max(0.0, min(1.0, (CFAbsoluteTimeGetCurrent() - startTime) / totalSec))
                if progress >= 1.0 { break }

                sequencerStorage.markMotorStarted(direction: request.direction)
                sendZoom(movement: .start)

                _ = semaphore.wait(timeout: .now() + .milliseconds(onMs))
                stopMotorIfActive()

                if shouldAbort() { break }

                let nowProgress = max(0.0, min(1.0, (CFAbsoluteTimeGetCurrent() - startTime) / totalSec))
                Task { @MainActor [weak self] in
                    self?.state.timedZoomProgress = nowProgress
                }

                if sessionStorage.isSimActive() && !bleController.isConnected {
                    let z = sessionStorage.currentZoom()
                    if request.direction == .in && z >= 99.8 { break }
                    if request.direction == .out && z <= 0.2 { break }
                }

                _ = semaphore.wait(timeout: .now() + .milliseconds(offMs))
            }
            stopMotorIfActive()
        }

        if sequencerStorage.finishIfCurrent(sequenceId: sequenceId) {
            Task { @MainActor [weak self] in
                self?.state.timedZoomRunning = false
                self?.state.timedZoomProgress = 0.0
                self?.state.timedZoomLabel = ""
                self?.appendLog("Sequenceur Zoom BLE termine.")
            }
        }
    }

    func setTouchAFPosition(normX: Double, normY: Double) {
        let cx = max(0.0, min(100.0, normX))
        let cy = max(0.0, min(100.0, normY))

        state.touchAFSet = true
        state.touchAFX = cx
        state.touchAFY = cy

        if sessionStorage.setTouchAF(set: true, x: cx, y: cy) {
            appendLog("SIM setTouchAFPosition(\(Int(cx))%, \(Int(cy))%)")
            return
        }

        enqueueJsonRpc(
            method: "setTouchAFPosition",
            params: [.double(cx), .double(cy)]
        ) { [weak self] res in
            self?.logFromBackground(res.ok ? "TouchAF OK [\(Int(cx)), \(Int(cy))]" : "TouchAF erreur: \(res.error)")
        }
    }

    func cancelTouchAFPosition() {
        state.touchAFSet = false
        if sessionStorage.setTouchAF(set: false, x: state.touchAFX, y: state.touchAFY) {
            appendLog("SIM cancelTouchAFPosition()")
            return
        }
        enqueueJsonRpc(method: "cancelTouchAFPosition", params: []) { _ in }
    }

    func setIsoSpeedRate(_ iso: String) {
        let previous = state.currentIso
        state.currentIso = iso
        if sessionStorage.setSimIso(iso) {
            appendLog("SIM setIsoSpeedRate(\(iso))")
            return
        }
        appendLog("Envoi ISO -> \(iso)...")
        enqueueJsonRpc(method: "setIsoSpeedRate", params: [.string(iso)]) { [weak self] res in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if res.ok {
                    self.appendLog("ISO -> \(iso)")
                } else {
                    self.state.currentIso = previous
                    self.appendLog("ISO erreur (\(iso)): \(res.error)")
                }
            }
        }
    }

    func setFNumber(_ fNumber: String) {
        let previous = state.currentFNumber
        state.currentFNumber = fNumber
        if sessionStorage.isSimActive() {
            appendLog("SIM setFNumber(f/\(fNumber))")
            return
        }
        appendLog("Envoi Ouverture -> f/\(fNumber)...")
        enqueueJsonRpc(method: "setFNumber", params: [.string(fNumber)]) { [weak self] res in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if res.ok {
                    self.appendLog("Ouverture -> f/\(fNumber)")
                } else {
                    self.state.currentFNumber = previous
                    self.appendLog("Ouverture erreur (f/\(fNumber)): \(res.error) — molette en A/M ?")
                }
            }
        }
    }

    func stepFNumber(delta: Int) {
        let candidates = state.fNumberCandidates
        guard !candidates.isEmpty else {
            appendLog("Ouverture : aucune valeur disponible.")
            return
        }
        let currentIdx = candidates.firstIndex(of: state.currentFNumber) ?? 0
        let targetIdx = max(0, min(candidates.count - 1, currentIdx + delta))
        let target = candidates[targetIdx]
        if target == state.currentFNumber {
            appendLog("Ouverture deja en butee (f/\(target)).")
            return
        }
        setFNumber(target)
    }

    func setShutterSpeed(_ shutter: String) {
        let previous = state.currentShutterSpeed
        state.currentShutterSpeed = shutter
        if sessionStorage.isSimActive() {
            appendLog("SIM setShutterSpeed(\(shutter))")
            return
        }
        appendLog("Envoi Vitesse -> \(shutter)...")
        enqueueJsonRpc(method: "setShutterSpeed", params: [.string(shutter)]) { [weak self] res in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if res.ok {
                    self.appendLog("Vitesse -> \(shutter)")
                } else {
                    self.state.currentShutterSpeed = previous
                    self.appendLog("Vitesse erreur (\(shutter)): \(res.error) — molette en S/M ?")
                }
            }
        }
    }

    func startMovieRec() {
        if sessionStorage.isSimActive() {
            sessionStorage.setSimRecording(true)
            state.isRecording = true
            state.cameraStatus = "MovieRecording"
            startRecTimer()
            appendLog("SIM startMovieRec() -> REC ON")
            return
        }

        enqueueJsonRpc(method: "startMovieRec", params: []) { [weak self] res in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if res.ok {
                    self.state.isRecording = true
                    self.state.cameraStatus = "MovieRecording"
                    self.startRecTimer()
                    self.appendLog("REC demarre sur a7R III.")
                } else {
                    self.appendLog("startMovieRec erreur: \(res.error)")
                }
            }
        }
    }

    func stopMovieRec() {
        if sessionStorage.isSimActive() {
            sessionStorage.setSimRecording(false)
            state.isRecording = false
            state.cameraStatus = "IDLE"
            stopRecTimer()
            appendLog("SIM stopMovieRec() -> REC OFF")
            return
        }

        enqueueJsonRpc(method: "stopMovieRec", params: []) { [weak self] res in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if res.ok {
                    self.state.isRecording = false
                    self.state.cameraStatus = "IDLE"
                    self.stopRecTimer()
                    self.appendLog("REC arrete.")
                } else {
                    self.appendLog("stopMovieRec erreur: \(res.error)")
                }
            }
        }
    }

    // MARK: - HTTP JSON-RPC

    private nonisolated func enqueueJsonRpc(
        method: String,
        params: [RpcParam],
        completion: @escaping @Sendable (RpcResponse) -> Void
    ) {
        commandQueue.async { [weak self] in
            guard let self else { return }
            guard self.isSessionAndCommandAllowed().active else {
                completion(RpcResponse(error: "Aucune session active (connectez la camera ou activez la simulation)"))
                return
            }

            let endpoint = self.nextRpcEndpointAndId()
            guard let url = URL(string: "http://\(endpoint.host):\(endpoint.port)\(endpoint.path)") else {
                completion(RpcResponse(error: "URL RPC invalide"))
                return
            }

            let bodyObj: [String: Any] = [
                "method": method,
                "params": params.map(\.jsonValue),
                "id": endpoint.reqId,
                "version": "1.0"
            ]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else {
                completion(RpcResponse(error: "Serialisation JSON impossible"))
                return
            }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = bodyData
            req.timeoutInterval = 2.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let sem = DispatchSemaphore(value: 0)
            let box = RpcResultBox()
            let t0 = CFAbsoluteTimeGetCurrent()

            let task = URLSession.shared.dataTask(with: req) { data, response, err in
                let latency = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                if let err {
                    box.value = RpcResponse(latencyMs: latency, error: err.localizedDescription)
                } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    box.value = RpcResponse(latencyMs: latency, error: "HTTP \(http.statusCode)")
                } else if let data,
                          let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    if let rpcErr = parsed["error"] {
                        box.value = RpcResponse(latencyMs: latency, error: "\(rpcErr)")
                    } else {
                        box.value = RpcResponse(ok: true, latencyMs: latency, rawData: data)
                    }
                } else {
                    box.value = RpcResponse(latencyMs: latency, error: "JSON invalide")
                }
                sem.signal()
            }
            task.resume()
            sem.wait()
            completion(box.value)
        }
    }

    private nonisolated func sendJsonRpc(method: String, params: [RpcParam], timeoutSec: Double) async -> RpcResponse {
        let endpoint = nextRpcEndpointAndId()
        guard let url = URL(string: "http://\(endpoint.host):\(endpoint.port)\(endpoint.path)") else {
            return RpcResponse(error: "URL RPC invalide")
        }

        let bodyObj: [String: Any] = [
            "method": method,
            "params": params.map(\.jsonValue),
            "id": endpoint.reqId,
            "version": "1.0"
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            return RpcResponse(error: "Serialisation JSON impossible")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.timeoutInterval = timeoutSec
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let latency = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                return RpcResponse(latencyMs: latency, error: "HTTP \(code)")
            }
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return RpcResponse(latencyMs: latency, error: "JSON invalide")
            }
            if let err = parsed["error"] {
                return RpcResponse(latencyMs: latency, error: "\(err)")
            }
            return RpcResponse(ok: true, latencyMs: latency, rawData: data)
        } catch {
            let latency = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            return RpcResponse(latencyMs: latency, error: error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func startRecTimer() {
        recTimer?.invalidate()
        recStartTime = Date()
        state.recordingElapsedSec = 0.0
        recTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recStartTime, self.state.isRecording else { return }
                self.state.recordingElapsedSec = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopRecTimer() {
        recTimer?.invalidate()
        recTimer = nil
        recStartTime = nil
    }

    func logExternal(_ entry: String) {
        appendLog(entry)
    }

    private func appendLog(_ entry: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let line = "[\(fmt.string(from: Date()))] \(entry)"
        state.recentLogs.append(line)
        if state.recentLogs.count > 50 {
            state.recentLogs.removeFirst(state.recentLogs.count - 50)
        }
    }
}
