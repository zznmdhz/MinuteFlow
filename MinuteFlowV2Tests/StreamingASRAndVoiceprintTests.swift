import CryptoKit
import Foundation
import Network
import Testing
import os
@testable import MinuteFlow

// MARK: - Synthetic PCM & Mock HTTP/WebSocket Helpers

private enum SyntheticAudio {
    /// Generates 16 kHz mono Int16 PCM silence of the requested duration.
    static func silence(seconds: TimeInterval) -> Data {
        let byteCount = Int(seconds * Double(CloudStreamingTranscriptionEngine.bytesPerSecond)) & ~1
        return Data(count: max(0, byteCount))
    }

    /// Generates a 16 kHz mono Int16 PCM sine wave with the requested amplitude (0...1).
    static func sineWave(seconds: TimeInterval, frequency: Double = 440, amplitude: Double = 0.4) -> Data {
        let sampleRate = CloudStreamingTranscriptionEngine.sampleRate
        let sampleCount = max(0, Int(seconds * sampleRate))
        var data = Data(capacity: sampleCount * 2)
        let peak = min(max(amplitude, 0), 0.99) * 32_767.0
        for i in 0..<sampleCount {
            let value = Int16(sin(2.0 * .pi * frequency * Double(i) / sampleRate) * peak)
            var le = value.littleEndian
            Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }
}

/// Captures outgoing HTTP requests deterministically without touching the network.
private final class MockHTTPURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let url: URL?
        let method: String?
        let headers: [String: String]
        let body: Data
    }

    typealias Handler = @Sendable (RecordedRequest) throws -> (statusCode: Int, body: Data)

    private struct Storage {
        var handlers: [String: Handler] = [:]
        var requests: [String: [RecordedRequest]] = [:]
    }

    private static let lock = OSAllocatedUnfairLock(initialState: Storage())

    static func register(token: String, handler: @escaping Handler) {
        lock.withLock {
            $0.handlers[token] = handler
            $0.requests[token] = []
        }
    }

    static func recordedRequests(for token: String) -> [RecordedRequest] {
        lock.withLock { $0.requests[token] ?? [] }
    }

    static func unregister(token: String) {
        lock.withLock {
            $0.handlers.removeValue(forKey: token)
            $0.requests.removeValue(forKey: token)
        }
    }

    static func makeSession(token: String) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.protocolClasses = [MockHTTPURLProtocol.self]
        cfg.httpAdditionalHeaders = ["X-Mock-Test-Token": token]
        return URLSession(configuration: cfg)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Mock-Test-Token") ?? ""
        let bodyData = Self.readBody(from: request)
        let recorded = RecordedRequest(
            url: request.url,
            method: request.httpMethod,
            headers: request.allHTTPHeaderFields ?? [:],
            body: bodyData
        )
        let handler: Handler? = Self.lock.withLock { state in
            state.requests[token, default: []].append(recorded)
            return state.handlers[token]
        }

        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let result = try handler(recorded)
            let response = HTTPURLResponse(
                url: url,
                statusCode: result.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Minimal in-process loopback RFC 6455 WebSocket server using Apple's built-in `Network` framework.
private final class LoopbackWebSocketServer: @unchecked Sendable {
    private struct State {
        var binaryFrames: [Data] = []
        var textFrames: [String] = []
        var connections: [NWConnection] = []
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.minuteflow.tests.ws-loopback")
    private let state = OSAllocatedUnfairLock(initialState: State())

    private(set) var port: UInt16 = 0

    init() async throws {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        listener = try NWListener(using: params, on: .any)

        port = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    let already = resumed.withLock { flag -> Bool in
                        if flag { return true }
                        flag = true
                        return false
                    }
                    if !already, let boundPort = self.listener.port?.rawValue {
                        continuation.resume(returning: boundPort)
                    }
                case .failed(let error):
                    let already = resumed.withLock { flag -> Bool in
                        if flag { return true }
                        flag = true
                        return false
                    }
                    if !already {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    var url: URL {
        URL(string: "ws://127.0.0.1:\(port)/ws")!
    }

    var binaryFrames: [Data] {
        state.withLock { $0.binaryFrames }
    }

    var textFrames: [String] {
        state.withLock { $0.textFrames }
    }

    func sendTextToAll(_ text: String) {
        let data = Data(text.utf8)
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        let active = state.withLock { $0.connections }
        for conn in active {
            conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    func stop() {
        let active = state.withLock { s -> [NWConnection] in
            let copy = s.connections
            s.connections.removeAll()
            return copy
        }
        active.forEach { $0.cancel() }
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        state.withLock { $0.connections.append(connection) }
        connection.start(queue: queue)
        receiveNext(on: connection)
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if let content, !content.isEmpty,
               let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch meta.opcode {
                case .binary:
                    self.state.withLock { $0.binaryFrames.append(content) }
                case .text:
                    if let text = String(data: content, encoding: .utf8) {
                        self.state.withLock { $0.textFrames.append(text) }
                    }
                default:
                    break
                }
            }
            if error == nil {
                self.receiveNext(on: connection)
            }
        }
    }
}

// MARK: - 1. WebSocket ASR Adapter Tests (All 6 Providers)

@Suite("Cloud Streaming ASR Adapters")
struct StreamingASRAdapterTests {

    @Test("Alibaba Tingwu adapter builds unlimited-speaker handshake and decodes partial/final/error")
    func testAlibabaTingwuAdapter() throws {
        let adapter = AlibabaTingwuASRAdapter()
        let config = StreamingASRConfig(
            provider: .alibabaTingwu,
            appKey: "tingwu_app",
            apiKey: "tingwu_token",
            maxSentenceSilenceMs: 450,
            enableDiarization: true,
            speakerCount: 0
        )

        let systemHandshake = try adapter.makeHandshake(config: config, track: .system, sessionId: "sess123")
        #expect(systemHandshake.headers["Authorization"] == "Bearer tingwu_token")
        #expect(systemHandshake.headers["X-NLS-Token"] == "tingwu_token")
        #expect(systemHandshake.startMessages.count == 1)

        if case .text(let startJSON) = systemHandshake.startMessages[0],
           let dict = try JSONSerialization.jsonObject(with: Data(startJSON.utf8)) as? [String: Any],
           let payload = dict["payload"] as? [String: Any],
           let header = dict["header"] as? [String: Any] {
            #expect(header["name"] as? String == "StartTranscription")
            #expect(header["appkey"] as? String == "tingwu_app")
            #expect(payload["diarization_enabled"] as? Bool == true)
            #expect(payload["speaker_count"] as? Int == 0)
            #expect(payload["max_sentence_silence"] as? Int == 450)
        } else {
            Issue.record("Expected StartTranscription JSON payload")
        }

        // Microphone track should disable remote diarization
        let micHandshake = try adapter.makeHandshake(config: config, track: .microphone, sessionId: "sess123")
        if case .text(let startJSON) = micHandshake.startMessages[0],
           let dict = try JSONSerialization.jsonObject(with: Data(startJSON.utf8)) as? [String: Any],
           let payload = dict["payload"] as? [String: Any] {
            #expect(payload["diarization_enabled"] as? Bool == false)
        }

        // Partial decoding
        let partialJSON = """
        {"header":{"name":"TranscriptionResultChanged","status":20000000},"payload":{"result":"我们想做本地部署","time":3200,"speaker_id":1}}
        """
        let partialEvents = adapter.decodeMessage(.text(partialJSON), track: .system, elapsedSeconds: 3.5)
        #expect(partialEvents.contains(.speakerClusterDetected(clusterId: "S2", track: .system)))
        #expect(partialEvents.contains(.partial(track: .system, text: "我们想做本地部署", speakerClusterId: "S2", timestamp: 3.2)))

        // Final decoding
        let finalJSON = """
        {"header":{"name":"SentenceEnd","status":20000000},"payload":{"result":"我们想做本地部署大模型方案。","begin_time":1200,"time":4800,"speaker_id":1,"confidence":0.94}}
        """
        let finalEvents = adapter.decodeMessage(.text(finalJSON), track: .system, elapsedSeconds: 5.0)
        #expect(finalEvents.contains(.final(
            track: .system,
            text: "我们想做本地部署大模型方案。",
            speakerClusterId: "S2",
            startTime: 1.2,
            endTime: 4.8,
            confidence: 0.94
        )))

        // Error decoding
        let errJSON = """
        {"header":{"name":"TaskFailed","status":40000001,"status_text":"quota exceeded"}}
        """
        let errEvents = adapter.decodeMessage(.text(errJSON), track: .system, elapsedSeconds: 6.0)
        #expect(errEvents == [.error(track: .system, message: "quota exceeded")])
    }

    @Test("Alibaba DashScope adapter handles both Paraformer/FunASR inference binary WS and Qwen3-ASR realtime JSON WS")
    func testAlibabaDashScopeAdapter() throws {
        // 1) Paraformer / Fun-ASR binary inference protocol
        let inferenceConfig = StreamingASRConfig(
            provider: .alibabaDashScope,
            webSocketURL: URL(string: "wss://dashscope.aliyuncs.com/api-ws/v1/inference"),
            model: "paraformer-realtime-v2",
            apiKey: "sk-dash-test"
        )
        let inferenceAdapter = StreamingASRAdapterFactory.make(for: inferenceConfig)
        let handshake = try inferenceAdapter.makeHandshake(config: inferenceConfig, track: .microphone, sessionId: "t1")
        #expect(handshake.headers["Authorization"] == "Bearer sk-dash-test")
        if case .text(let json) = handshake.startMessages.first {
            #expect(json.contains("\"run-task\""))
            #expect(json.contains("paraformer-realtime-v2"))
        } else {
            Issue.record("Expected DashScope run-task start frame")
        }

        let pcm = SyntheticAudio.silence(seconds: 0.1)
        if case .binary(let sent) = inferenceAdapter.encodeAudioFrame(pcm, sequence: 1, isLast: false) {
            #expect(sent.count == 3_200)
        } else {
            Issue.record("Expected binary PCM frame for DashScope /inference")
        }

        let sentenceEndJSON = """
        {"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"预算大概五十万。","sentence_end":true,"begin_time":2000,"end_time":4500}}}}
        """
        let decoded = inferenceAdapter.decodeMessage(.text(sentenceEndJSON), track: .microphone, elapsedSeconds: 4.6)
        #expect(decoded == [.final(track: .microphone, text: "预算大概五十万。", speakerClusterId: nil, startTime: 2.0, endTime: 4.5, confidence: nil)])

        // 2) Qwen3-ASR Realtime protocol
        let realtimeConfig = StreamingASRConfig(
            provider: .alibabaDashScope,
            webSocketURL: URL(string: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime"),
            model: "qwen3-asr-flash-realtime",
            apiKey: "sk-dash-test",
            hotwords: ["Kubernetes", "vLLM"]
        )
        let realtimeAdapter = StreamingASRAdapterFactory.make(for: realtimeConfig)
        let rtHandshake = try realtimeAdapter.makeHandshake(config: realtimeConfig, track: .system, sessionId: "t2")
        #expect(rtHandshake.url.absoluteString.contains("model=qwen3-asr-flash-realtime"))
        #expect(rtHandshake.headers["OpenAI-Beta"] == "realtime=v1")

        if case .text(let appendFrame) = realtimeAdapter.encodeAudioFrame(pcm, sequence: 1, isLast: false) {
            #expect(appendFrame.contains("input_audio_buffer.append"))
        } else {
            Issue.record("Expected JSON input_audio_buffer.append frame for Qwen3-ASR /realtime")
        }

        let rtDelta = """
        {"type":"conversation.item.input_audio_transcription.delta","delta":"私有化部署"}
        """
        let rtDone = """
        {"type":"conversation.item.input_audio_transcription.completed","transcript":"私有化部署报价"}
        """
        #expect(realtimeAdapter.decodeMessage(.text(rtDelta), track: .system, elapsedSeconds: 2.0)
                == [.partial(track: .system, text: "私有化部署", speakerClusterId: nil, timestamp: 2.0)])
        let rtFinal = realtimeAdapter.decodeMessage(.text(rtDone), track: .system, elapsedSeconds: 3.0)
        #expect(rtFinal.count == 1)
        if case .final(let track, let text, _, _, let end, _) = rtFinal[0] {
            #expect(track == .system)
            #expect(text == "私有化部署报价")
            #expect(end == 3.0)
        } else {
            Issue.record("Expected final event from Qwen3-ASR completed payload")
        }
    }

    @Test("Volcengine Doubao adapter constructs 4-byte binary headers and decodes binary server frames")
    func testVolcengineDoubaoAdapter() throws {
        let adapter = VolcengineDoubaoASRAdapter()
        let config = StreamingASRConfig(
            provider: .volcengineDoubao,
            appKey: "doubao_app",
            apiKey: "doubao_key",
            enableDiarization: true
        )
        let handshake = try adapter.makeHandshake(config: config, track: .system, sessionId: "conn-1")
        #expect(handshake.headers["X-Api-App-Key"] == "doubao_app")
        #expect(handshake.headers["X-Api-Access-Key"] == "doubao_key")

        // Verify initial full-client binary frame header
        if case .binary(let initFrame) = handshake.startMessages.first {
            #expect(initFrame.count > 8)
            #expect(initFrame[0] == 0x11)
            #expect(initFrame[1] == 0x10) // msgType 0x1, flags 0x0
            #expect(initFrame[2] == 0x10) // JSON serialization, no compression
        } else {
            Issue.record("Expected binary start frame for Doubao")
        }

        // Verify audio frame & last-packet flag
        let audio = SyntheticAudio.silence(seconds: 0.1)
        if case .binary(let frame) = adapter.encodeAudioFrame(audio, sequence: 1, isLast: false) {
            #expect(frame[0] == 0x11)
            #expect(frame[1] == 0x20) // audio-only, flags 0
            #expect(frame.count == 8 + 3_200)
        }
        if case .binary(let lastFrame) = adapter.makeStopMessage(sessionId: "conn-1") {
            #expect(lastFrame[1] == 0x22) // audio-only, last flag 0x2
            #expect(lastFrame.count == 8)
        }

        // Build synthetic server binary response frame (header 4B + seq 4B + payloadLen 4B + JSON)
        let serverPayload = Data("""
        {"result":{"utterances":[{"text":"这个外包项目有十个系统","definite":true,"start_time":1000,"end_time":4200,"additions":{"speaker":"3"}}]}}
        """.utf8)
        var serverFrame = Data([0x11, 0x91, 0x10, 0x00]) // full server response + pos_seq flag
        var seq = UInt32(1).bigEndian
        Swift.withUnsafeBytes(of: &seq) { serverFrame.append(contentsOf: $0) }
        var len = UInt32(serverPayload.count).bigEndian
        Swift.withUnsafeBytes(of: &len) { serverFrame.append(contentsOf: $0) }
        serverFrame.append(serverPayload)

        let events = adapter.decodeMessage(.binary(serverFrame), track: .system, elapsedSeconds: 4.5)
        #expect(events.contains(.speakerClusterDetected(clusterId: "S3", track: .system)))
        #expect(events.contains(.final(
            track: .system,
            text: "这个外包项目有十个系统",
            speakerClusterId: "S3",
            startTime: 1.0,
            endTime: 4.2,
            confidence: nil
        )))
    }

    @Test("Tencent RTASR adapter signs WebSocket query with HMAC-SHA1 and decodes slice_type")
    func testTencentRTASRAdapter() throws {
        let adapter = TencentRTASRAdapter()
        let config = StreamingASRConfig(
            provider: .tencentRTASR,
            appKey: "1250000001",
            apiKey: "AKIDtest123",
            accessSecret: "SecretKeyXYZ",
            enableDiarization: true,
            speakerCount: 0
        )

        let handshake = try adapter.makeHandshake(config: config, track: .system, sessionId: "voice-session-01")
        let urlString = handshake.url.absoluteString
        #expect(urlString.hasPrefix("wss://asr.cloud.tencent.com/asr/v2/1250000001?"))
        #expect(urlString.contains("speaker_diarization=1"))
        #expect(urlString.contains("speaker_number=0"))
        #expect(urlString.contains("secretid=AKIDtest123"))
        #expect(urlString.contains("&signature="))

        // Verify signature mathematically matches HMAC-SHA1 over `<host><path>?<sortedQuery>`
        let parts = urlString.components(separatedBy: "&signature=")
        #expect(parts.count == 2)
        let unsignedSource = parts[0].replacingOccurrences(of: "wss://", with: "")
        let expectedMAC = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(unsignedSource.utf8),
            using: SymmetricKey(data: Data("SecretKeyXYZ".utf8))
        )
        let expectedBase64 = Data(expectedMAC).base64EncodedString()
        let actualBase64 = parts[1].removingPercentEncoding
        #expect(actualBase64 == expectedBase64)

        // Decode partial (slice_type=1) and final (slice_type=2)
        let partialJSON = """
        {"code":0,"result":{"slice_type":1,"voice_text_str":"测试腾讯云","start_time":1000,"end_time":2100,"speaker_id":2}}
        """
        let finalJSON = """
        {"code":0,"result":{"slice_type":2,"voice_text_str":"测试腾讯云实时转写。","start_time":1000,"end_time":3400,"speaker_id":2}}
        """
        let partials = adapter.decodeMessage(.text(partialJSON), track: .system, elapsedSeconds: 2.2)
        #expect(partials.contains(.partial(track: .system, text: "测试腾讯云", speakerClusterId: "S3", timestamp: 2.1)))
        let finals = adapter.decodeMessage(.text(finalJSON), track: .system, elapsedSeconds: 3.5)
        #expect(finals.contains(.final(
            track: .system,
            text: "测试腾讯云实时转写。",
            speakerClusterId: "S3",
            startTime: 1.0,
            endTime: 3.4,
            confidence: nil
        )))
    }

    @Test("Speechmatics adapter injects enrolled speaker_identifiers and decodes AddTranscript + SpeakersResult")
    func testSpeechmaticsAdapter() throws {
        let adapter = SpeechmaticsASRAdapter()
        let wang = EnrolledVoiceprint(
            provider: .speechmaticsNative,
            cloudProfileId: "[\"enc_wang_001\"]",
            displayName: "王总",
            role: "客户CTO"
        )
        let config = StreamingASRConfig(
            provider: .speechmatics,
            apiKey: "sm_secret",
            language: "zh",
            enableDiarization: true,
            hotwords: ["DeepSeek"],
            enrolledSpeechmaticsSpeakers: [wang]
        )

        let handshake = try adapter.makeHandshake(config: config, track: .system, sessionId: "sm-1")
        #expect(handshake.headers["Authorization"] == "Bearer sm_secret")
        if case .text(let startJSON) = handshake.startMessages.first {
            #expect(startJSON.contains("\"StartRecognition\""))
            #expect(startJSON.contains("\"diarization\":\"speaker\""))
            #expect(startJSON.contains("enc_wang_001"))
            #expect(startJSON.contains("DeepSeek"))
        } else {
            Issue.record("Expected Speechmatics StartRecognition message")
        }

        let getSpeakers = adapter.makeGetSpeakersMessage(final: true)
        #expect(getSpeakers == .text("{\"message\":\"GetSpeakers\",\"final\":true}"))

        let transcriptJSON = """
        {"message":"AddTranscript","metadata":{"transcript":"部署方案要多少钱？","start_time":12.5,"end_time":15.0},"results":[{"alternatives":[{"speaker":"王总"}]}]}
        """
        let events = adapter.decodeMessage(.text(transcriptJSON), track: .system, elapsedSeconds: 15.1)
        #expect(events.contains(.speakerClusterDetected(clusterId: "王总", track: .system)))
        #expect(events.contains(.final(
            track: .system,
            text: "部署方案要多少钱？",
            speakerClusterId: "王总",
            startTime: 12.5,
            endTime: 15.0,
            confidence: nil
        )))

        let speakersResultJSON = """
        {"message":"SpeakersResult","speakers":[{"label":"S2","speaker_identifiers":["enc_s2_xyz"]}]}
        """
        let exported = adapter.decodeMessage(.text(speakersResultJSON), track: .system, elapsedSeconds: 20.0)
        #expect(exported == [.speechmaticsSpeakersExported(
            track: .system,
            speakers: [SpeechmaticsSpeakerExport(label: "S2", speakerIdentifiers: ["enc_s2_xyz"])]
        )])
    }

    @Test("Custom WebSocket adapter encodes Bearer auth and decodes flexible JSON events")
    func testCustomWebSocketAdapter() throws {
        let adapter = CustomWebSocketASRAdapter()
        let config = StreamingASRConfig(
            provider: .customWebSocket,
            webSocketURL: URL(string: "wss://custom.local/asr"),
            apiKey: "custom_token"
        )
        let handshake = try adapter.makeHandshake(config: config, track: .system, sessionId: "c1")
        #expect(handshake.headers["Authorization"] == "Bearer custom_token")

        let finalJSON = """
        {"text":"自定义网关测试成功","is_final":true,"speaker":"S4","start_time":2.0,"end_time":4.5,"confidence":0.88}
        """
        let events = adapter.decodeMessage(.text(finalJSON), track: .system, elapsedSeconds: 4.6)
        #expect(events.contains(.final(
            track: .system,
            text: "自定义网关测试成功",
            speakerClusterId: "S4",
            startTime: 2.0,
            endTime: 4.5,
            confidence: 0.88
        )))
    }
}

// MARK: - 2. CloudStreamingTranscriptionEngine Tests (RMS Gate, 100ms Framing, 320 KB Rolling Cap)

@Suite("Cloud Streaming Transcription Engine")
struct CloudStreamingTranscriptionEngineTests {

    @Test("PCM16 RMS computation distinguishes silence from voiced audio")
    func testPCM16RMS() {
        let silentRMS = CloudStreamingTranscriptionEngine.computePCM16RMS(SyntheticAudio.silence(seconds: 0.1))
        let loudRMS = CloudStreamingTranscriptionEngine.computePCM16RMS(SyntheticAudio.sineWave(seconds: 0.1, amplitude: 0.5))
        #expect(silentRMS == 0)
        #expect(loudRMS > 0.30 && loudRMS < 0.40) // 0.5 / sqrt(2) ≈ 0.353
    }

    @Test("Live loopback WebSocket verifies mic RMS gate, pre-roll, 100ms 3200B framing, and 320KB rolling slice cap")
    func testDualTrackFramingMicGateAndRollingCap() async throws {
        let server = try await LoopbackWebSocketServer()
        defer { server.stop() }

        let engine = CloudStreamingTranscriptionEngine()
        let micEvents = OSAllocatedUnfairLock(initialState: [Bool]())
        let clusterSlices = OSAllocatedUnfairLock(initialState: [(String, Int)]())

        await engine.setCallbacks(
            onEvent: { _ in },
            onMicActivityChanged: { active in
                micEvents.withLock { $0.append(active) }
            },
            onClusterUtteranceAudio: { clusterId, data, _ in
                clusterSlices.withLock { $0.append((clusterId, data.count)) }
            }
        )

        let config = StreamingASRConfig(
            provider: .customWebSocket,
            webSocketURL: server.url,
            apiKey: "loopback-key",
            micGateEnabled: true,
            micGateThresholdRMS: 0.05,
            micPreRollMs: 300,
            micTailHoldMs: 300
        )

        try await engine.start(config: config, activeTracks: [.microphone, .system])
        // Allow WS handshake to complete cleanly
        try await Task.sleep(for: .milliseconds(150))

        // 1) Feed 0.5s silence on microphone -> mic gate stays CLOSED -> 0 audio frames sent for mic
        await engine.ingestPCM16(SyntheticAudio.silence(seconds: 0.5), track: .microphone)
        try await Task.sleep(for: .milliseconds(80))
        let framesAfterMicSilence = server.binaryFrames.count
        #expect(framesAfterMicSilence == 0)
        #expect(micEvents.withLock { $0.isEmpty })

        // 2) Feed 0.2s voiced audio on microphone -> mic gate OPENS, flushes 300ms pre-roll + 200ms audio = 5 frames of 3,200B!
        await engine.ingestPCM16(SyntheticAudio.sineWave(seconds: 0.2, amplitude: 0.4), track: .microphone)
        try await Task.sleep(for: .milliseconds(120))
        let micFramesSent = server.binaryFrames
        #expect(micFramesSent.count == 5)
        #expect(micFramesSent.allSatisfy { $0.count == CloudStreamingTranscriptionEngine.frameBytes })
        #expect(micEvents.withLock { $0.first } == true)

        // 3) Wait past tail hold (350ms) and send silence -> mic gate closes
        try await Task.sleep(for: .milliseconds(350))
        await engine.ingestPCM16(SyntheticAudio.silence(seconds: 0.1), track: .microphone)
        #expect(micEvents.withLock { $0.last } == false)

        // 4) Feed 12 seconds on `.system` -> rolling buffer MUST stay capped at 10s (320 KB)
        await engine.ingestPCM16(SyntheticAudio.sineWave(seconds: 12.0, amplitude: 0.25), track: .system)
        let slice = await engine.audioSlice(track: .system, startTime: 0, endTime: 20)
        let sliceBytes = try #require(slice?.count)
        #expect(sliceBytes <= CloudStreamingTranscriptionEngine.rollingBufferCapacityBytes)
        #expect(sliceBytes >= 3_200)

        // 5) Server pushes a synthetic final event with speaker="S2" -> triggers onClusterUtteranceAudio
        server.sendTextToAll("{\"text\":\"请问支持私有化吗\",\"is_final\":true,\"speaker\":\"S2\",\"start_time\":0.0,\"end_time\":2.0}")
        try await Task.sleep(for: .milliseconds(150))
        let captured = clusterSlices.withLock { $0 }
        #expect(captured.contains { $0.0 == "S2" && $0.1 >= 3_200 })

        await engine.stop()
    }
}

// MARK: - 3. CloudVoiceprintEngine Tests (Cluster-Once, Signing, WAV Header, Manual Lock)

@Suite("Cloud Voiceprint Engine")
struct CloudVoiceprintEngineTests {

    @Test("wrapPCM16AsWAV creates valid 44-byte RIFF/WAVE header around PCM16 payload")
    func testWrapPCM16AsWAV() {
        let pcm = SyntheticAudio.sineWave(seconds: 1.0, amplitude: 0.3)
        let wav = CloudVoiceprintEngine.wrapPCM16AsWAV(pcm, sampleRate: 16_000)
        #expect(wav.count == 44 + pcm.count)
        #expect(String(data: wav.prefix(4), encoding: .ascii) == "RIFF")
        #expect(String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
        #expect(String(data: wav.subdata(in: 12..<16), encoding: .ascii) == "fmt ")
        #expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data")
        #expect(wav.suffix(pcm.count) == pcm)
    }

    @Test("Cluster-Once lazy verification calls Tencent TC3 API only at minAudioSeconds + confirmAudioSeconds, respects margin & manual lock")
    func testTencentClusterOnceAndTC3Signing() async throws {
        let token = "tencent-\(UUID().uuidString)"
        defer { MockHTTPURLProtocol.unregister(token: token) }

        let wang = EnrolledVoiceprint(
            provider: .tencentVoicePrint,
            cloudProfileId: "vp_wang_01",
            displayName: "王总",
            role: "客户CTO"
        )
        let zhang = EnrolledVoiceprint(
            provider: .tencentVoicePrint,
            cloudProfileId: "vp_zhang_02",
            displayName: "张工",
            role: "后端"
        )

        MockHTTPURLProtocol.register(token: token) { req in
            let action = req.headers["X-TC-Action"] ?? ""
            switch action {
            case "VoicePrintGroupVerify":
                let json = """
                {"Response":{"Data":{"VerifyTops":[{"VoicePrintId":"vp_wang_01","Score":"86.5"},{"VoicePrintId":"vp_zhang_02","Score":"52.0"}]}}}
                """
                return (200, Data(json.utf8))
            case "VoicePrintEnroll":
                let json = """
                {"Response":{"Data":{"VoicePrintId":"vp_li_03"}}}
                """
                return (200, Data(json.utf8))
            default:
                return (200, Data("{\"Response\":{}}".utf8))
            }
        }

        let config = CloudVoiceprintConfig(
            provider: .tencentVoicePrint,
            groupId: "team-prod",
            region: "ap-shanghai",
            secretId: "test_sid",
            secretKey: "test_skey",
            threshold: 75,
            margin: 8,
            minAudioSeconds: 2.8,
            confirmAudioSeconds: 8.0
        )

        let engine = CloudVoiceprintEngine(
            config: config,
            session: MockHTTPURLProtocol.makeSession(token: token)
        )
        await engine.resetSession(enrolledVoiceprints: [wang, zhang])

        // 1) Below minAudioSeconds (1.5s) -> 0 API calls
        let early = await engine.observeClusterAudio(clusterId: "S2", pcm16: SyntheticAudio.sineWave(seconds: 1.5), duration: 1.5)
        #expect(early == nil)
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).count == 0)

        // 2) Crosses minAudioSeconds (total 3.0s) -> exactly 1 API call -> resolves 王总!
        let initial = await engine.observeClusterAudio(clusterId: "S2", pcm16: SyntheticAudio.sineWave(seconds: 1.5), duration: 1.5)
        #expect(initial?.voiceprint?.displayName == "王总")
        #expect(initial?.score == 86.5)
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).count == 1)

        // Inspect TC3-HMAC-SHA256 authorization header & payload
        let firstReq = try #require(MockHTTPURLProtocol.recordedRequests(for: token).first)
        #expect(firstReq.headers["X-TC-Action"] == "VoicePrintGroupVerify")
        #expect(firstReq.headers["X-TC-Version"] == "2019-06-14")
        #expect(firstReq.headers["X-TC-Region"] == "ap-shanghai")
        let authHeader = try #require(firstReq.headers["Authorization"])
        #expect(authHeader.hasPrefix("TC3-HMAC-SHA256 Credential=test_sid/"))
        #expect(authHeader.contains("/asr/tc3_request, SignedHeaders=content-type;host;x-tc-action, Signature="))
        let sigPart = authHeader.components(separatedBy: "Signature=").last ?? ""
        #expect(sigPart.count == 64)

        // 3) Between min & confirm (total 5.5s) -> still 1 API call total
        _ = await engine.observeClusterAudio(clusterId: "S2", pcm16: SyntheticAudio.sineWave(seconds: 2.5), duration: 2.5)
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).count == 1)

        // 4) Crosses confirmAudioSeconds (total 8.5s) -> 2nd (confirmation) API call
        let confirmed = await engine.observeClusterAudio(clusterId: "S2", pcm16: SyntheticAudio.sineWave(seconds: 3.0), duration: 3.0)
        #expect(confirmed?.isConfirmed == true)
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).count == 2)

        // 5) Further speech (total 15s, 25s) -> ZERO additional API calls!
        _ = await engine.observeClusterAudio(clusterId: "S2", pcm16: SyntheticAudio.sineWave(seconds: 6.5), duration: 6.5)
        _ = await engine.observeClusterAudio(clusterId: "S2", pcm16: SyntheticAudio.sineWave(seconds: 10.0), duration: 10.0)
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).count == 2)

        // 6) Manual lock prevents automatic verification on S3
        await engine.lockManualBinding(clusterId: "S3", voiceprint: zhang)
        let locked = await engine.observeClusterAudio(clusterId: "S3", pcm16: SyntheticAudio.sineWave(seconds: 4.0), duration: 4.0)
        #expect(locked?.voiceprint?.displayName == "张工")
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).count == 2)

        // 7) One-click cluster enrollment for S4
        _ = await engine.observeClusterAudio(clusterId: "S4", pcm16: SyntheticAudio.sineWave(seconds: 2.5), duration: 2.5)
        let enrolled = try await engine.enrollCluster("S4", displayName: "李工", role: "架构师")
        #expect(enrolled.cloudProfileId == "vp_li_03")
        #expect(enrolled.formattedTitle == "李工（架构师）")
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).last?.headers["X-TC-Action"] == "VoicePrintEnroll")
    }

    @Test("Margin guard rejects ambiguous top-2 scores to prevent colleague misattribution")
    func testMarginGuardRejectsCloseScores() async {
        let token = "margin-\(UUID().uuidString)"
        defer { MockHTTPURLProtocol.unregister(token: token) }

        let a = EnrolledVoiceprint(provider: .customREST, cloudProfileId: "p1", displayName: "同事A")
        let b = EnrolledVoiceprint(provider: .customREST, cloudProfileId: "p2", displayName: "同事B")

        MockHTTPURLProtocol.register(token: token) { _ in
            // Score 80 vs 76 => margin 4 < required margin 8 => must NOT assign either!
            let json = "{\"matches\":[{\"profile_id\":\"p1\",\"score\":0.80},{\"profile_id\":\"p2\",\"score\":0.76}]}"
            return (200, Data(json.utf8))
        }

        let config = CloudVoiceprintConfig(
            provider: .customREST,
            endpoint: URL(string: "https://vp.local/v1"),
            secretKey: "bearer-xyz",
            threshold: 75,
            margin: 8,
            minAudioSeconds: 2.0
        )
        let engine = CloudVoiceprintEngine(config: config, session: MockHTTPURLProtocol.makeSession(token: token))
        await engine.resetSession(enrolledVoiceprints: [a, b])

        let match = await engine.observeClusterAudio(clusterId: "S5", pcm16: SyntheticAudio.sineWave(seconds: 2.5), duration: 2.5)
        #expect(match != nil)
        #expect(match?.voiceprint == nil)
        #expect(match?.score == 80)
        #expect(match?.secondBestScore == 76)
        #expect(MockHTTPURLProtocol.recordedRequests(for: token).first?.headers["Authorization"] == "Bearer bearer-xyz")
    }

    @Test("Alibaba Cloud POP HMAC-SHA1 voiceprint adapter signs form body and parses candidates")
    func testAlibabaVoiceprintPOPSigning() async throws {
        let token = "ali-vp-\(UUID().uuidString)"
        defer { MockHTTPURLProtocol.unregister(token: token) }

        let chen = EnrolledVoiceprint(provider: .alibabaVoicePrint, cloudProfileId: "mf_chen", displayName: "陈总")

        MockHTTPURLProtocol.register(token: token) { _ in
            let json = "{\"Code\":\"200\",\"Candidates\":[{\"SpeakerId\":\"mf_chen\",\"Score\":0.91}]}"
            return (200, Data(json.utf8))
        }

        let config = CloudVoiceprintConfig(
            provider: .alibabaVoicePrint,
            region: "cn-shanghai",
            secretId: "LTAI_test",
            secretKey: "ali_secret",
            minAudioSeconds: 2.0
        )
        let engine = CloudVoiceprintEngine(config: config, session: MockHTTPURLProtocol.makeSession(token: token))
        await engine.resetSession(enrolledVoiceprints: [chen])

        let match = await engine.observeClusterAudio(clusterId: "S1", pcm16: SyntheticAudio.sineWave(seconds: 2.5), duration: 2.5)
        #expect(match?.voiceprint?.displayName == "陈总")
        #expect(match?.score == 91)

        let req = try #require(MockHTTPURLProtocol.recordedRequests(for: token).first)
        let bodyText = String(data: req.body, encoding: .utf8) ?? ""
        #expect(bodyText.contains("Action=IdentifySpeaker"))
        #expect(bodyText.contains("SignatureMethod=HMAC-SHA1"))
        #expect(bodyText.contains("SignatureVersion=1.0"))
        #expect(bodyText.contains("&Signature="))
    }

    @Test("Speechmatics native voiceprint adapter resolves inline labels with zero HTTP calls")
    func testSpeechmaticsNativeVoiceprint() async throws {
        let wang = EnrolledVoiceprint(
            provider: .speechmaticsNative,
            cloudProfileId: "[\"enc_wang_native\"]",
            displayName: "王总",
            role: "CTO"
        )
        let config = CloudVoiceprintConfig(provider: .speechmaticsNative)
        let engine = CloudVoiceprintEngine(config: config)
        await engine.resetSession(enrolledVoiceprints: [wang])

        let resolved = await engine.resolveNativeLabel(clusterId: "王总")
        #expect(resolved?.voiceprint?.displayName == "王总")
        #expect(resolved?.isConfirmed == true)

        let enrolled = try await engine.enrollCluster(
            "S6",
            displayName: "周经理",
            role: "采购",
            speechmaticsIdentifiers: ["enc_zhou_99"]
        )
        #expect(enrolled.provider == .speechmaticsNative)
        #expect(enrolled.cloudProfileId.contains("enc_zhou_99"))
    }
}
