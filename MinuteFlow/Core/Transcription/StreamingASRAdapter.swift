import CryptoKit
import Foundation

/// A single WebSocket wire frame sent or received by an ASR adapter.
enum StreamingASRWireMessage: Sendable, Equatable {
    case text(String)
    case binary(Data)
}

/// Connection handshake metadata produced by an adapter before opening `URLSessionWebSocketTask`.
struct StreamingASRHandshake: Sendable {
    let url: URL
    let headers: [String: String]
    let startMessages: [StreamingASRWireMessage]
}

/// Provider-agnostic WebSocket protocol adapter for cloud streaming ASR.
protocol StreamingASRAdapter: Sendable {
    var provider: StreamingASRProviderKind { get }

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake

    func encodeAudioFrame(
        _ pcm16Data: Data,
        sequence: Int32,
        isLast: Bool
    ) -> StreamingASRWireMessage

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage?

    func makeGetSpeakersMessage(final: Bool) -> StreamingASRWireMessage?

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent]
}

extension StreamingASRAdapter {
    func makeGetSpeakersMessage(final: Bool) -> StreamingASRWireMessage? { nil }
}

enum StreamingASRAdapterFactory {
    static func make(for provider: StreamingASRProviderKind) -> any StreamingASRAdapter {
        switch provider {
        case .alibabaTingwu: AlibabaTingwuASRAdapter()
        case .alibabaDashScope: AlibabaDashScopeASRAdapter()
        case .volcengineDoubao: VolcengineDoubaoASRAdapter()
        case .tencentRTASR: TencentRTASRAdapter()
        case .speechmatics: SpeechmaticsASRAdapter()
        case .customWebSocket, .legacyHTTP: CustomWebSocketASRAdapter()
        }
    }

    static func make(for config: StreamingASRConfig) -> any StreamingASRAdapter {
        switch config.provider {
        case .alibabaDashScope:
            let useRealtimeJSON = config.webSocketURL.path.lowercased().contains("/realtime")
                || config.model.lowercased().hasPrefix("qwen3-asr")
            return AlibabaDashScopeASRAdapter(useRealtimeJSON: useRealtimeJSON)
        default:
            return make(for: config.provider)
        }
    }
}

// MARK: - 1. Alibaba Tingwu Real-Time WebSocket Adapter (Unlimited Speakers)

struct AlibabaTingwuASRAdapter: StreamingASRAdapter {
    let provider: StreamingASRProviderKind = .alibabaTingwu

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake {
        var headers: [String: String] = [:]
        if !config.apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(config.apiKey)"
            headers["X-NLS-Token"] = config.apiKey
        }

        let enableDiarization = config.enableDiarization && track == .system
        var payload: [String: Any] = [
            "format": "pcm",
            "sample_rate": 16_000,
            "enable_intermediate_result": true,
            "enable_punctuation_prediction": true,
            "enable_inverse_text_normalization": true,
            "max_sentence_silence": config.maxSentenceSilenceMs,
            "diarization_enabled": enableDiarization
        ]
        if enableDiarization {
            payload["speaker_count"] = config.speakerCount
        }
        if !config.language.isEmpty, config.language != "auto" {
            payload["language"] = config.language
        }

        var header: [String: Any] = [
            "message_id": compactUUID(),
            "task_id": sessionId,
            "namespace": "SpeechTranscriber",
            "name": "StartTranscription"
        ]
        if !config.appKey.isEmpty {
            header["appkey"] = config.appKey
        }

        let body: [String: Any] = ["header": header, "payload": payload]
        return StreamingASRHandshake(
            url: config.webSocketURL,
            headers: headers,
            startMessages: [.text(try encodeJSONString(body))]
        )
    }

    func encodeAudioFrame(_ pcm16Data: Data, sequence: Int32, isLast: Bool) -> StreamingASRWireMessage {
        .binary(pcm16Data)
    }

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage? {
        let body: [String: Any] = [
            "header": [
                "message_id": compactUUID(),
                "task_id": sessionId,
                "namespace": "SpeechTranscriber",
                "name": "StopTranscription"
            ]
        ]
        return (try? encodeJSONString(body)).map { .text($0) }
    }

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent] {
        guard let dict = parseJSONObject(from: message) else { return [] }
        let header = dict["header"] as? [String: Any] ?? [:]
        let payload = dict["payload"] as? [String: Any] ?? [:]
        let name = (header["name"] as? String ?? "").lowercased()
        let status = header["status"] as? Int

        if let status, status != 20000000, status != 200, status != 0 {
            let errText = header["status_text"] as? String
                ?? header["status_message"] as? String
                ?? "Tingwu status \(status)"
            return [.error(track: track, message: errText)]
        }

        let speakerId = extractSpeakerClusterId(from: payload, track: track)
        let text = sanitizeASRText(
            payload["result"] as? String
                ?? (payload["stash_result"] as? [String: Any])?["text"] as? String
                ?? ""
        )

        var events: [StreamingASREvent] = []
        if let speakerId, track == .system {
            events.append(.speakerClusterDetected(clusterId: speakerId, track: track))
        }

        switch name {
        case "transcriptionresultchanged":
            if !text.isEmpty {
                let ts = extractMillisecondsAsSeconds(payload["time"]) ?? elapsedSeconds
                events.append(.partial(track: track, text: text, speakerClusterId: speakerId, timestamp: ts))
            }
        case "sentenceend":
            if !text.isEmpty {
                let end = extractMillisecondsAsSeconds(payload["time"]) ?? elapsedSeconds
                let begin = extractMillisecondsAsSeconds(payload["begin_time"]) ?? max(0, end - 2.0)
                let confidence = (payload["confidence"] as? NSNumber)?.floatValue
                events.append(.final(
                    track: track,
                    text: text,
                    speakerClusterId: speakerId,
                    startTime: min(begin, end),
                    endTime: max(begin, end),
                    confidence: confidence
                ))
            }
        case "taskfailed":
            let reason = header["status_text"] as? String ?? "Tingwu task failed"
            events.append(.error(track: track, message: reason))
        default:
            break
        }
        return events
    }
}

// MARK: - 2. Alibaba DashScope WebSocket Adapter (Qwen3-ASR / Fun-ASR / Paraformer)

struct AlibabaDashScopeASRAdapter: StreamingASRAdapter {
    let provider: StreamingASRProviderKind = .alibabaDashScope
    let useRealtimeJSON: Bool

    init(useRealtimeJSON: Bool = false) {
        self.useRealtimeJSON = useRealtimeJSON
    }

    private func usesOpenAIRealtimeProtocol(config: StreamingASRConfig) -> Bool {
        useRealtimeJSON
            || config.webSocketURL.path.lowercased().contains("/realtime")
            || config.model.lowercased().hasPrefix("qwen3-asr")
    }

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake {
        guard !config.apiKey.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写阿里云百炼 DashScope API Key")
        }

        var url = config.webSocketURL
        var headers: [String: String] = [
            "Authorization": "Bearer \(config.apiKey)"
        ]

        if usesOpenAIRealtimeProtocol(config: config) {
            if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var items = components.queryItems ?? []
                if !items.contains(where: { $0.name == "model" }) {
                    items.append(URLQueryItem(name: "model", value: config.model))
                }
                components.queryItems = items
                if let built = components.url { url = built }
            }
            headers["OpenAI-Beta"] = "realtime=v1"
            var transcription: [String: Any] = [
                "corpus": ["text": config.hotwords.joined(separator: ", ")]
            ]
            if !config.language.isEmpty, config.language != "auto" {
                transcription["language"] = config.language
            }
            let sessionUpdate: [String: Any] = [
                "event_id": "evt_\(compactUUID())",
                "type": "session.update",
                "session": [
                    "modalities": ["text"],
                    "input_audio_format": "pcm",
                    "sample_rate": 16_000,
                    "input_audio_transcription": transcription,
                    "turn_detection": [
                        "type": "server_vad",
                        "threshold": 0.2,
                        "silence_duration_ms": config.maxSentenceSilenceMs
                    ]
                ]
            ]
            return StreamingASRHandshake(
                url: url,
                headers: headers,
                startMessages: [.text(try encodeJSONString(sessionUpdate))]
            )
        }

        // Standard DashScope inference WebSocket (`paraformer-realtime-v2` / `fun-asr-realtime`)
        var parameters: [String: Any] = [
            "format": "pcm",
            "sample_rate": 16_000,
            "semantic_punctuation_enabled": true,
            "max_sentence_silence": config.maxSentenceSilenceMs,
            "punctuation_prediction_enabled": true,
            "inverse_text_normalization_enabled": true
        ]
        if !config.language.isEmpty, config.language != "auto" {
            parameters["language_hints"] = [config.language, "en"]
        }
        let runTask: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": sessionId,
                "streaming": "duplex"
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": config.model,
                "parameters": parameters,
                "input": [String: Any]()
            ]
        ]
        return StreamingASRHandshake(
            url: url,
            headers: headers,
            startMessages: [.text(try encodeJSONString(runTask))]
        )
    }

    func encodeAudioFrame(_ pcm16Data: Data, sequence: Int32, isLast: Bool) -> StreamingASRWireMessage {
        if useRealtimeJSON {
            let b64 = pcm16Data.base64EncodedString()
            return .text("{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(b64)\"}")
        }
        return .binary(pcm16Data)
    }

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage? {
        if useRealtimeJSON {
            return .text("{\"type\":\"input_audio_buffer.commit\"}")
        }
        let finishTask: [String: Any] = [
            "header": [
                "action": "finish-task",
                "task_id": sessionId,
                "streaming": "duplex"
            ],
            "payload": ["input": [String: Any]()]
        ]
        return (try? encodeJSONString(finishTask)).map { .text($0) }
    }

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent] {
        guard let dict = parseJSONObject(from: message) else { return [] }

        // OpenAI-compatible Qwen3-ASR Realtime events
        if let eventType = dict["type"] as? String {
            switch eventType {
            case "conversation.item.input_audio_transcription.text",
                 "conversation.item.input_audio_transcription.delta":
                let text = sanitizeASRText(
                    (dict["text"] as? String)
                        ?? (dict["stash"] as? String)
                        ?? (dict["delta"] as? String)
                        ?? ""
                )
                if !text.isEmpty {
                    return [.partial(track: track, text: text, speakerClusterId: nil, timestamp: elapsedSeconds)]
                }
            case "conversation.item.input_audio_transcription.completed":
                let text = sanitizeASRText(dict["transcript"] as? String ?? "")
                if !text.isEmpty {
                    return [.final(
                        track: track,
                        text: text,
                        speakerClusterId: nil,
                        startTime: max(0, elapsedSeconds - 2.0),
                        endTime: elapsedSeconds,
                        confidence: nil
                    )]
                }
            case "error":
                let msg = (dict["error"] as? [String: Any])?["message"] as? String ?? "DashScope realtime error"
                return [.error(track: track, message: msg)]
            default:
                return []
            }
        }

        // Standard DashScope `api-ws/v1/inference` events
        let header = dict["header"] as? [String: Any] ?? [:]
        let event = header["event"] as? String ?? ""
        if event == "task-failed" {
            let msg = header["error_message"] as? String ?? "DashScope task failed"
            return [.error(track: track, message: msg)]
        }
        guard event == "result-generated",
              let payload = dict["payload"] as? [String: Any],
              let output = payload["output"] as? [String: Any],
              let sentence = output["sentence"] as? [String: Any] else {
            return []
        }

        let text = sanitizeASRText(sentence["text"] as? String ?? "")
        guard !text.isEmpty else { return [] }

        let speakerId = extractSpeakerClusterId(from: sentence, track: track)
        let isFinal = (sentence["sentence_end"] as? Bool) ?? false
        let begin = extractMillisecondsAsSeconds(sentence["begin_time"]) ?? max(0, elapsedSeconds - 1.5)
        let end = extractMillisecondsAsSeconds(sentence["end_time"]) ?? elapsedSeconds

        var events: [StreamingASREvent] = []
        if let speakerId, track == .system {
            events.append(.speakerClusterDetected(clusterId: speakerId, track: track))
        }
        if isFinal {
            events.append(.final(
                track: track,
                text: text,
                speakerClusterId: speakerId,
                startTime: min(begin, end),
                endTime: max(begin, end),
                confidence: nil
            ))
        } else {
            events.append(.partial(
                track: track,
                text: text,
                speakerClusterId: speakerId,
                timestamp: end
            ))
        }
        return events
    }
}

// MARK: - 3. Volcengine Doubao Seed-ASR 2.0 Binary WebSocket Adapter

struct VolcengineDoubaoASRAdapter: StreamingASRAdapter {
    let provider: StreamingASRProviderKind = .volcengineDoubao

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake {
        guard !config.appKey.isEmpty, !config.apiKey.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写火山引擎 App Key 与 Access Key")
        }

        let headers: [String: String] = [
            "X-Api-App-Key": config.appKey,
            "X-Api-Access-Key": config.apiKey,
            "X-Api-Resource-Id": config.resourceId.isEmpty ? "volc.bigasr.sauc.duration" : config.resourceId,
            "X-Api-Connect-Id": sessionId
        ]

        let enableSpeaker = config.enableDiarization && track == .system
        let requestPayload: [String: Any] = [
            "user": ["uid": "minuteflow-air"],
            "audio": [
                "format": "pcm",
                "codec": "raw",
                "rate": 16_000,
                "bits": 16,
                "channel": 1
            ],
            "request": [
                "model_name": config.model.isEmpty ? "bigmodel" : config.model,
                "enable_itn": true,
                "enable_punc": true,
                "enable_ddc": true,
                "show_utterances": true,
                "enable_nonstream": true,
                "end_window_size": config.maxSentenceSilenceMs,
                "enable_speaker_info": enableSpeaker
            ]
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: requestPayload)
        let framed = Self.buildBinaryFrame(
            messageType: 0x1, // full client request
            flags: 0x0,
            serialization: 0x1, // JSON
            compression: 0x0, // none
            payload: jsonData
        )
        return StreamingASRHandshake(
            url: config.webSocketURL,
            headers: headers,
            startMessages: [.binary(framed)]
        )
    }

    func encodeAudioFrame(_ pcm16Data: Data, sequence: Int32, isLast: Bool) -> StreamingASRWireMessage {
        let flags: UInt8 = isLast ? 0x2 : 0x0
        let framed = Self.buildBinaryFrame(
            messageType: 0x2, // audio only client request
            flags: flags,
            serialization: 0x0, // raw PCM
            compression: 0x0,
            payload: pcm16Data
        )
        return .binary(framed)
    }

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage? {
        encodeAudioFrame(Data(), sequence: -1, isLast: true)
    }

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent] {
        let jsonObject: [String: Any]?
        switch message {
        case .text:
            jsonObject = parseJSONObject(from: message)
        case .binary(let data):
            guard data.count >= 8 else { return [] }
            let headerWords = Int(data[0] & 0x0F)
            let headerBytes = max(4, headerWords * 4)
            let msgType = (data[1] >> 4) & 0x0F
            let flags = data[1] & 0x0F

            if msgType == 0xF {
                // Server error frame: 4-byte header + 4-byte error code + 4-byte size + UTF-8 msg
                let msgOffset = headerBytes + 8
                if data.count >= msgOffset {
                    let text = String(data: data.subdata(in: msgOffset..<data.count), encoding: .utf8) ?? "Doubao server error"
                    return [.error(track: track, message: text)]
                }
                return [.error(track: track, message: "Doubao binary error frame")]
            }

            // Full server response (0x9): skip optional 4-byte sequence number when flag bit 0 or 1 is set
            var offset = headerBytes
            if (flags & 0x01) != 0 || (flags & 0x02) != 0 {
                offset += 4
            }
            guard data.count >= offset + 4 else { return [] }
            let payloadLen = Int(data.readBigEndianUInt32(at: offset))
            offset += 4
            guard payloadLen > 0, data.count >= offset + payloadLen else { return [] }
            let payloadData = data.subdata(in: offset..<(offset + payloadLen))
            jsonObject = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any]
        }

        guard let dict = jsonObject,
              let result = dict["result"] as? [String: Any] else {
            return []
        }

        var events: [StreamingASREvent] = []
        if let utterances = result["utterances"] as? [[String: Any]], !utterances.isEmpty {
            for utterance in utterances {
                let text = sanitizeASRText(utterance["text"] as? String ?? "")
                guard !text.isEmpty else { continue }
                let definite = (utterance["definite"] as? Bool) ?? false
                let start = extractMillisecondsAsSeconds(utterance["start_time"]) ?? max(0, elapsedSeconds - 1.5)
                let end = extractMillisecondsAsSeconds(utterance["end_time"]) ?? elapsedSeconds
                let additions = utterance["additions"] as? [String: Any] ?? [:]
                let speakerId = extractSpeakerClusterId(from: additions, track: track)
                    ?? extractSpeakerClusterId(from: utterance, track: track)
                if let speakerId, track == .system {
                    events.append(.speakerClusterDetected(clusterId: speakerId, track: track))
                }
                if definite {
                    events.append(.final(
                        track: track,
                        text: text,
                        speakerClusterId: speakerId,
                        startTime: min(start, end),
                        endTime: max(start, end),
                        confidence: nil
                    ))
                } else {
                    events.append(.partial(
                        track: track,
                        text: text,
                        speakerClusterId: speakerId,
                        timestamp: end
                    ))
                }
            }
            return events
        }

        let fallbackText = sanitizeASRText(result["text"] as? String ?? "")
        if !fallbackText.isEmpty {
            events.append(.partial(track: track, text: fallbackText, speakerClusterId: nil, timestamp: elapsedSeconds))
        }
        return events
    }

    private static func buildBinaryFrame(
        messageType: UInt8,
        flags: UInt8,
        serialization: UInt8,
        compression: UInt8,
        payload: Data
    ) -> Data {
        var frame = Data(capacity: 8 + payload.count)
        frame.append(0x11) // protocol version 1, header size 1 (4 bytes)
        frame.append((messageType << 4) | (flags & 0x0F))
        frame.append((serialization << 4) | (compression & 0x0F))
        frame.append(0x00)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }
}

// MARK: - 4. Tencent Cloud Real-Time ASR WebSocket Adapter (HMAC-SHA1 Signed)

struct TencentRTASRAdapter: StreamingASRAdapter {
    let provider: StreamingASRProviderKind = .tencentRTASR

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake {
        guard !config.appKey.isEmpty, !config.apiKey.isEmpty, !config.accessSecret.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写腾讯云 AppId、SecretId 与 SecretKey")
        }

        let now = Int(Date().timeIntervalSince1970)
        let expired = now + 86_400
        let nonce = Int.random(in: 100_000...999_999)
        let engineModel = config.model.isEmpty ? "16k_zh_en" : config.model

        var params: [String: String] = [
            "engine_model_type": engineModel,
            "expired": "\(expired)",
            "needvad": "1",
            "nonce": "\(nonce)",
            "secretid": config.apiKey,
            "timestamp": "\(now)",
            "vad_silence_time": "\(config.maxSentenceSilenceMs)",
            "voice_format": "1", // PCM
            "voice_id": String(sessionId.prefix(32))
        ]
        if config.enableDiarization && track == .system {
            params["speaker_diarization"] = "1"
            params["speaker_number"] = "\(min(max(config.speakerCount, 0), 10))"
        }

        let baseHost = config.webSocketURL.host ?? "asr.cloud.tencent.com"
        let basePath = "/asr/v2/\(config.appKey)"
        let sortedQuery = params.keys.sorted().map { "\($0)=\(params[$0]!)" }.joined(separator: "&")
        let signSource = "\(baseHost)\(basePath)?\(sortedQuery)"

        let key = SymmetricKey(data: Data(config.accessSecret.utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(signSource.utf8), using: key)
        let signature = Data(mac).base64EncodedString()
        let encodedSignature = signature.addingPercentEncoding(withAllowedCharacters: .tencentQueryAllowed) ?? signature

        guard let signedURL = URL(string: "wss://\(signSource)&signature=\(encodedSignature)") else {
            throw CloudASRError.invalidConfiguration("无法构造腾讯云 WebSocket 签名地址")
        }

        return StreamingASRHandshake(url: signedURL, headers: [:], startMessages: [])
    }

    func encodeAudioFrame(_ pcm16Data: Data, sequence: Int32, isLast: Bool) -> StreamingASRWireMessage {
        .binary(pcm16Data)
    }

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage? {
        .text("{\"type\":\"end\"}")
    }

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent] {
        guard let dict = parseJSONObject(from: message) else { return [] }
        if let code = dict["code"] as? Int, code != 0 {
            let msg = dict["message"] as? String ?? "Tencent ASR error \(code)"
            return [.error(track: track, message: msg)]
        }
        guard let result = dict["result"] as? [String: Any] else { return [] }
        let text = sanitizeASRText(result["voice_text_str"] as? String ?? "")
        guard !text.isEmpty else { return [] }

        let sliceType = result["slice_type"] as? Int ?? 1
        let start = extractMillisecondsAsSeconds(result["start_time"]) ?? max(0, elapsedSeconds - 1.5)
        let end = extractMillisecondsAsSeconds(result["end_time"]) ?? elapsedSeconds
        let speakerId = extractSpeakerClusterId(from: result, track: track)

        var events: [StreamingASREvent] = []
        if let speakerId, track == .system {
            events.append(.speakerClusterDetected(clusterId: speakerId, track: track))
        }
        if sliceType == 2 {
            events.append(.final(
                track: track,
                text: text,
                speakerClusterId: speakerId,
                startTime: min(start, end),
                endTime: max(start, end),
                confidence: nil
            ))
        } else {
            events.append(.partial(
                track: track,
                text: text,
                speakerClusterId: speakerId,
                timestamp: end
            ))
        }
        return events
    }
}

// MARK: - 5. Speechmatics Real-Time WebSocket Adapter (ASR + Diarization + Native Voiceprint ID)

struct SpeechmaticsASRAdapter: StreamingASRAdapter {
    let provider: StreamingASRProviderKind = .speechmatics

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake {
        guard !config.apiKey.isEmpty else {
            throw CloudASRError.invalidConfiguration("请填写 Speechmatics API Key")
        }

        let headers = ["Authorization": "Bearer \(config.apiKey)"]
        var transcriptionConfig: [String: Any] = [
            "language": Self.normalizedLanguage(config.language),
            "operating_point": config.model == "standard" ? "standard" : "enhanced",
            "enable_partials": true,
            "max_delay": max(0.7, Double(config.maxSentenceSilenceMs) / 1000.0 + 0.5)
        ]

        if config.enableDiarization && track == .system {
            transcriptionConfig["diarization"] = "speaker"
            let enrolled = config.enrolledSpeechmaticsSpeakers.filter {
                $0.provider == .speechmaticsNative && !$0.cloudProfileId.isEmpty
            }
            if !enrolled.isEmpty {
                let speakerEntries: [[String: Any]] = enrolled.compactMap { profile in
                    let identifiers = Self.decodeIdentifiers(from: profile.cloudProfileId)
                    guard !identifiers.isEmpty else { return nil }
                    return [
                        "label": profile.displayName,
                        "speaker_identifiers": identifiers
                    ]
                }
                if !speakerEntries.isEmpty {
                    transcriptionConfig["speaker_diarization_config"] = [
                        "speakers": speakerEntries
                    ]
                }
            }
        }

        if !config.hotwords.isEmpty {
            transcriptionConfig["additional_vocab"] = config.hotwords.map { ["content": $0] }
        }

        let startMessage: [String: Any] = [
            "message": "StartRecognition",
            "audio_format": [
                "type": "raw",
                "encoding": "pcm_s16le",
                "sample_rate": 16_000
            ],
            "transcription_config": transcriptionConfig
        ]

        return StreamingASRHandshake(
            url: config.webSocketURL,
            headers: headers,
            startMessages: [.text(try encodeJSONString(startMessage))]
        )
    }

    func encodeAudioFrame(_ pcm16Data: Data, sequence: Int32, isLast: Bool) -> StreamingASRWireMessage {
        .binary(pcm16Data)
    }

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage? {
        .text("{\"message\":\"EndOfStream\",\"last_seq_no\":0}")
    }

    func makeGetSpeakersMessage(final: Bool) -> StreamingASRWireMessage? {
        .text("{\"message\":\"GetSpeakers\",\"final\":\(final ? "true" : "false")}")
    }

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent] {
        guard let dict = parseJSONObject(from: message),
              let messageType = dict["message"] as? String else {
            return []
        }

        switch messageType {
        case "AddPartialTranscript":
            let metadata = dict["metadata"] as? [String: Any] ?? [:]
            let text = sanitizeASRText(metadata["transcript"] as? String ?? "")
            guard !text.isEmpty else { return [] }
            let speakerId = extractSpeechmaticsSpeaker(from: dict["results"] as? [[String: Any]], track: track)
            let end = (metadata["end_time"] as? Double) ?? elapsedSeconds
            return [.partial(track: track, text: text, speakerClusterId: speakerId, timestamp: end)]

        case "AddTranscript":
            let metadata = dict["metadata"] as? [String: Any] ?? [:]
            let text = sanitizeASRText(metadata["transcript"] as? String ?? "")
            guard !text.isEmpty else { return [] }
            let results = dict["results"] as? [[String: Any]]
            let speakerId = extractSpeechmaticsSpeaker(from: results, track: track)
            let start = (metadata["start_time"] as? Double) ?? max(0, elapsedSeconds - 1.5)
            let end = (metadata["end_time"] as? Double) ?? elapsedSeconds
            var events: [StreamingASREvent] = []
            if let speakerId, track == .system {
                events.append(.speakerClusterDetected(clusterId: speakerId, track: track))
            }
            events.append(.final(
                track: track,
                text: text,
                speakerClusterId: speakerId,
                startTime: min(start, end),
                endTime: max(start, end),
                confidence: nil
            ))
            return events

        case "SpeakersResult":
            let rawSpeakers = dict["speakers"] as? [[String: Any]] ?? []
            let exports: [SpeechmaticsSpeakerExport] = rawSpeakers.compactMap { item in
                guard let label = item["label"] as? String,
                      let ids = item["speaker_identifiers"] as? [String],
                      !ids.isEmpty else { return nil }
                return SpeechmaticsSpeakerExport(label: label, speakerIdentifiers: ids)
            }
            return exports.isEmpty ? [] : [.speechmaticsSpeakersExported(track: track, speakers: exports)]

        case "Error":
            let reason = dict["reason"] as? String ?? dict["type"] as? String ?? "Speechmatics error"
            return [.error(track: track, message: reason)]

        default:
            return []
        }
    }

    private static func normalizedLanguage(_ language: String) -> String {
        switch language.lowercased() {
        case "zh", "zh-cn", "cmn", "auto": "cmn"
        case "en", "en-us": "en"
        default: language.lowercased()
        }
    }

    private static func decodeIdentifiers(from stored: String) -> [String] {
        if let data = stored.data(using: .utf8),
           let array = try? JSONDecoder().decode([String].self, from: data) {
            return array
        }
        return stored.isEmpty ? [] : [stored]
    }

    private func extractSpeechmaticsSpeaker(from results: [[String: Any]]?, track: AudioTrackKind) -> String? {
        guard track == .system, let results else { return nil }
        for token in results {
            if let alternatives = token["alternatives"] as? [[String: Any]],
               let first = alternatives.first,
               let speaker = first["speaker"] as? String,
               !speaker.isEmpty,
               speaker.uppercased() != "UU" {
                return speaker
            }
        }
        return nil
    }
}

// MARK: - 6. Custom / Generic WebSocket ASR Adapter

struct CustomWebSocketASRAdapter: StreamingASRAdapter {
    let provider: StreamingASRProviderKind = .customWebSocket

    func makeHandshake(
        config: StreamingASRConfig,
        track: AudioTrackKind,
        sessionId: String
    ) throws -> StreamingASRHandshake {
        var headers: [String: String] = [:]
        if !config.apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(config.apiKey)"
        }
        let start: [String: Any] = [
            "type": "start",
            "session_id": sessionId,
            "model": config.model,
            "language": config.language,
            "sample_rate": 16_000,
            "encoding": "pcm_s16le",
            "diarization": config.enableDiarization && track == .system,
            "max_sentence_silence_ms": config.maxSentenceSilenceMs
        ]
        return StreamingASRHandshake(
            url: config.webSocketURL,
            headers: headers,
            startMessages: [.text(try encodeJSONString(start))]
        )
    }

    func encodeAudioFrame(_ pcm16Data: Data, sequence: Int32, isLast: Bool) -> StreamingASRWireMessage {
        .binary(pcm16Data)
    }

    func makeStopMessage(sessionId: String) -> StreamingASRWireMessage? {
        .text("{\"type\":\"stop\",\"session_id\":\"\(sessionId)\"}")
    }

    func decodeMessage(
        _ message: StreamingASRWireMessage,
        track: AudioTrackKind,
        elapsedSeconds: TimeInterval
    ) -> [StreamingASREvent] {
        guard let dict = parseJSONObject(from: message) else { return [] }
        if let err = dict["error"] as? String, !err.isEmpty {
            return [.error(track: track, message: err)]
        }
        let text = sanitizeASRText(
            (dict["text"] as? String)
                ?? (dict["transcript"] as? String)
                ?? (dict["delta"] as? String)
                ?? ""
        )
        guard !text.isEmpty else { return [] }
        let isFinal = (dict["is_final"] as? Bool)
            ?? (dict["final"] as? Bool)
            ?? ((dict["type"] as? String)?.lowercased().contains("final") == true)
        let speakerId = extractSpeakerClusterId(from: dict, track: track)
        let start = extractSeconds(dict["start_time"]) ?? max(0, elapsedSeconds - 1.5)
        let end = extractSeconds(dict["end_time"]) ?? elapsedSeconds

        var events: [StreamingASREvent] = []
        if let speakerId, track == .system {
            events.append(.speakerClusterDetected(clusterId: speakerId, track: track))
        }
        if isFinal {
            events.append(.final(
                track: track,
                text: text,
                speakerClusterId: speakerId,
                startTime: min(start, end),
                endTime: max(start, end),
                confidence: (dict["confidence"] as? NSNumber)?.floatValue
            ))
        } else {
            events.append(.partial(track: track, text: text, speakerClusterId: speakerId, timestamp: end))
        }
        return events
    }
}

// MARK: - Shared Pure-Swift Parsing & Utility Helpers

private func compactUUID() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}

private func encodeJSONString(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object)
    guard let text = String(data: data, encoding: .utf8) else {
        throw CloudASRError.invalidConfiguration("JSON 序列化失败")
    }
    return text
}

private func parseJSONObject(from message: StreamingASRWireMessage) -> [String: Any]? {
    let data: Data
    switch message {
    case .text(let string): data = Data(string.utf8)
    case .binary(let raw): data = raw
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func extractSpeakerClusterId(from dict: [String: Any], track: AudioTrackKind) -> String? {
    guard track == .system else { return nil }
    for key in ["speaker_id", "speakerId", "speaker", "spk_id", "role_id"] {
        if let string = dict[key] as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed.hasPrefix("S") ? trimmed : "S\(trimmed)" }
        } else if let number = dict[key] as? NSNumber {
            let value = number.intValue
            if value >= 0 { return "S\(value + 1)" }
        }
    }
    return nil
}

private func extractMillisecondsAsSeconds(_ value: Any?) -> TimeInterval? {
    guard let number = value as? NSNumber else { return nil }
    let raw = number.doubleValue
    guard raw.isFinite, raw >= 0 else { return nil }
    return raw / 1_000.0
}

private func extractSeconds(_ value: Any?) -> TimeInterval? {
    guard let number = value as? NSNumber else { return nil }
    let raw = number.doubleValue
    guard raw.isFinite, raw >= 0 else { return nil }
    return raw >= 1_000 ? raw / 1_000.0 : raw
}

private func sanitizeASRText(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
}

private extension Data {
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        guard count >= offset + 4 else { return 0 }
        return (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }
}

private extension CharacterSet {
    static let tencentQueryAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}
