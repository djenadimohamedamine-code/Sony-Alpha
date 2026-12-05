import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Photos
import UIKit

/// Controleur NDI natif iOS inspire de MIMO_IOS :
/// - Decouverte mDNS NDI des sources (vMix, OBS, etc.)
/// - NDI Send : publie le flux Live View de l'application (ex. "SonyA7R3_Control") vers vMix
/// - NDI Receive : affiche une source NDI (vMix) dans l'application + audio optionnel
/// - Enregistrement MP4 (H.264 + AAC) via AVAssetWriter dans la Pellicule Photos
@MainActor
final class NDIController: ObservableObject {
    @Published private(set) var state = NdiState()
    @Published private(set) var receivedImage: UIImage?

    private nonisolated let engine = NdiEngine()
    private var recTimer: Timer?
    private var recStartDate: Date?

    init() {
        setupEngineCallbacks()
        engine.initializeLibrary()
    }

    private nonisolated func setupEngineCallbacks() {
        engine.onInitialized = { [weak self] ok in
            Task { @MainActor [weak self] in
                self?.state.isInitialized = ok
                self?.appendLog(ok ? "NDI SDK iOS initialise." : "Echec initialisation NDI SDK.")
            }
        }

        engine.onSourcesUpdated = { [weak self] sources in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.availableSources = sources
                if self.state.selectedSource.isEmpty, let first = sources.first {
                    self.state.selectedSource = first
                } else if !self.state.selectedSource.isEmpty && !sources.contains(self.state.selectedSource) {
                    if let first = sources.first {
                        self.state.selectedSource = first
                    }
                }
            }
        }

        engine.onSendStateChanged = { [weak self] active, name, status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.sendActive = active
                if !name.isEmpty { self.state.sendSourceName = name }
                self.state.sendStatusText = status
            }
        }

        engine.onReceiveFrame = { [weak self] cgImage, width, height, fps in
            Task { @MainActor [weak self] in
                guard let self, self.state.receiveActive else { return }
                self.receivedImage = UIImage(cgImage: cgImage)
                self.state.receivedResolution = "\(width)x\(height)"
                self.state.receivedFps = fps
            }
        }

        engine.onReceiveStateChanged = { [weak self] active, status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.receiveActive = active
                self.state.receiveStatusText = status
                if !active {
                    self.state.receivedFps = 0.0
                    self.state.receivedResolution = ""
                }
            }
        }

        engine.onRecordingStateChanged = { [weak self] recording, statusMsg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state.isRecordingMp4 = recording
                if !statusMsg.isEmpty {
                    self.state.lastRecordingStatus = statusMsg
                }
                if recording {
                    self.startRecTimer()
                } else {
                    self.stopRecTimer()
                }
            }
        }

        engine.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendLog(msg)
            }
        }
    }

    // MARK: - Actions NDI Send / Receive / Enregistrement MP4

    func refreshSources() {
        engine.refreshSources()
    }

    func startSend(sourceName: String) {
        let trimmed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "SonyA7R3_Control" : trimmed
        state.sendSourceName = finalName
        engine.startSend(sourceName: finalName)
    }

    func stopSend() {
        engine.stopSend()
    }

    nonisolated func pushLiveviewFrame(_ cgImage: CGImage) {
        engine.pushSendVideoFrame(cgImage)
    }

    func selectSource(_ sourceName: String) {
        state.selectedSource = sourceName
    }

    func startReceive(sourceName: String, quality: NdiQualityPreset) {
        let trimmed = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            appendLog("NDI RX : selectionnez d'abord une source NDI (ex: vMix).")
            return
        }
        state.selectedSource = trimmed
        state.receiveQuality = quality
        engine.startReceive(sourceName: trimmed, quality: quality)
    }

    func stopReceive() {
        if state.isRecordingMp4 {
            stopRecordingMp4()
        }
        receivedImage = nil
        engine.stopReceive()
    }

    func setMuted(_ muted: Bool) {
        state.isMuted = muted
        engine.setMuted(muted)
    }

    func startRecordingMp4() {
        guard state.receiveActive else {
            appendLog("REC MP4 : demarrez d'abord la reception NDI d'une source vMix.")
            return
        }
        engine.startRecordingMp4()
    }

    func stopRecordingMp4() {
        engine.stopRecordingMp4()
    }

    // MARK: - Helpers UI

    private func startRecTimer() {
        recTimer?.invalidate()
        recStartDate = Date()
        state.recordingElapsedSec = 0.0
        recTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recStartDate, self.state.isRecordingMp4 else { return }
                self.state.recordingElapsedSec = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopRecTimer() {
        recTimer?.invalidate()
        recTimer = nil
        recStartDate = nil
    }

    private func appendLog(_ entry: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let line = "[\(fmt.string(from: Date()))] \(entry)"
        state.recentLogs.append(line)
        if state.recentLogs.count > 40 {
            state.recentLogs.removeFirst(state.recentLogs.count - 40)
        }
    }
}

// MARK: - Moteur NDI + AVAssetWriter isole hors @MainActor

private final class NdiEngine: NSObject, @unchecked Sendable {
    var onInitialized: (@Sendable (Bool) -> Void)?
    var onSourcesUpdated: (@Sendable ([String]) -> Void)?
    var onSendStateChanged: (@Sendable (Bool, String, String) -> Void)?
    var onReceiveFrame: (@Sendable (CGImage, Int, Int, Double) -> Void)?
    var onReceiveStateChanged: (@Sendable (Bool, String) -> Void)?
    var onRecordingStateChanged: (@Sendable (Bool, String) -> Void)?
    var onLog: (@Sendable (String) -> Void)?

    private let discoveryQueue = DispatchQueue(label: "com.mimo.sonya7r3.ndi.discovery", qos: .utility)
    private let sendQueue = DispatchQueue(label: "com.mimo.sonya7r3.ndi.send", qos: .userInitiated)
    private let receiveQueue = DispatchQueue(label: "com.mimo.sonya7r3.ndi.receive", qos: .userInteractive)
    private let recordingQueue = DispatchQueue(label: "com.mimo.sonya7r3.ndi.record", qos: .utility)

    private let lock = NSLock()
    private let sharedCIContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])

    // Instances NDI C
    private var ndiInitialized = false
    private var findInstance: NDIlib_find_instance_t?
    private var discoveryRunning = false

    // NDI Send
    private var sendInstance: NDIlib_send_instance_t?
    private var persistentSendName: UnsafeMutablePointer<CChar>?
    private var sendActive = false
    private var sendBusy = false
    private var sendBgraBuffer: [UInt8] = []
    private var sendWidth = 0
    private var sendHeight = 0
    private var sendHeartbeatTimer: DispatchSourceTimer?

    // NDI Receive
    private var recvInstance: NDIlib_recv_instance_t?
    private var receiveActive = false
    private var currentSourceName = ""
    private var currentQuality: NdiQualityPreset = .highest
    private var lastDisplayTime = CFAbsoluteTimeGetCurrent()
    private var lastCaptureTime = CFAbsoluteTimeGetCurrent()
    private var fpsWindowCount = 0
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()
    private var measuredFps = 0.0
    private var lastRecvWidth = 1280
    private var lastRecvHeight = 720
    private var isRecovering = false

    // Audio playback
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?
    private var isMuted = false

    // MP4 Recording (AVAssetWriter H.264 + AAC)
    private var isRecording = false
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioFormatDesc: CMAudioFormatDescription?
    private var recordingStartHostTime: CFTimeInterval?
    private var lastVideoPtsSeconds: Double = -1.0
    private var lastAudioPtsSeconds: Double = -1.0

    deinit {
        discoveryRunning = false
        sendHeartbeatTimer?.cancel()
        if let send = sendInstance { NDIlib_send_destroy(send) }
        if let name = persistentSendName { free(name) }
        if let recv = recvInstance { NDIlib_recv_destroy(recv) }
        if let find = findInstance { NDIlib_find_destroy(find) }
        if ndiInitialized { NDIlib_destroy() }
    }

    func initializeLibrary() {
        discoveryQueue.async { [weak self] in
            guard let self else { return }
            guard NDIlib_initialize() else {
                self.onInitialized?(false)
                return
            }
            self.ndiInitialized = true

            var findCreate = NDIlib_find_create_t()
            findCreate.show_local_sources = true
            self.findInstance = NDIlib_find_create_v2(&findCreate)
            guard self.findInstance != nil else {
                self.onInitialized?(false)
                return
            }

            self.onInitialized?(true)
            self.discoveryRunning = true
            self.scheduleNextDiscoveryPoll()
        }
    }

    func refreshSources() {
        discoveryQueue.async { [weak self] in
            guard let self, let find = self.findInstance else { return }
            self.onLog?("NDI : recherche des sources sur le reseau...")
            NDIlib_find_wait_for_sources(find, 1000)
            self.publishDiscoveredSources(find: find)
        }
    }

    private func scheduleNextDiscoveryPoll() {
        guard discoveryRunning else { return }
        discoveryQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.discoveryRunning, let find = self.findInstance else { return }
            NDIlib_find_wait_for_sources(find, 400)
            self.publishDiscoveredSources(find: find)
            self.scheduleNextDiscoveryPoll()
        }
    }

    private func publishDiscoveredSources(find: NDIlib_find_instance_t) {
        var count: UInt32 = 0
        let ptr = NDIlib_find_get_current_sources(find, &count)
        var names: [String] = []
        if count > 0, let ptr {
            for i in 0..<Int(count) {
                let name = String(cString: ptr[i].p_ndi_name)
                if !name.isEmpty {
                    names.append(name)
                }
            }
        }
        onSourcesUpdated?(names)
    }

    // MARK: - NDI Send

    func startSend(sourceName: String) {
        sendQueue.async { [weak self] in
            guard let self else { return }
            if let old = self.sendInstance {
                NDIlib_send_destroy(old)
                self.sendInstance = nil
            }
            if let oldName = self.persistentSendName {
                free(oldName)
                self.persistentSendName = nil
            }

            if let utf8 = (sourceName as NSString).utf8String {
                self.persistentSendName = strdup(utf8)
            }

            var sendCreate = NDIlib_send_create_t()
            if let namePtr = self.persistentSendName {
                sendCreate.p_ndi_name = UnsafePointer(namePtr)
            }
            sendCreate.p_groups = nil
            sendCreate.clock_video = false
            sendCreate.clock_audio = false

            self.sendInstance = NDIlib_send_create(&sendCreate)
            guard self.sendInstance != nil else {
                self.sendActive = false
                self.onSendStateChanged?(false, sourceName, "Echec demarrage NDI Send")
                self.onLog?("NDI Send : impossible de creer le flux '\(sourceName)'.")
                return
            }

            self.sendActive = true
            self.startSendHeartbeat()
            self.onSendStateChanged?(true, sourceName, "Diffuse NDI : \(sourceName)")
            self.onLog?("NDI Send actif : '\(sourceName)' visible dans vMix.")
        }
    }

    func stopSend() {
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.sendActive = false
            self.sendHeartbeatTimer?.cancel()
            self.sendHeartbeatTimer = nil

            if let send = self.sendInstance {
                self.sendInstance = nil
                NDIlib_send_destroy(send)
            }
            if let oldName = self.persistentSendName {
                free(oldName)
                self.persistentSendName = nil
            }
            self.onSendStateChanged?(false, "", "NDI Send arrete")
            self.onLog?("NDI Send arrete.")
        }
    }

    func pushSendVideoFrame(_ cgImage: CGImage) {
        let shouldQueue = lock.withNdiLock { () -> Bool in
            guard sendActive, !sendBusy else { return false }
            sendBusy = true
            return true
        }
        guard shouldQueue else { return }

        sendQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.withNdiLock { self.sendBusy = false }
            }
            guard self.sendActive, let send = self.sendInstance else { return }

            // Assure des dimensions paires bornees a 1280x720 pour fluidite optimale
            var targetW = cgImage.width & ~1
            var targetH = cgImage.height & ~1
            if targetW <= 0 || targetH <= 0 {
                targetW = 1280
                targetH = 720
            } else if targetW > 1280 {
                let scale = 1280.0 / Double(targetW)
                targetW = 1280
                targetH = max(2, Int((Double(targetH) * scale).rounded()) & ~1)
            }

            let stride = targetW * 4
            let neededBytes = stride * targetH
            if self.sendBgraBuffer.count != neededBytes {
                self.sendBgraBuffer = [UInt8](repeating: 0, count: neededBytes)
            }
            self.sendWidth = targetW
            self.sendHeight = targetH

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

            self.sendBgraBuffer.withUnsafeMutableBytes { rawBuf in
                guard let basePtr = rawBuf.baseAddress else { return }
                guard let ctx = CGContext(
                    data: basePtr,
                    width: targetW,
                    height: targetH,
                    bitsPerComponent: 8,
                    bytesPerRow: stride,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) else { return }

                ctx.interpolationQuality = .medium
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

                var videoFrame = NDIlib_video_frame_v2_t()
                videoFrame.xres = Int32(targetW)
                videoFrame.yres = Int32(targetH)
                videoFrame.FourCC = NDIlib_FourCC_video_type_BGRA
                videoFrame.frame_rate_N = 30000
                videoFrame.frame_rate_D = 1000
                videoFrame.picture_aspect_ratio = Float(targetW) / Float(targetH)
                videoFrame.frame_format_type = NDIlib_frame_format_type_progressive
                videoFrame.timecode = Int64.max
                videoFrame.line_stride_in_bytes = Int32(stride)
                videoFrame.p_data = basePtr.assumingMemoryBound(to: UInt8.self)

                NDIlib_send_send_video_v2(send, &videoFrame)
            }
        }
    }

    private func startSendHeartbeat() {
        sendHeartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now() + 0.3, repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, self.sendActive, let send = self.sendInstance else { return }
            guard self.sendWidth > 0, self.sendHeight > 0,
                  self.sendBgraBuffer.count == self.sendWidth * self.sendHeight * 4 else { return }

            let w = self.sendWidth
            let h = self.sendHeight
            let stride = w * 4
            self.sendBgraBuffer.withUnsafeMutableBytes { rawBuf in
                guard let basePtr = rawBuf.baseAddress else { return }
                var videoFrame = NDIlib_video_frame_v2_t()
                videoFrame.xres = Int32(w)
                videoFrame.yres = Int32(h)
                videoFrame.FourCC = NDIlib_FourCC_video_type_BGRA
                videoFrame.frame_rate_N = 30000
                videoFrame.frame_rate_D = 1000
                videoFrame.picture_aspect_ratio = Float(w) / Float(h)
                videoFrame.frame_format_type = NDIlib_frame_format_type_progressive
                videoFrame.timecode = Int64.max
                videoFrame.line_stride_in_bytes = Int32(stride)
                videoFrame.p_data = basePtr.assumingMemoryBound(to: UInt8.self)
                NDIlib_send_send_video_v2(send, &videoFrame)
            }
        }
        sendHeartbeatTimer = timer
        timer.resume()
    }

    // MARK: - NDI Receive

    func startReceive(sourceName: String, quality: NdiQualityPreset) {
        receiveQueue.async { [weak self] in
            guard let self else { return }
            self.receiveActive = false
            if let old = self.recvInstance {
                NDIlib_recv_destroy(old)
                self.recvInstance = nil
            }

            self.currentSourceName = sourceName
            self.currentQuality = quality
            self.fpsWindowCount = 0
            self.fpsWindowStart = CFAbsoluteTimeGetCurrent()
            self.measuredFps = 0.0

            guard let find = self.findInstance else {
                self.onReceiveStateChanged?(false, "NDI Finder indisponible")
                return
            }

            var targetSource = self.findSourceByName(sourceName, find: find)
            if targetSource == nil {
                NDIlib_find_wait_for_sources(find, 1000)
                targetSource = self.findSourceByName(sourceName, find: find)
            }

            guard let source = targetSource else {
                self.onReceiveStateChanged?(false, "Source introuvable : \(sourceName)")
                self.onLog?("NDI RX : source '\(sourceName)' introuvable.")
                return
            }

            var recvCreate = NDIlib_recv_create_v3_t()
            recvCreate.source_to_connect_to = source
            recvCreate.color_format = NDIlib_recv_color_format_BGRX_BGRA
            recvCreate.bandwidth = (quality == .proxy480p)
                ? NDIlib_recv_bandwidth_lowest
                : NDIlib_recv_bandwidth_highest
            recvCreate.allow_video_fields = false

            self.recvInstance = NDIlib_recv_create_v3(&recvCreate)
            guard self.recvInstance != nil else {
                self.onReceiveStateChanged?(false, "Echec creation recepteur NDI")
                return
            }

            if !self.isMuted {
                self.setupAudioEngine()
            }

            self.receiveActive = true
            self.lastCaptureTime = CFAbsoluteTimeGetCurrent()
            self.isRecovering = false
            self.onReceiveStateChanged?(true, "NDI RX : \(sourceName)")
            self.onLog?("NDI Receive connecte a '\(sourceName)' (\(quality.label)).")
            self.scheduleNextReceivePoll()
        }
    }

    func stopReceive() {
        receiveQueue.async { [weak self] in
            guard let self else { return }
            self.receiveActive = false
            if let old = self.recvInstance {
                NDIlib_recv_destroy(old)
                self.recvInstance = nil
            }
            self.teardownAudioEngine()
            self.onReceiveStateChanged?(false, "NDI Receive inactif")
            self.onLog?("NDI Receive arrete.")
        }
    }

    func setMuted(_ muted: Bool) {
        receiveQueue.async { [weak self] in
            guard let self else { return }
            self.isMuted = muted
            if muted {
                self.teardownAudioEngine()
            } else if self.receiveActive {
                self.setupAudioEngine()
            }
        }
    }

    private func findSourceByName(_ name: String, find: NDIlib_find_instance_t) -> NDIlib_source_t? {
        var count: UInt32 = 0
        guard let ptr = NDIlib_find_get_current_sources(find, &count), count > 0 else { return nil }
        for i in 0..<Int(count) {
            if String(cString: ptr[i].p_ndi_name) == name {
                return ptr[i]
            }
        }
        return nil
    }

    private func scheduleNextReceivePoll() {
        guard receiveActive else { return }
        receiveQueue.async { [weak self] in
            self?.pollNextReceiveFrame()
        }
    }

    private func pollNextReceiveFrame() {
        guard receiveActive, let recv = recvInstance else { return }

        var hadFrame = false
        autoreleasepool {
            var v = NDIlib_video_frame_v2_t()
            var a = NDIlib_audio_frame_v2_t()
            var m = NDIlib_metadata_frame_t()
            let frameType = NDIlib_recv_capture_v2(recv, &v, &a, &m, 16)

            switch frameType {
            case NDIlib_frame_type_video:
                hadFrame = true
                lastCaptureTime = CFAbsoluteTimeGetCurrent()
                handleReceivedVideo(v)
                var mutV = v
                NDIlib_recv_free_video_v2(recv, &mutV)

            case NDIlib_frame_type_audio:
                hadFrame = true
                lastCaptureTime = CFAbsoluteTimeGetCurrent()
                handleReceivedAudio(a)
                var mutA = a
                NDIlib_recv_free_audio_v2(recv, &mutA)

            case NDIlib_frame_type_metadata:
                hadFrame = true
                var mutM = m
                NDIlib_recv_free_metadata(recv, &mutM)

            default:
                if !isRecovering && (CFAbsoluteTimeGetCurrent() - lastCaptureTime > 3.5) {
                    isRecovering = true
                    onLog?("NDI RX : delai depasse, tentative de reconnexion a \(currentSourceName)...")
                    let src = currentSourceName
                    let q = currentQuality
                    receiveQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.receiveActive else { return }
                        self.startReceive(sourceName: src, quality: q)
                    }
                    return
                }
            }
        }

        guard receiveActive else { return }
        if hadFrame {
            scheduleNextReceivePoll()
        } else {
            receiveQueue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
                self?.pollNextReceiveFrame()
            }
        }
    }

    private func handleReceivedVideo(_ frame: NDIlib_video_frame_v2_t) {
        let width = Int(frame.xres)
        let height = Int(frame.yres)
        let stride = Int(frame.line_stride_in_bytes)
        guard let pData = frame.p_data, width > 0, height > 0, stride >= width * 4 else { return }

        lastRecvWidth = width
        lastRecvHeight = height

        let now = CFAbsoluteTimeGetCurrent()
        fpsWindowCount += 1
        if now - fpsWindowStart >= 1.0 {
            measuredFps = Double(fpsWindowCount) / (now - fpsWindowStart)
            fpsWindowCount = 0
            fpsWindowStart = now
        }

        let recordingNow = lock.withNdiLock { isRecording }
        let shouldRender = (now - lastDisplayTime >= 0.030) || recordingNow
        guard shouldRender else { return }

        let data = Data(bytes: pData, count: stride * height)
        let ciImage = CIImage(
            bitmapData: data,
            bytesPerRow: stride,
            size: CGSize(width: width, height: height),
            format: .BGRA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        guard let cgImage = sharedCIContext.createCGImage(ciImage, from: ciImage.extent) else { return }

        if now - lastDisplayTime >= 0.030 {
            lastDisplayTime = now
            onReceiveFrame?(cgImage, width, height, measuredFps)
        }

        if recordingNow {
            let hostTime = CACurrentMediaTime()
            recordingQueue.async { [weak self] in
                self?.appendVideoFrameToMp4(cgImage: cgImage, hostTime: hostTime)
            }
        }
    }

    private func handleReceivedAudio(_ frame: NDIlib_audio_frame_v2_t) {
        let numSamples = Int(frame.no_samples)
        let numChannels = Int(frame.no_channels)
        let sampleRate = Int(frame.sample_rate)
        guard let data = frame.p_data, numSamples > 0, numChannels > 0, sampleRate > 0 else { return }

        let strideBytes = Int(frame.channel_stride_in_bytes)
        let actualStride = (strideBytes == 0) ? (numSamples * 4) : strideBytes

        // Lecture locale haut-parleur si non coupe
        if !isMuted {
            ensureAudioEngineRunning(sampleRate: Double(sampleRate), channels: min(2, numChannels))
            if let engine = audioEngine, engine.isRunning,
               let node = playerNode, node.isPlaying,
               let format = audioFormat,
               let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(numSamples)) {
                pcmBuffer.frameLength = AVAudioFrameCount(numSamples)
                if let floatChannels = pcmBuffer.floatChannelData {
                    let rawAudio = UnsafeRawPointer(data)
                    for ch in 0..<min(numChannels, 2) {
                        let src = rawAudio.advanced(by: ch * actualStride)
                        memcpy(floatChannels[ch], src, numSamples * 4)
                    }
                    if numChannels == 1 && format.channelCount == 2 {
                        memcpy(floatChannels[1], data, numSamples * 4)
                    }
                }
                node.scheduleBuffer(pcmBuffer, at: nil, options: [], completionHandler: nil)
            }
        }

        // Enregistrement AAC si REC actif : conversion Float32 planar -> Stereo 32-bit float interleaved
        let recordingNow = lock.withNdiLock { isRecording }
        if recordingNow {
            var interleaved = [Float](repeating: 0, count: numSamples * 2)
            let rawAudio = UnsafeRawPointer(data)
            let leftPtr = rawAudio.assumingMemoryBound(to: Float.self)
            let rightPtr = (numChannels >= 2)
                ? rawAudio.advanced(by: actualStride).assumingMemoryBound(to: Float.self)
                : leftPtr

            for i in 0..<numSamples {
                interleaved[i * 2] = leftPtr[i]
                interleaved[i * 2 + 1] = rightPtr[i]
            }

            let pcmData = interleaved.withUnsafeBytes { Data($0) }
            let hostTime = CACurrentMediaTime()
            recordingQueue.async { [weak self] in
                self?.appendAudioPcmToMp4(
                    pcmData: pcmData,
                    numSamples: numSamples,
                    sampleRate: Double(sampleRate),
                    hostTime: hostTime
                )
            }
        }
    }

    // MARK: - Audio Playback Engine

    private func setupAudioEngine() {
        ensureAudioEngineRunning(sampleRate: 48000, channels: 2)
    }

    private func ensureAudioEngineRunning(sampleRate: Double, channels: Int) {
        if audioEngine == nil {
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)

            let chCount = AVAudioChannelCount(max(1, min(2, channels)))
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: chCount) else { return }
            engine.connect(node, to: engine.mainMixerNode, format: format)

            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
                try session.setActive(true)
                try session.overrideOutputAudioPort(.speaker)
                engine.prepare()
                try engine.start()
                node.play()

                self.audioEngine = engine
                self.playerNode = node
                self.audioFormat = format
            } catch {
                onLog?("Audio NDI erreur : \(error.localizedDescription)")
            }
            return
        }

        if let engine = audioEngine, !engine.isRunning {
            try? engine.start()
        }
        if let node = playerNode, !node.isPlaying {
            node.play()
        }
    }

    private func teardownAudioEngine() {
        playerNode?.stop()
        audioEngine?.stop()
        audioEngine = nil
        playerNode = nil
        audioFormat = nil
    }

    // MARK: - Enregistrement MP4 H.264 + AAC (AVAssetWriter -> Pellicule Photos)

    func startRecordingMp4() {
        let targetW = max(320, min(1920, lastRecvWidth & ~1))
        let targetH = max(240, min(1080, lastRecvHeight & ~1))

        recordingQueue.async { [weak self] in
            guard let self else { return }
            let alreadyRec = self.lock.withNdiLock { self.isRecording }
            guard !alreadyRec else { return }

            let fileName = "SonyA7R3_NDI_\(Int(Date().timeIntervalSince1970)).mp4"
            let outputUrl = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: outputUrl)

            do {
                let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)

                // Piste Video H.264
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: targetW,
                    AVVideoHeightKey: targetH,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: 3_000_000,
                        AVVideoMaxKeyFrameIntervalKey: 30,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                    ]
                ]
                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vInput.expectsMediaDataInRealTime = true

                let adaptorAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: targetW,
                    kCVPixelBufferHeightKey as String: targetH
                ]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vInput,
                    sourcePixelBufferAttributes: adaptorAttrs
                )

                // Piste Audio AAC (48 kHz Stereo)
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true

                if writer.canAdd(vInput) { writer.add(vInput) }
                if writer.canAdd(aInput) { writer.add(aInput) }

                guard writer.startWriting() else {
                    let msg = writer.error?.localizedDescription ?? "startWriting impossible"
                    self.onLog?("REC MP4 erreur : \(msg)")
                    self.onRecordingStateChanged?(false, "Erreur REC : \(msg)")
                    return
                }

                self.assetWriter = writer
                self.videoInput = vInput
                self.audioInput = aInput
                self.pixelBufferAdaptor = adaptor
                self.audioFormatDesc = nil
                self.recordingStartHostTime = nil
                self.lastVideoPtsSeconds = -1.0
                self.lastAudioPtsSeconds = -1.0

                self.lock.withNdiLock { self.isRecording = true }
                self.onRecordingStateChanged?(true, "Enregistrement MP4 (\(targetW)x\(targetH))...")
                self.onLog?("REC MP4 H.264/AAC demarre (\(targetW)x\(targetH)).")
            } catch {
                self.onLog?("REC MP4 erreur : \(error.localizedDescription)")
                self.onRecordingStateChanged?(false, "Erreur REC")
            }
        }
    }

    func stopRecordingMp4() {
        lock.withNdiLock { isRecording = false }

        recordingQueue.async { [weak self] in
            guard let self, let writer = self.assetWriter else {
                self?.onRecordingStateChanged?(false, "")
                return
            }

            // Si aucune image n'a demarre la session AVAssetWriter, annule proprement
            if self.recordingStartHostTime == nil {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: writer.outputURL)
                self.cleanupWriter()
                self.onRecordingStateChanged?(false, "Aucune image recue pendant REC")
                self.onLog?("REC MP4 annule (aucune trame video NDI recue).")
                return
            }

            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()

            let outUrl = writer.outputURL
            writer.finishWriting { [weak self] in
                guard let self else { return }
                let status = writer.status
                let errMsg = writer.error?.localizedDescription
                self.cleanupWriter()

                if status == .completed {
                    self.onRecordingStateChanged?(false, "Sauvegarde dans Photos...")
                    self.saveVideoToPhotosLibrary(fileURL: outUrl)
                } else {
                    try? FileManager.default.removeItem(at: outUrl)
                    let msg = errMsg ?? "finishWriting echoue"
                    self.onRecordingStateChanged?(false, "Erreur MP4 : \(msg)")
                    self.onLog?("REC MP4 erreur finalisation : \(msg)")
                }
            }
        }
    }

    private func cleanupWriter() {
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        pixelBufferAdaptor = nil
        audioFormatDesc = nil
        recordingStartHostTime = nil
        lastVideoPtsSeconds = -1.0
        lastAudioPtsSeconds = -1.0
    }

    private func appendVideoFrameToMp4(cgImage: CGImage, hostTime: CFTimeInterval) {
        let active = lock.withNdiLock { isRecording }
        guard active,
              let writer = assetWriter,
              let adaptor = pixelBufferAdaptor,
              let vInput = videoInput else {
            return
        }

        if recordingStartHostTime == nil {
            recordingStartHostTime = hostTime
            writer.startSession(atSourceTime: .zero)
        }

        guard vInput.isReadyForMoreMediaData,
              let pool = adaptor.pixelBufferPool,
              let startHost = recordingStartHostTime else {
            return
        }

        let relSec = max(0.0, hostTime - startHost)
        guard relSec > lastVideoPtsSeconds else { return }
        lastVideoPtsSeconds = relSec
        let pts = CMTime(seconds: relSec, preferredTimescale: 600)

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return }

        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer),
           let ctx = CGContext(
               data: base,
               width: w,
               height: h,
               bitsPerComponent: 8,
               bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
           ) {
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            adaptor.append(buffer, withPresentationTime: pts)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
    }

    private func appendAudioPcmToMp4(
        pcmData: Data,
        numSamples: Int,
        sampleRate: Double,
        hostTime: CFTimeInterval
    ) {
        let active = lock.withNdiLock { isRecording }
        guard active,
              let startHost = recordingStartHostTime,
              let aInput = audioInput,
              aInput.isReadyForMoreMediaData,
              !pcmData.isEmpty else {
            return
        }

        let relSec = max(0.0, hostTime - startHost)
        guard relSec > lastAudioPtsSeconds else { return }
        lastAudioPtsSeconds = relSec

        if audioFormatDesc == nil {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8,
                mFramesPerPacket: 1,
                mBytesPerFrame: 8,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            let err = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            if err == noErr {
                audioFormatDesc = desc
            }
        }

        guard let formatDesc = audioFormatDesc else { return }

        var blockBuffer: CMBlockBuffer?
        let dataSize = pcmData.count
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataSize,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard bbStatus == kCMBlockBufferNoErr, let unwrappedBlock = blockBuffer else { return }

        guard dataSize > 0 else { return }
        let copyStatus = pcmData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let ptr = rawBuf.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: ptr,
                blockBuffer: unwrappedBlock,
                offsetIntoDestination: 0,
                dataLength: dataSize
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let pts = CMTime(seconds: relSec, preferredTimescale: Int32(sampleRate))
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: unwrappedBlock,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(numSamples),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )

        if sbStatus == noErr, let finalBuffer = sampleBuffer {
            aInput.append(finalBuffer)
        }
    }

    private func saveVideoToPhotosLibrary(fileURL: URL) {
        let performSave: @Sendable (URL) -> Void = { [weak self] url in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, error in
                try? FileManager.default.removeItem(at: url)
                if success {
                    self?.onRecordingStateChanged?(false, "MP4 enregistre dans Pellicule Photos")
                    self?.onLog?("MP4 NDI sauvegarde dans Pellicule Photos.")
                } else {
                    let msg = error?.localizedDescription ?? "echec sauvegarde Photos"
                    self?.onRecordingStateChanged?(false, "Erreur Photos : \(msg)")
                    self?.onLog?("Erreur sauvegarde Pellicule Photos : \(msg)")
                }
            }
        }

        let auth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch auth {
        case .authorized, .limited:
            performSave(fileURL)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] newStatus in
                if newStatus == .authorized || newStatus == .limited {
                    performSave(fileURL)
                } else {
                    try? FileManager.default.removeItem(at: fileURL)
                    self?.onRecordingStateChanged?(false, "Permission Photos refusee")
                    self?.onLog?("Permission Pellicule Photos refusee.")
                }
            }
        default:
            try? FileManager.default.removeItem(at: fileURL)
            onRecordingStateChanged?(false, "Autorisez Photos dans Reglages")
            onLog?("Permission Pellicule Photos refusee (Reglages).")
        }
    }
}

private extension NSLock {
    func withNdiLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
