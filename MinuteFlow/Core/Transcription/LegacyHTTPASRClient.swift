@preconcurrency import AVFoundation
import Foundation

struct ASRConfiguration: Sendable {
    let transport: ASRTransport
    let endpoint: URL
    let model: String
    let apiKey: String
    let language: String
}

enum RemoteModelError: LocalizedError, Sendable {
    case invalidConfiguration
    case invalidResponse
    case server(status: Int, message: String)
    case emptyResult

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "模型配置不完整。请检查服务地址、模型名称和 API Key。"
        case .invalidResponse: "模型服务返回了无法解析的响应。"
        case .server(let status, let message):
            "模型服务请求失败（\(status)）。\(message.isEmpty ? "请检查配置或稍后重试。" : String(message.prefix(200)))"
        case .emptyResult: "模型服务未返回识别文字。"
        }
    }
}

/// Lean fallback HTTP ASR client used ONLY when `asrTransportMode == .legacyHTTP`
/// (e.g., existing MiMo Token Plan or OpenAI `/audio/transcriptions` users who have not
/// switched to a WebSocket provider yet). Uses in-memory 16-bit Int16 WAV (50% smaller
/// than legacy 32-bit float WAV), zero disk temp files, and an ephemeral `URLSession`.
actor LegacyHTTPASRClient {
    private let session: URLSession
    private let resampler = PCM16Resampler()
    private var buffers: [AudioTrackKind: TrackBuffer] = [:]
    private var isRunning = false
    private var config: ASRConfiguration?
    private var sessionStartUptime: TimeInterval = 0
    private var onEvent: (@Sendable (StreamingASREvent) -> Void)?

    private struct TrackBuffer {
        var pcm16 = Data()
        var chunkStartOffset: TimeInterval = 0
        var hasSpeech = false
        var trailingSilence: TimeInterval = 0
    }

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.timeoutIntervalForRequest = 35
            self.session = URLSession(configuration: cfg)
        }
    }

    func setEventHandler(_ handler: (@Sendable (StreamingASREvent) -> Void)?) {
        self.onEvent = handler
    }

    func start(configuration: ASRConfiguration, activeTracks: Set<AudioTrackKind>) {
        self.config = configuration
        self.isRunning = true
        self.sessionStartUptime = ProcessInfo.processInfo.systemUptime
        self.buffers = Dictionary(uniqueKeysWithValues: activeTracks.map { ($0, TrackBuffer()) })
        for track in activeTracks {
            onEvent?(.connected(track: track))
        }
    }

    func stop() async {
        isRunning = false
        let currentConfig = config
        let remaining = buffers
        buffers = [:]
        if let currentConfig {
            for (track, buf) in remaining where buf.hasSpeech && buf.pcm16.count >= 6_400 {
                await flush(track: track, pcm16: buf.pcm16, startTime: buf.chunkStartOffset, config: currentConfig)
            }
        }
        for track in remaining.keys {
            onEvent?(.disconnected(track: track, reason: ""))
        }
    }

    func ingestBuffer(_ buffer: AVAudioPCMBuffer, track: AudioTrackKind) async {
        guard isRunning, let config, var state = buffers[track] else { return }
        guard let pcm = try? resampler.convertToData(buffer), !pcm.isEmpty else { return }

        let rms = CloudStreamingTranscriptionEngine.computePCM16RMS(pcm)
        let chunkDuration = Double(pcm.count) / 32_000.0
        let nowOffset = max(0, ProcessInfo.processInfo.systemUptime - sessionStartUptime)

        if state.pcm16.isEmpty {
            state.chunkStartOffset = max(0, nowOffset - chunkDuration)
        }
        state.pcm16.append(pcm)
        if rms >= 0.012 {
            state.hasSpeech = true
            state.trailingSilence = 0
        } else if state.hasSpeech {
            state.trailingSilence += chunkDuration
        }

        let totalDuration = Double(state.pcm16.count) / 32_000.0
        let shouldFlush = (state.hasSpeech && totalDuration >= 0.8 && state.trailingSilence >= 0.65)
            || (state.hasSpeech && totalDuration >= 12.0)

        if shouldFlush {
            let pcmToSend = state.pcm16
            let start = state.chunkStartOffset
            state = TrackBuffer()
            buffers[track] = state
            await flush(track: track, pcm16: pcmToSend, startTime: start, config: config)
        } else if !state.hasSpeech && totalDuration >= 3.0 {
            state = TrackBuffer()
            buffers[track] = state
        } else {
            buffers[track] = state
        }
    }

    /// Direct one-shot transcription for diagnostics or short audio buffers (in-memory Int16 WAV).
    func transcribeWAVData(_ wavData: Data, configuration: ASRConfiguration) async throws -> String {
        switch configuration.transport {
        case .miMoChatAudio:
            return try await transcribeMiMo(wavData: wavData, configuration: configuration)
        case .openAIAudioTranscription:
            return try await transcribeMultipart(wavData: wavData, configuration: configuration)
        }
    }

    func transcribe(wavURL: URL, configuration: ASRConfiguration) async throws -> String {
        let data = try Data(contentsOf: wavURL)
        return try await transcribeWAVData(data, configuration: configuration)
    }

    private func flush(
        track: AudioTrackKind,
        pcm16: Data,
        startTime: TimeInterval,
        config: ASRConfiguration
    ) async {
        let duration = Double(pcm16.count) / 32_000.0
        let wav = RollingPCM16SliceBuffer.wrapAsWAV(pcm16: pcm16)
        do {
            let text = try await transcribeWAVData(wav, configuration: config)
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            onEvent?(.final(
                track: track,
                text: cleaned,
                speakerClusterId: track == .microphone ? "me" : nil,
                startTime: startTime,
                endTime: startTime + duration,
                confidence: nil
            ))
        } catch {
            onEvent?(.error(track: track, message: error.localizedDescription))
        }
    }

    private func transcribeMiMo(wavData: Data, configuration: ASRConfiguration) async throws -> String {
        let payload: [String: Any] = [
            "model": configuration.model,
            "messages": [[
                "role": "user",
                "content": [[
                    "type": "input_audio",
                    "input_audio": ["data": "data:audio/wav;base64,\(wavData.base64EncodedString())"]
                ]]
            ]],
            "asr_options": ["language": Self.normalizedLanguage(configuration.language)],
            "stream": false
        ]
        var request = URLRequest(url: configuration.endpoint)
        request.timeoutInterval = 35
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        APIRequestAuthentication.apply(apiKey: configuration.apiKey, endpoint: configuration.endpoint, to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try await perform(request)
    }

    private func transcribeMultipart(wavData: Data, configuration: ASRConfiguration) async throws -> String {
        let boundary = "MinuteFlow-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        appendField("model", configuration.model)
        appendField("stream", "false")
        if configuration.language != "auto" {
            appendField("language", Self.normalizedLanguage(configuration.language))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"chunk.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: configuration.endpoint)
        request.timeoutInterval = 35
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        APIRequestAuthentication.apply(apiKey: configuration.apiKey, endpoint: configuration.endpoint, to: &request)
        request.httpBody = body
        return try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws -> String {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RemoteModelError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw RemoteModelError.server(status: http.statusCode, message: msg)
        }
        struct Envelope: Decodable {
            let text: String?
            let choices: [Choice]?
            struct Choice: Decodable { let message: Msg }
            struct Msg: Decodable { let content: String }
        }
        let decoded = try JSONDecoder().decode(Envelope.self, from: data)
        let text = (decoded.text ?? decoded.choices?.first?.message.content ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw RemoteModelError.emptyResult }
        return text
    }

    private static func normalizedLanguage(_ language: String) -> String {
        switch language.lowercased() {
        case "zh-cn", "zh": "zh"
        case "en-us", "en": "en"
        default: "auto"
        }
    }
}
