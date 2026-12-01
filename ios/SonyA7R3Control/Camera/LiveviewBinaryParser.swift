import Foundation
import UIKit

struct LiveviewMetrics: Sendable {
    var framesReceived: UInt64 = 0
    var resyncCount: UInt64 = 0
    var fps: Double = 0.0
}

/// Parseur HTTP binaire pour le flux Liveview Sony Camera Remote API :
/// - Common Header (8 octets) : 0xFF | 0x01 (JPEG) ou 0x02 (FrameInfo) | seq(2 BE) | ts(4 BE)
/// - Payload Header (128 octets) : "$5hy" (0x24 0x35 0x68 0x79) | jpegSize(3 BE) | padding(1) | reserved(120)
/// - Payload Data (jpegSize) + Padding (paddingSize)
final class LiveviewBinaryParser: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private enum ParseState {
        case waitingHeaders
        case waitingPayload
    }

    private let commonHeaderSize = 8
    private let payloadHeaderSize = 128
    private var combinedHeaderSize: Int { commonHeaderSize + payloadHeaderSize }
    private let maxPayloadSizeBytes = 8 * 1024 * 1024
    private let payloadMagic: [UInt8] = [0x24, 0x35, 0x68, 0x79] // "$5hy"

    private let parseQueue = DispatchQueue(label: "com.mimo.sonya7r3.liveview.parser", qos: .userInteractive)
    private let stateLock = NSLock()

    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var activeUrl: URL?
    private var running = false

    private var rxBuffer: [UInt8] = []
    private var rxReadPos = 0
    private var parseState: ParseState = .waitingHeaders
    private var pendingPayloadType: UInt8 = 0
    private var pendingPayloadSize = 0
    private var pendingPaddingSize = 0

    private var framesReceived: UInt64 = 0
    private var resyncCount: UInt64 = 0
    private var fpsWindowFrames: UInt64 = 0
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    private var currentFps: Double = 0.0

    var onFrameDecoded: (@Sendable (CGImage, LiveviewMetrics) -> Void)?
    var onStreamConnected: (@Sendable (Bool) -> Void)?

    func start(urlString: String) {
        stop()
        guard let url = URL(string: urlString) else { return }

        parseQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.activeUrl = url
            self.running = true
            self.rxBuffer.removeAll(keepingCapacity: true)
            self.rxReadPos = 0
            self.parseState = .waitingHeaders
            self.fpsWindowFrames = 0
            self.fpsWindowStart = CFAbsoluteTimeGetCurrent()
            self.currentFps = 0.0
            self.stateLock.unlock()

            self.openStream(url: url)
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        activeUrl = nil
        let taskToCancel = dataTask
        let sessionToInvalidate = session
        dataTask = nil
        session = nil
        stateLock.unlock()

        taskToCancel?.cancel()
        sessionToInvalidate?.invalidateAndCancel()

        parseQueue.async { [weak self] in
            guard let self else { return }
            self.rxBuffer.removeAll(keepingCapacity: false)
            self.rxReadPos = 0
            self.parseState = .waitingHeaders
        }
        onStreamConnected?(false)
    }

    private func openStream(url: URL) {
        stateLock.lock()
        let shouldRun = running
        stateLock.unlock()
        guard shouldRun else { return }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false

        let newSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let task = newSession.dataTask(with: request)

        stateLock.lock()
        if !running {
            stateLock.unlock()
            newSession.invalidateAndCancel()
            return
        }
        session = newSession
        dataTask = task
        stateLock.unlock()

        task.resume()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            onStreamConnected?(true)
            completionHandler(.allow)
        } else {
            onStreamConnected?(false)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        let stillRunning = running
        stateLock.unlock()
        guard stillRunning, !data.isEmpty else { return }

        let bytes = [UInt8](data)
        parseQueue.async { [weak self] in
            self?.feedBytes(bytes)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onStreamConnected?(false)

        stateLock.lock()
        let shouldReconnect = running
        let url = activeUrl
        self.dataTask = nil
        let oldSession = self.session
        self.session = nil
        stateLock.unlock()

        oldSession?.finishTasksAndInvalidate()

        guard shouldReconnect, let reconnectUrl = url else { return }
        parseQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.rxBuffer.removeAll(keepingCapacity: true)
            self.rxReadPos = 0
            self.parseState = .waitingHeaders
            self.openStream(url: reconnectUrl)
        }
    }

    // MARK: - Binary Framing & Resynchronization

    func feedBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        rxBuffer.append(contentsOf: bytes)

        while true {
            let available = rxBuffer.count - rxReadPos

            if parseState == .waitingHeaders {
                if available < combinedHeaderSize {
                    break
                }

                if !isValidCombinedHeader(at: rxReadPos) {
                    var searchOffset = 1
                    var found = false
                    while rxReadPos + searchOffset + combinedHeaderSize <= rxBuffer.count {
                        if isValidCombinedHeader(at: rxReadPos + searchOffset) {
                            found = true
                            break
                        }
                        searchOffset += 1
                    }

                    if !found {
                        let safeAdvance = max(0, available - (combinedHeaderSize - 1))
                        if safeAdvance > 0 {
                            rxReadPos += safeAdvance
                            resyncCount += 1
                        }
                        break
                    }

                    rxReadPos += searchOffset
                    resyncCount += 1
                    continue
                }

                // Common Header (8 octets)
                pendingPayloadType = rxBuffer[rxReadPos + 1]

                // Payload Header (128 octets) : taille JPEG sur 3 octets Big-Endian aux offsets 4..6
                let payloadHdrOffset = rxReadPos + commonHeaderSize
                let b4 = Int(rxBuffer[payloadHdrOffset + 4])
                let b5 = Int(rxBuffer[payloadHdrOffset + 5])
                let b6 = Int(rxBuffer[payloadHdrOffset + 6])
                pendingPayloadSize = (b4 << 16) | (b5 << 8) | b6
                pendingPaddingSize = Int(rxBuffer[payloadHdrOffset + 7])

                if pendingPayloadSize <= 0 || pendingPayloadSize > maxPayloadSizeBytes {
                    rxReadPos += 1
                    resyncCount += 1
                    continue
                }

                rxReadPos += combinedHeaderSize
                parseState = .waitingPayload
            }

            if parseState == .waitingPayload {
                let currentAvailable = rxBuffer.count - rxReadPos
                let totalNeeded = pendingPayloadSize + pendingPaddingSize
                if currentAvailable < totalNeeded {
                    break
                }

                if pendingPayloadType == 0x01 && pendingPayloadSize >= 4 {
                    if rxBuffer[rxReadPos] == 0xFF && rxBuffer[rxReadPos + 1] == 0xD8 {
                        let jpegData = Data(rxBuffer[rxReadPos..<(rxReadPos + pendingPayloadSize)])
                        if let cgImage = UIImage(data: jpegData)?.cgImage {
                            publishFrame(cgImage)
                        }
                    } else {
                        resyncCount += 1
                    }
                }

                rxReadPos += totalNeeded
                parseState = .waitingHeaders
            }
        }

        compactBuffer()
    }

    private func isValidCombinedHeader(at offset: Int) -> Bool {
        guard offset + commonHeaderSize + payloadMagic.count <= rxBuffer.count else { return false }
        if rxBuffer[offset] != 0xFF { return false }
        let pType = rxBuffer[offset + 1]
        if pType != 0x01 && pType != 0x02 { return false }
        let magicBase = offset + commonHeaderSize
        return rxBuffer[magicBase] == payloadMagic[0]
            && rxBuffer[magicBase + 1] == payloadMagic[1]
            && rxBuffer[magicBase + 2] == payloadMagic[2]
            && rxBuffer[magicBase + 3] == payloadMagic[3]
    }

    private func compactBuffer() {
        if rxReadPos == 0 { return }
        if rxReadPos >= rxBuffer.count {
            rxBuffer.removeAll(keepingCapacity: true)
            rxReadPos = 0
        } else if rxReadPos >= 65536 {
            rxBuffer.removeFirst(rxReadPos)
            rxReadPos = 0
        }
    }

    private func publishFrame(_ image: CGImage) {
        framesReceived += 1
        fpsWindowFrames += 1

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - fpsWindowStart
        if elapsed >= 1.0 {
            currentFps = Double(fpsWindowFrames) / elapsed
            fpsWindowFrames = 0
            fpsWindowStart = now
        }

        let metrics = LiveviewMetrics(
            framesReceived: framesReceived,
            resyncCount: resyncCount,
            fps: currentFps
        )
        onFrameDecoded?(image, metrics)
    }
}
