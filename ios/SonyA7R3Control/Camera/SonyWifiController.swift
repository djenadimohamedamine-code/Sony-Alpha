import Darwin
import Foundation
import UIKit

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

    private let liveviewParser = LiveviewBinaryParser()
    private let commandQueue = DispatchQueue(label: "com.mimo.sonya7r3.rpc.commands")
    private let sessionLock = NSLock()
    private let seqLock = NSLock()

    // Etat interne thread-safe (accede uniquement via methodes synchrones)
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

    private var activeHost = "192.168.122.1"
    private var activePort = 8080
    private var activeRpcPath = "/sony/camera"
    private var rpcRequestId = 1

    private var connectGeneration: UInt64 = 0
    private var zoomSeqGeneration: UInt64 = 0
    private var zoomSeqRunning = false
    private var zoomSeqMotorActive = false
    private var lastZoomDir: ZoomDirection = .in
    private var zoomSeqSemaphore: DispatchSemaphore?

    private var recStartTime: Date?
    private var recTimer: Timer?
    private var simTimer: DispatchSourceTimer?
    private var pollingTask: Task<Void, Never>?

    init() {
        setupLiveviewCallbacks()
        appendLog("Controleur iOS Sony ILCE-7RM3 initialise.")
    }

    private func setupLiveviewCallbacks() {
        liveviewParser.onFrameDecoded = { [weak self] image, metrics in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.liveviewImage = image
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

    // MARK: - Helpers synchrones de verrouillage (compatibles Swift Concurrency / noasync)

    private nonisolated func withSessionLock<T>(_ body: () -> T) -> T {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return body()
    }

    private nonisolated func withSeqLock<T>(_ body: () -> T) -> T {
        seqLock.lock()
        defer { seqLock.unlock() }
        return body()
    }

    private nonisolated func isConnectCancelled(gen: UInt64) -> Bool {
        withSessionLock { stopRequested || (gen != connectGeneration) }
    }

    private nonisolated func isSessionAndCommandAllowed() -> (active: Bool, isSim: Bool) {
        withSessionLock { (sessionActive && !stopRequested, simActive) }
    }

    private nonisolated func setEndpoint(host: String, port: Int, path: String) {
        withSessionLock {
            activeHost = host
            activePort = port
            activeRpcPath = path
        }
    }

    private nonisolated func nextRpcEndpointAndId() -> (host: String, port: Int, path: String, reqId: Int) {
        withSessionLock {
            rpcRequestId += 1
            return (activeHost, activePort, activeRpcPath, rpcRequestId)
        }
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
        state.statusText = runSsdpFirst ? "Scan SSDP en cours..." : "Connexion a \(targetIp)..."

        let myGen: UInt64 = withSessionLock {
            connectGeneration += 1
            stopRequested = false
            return connectGeneration
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            if runSsdpFirst {
                if let discovered = await self.discoverCamera(timeoutSeconds: 2) {
                    if self.isConnectCancelled(gen: myGen) { return }
                    let path = await self.extractPath(from: discovered.cameraServiceUrl) ?? "/sony/camera"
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
                    self.state.statusText = "Echec connexion (\(targetIp))"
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

        withSessionLock {
            connectGeneration += 1
            sessionActive = false
            stopRequested = true
            simActive = false
            simZoomMoving = false
            simZoomDirection = 0
        }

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
        withSessionLock {
            sessionActive = false
            stopRequested = true
            simActive = false
            simZoomMoving = false
            simZoomDirection = 0
        }

        stopTimedZoom()
        pollingTask?.cancel()
        pollingTask = nil
        liveviewParser.stop()

        simTimer?.cancel()
        simTimer = nil
        stopRecTimer()

        withSessionLock {
            stopRequested = false
        }
    }

    private func extractPath(from urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        return url.path.isEmpty ? "/sony/camera" : url.path
    }

    // MARK: - Decouverte SSDP (239.255.255.250:1900)

    func discoverCamera(timeoutSeconds: Int = 2) async -> SsdpDiscoveryResult? {
        await Task.detached(priority: .userInitiated) { [weak self] () -> SsdpDiscoveryResult? in
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else {
                self?.logFromBackground("SSDP erreur : creation socket UDP impossible.")
                return nil
            }
            defer { Darwin.close(sock) }

            var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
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
                self?.logFromBackground("SSDP : envoi multicast impossible sur ce reseau.")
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
                self?.logFromBackground("SSDP : aucune reponse de Sony a7R III.")
                return nil
            }

            let response = String(cString: buffer)
            var locationUrl = ""
            for rawLine in response.components(separatedBy: .newlines) {
                let lower = rawLine.lowercased()
                if lower.hasPrefix("location:") {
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
            req.timeoutInterval = 1.5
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
        }.value
    }

    // MARK: - Initialisation Session Sony HTTP JSON-RPC

    private func initializeRealSession(host: String, port: Int, rpcPath: String, gen: UInt64) async -> Bool {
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
           let json = lvRes.json,
           let resultArr = json["result"] as? [Any],
           let first = resultArr.first as? String,
           !first.isEmpty {
            streamUrl = first
        }

        let activated = withSessionLock { () -> Bool in
            if stopRequested || gen != connectGeneration {
                return false
            }
            sessionActive = true
            simActive = false
            return true
        }
        guard activated else { return false }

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
        }

        liveviewParser.start(urlString: finalStreamUrl)
        startEventPollingLoop(gen: gen)
        return true
    }

    private func startEventPollingLoop(gen: UInt64) {
        pollingTask?.cancel()
        pollingTask = Task.detached(priority: .utility) { [weak self] in
            var firstSnapshot = true
            var consecutiveFailures = 0

            while let self, !Task.isCancelled {
                if self.isConnectCancelled(gen: gen) { break }

                let timeout = firstSnapshot ? 2.5 : 12.0
                let res = await self.sendJsonRpc(method: "getEvent", params: [!firstSnapshot], timeoutSec: timeout)
                if Task.isCancelled || self.isConnectCancelled(gen: gen) { break }

                if res.ok, let json = res.json {
                    firstSnapshot = false
                    consecutiveFailures = 0
                    await self.applyGetEvent(json: json, latencyMs: res.latencyMs)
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
                    withSessionLock { latestRealZoomPercent = clamped }
                } else if let zInt = item["zoomPosition"] as? Int {
                    let clamped = max(0.0, min(100.0, Double(zInt)))
                    state.zoomPercent = clamped
                    withSessionLock { latestRealZoomPercent = clamped }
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
        withSessionLock {
            sessionActive = true
            stopRequested = false
            simActive = true
            simZoomMoving = false
            simZoomDirection = 0
            simZoomPercent = state.zoomPercent
            simIso = state.currentIso
            simIsRecording = state.isRecording
            simTouchAFSet = state.touchAFSet
            simTouchAFX = state.touchAFX
            simTouchAFY = state.touchAFY
        }

        state.connectionState = .simulated
        state.statusText = reason
        state.cameraEndpointUrl = "virtual://ilce-7rm3/sony/camera"
        state.liveviewUrl = "virtual://ilce-7rm3/liveview"
        state.liveviewActive = true
        state.batteryPercent = 86
        state.cameraStatus = "IDLE"
        state.latencyMs = 9.5
        appendLog(reason)

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        var animTime = 0.0
        var lastTick = CFAbsoluteTimeGetCurrent()
        var frameCount: UInt64 = 0
        var fpsWindowCount: UInt64 = 0
        var fpsWindowStart = CFAbsoluteTimeGetCurrent()
        var measuredFps = 30.0

        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let dt = max(0.001, min(0.1, now - lastTick))
            lastTick = now
            animTime += dt

            let simSnapshot = self.withSessionLock { () -> (Bool, Double, String, Bool, Bool, Double, Double) in
                let isSim = self.simActive && !self.stopRequested
                if !isSim {
                    return (false, 0, "800", false, false, 50, 50)
                }
                if self.simZoomMoving && self.simZoomDirection != 0 {
                    self.simZoomPercent = max(
                        0.0,
                        min(100.0, self.simZoomPercent + Double(self.simZoomDirection) * dt * 31.25)
                    )
                }
                return (
                    true,
                    self.simZoomPercent,
                    self.simIso,
                    self.simIsRecording,
                    self.simTouchAFSet,
                    self.simTouchAFX,
                    self.simTouchAFY
                )
            }
            guard simSnapshot.0 else { return }

            guard let img = SimulationFrameRenderer.renderFrame(
                animTime: animTime,
                zoomPercent: simSnapshot.1,
                iso: simSnapshot.2,
                isRecording: simSnapshot.3,
                touchAFSet: simSnapshot.4,
                touchAFX: simSnapshot.5,
                touchAFY: simSnapshot.6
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
            let fpsSnapshot = measuredFps
            let countSnapshot = frameCount

            Task { @MainActor [weak self] in
                guard let self, self.state.connectionState == .simulated else { return }
                self.liveviewImage = img
                self.state.zoomPercent = simSnapshot.1
                self.state.latencyMs = lat
                self.state.streamFps = fpsSnapshot
                self.state.framesReceived = countSnapshot
            }
        }
        simTimer = timer
        timer.resume()
    }

    // MARK: - Commandes Camera (actZoom, Sequenceur, Touch AF, Exposition, REC)

    func actZoom(direction: ZoomDirection, movement: ZoomMovement) {
        let status = isSessionAndCommandAllowed()
        guard status.active else { return }

        withSeqLock { lastZoomDir = direction }

        if status.isSim {
            let zNow = withSessionLock { () -> Double in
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

            state.zoomPercent = zNow
            appendLog("SIM actZoom([\"\(direction.rawValue)\", \"\(movement.rawValue)\"])")
            return
        }

        enqueueJsonRpc(method: "actZoom", params: [direction.rawValue, movement.rawValue]) { [weak self] res in
            if res.ok {
                self?.logFromBackground("actZoom([\"\(direction.rawValue)\", \"\(movement.rawValue)\"]) OK (\(Int(res.latencyMs)) ms)")
            } else {
                self?.logFromBackground("actZoom erreur: \(res.error)")
            }
        }
    }

    func startTimedZoom(_ request: TimedZoomRequest) {
        guard isSessionAndCommandAllowed().active else { return }

        stopTimedZoom()

        let semaphore = DispatchSemaphore(value: 0)
        let seqId = withSeqLock { () -> UInt64 in
            zoomSeqGeneration += 1
            zoomSeqRunning = true
            zoomSeqMotorActive = false
            lastZoomDir = request.direction
            zoomSeqSemaphore = semaphore
            return zoomSeqGeneration
        }

        state.timedZoomRunning = true
        state.timedZoomProgress = 0.0
        state.timedZoomLabel =
            (request.direction == .in ? "Auto Push-In " : "Auto Pull-Out ") +
            (request.mode == .pulseTrain ? "(Impulsions)" : "(Continu)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runTimedZoomWorker(request: request, sequenceId: seqId, semaphore: semaphore)
        }
    }

    func stopTimedZoom() {
        let stopInfo = withSeqLock { () -> (DispatchSemaphore?, Bool, ZoomDirection) in
            zoomSeqGeneration += 1
            let sem = zoomSeqSemaphore
            let shouldSendStop = zoomSeqMotorActive
            let dirToStop = lastZoomDir
            zoomSeqRunning = false
            zoomSeqMotorActive = false
            return (sem, shouldSendStop, dirToStop)
        }

        stopInfo.0?.signal()

        state.timedZoomRunning = false
        state.timedZoomProgress = 0.0
        state.timedZoomLabel = ""

        if stopInfo.1 && isSessionAndCommandAllowed().active {
            actZoom(direction: stopInfo.2, movement: .stop)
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
            let stopped = !isSessionAndCommandAllowed().active
            let cancelled = withSeqLock { zoomSeqGeneration != sequenceId }
            return stopped || cancelled
        }

        func stopMotorIfActive() {
            let wasMotorActive = withSeqLock { () -> Bool in
                let prev = zoomSeqMotorActive
                zoomSeqMotorActive = false
                return prev
            }
            if wasMotorActive && isSessionAndCommandAllowed().active {
                Task { @MainActor [weak self] in
                    self?.actZoom(direction: request.direction, movement: .stop)
                }
            }
        }

        func currentZoom() -> Double {
            withSessionLock { simActive ? simZoomPercent : latestRealZoomPercent }
        }

        let dirTxt = request.direction == .in ? "Push-In" : "Pull-Out"
        logFromBackground("Sequenceur Zoom demarre : \(dirTxt) \(String(format: "%.1fs", totalSec))")

        if request.mode == .continuousSweep {
            if !shouldAbort() {
                withSeqLock {
                    lastZoomDir = request.direction
                    zoomSeqMotorActive = true
                }
                Task { @MainActor [weak self] in
                    self?.actZoom(direction: request.direction, movement: .start)
                }
            }

            while !shouldAbort() {
                let progress = max(0.0, min(1.0, (CFAbsoluteTimeGetCurrent() - startTime) / totalSec))
                Task { @MainActor [weak self] in
                    self?.state.timedZoomProgress = progress
                }
                if progress >= 1.0 { break }

                let z = currentZoom()
                if request.useTargetPercent {
                    if request.direction == .in && z >= request.targetPercent { break }
                    if request.direction == .out && z <= request.targetPercent { break }
                } else {
                    if request.direction == .in && z >= 99.8 { break }
                    if request.direction == .out && z <= 0.2 { break }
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

                withSeqLock {
                    lastZoomDir = request.direction
                    zoomSeqMotorActive = true
                }
                Task { @MainActor [weak self] in
                    self?.actZoom(direction: request.direction, movement: .start)
                }

                _ = semaphore.wait(timeout: .now() + .milliseconds(onMs))
                stopMotorIfActive()

                if shouldAbort() { break }

                let nowProgress = max(0.0, min(1.0, (CFAbsoluteTimeGetCurrent() - startTime) / totalSec))
                Task { @MainActor [weak self] in
                    self?.state.timedZoomProgress = nowProgress
                }

                let z = currentZoom()
                if request.direction == .in && z >= 99.8 { break }
                if request.direction == .out && z <= 0.2 { break }

                _ = semaphore.wait(timeout: .now() + .milliseconds(offMs))
            }
            stopMotorIfActive()
        }

        let finishedNormally = withSeqLock { () -> Bool in
            guard zoomSeqGeneration == sequenceId else { return false }
            zoomSeqRunning = false
            return true
        }

        if finishedNormally {
            Task { @MainActor [weak self] in
                self?.state.timedZoomRunning = false
                self?.state.timedZoomProgress = 0.0
                self?.state.timedZoomLabel = ""
                self?.appendLog("Sequenceur Zoom termine.")
            }
        }
    }

    func setTouchAFPosition(normX: Double, normY: Double) {
        let cx = max(0.0, min(100.0, normX))
        let cy = max(0.0, min(100.0, normY))

        state.touchAFSet = true
        state.touchAFX = cx
        state.touchAFY = cy

        let isSim = withSessionLock { () -> Bool in
            simTouchAFSet = true
            simTouchAFX = cx
            simTouchAFY = cy
            return simActive
        }

        if isSim {
            appendLog("SIM setTouchAFPosition(\(Int(cx))%, \(Int(cy))%)")
            return
        }

        enqueueJsonRpc(method: "setTouchAFPosition", params: [cx, cy]) { [weak self] res in
            self?.logFromBackground(res.ok ? "TouchAF OK [\(Int(cx)), \(Int(cy))]" : "TouchAF erreur: \(res.error)")
        }
    }

    func cancelTouchAFPosition() {
        state.touchAFSet = false
        let isSim = withSessionLock { () -> Bool in
            simTouchAFSet = false
            return simActive
        }

        if isSim {
            appendLog("SIM cancelTouchAFPosition()")
            return
        }
        enqueueJsonRpc(method: "cancelTouchAFPosition", params: []) { _ in }
    }

    func setIsoSpeedRate(_ iso: String) {
        state.currentIso = iso
        let isSim = withSessionLock { () -> Bool in
            simIso = iso
            return simActive
        }

        if isSim {
            appendLog("SIM setIsoSpeedRate(\(iso))")
            return
        }
        enqueueJsonRpc(method: "setIsoSpeedRate", params: [iso]) { [weak self] res in
            self?.logFromBackground(res.ok ? "ISO -> \(iso)" : "ISO erreur: \(res.error)")
        }
    }

    func setFNumber(_ fNumber: String) {
        state.currentFNumber = fNumber
        let isSim = withSessionLock { simActive }

        if isSim {
            appendLog("SIM setFNumber(f/\(fNumber))")
            return
        }
        enqueueJsonRpc(method: "setFNumber", params: [fNumber]) { [weak self] res in
            self?.logFromBackground(res.ok ? "Ouverture -> f/\(fNumber)" : "Ouverture erreur: \(res.error)")
        }
    }

    func setShutterSpeed(_ shutter: String) {
        state.currentShutterSpeed = shutter
        let isSim = withSessionLock { simActive }

        if isSim {
            appendLog("SIM setShutterSpeed(\(shutter))")
            return
        }
        enqueueJsonRpc(method: "setShutterSpeed", params: [shutter]) { [weak self] res in
            self?.logFromBackground(res.ok ? "Vitesse -> \(shutter)" : "Vitesse erreur: \(res.error)")
        }
    }

    func startMovieRec() {
        let isSim = withSessionLock { simActive }

        if isSim {
            withSessionLock { simIsRecording = true }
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
        let isSim = withSessionLock { simActive }

        if isSim {
            withSessionLock { simIsRecording = false }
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

    private struct RpcResponse {
        var ok: Bool = false
        var latencyMs: Double = 0.0
        var json: [String: Any]?
        var error: String = ""
    }

    private final class RpcResultBox: @unchecked Sendable {
        var value = RpcResponse()
    }

    private nonisolated func enqueueJsonRpc(
        method: String,
        params: [Any],
        completion: @escaping @Sendable (RpcResponse) -> Void
    ) {
        let paramsCopy = params
        commandQueue.async { [weak self] in
            guard let self else { return }
            guard self.isSessionAndCommandAllowed().active else { return }

            let endpoint = self.nextRpcEndpointAndId()
            guard let url = URL(string: "http://\(endpoint.host):\(endpoint.port)\(endpoint.path)") else {
                completion(RpcResponse(error: "URL RPC invalide"))
                return
            }

            let bodyObj: [String: Any] = [
                "method": method,
                "params": paramsCopy,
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
                          let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let rpcErr = parsed["error"] {
                        box.value = RpcResponse(latencyMs: latency, error: "\(rpcErr)")
                    } else {
                        box.value = RpcResponse(ok: true, latencyMs: latency, json: parsed)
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

    private nonisolated func sendJsonRpc(method: String, params: [Any], timeoutSec: Double) async -> RpcResponse {
        let endpoint = nextRpcEndpointAndId()
        guard let url = URL(string: "http://\(endpoint.host):\(endpoint.port)\(endpoint.path)") else {
            return RpcResponse(error: "URL RPC invalide")
        }

        let bodyObj: [String: Any] = [
            "method": method,
            "params": params,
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
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return RpcResponse(latencyMs: latency, error: "JSON invalide")
            }
            if let err = parsed["error"] {
                return RpcResponse(latencyMs: latency, error: "\(err)")
            }
            return RpcResponse(ok: true, latencyMs: latency, json: parsed)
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
