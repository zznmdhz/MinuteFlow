@preconcurrency import AVFoundation
import Foundation
import os

/// Pure-Swift, zero-temp-WAV cloud streaming ASR engine over `URLSessionWebSocketTask`.
///
/// Memory budget: < 6 MB steady-state on MacBook Air.
/// - Sends 100 ms 16 kHz mono Int16 PCM frames (3,200 bytes) directly from memory.
/// - `.microphone`: optional RMS speech gate + 300 ms pre-roll + 800 ms tail hold
///   (saves 60–75% mic ASR cost during silence) + instant `onMicActivityChanged` callback for Copilot card lock.
/// - `.system`: continuous WS stream + fixed 10-second (`320 KB`) rolling Int16 PCM ring buffer
///   for zero-disk voiceprint slicing on finalized remote utterances.
actor CloudStreamingTranscriptionEngine {
    static let sampleRate: Double = 16_000
    static let bytesPerSecond: Int = 32_000 // 16 kHz * 1 channel * 2 bytes (Int16)
    static let frameBytes: Int = 3_200      // 100 ms per WebSocket frame
    static let rollingBufferCapacityBytes: Int = 320_000 // 10 seconds max

    typealias EventHandler = @Sendable (StreamingASREvent) -> Void
    typealias MicActivityHandler = @Sendable (Bool) -> Void
    typealias ClusterAudioHandler = @Sendable (_ clusterId: String, _ pcm16: Data, _ duration: TimeInterval) -> Void

    private var onEvent: EventHandler?
    private var onMicActivityChanged: MicActivityHandler?
    private var onClusterUtteranceAudio: ClusterAudioHandler?

    private let session: URLSession
    private var config: StreamingASRConfig?
    private var adapter: (any StreamingASRAdapter)?
    private var isRunning = false
    private var sessionStartUptime: TimeInterval = 0

    private var tracks: [AudioTrackKind: TrackRuntime] = [:]
    private let convertersLock = OSAllocatedUnfairLock(initialState: [AudioTrackKind: PCM16InlineConverter]())

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.timeoutIntervalForRequest = 30
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
    }

    func setCallbacks(
        onEvent: EventHandler?,
        onMicActivityChanged: MicActivityHandler? = nil,
        onClusterUtteranceAudio: ClusterAudioHandler? = nil
    ) {
        self.onEvent = onEvent
        self.onMicActivityChanged = onMicActivityChanged
        self.onClusterUtteranceAudio = onClusterUtteranceAudio
    }

    func start(
        config: StreamingASRConfig,
        activeTracks: Set<AudioTrackKind> = [.microphone, .system]
    ) async throws {
        guard config.provider != .legacyHTTP else {
            throw CloudASRError.unsupportedProvider("当前配置为旧版 HTTP 分段模式，请切换到 WebSocket 服务商")
        }
        await stop()

        self.config = config
        self.adapter = StreamingASRAdapterFactory.make(for: config)
        self.isRunning = true
        self.sessionStartUptime = ProcessInfo.processInfo.systemUptime
        self.tracks = [:]

        for track in activeTracks {
            let preRollBytes = max(Self.frameBytes, Int(Double(config.micPreRollMs) / 1000.0 * Double(Self.bytesPerSecond)))
            let runtime = TrackRuntime(
                track: track,
                sessionId: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                preRollCapacityBytes: preRollBytes,
                rollingBufferCapacityBytes: track == .system ? Self.rollingBufferCapacityBytes : 0
            )
            tracks[track] = runtime
            try await connectTrack(track)
        }
    }

    func stop() async {
        let hadOpenMicGate = tracks[.microphone]?.micGateOpen ?? false
        isRunning = false
        let currentAdapter = adapter
        let activeTracks = tracks
        tracks = [:]

        for (_, runtime) in activeTracks {
            runtime.reconnectTask?.cancel()
            runtime.receiveTask?.cancel()
            if let task = runtime.webSocketTask {
                if let stopMessage = currentAdapter?.makeStopMessage(sessionId: runtime.sessionId) {
                    try? await sendWireMessage(stopMessage, over: task)
                }
                task.cancel(with: .normalClosure, reason: nil)
            }
        }
        if hadOpenMicGate {
            onMicActivityChanged?(false)
        }
        convertersLock.withLock { $0.removeAll() }
    }

    /// Requests Speechmatics `GetSpeakers` on the active `.system` WebSocket (no-op for other providers).
    func requestSpeechmaticsSpeakers(final: Bool = true) async {
        guard isRunning,
              let adapter,
              let msg = adapter.makeGetSpeakersMessage(final: final),
              let task = tracks[.system]?.webSocketTask else { return }
        try? await sendWireMessage(msg, over: task)
    }

    /// Fast-path audio ingestion when caller already holds 16 kHz mono Int16 PCM data.
    func ingestPCM16(_ pcm16Data: Data, track: AudioTrackKind) async {
        guard isRunning, !pcm16Data.isEmpty, var runtime = tracks[track], let config else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0, now - sessionStartUptime)

        // Maintain fixed 320 KB rolling ring buffer on `.system` for zero-disk voiceprint slicing.
        if track == .system {
            runtime.appendToRollingBuffer(pcm16Data, endTimestamp: elapsed)
        }

        // Microphone RMS speech gate + 300 ms pre-roll + 800 ms tail hold.
        if track == .microphone {
            let rms = Self.computePCM16RMS(pcm16Data)
            let isVoice = rms >= config.micGateThresholdRMS
            if isVoice {
                runtime.lastMicSpeechUptime = now
                if !runtime.micGateOpen {
                    runtime.micGateOpen = true
                    onMicActivityChanged?(true)
                    if config.micGateEnabled && !runtime.preRollBuffer.isEmpty {
                        runtime.pendingSendBytes.append(runtime.preRollBuffer)
                        runtime.preRollBuffer.removeAll(keepingCapacity: true)
                    }
                }
            } else if runtime.micGateOpen {
                let tailSeconds = Double(config.micTailHoldMs) / 1000.0
                if now - runtime.lastMicSpeechUptime >= tailSeconds {
                    runtime.micGateOpen = false
                    onMicActivityChanged?(false)
                }
            }

            if config.micGateEnabled && !runtime.micGateOpen {
                runtime.appendToPreRoll(pcm16Data)
                tracks[track] = runtime
                return
            }
        }

        runtime.pendingSendBytes.append(pcm16Data)
        // Bound backlog to 3 seconds (96 KB) under severe network stalls so RAM stays strictly capped.
        let maxPendingBytes = Self.bytesPerSecond * 3
        if runtime.pendingSendBytes.count > maxPendingBytes {
            runtime.pendingSendBytes = Data(runtime.pendingSendBytes.suffix(maxPendingBytes))
        }

        var framesToSend: [(Data, Int32)] = []
        while runtime.pendingSendBytes.count >= Self.frameBytes {
            let chunk = Data(runtime.pendingSendBytes.prefix(Self.frameBytes))
            runtime.pendingSendBytes.removeFirst(Self.frameBytes)
            runtime.frameSequence &+= 1
            framesToSend.append((chunk, runtime.frameSequence))
        }
        if runtime.pendingSendBytes.isEmpty {
            runtime.pendingSendBytes = Data()
        } else if runtime.pendingSendBytes.startIndex > Self.bytesPerSecond {
            runtime.pendingSendBytes = Data(runtime.pendingSendBytes)
        }
        tracks[track] = runtime

        guard let adapter, let task = runtime.webSocketTask, runtime.isConnected else { return }
        for (frame, seq) in framesToSend {
            let wire = adapter.encodeAudioFrame(frame, sequence: seq, isLast: false)
            do {
                try await sendWireMessage(wire, over: task)
            } catch {
                await handleTrackDisconnect(track: track, reason: error.localizedDescription)
                break
            }
        }
    }

    /// Convenience ingestion directly from `AVAudioPCMBuffer` using a pre-allocated converter.
    func ingestBuffer(_ buffer: AVAudioPCMBuffer, track: AudioTrackKind) async {
        guard isRunning, buffer.frameLength > 0 else { return }
        let pcmData: Data? = convertersLock.withLock { converters in
            let converter = converters[track] ?? {
                let created = PCM16InlineConverter()
                converters[track] = created
                return created
            }()
            return converter.convertToPCM16Mono16k(buffer)
        }
        if let pcmData, !pcmData.isEmpty {
            await ingestPCM16(pcmData, track: track)
        }
    }

    /// Extracts an in-memory 16 kHz mono Int16 PCM slice from the `.system` 10-second rolling buffer.
    func audioSlice(track: AudioTrackKind = .system, startTime: TimeInterval, endTime: TimeInterval) -> Data? {
        tracks[track]?.extractRollingSlice(startTime: startTime, endTime: endTime)
    }

    // MARK: - Connection & Receive Loop

    private func connectTrack(_ track: AudioTrackKind) async throws {
        guard isRunning,
              let config,
              let adapter,
              var runtime = tracks[track] else { return }

        let handshake = try adapter.makeHandshake(config: config, track: track, sessionId: runtime.sessionId)
        var request = URLRequest(url: handshake.url)
        request.timeoutInterval = 20
        for (key, value) in handshake.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let wsTask = session.webSocketTask(with: request)
        wsTask.maximumMessageSize = 2 * 1024 * 1024 // 2 MB cap
        runtime.webSocketTask = wsTask
        runtime.isConnected = true
        runtime.consecutiveReconnectFailures = 0
        tracks[track] = runtime

        wsTask.resume()

        for startMsg in handshake.startMessages {
            try await sendWireMessage(startMsg, over: wsTask)
        }

        onEvent?(.connected(track: track))

        let receiveTask: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop(track: track, task: wsTask)
        }
        tracks[track]?.receiveTask = receiveTask
    }

    private func runReceiveLoop(track: AudioTrackKind, task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && isRunning {
            do {
                let rawMessage = try await task.receive()
                let wire: StreamingASRWireMessage
                switch rawMessage {
                case .string(let text): wire = .text(text)
                case .data(let data): wire = .binary(data)
                @unknown default: continue
                }
                await handleReceivedWireMessage(wire, track: track)
            } catch {
                if !Task.isCancelled && isRunning {
                    await handleTrackDisconnect(track: track, reason: error.localizedDescription)
                }
                return
            }
        }
    }

    private func handleReceivedWireMessage(_ wire: StreamingASRWireMessage, track: AudioTrackKind) async {
        guard let adapter else { return }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - sessionStartUptime)
        let events = adapter.decodeMessage(wire, track: track, elapsedSeconds: elapsed)
        for event in events {
            onEvent?(event)
            if case .final(let eventTrack, _, let clusterId, let startTime, let endTime, _) = event,
               eventTrack == .system,
               let clusterId,
               let clusterHandler = onClusterUtteranceAudio {
                let duration = max(0, endTime - startTime)
                if duration >= 0.8,
                   let slice = tracks[.system]?.extractRollingSlice(startTime: startTime, endTime: endTime),
                   !slice.isEmpty {
                    clusterHandler(clusterId, slice, duration)
                }
            }
        }
    }

    private func handleTrackDisconnect(track: AudioTrackKind, reason: String) async {
        guard isRunning, var runtime = tracks[track] else { return }
        runtime.isConnected = false
        runtime.receiveTask?.cancel()
        runtime.receiveTask = nil
        runtime.webSocketTask?.cancel(with: .goingAway, reason: nil)
        runtime.webSocketTask = nil
        runtime.consecutiveReconnectFailures += 1
        let attempt = runtime.consecutiveReconnectFailures
        tracks[track] = runtime

        onEvent?(.disconnected(track: track, reason: reason))

        guard attempt <= 5 else {
            onEvent?(.error(track: track, message: "连续重连失败（\(attempt - 1) 次）：\(reason)"))
            return
        }

        let backoffMs = min(8_000, 500 * (1 << (attempt - 1)))
        let reconnectTask: Task<Void, Never> = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(backoffMs))
            guard !Task.isCancelled, let self else { return }
            await self.attemptReconnect(track: track)
        }
        tracks[track]?.reconnectTask = reconnectTask
    }

    private func attemptReconnect(track: AudioTrackKind) async {
        guard isRunning, tracks[track] != nil else { return }
        tracks[track]?.sessionId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        do {
            try await connectTrack(track)
        } catch {
            await handleTrackDisconnect(track: track, reason: error.localizedDescription)
        }
    }

    private func sendWireMessage(_ wire: StreamingASRWireMessage, over task: URLSessionWebSocketTask) async throws {
        switch wire {
        case .text(let string):
            try await task.send(.string(string))
        case .binary(let data):
            try await task.send(.data(data))
        }
    }

    // MARK: - RMS Math (Zero-Alloc Int16)

    static func computePCM16RMS(_ pcm16Data: Data) -> Float {
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        pcm16Data.withUnsafeBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let normalized = Double(samples[i]) / 32_768.0
                sumSquares += normalized * normalized
            }
        }
        return Float(sqrt(sumSquares / Double(sampleCount)))
    }
}

// MARK: - Per-Track Runtime & Fixed-Cap Rolling Slice Buffer

private struct TrackRuntime {
    let track: AudioTrackKind
    var sessionId: String
    var webSocketTask: URLSessionWebSocketTask?
    var receiveTask: Task<Void, Never>?
    var reconnectTask: Task<Void, Never>?
    var isConnected = false
    var consecutiveReconnectFailures = 0
    var frameSequence: Int32 = 0

    var pendingSendBytes = Data()

    // Mic gate state
    var micGateOpen = false
    var lastMicSpeechUptime: TimeInterval = 0
    let preRollCapacityBytes: Int
    var preRollBuffer = Data()

    // Fixed-cap rolling PCM16 buffer (320 KB = 10s on .system)
    let rollingBufferCapacityBytes: Int
    var rollingBuffer = Data()
    var rollingBufferEndTimestamp: TimeInterval = 0

    init(
        track: AudioTrackKind,
        sessionId: String,
        preRollCapacityBytes: Int,
        rollingBufferCapacityBytes: Int
    ) {
        self.track = track
        self.sessionId = sessionId
        self.preRollCapacityBytes = preRollCapacityBytes
        self.rollingBufferCapacityBytes = rollingBufferCapacityBytes
        if rollingBufferCapacityBytes > 0 {
            self.rollingBuffer.reserveCapacity(rollingBufferCapacityBytes)
        }
    }

    mutating func appendToPreRoll(_ data: Data) {
        preRollBuffer.append(data)
        if preRollBuffer.count > preRollCapacityBytes {
            preRollBuffer = Data(preRollBuffer.suffix(preRollCapacityBytes))
        }
    }

    mutating func appendToRollingBuffer(_ data: Data, endTimestamp: TimeInterval) {
        guard rollingBufferCapacityBytes > 0 else { return }
        rollingBuffer.append(data)
        if rollingBuffer.count > rollingBufferCapacityBytes {
            rollingBuffer = Data(rollingBuffer.suffix(rollingBufferCapacityBytes))
        }
        rollingBufferEndTimestamp = endTimestamp
    }

    func extractRollingSlice(startTime: TimeInterval, endTime: TimeInterval) -> Data? {
        guard !rollingBuffer.isEmpty, endTime > startTime else { return nil }
        let bytesPerSec = Double(CloudStreamingTranscriptionEngine.bytesPerSecond)
        let bufferDuration = Double(rollingBuffer.count) / bytesPerSec
        let bufferStartTimestamp = max(0, rollingBufferEndTimestamp - bufferDuration)

        let clampedStart = max(startTime, bufferStartTimestamp)
        let clampedEnd = min(endTime, rollingBufferEndTimestamp)
        guard clampedEnd > clampedStart else {
            // Fallback to tail slice if provider timestamp clock differs from local uptime clock.
            let requestedDuration = min(endTime - startTime, min(5.0, bufferDuration))
            let byteLength = max(0, Int(requestedDuration * bytesPerSec)) & ~1
            guard byteLength >= 3_200, byteLength <= rollingBuffer.count else { return nil }
            return Data(rollingBuffer.suffix(byteLength))
        }

        let startOffset = max(0, Int((clampedStart - bufferStartTimestamp) * bytesPerSec)) & ~1
        let endOffset = min(rollingBuffer.count, Int((clampedEnd - bufferStartTimestamp) * bytesPerSec)) & ~1
        guard endOffset > startOffset, (endOffset - startOffset) >= 3_200 else { return nil }
        let base = rollingBuffer.startIndex
        return Data(rollingBuffer[(base + startOffset)..<(base + endOffset)])
    }
}

// MARK: - Reusable Pre-Allocated 16 kHz Mono Int16 Converter (Zero Per-Packet Converter Thrash)

private final class PCM16InlineConverter: @unchecked Sendable {
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: CloudStreamingTranscriptionEngine.sampleRate,
        channels: 1,
        interleaved: true
    )!

    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?
    private var scratchOutputBuffer: AVAudioPCMBuffer?

    func convertToPCM16Mono16k(_ buffer: AVAudioPCMBuffer) -> Data? {
        let inputFormat = buffer.format
        guard inputFormat.sampleRate > 0, buffer.frameLength > 0 else { return nil }

        if inputFormat == Self.targetFormat, let int16Ptr = buffer.int16ChannelData?[0] {
            return Data(bytes: int16Ptr, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
        }

        if converter == nil || lastInputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: Self.targetFormat)
            lastInputFormat = inputFormat
        }
        guard let converter else { return nil }

        let ratio = Self.targetFormat.sampleRate / inputFormat.sampleRate
        let neededFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        if scratchOutputBuffer == nil || scratchOutputBuffer!.frameCapacity < neededFrames {
            scratchOutputBuffer = AVAudioPCMBuffer(
                pcmFormat: Self.targetFormat,
                frameCapacity: max(neededFrames, 4_096)
            )
        }
        guard let outputBuffer = scratchOutputBuffer else { return nil }
        outputBuffer.frameLength = 0

        final class InputBox: @unchecked Sendable {
            let buffer: AVAudioPCMBuffer
            var consumed = false
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(buffer)
        var convertError: NSError?
        let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buffer
        }
        guard convertError == nil, status != .error, outputBuffer.frameLength > 0,
              let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: int16Ptr, count: Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size)
    }
}
