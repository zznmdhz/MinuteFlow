import Foundation

/// Logical audio source track captured by MinuteFlow.
enum AudioTrackKind: String, Codable, CaseIterable, Sendable, Hashable {
    case microphone
    case system

    var title: String {
        switch self {
        case .microphone: "麦克风"
        case .system: "系统声音"
        }
    }

    var defaultSpeakerLabel: String {
        switch self {
        case .microphone: "我"
        case .system: "参会方"
        }
    }
}

/// Supported cloud streaming ASR providers (100% cloud, zero local ML weights).
enum StreamingASRProviderKind: String, Codable, CaseIterable, Sendable, Hashable {
    case alibabaTingwu
    case alibabaDashScope
    case volcengineDoubao
    case tencentRTASR
    case speechmatics
    case customWebSocket
    case legacyHTTP

    var displayName: String {
        switch self {
        case .alibabaTingwu: "阿里云通义听悟（实时 WS · 含多人分离）"
        case .alibabaDashScope: "阿里云百炼 DashScope（Qwen3/FunASR/Paraformer WS）"
        case .volcengineDoubao: "火山引擎豆包 Seed-ASR 2.0（流式 WS）"
        case .tencentRTASR: "腾讯云实时语音识别（WS · 含多人分离）"
        case .speechmatics: "Speechmatics Real-Time（WS · 含声纹识别）"
        case .customWebSocket: "自定义 WebSocket ASR"
        case .legacyHTTP: "兼容 HTTP 分段转写（旧版 MiMo / OpenAI）"
        }
    }

    var defaultWebSocketURLString: String {
        switch self {
        case .alibabaTingwu: "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
        case .alibabaDashScope: "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
        case .volcengineDoubao: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel"
        case .tencentRTASR: "wss://asr.cloud.tencent.com/asr/v2"
        case .speechmatics: "wss://eu2.rt.speechmatics.com/v2"
        case .customWebSocket: "wss://api.example.com/v1/realtime"
        case .legacyHTTP: "https://token-plan-cn.xiaomimimo.com/v1/chat/completions"
        }
    }

    var defaultModel: String {
        switch self {
        case .alibabaTingwu: "tingwu-realtime"
        case .alibabaDashScope: "qwen3-asr-flash-realtime"
        case .volcengineDoubao: "bigmodel"
        case .tencentRTASR: "16k_zh_en"
        case .speechmatics: "enhanced"
        case .customWebSocket: "realtime-asr"
        case .legacyHTTP: "mimo-v2.5-asr"
        }
    }

    var supportsRealtimeDiarization: Bool {
        switch self {
        case .alibabaTingwu, .volcengineDoubao, .tencentRTASR, .speechmatics: true
        case .alibabaDashScope, .customWebSocket, .legacyHTTP: false
        }
    }

    var supportsNativeSpeakerIdentification: Bool {
        self == .speechmatics
    }
}

/// Supported cloud voiceprint recognition providers (zero local embeddings).
enum CloudVoiceprintProviderKind: String, Codable, CaseIterable, Sendable, Hashable {
    case disabled
    case tencentVoicePrint
    case alibabaVoicePrint
    case speechmaticsNative
    case customREST

    var displayName: String {
        switch self {
        case .disabled: "关闭云端声纹识别"
        case .tencentVoicePrint: "腾讯云声纹识别（前 1000 人免费）"
        case .alibabaVoicePrint: "阿里云智能语音声纹 API"
        case .speechmaticsNative: "Speechmatics 原生声纹（同 WS 零额外调用）"
        case .customREST: "自定义 REST 声纹服务"
        }
    }

    var defaultEndpointString: String {
        switch self {
        case .disabled: ""
        case .tencentVoicePrint: "https://asr.tencentcloudapi.com"
        case .alibabaVoicePrint: "https://nls-meta.cn-shanghai.aliyuncs.com"
        case .speechmaticsNative: ""
        case .customREST: "https://voiceprint.example.com/v1"
        }
    }
}

/// A colleague's voiceprint record persisted in local SQLite (only opaque cloud ID + metadata).
struct EnrolledVoiceprint: Codable, Identifiable, Equatable, Sendable, Hashable {
    let id: UUID
    var provider: CloudVoiceprintProviderKind
    var cloudProfileId: String
    var displayName: String
    var role: String
    var notes: String
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        provider: CloudVoiceprintProviderKind,
        cloudProfileId: String,
        displayName: String,
        role: String = "",
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.provider = provider
        self.cloudProfileId = cloudProfileId
        self.displayName = displayName
        self.role = role
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var formattedTitle: String {
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedRole.isEmpty ? displayName : "\(displayName)（\(trimmedRole)）"
    }
}

/// Resolved match between a meeting-local speaker cluster (e.g. "S2") and an enrolled colleague.
struct VoiceprintMatchResult: Equatable, Sendable {
    let clusterId: String
    let voiceprint: EnrolledVoiceprint?
    let score: Double
    let secondBestScore: Double?
    let isConfirmed: Bool
    let matchedAt: Date

    init(
        clusterId: String,
        voiceprint: EnrolledVoiceprint?,
        score: Double,
        secondBestScore: Double? = nil,
        isConfirmed: Bool = false,
        matchedAt: Date = Date()
    ) {
        self.clusterId = clusterId
        self.voiceprint = voiceprint
        self.score = score
        self.secondBestScore = secondBestScore
        self.isConfirmed = isConfirmed
        self.matchedAt = matchedAt
    }
}

/// Returned by Speechmatics `GetSpeakers` for zero-extra-HTTP enrollment.
struct SpeechmaticsSpeakerExport: Codable, Equatable, Sendable {
    let label: String
    let speakerIdentifiers: [String]
}

/// Runtime configuration passed to `CloudStreamingTranscriptionEngine`.
struct StreamingASRConfig: Sendable, Equatable {
    var provider: StreamingASRProviderKind
    var webSocketURL: URL
    var model: String
    var appKey: String
    var apiKey: String
    var accessSecret: String
    var language: String
    var maxSentenceSilenceMs: Int
    var enableDiarization: Bool
    /// 0 = unlimited / auto-detect speaker count where supported.
    var speakerCount: Int
    var hotwords: [String]
    var enrolledSpeechmaticsSpeakers: [EnrolledVoiceprint]
    var micGateEnabled: Bool
    var micGateThresholdRMS: Float
    var micPreRollMs: Int
    var micTailHoldMs: Int
    var resourceId: String

    init(
        provider: StreamingASRProviderKind,
        webSocketURL: URL? = nil,
        model: String? = nil,
        appKey: String = "",
        apiKey: String = "",
        accessSecret: String = "",
        language: String = "zh",
        maxSentenceSilenceMs: Int = 450,
        enableDiarization: Bool = true,
        speakerCount: Int = 0,
        hotwords: [String] = [],
        enrolledSpeechmaticsSpeakers: [EnrolledVoiceprint] = [],
        micGateEnabled: Bool = true,
        micGateThresholdRMS: Float = 0.012,
        micPreRollMs: Int = 300,
        micTailHoldMs: Int = 800,
        resourceId: String = "volc.bigasr.sauc.duration"
    ) {
        self.provider = provider
        self.webSocketURL = webSocketURL
            ?? URL(string: provider.defaultWebSocketURLString)
            ?? URL(string: "wss://dashscope.aliyuncs.com/api-ws/v1/inference")!
        self.model = (model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? model!.trimmingCharacters(in: .whitespacesAndNewlines)
            : provider.defaultModel
        self.appKey = appKey
        self.apiKey = apiKey
        self.accessSecret = accessSecret
        self.language = language
        self.maxSentenceSilenceMs = min(max(maxSentenceSilenceMs, 200), 2_000)
        self.enableDiarization = enableDiarization
        self.speakerCount = max(0, speakerCount)
        self.hotwords = hotwords
        self.enrolledSpeechmaticsSpeakers = enrolledSpeechmaticsSpeakers
        self.micGateEnabled = micGateEnabled
        self.micGateThresholdRMS = min(max(micGateThresholdRMS, 0.002), 0.2)
        self.micPreRollMs = min(max(micPreRollMs, 100), 1_000)
        self.micTailHoldMs = min(max(micTailHoldMs, 300), 3_000)
        self.resourceId = resourceId
    }
}

/// Runtime configuration passed to `CloudVoiceprintEngine`.
struct CloudVoiceprintConfig: Sendable, Equatable {
    var provider: CloudVoiceprintProviderKind
    var endpoint: URL?
    var groupId: String
    var region: String
    var secretId: String
    var secretKey: String
    /// Minimum match score on a 0...100 scale (default 75).
    var threshold: Double
    /// Minimum margin over the 2nd-best candidate on a 0...100 scale (default 8).
    var margin: Double
    /// Clean audio duration required before the initial lazy verification call.
    var minAudioSeconds: TimeInterval
    /// Cumulative clean audio duration before the single confirmation re-check.
    var confirmAudioSeconds: TimeInterval

    init(
        provider: CloudVoiceprintProviderKind = .disabled,
        endpoint: URL? = nil,
        groupId: String = "minuteflow-default",
        region: String = "ap-shanghai",
        secretId: String = "",
        secretKey: String = "",
        threshold: Double = 75,
        margin: Double = 8,
        minAudioSeconds: TimeInterval = 2.8,
        confirmAudioSeconds: TimeInterval = 8.0
    ) {
        self.provider = provider
        self.endpoint = endpoint ?? URL(string: provider.defaultEndpointString)
        self.groupId = groupId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "minuteflow-default"
            : groupId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.region = region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "ap-shanghai"
            : region.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secretId = secretId
        self.secretKey = secretKey
        self.threshold = min(max(threshold, 30), 99)
        self.margin = min(max(margin, 0), 40)
        self.minAudioSeconds = min(max(minAudioSeconds, 1.5), 10)
        self.confirmAudioSeconds = max(self.minAudioSeconds + 2.0, min(confirmAudioSeconds, 20))
    }

    var isConfigured: Bool {
        switch provider {
        case .disabled:
            return false
        case .speechmaticsNative:
            return true
        case .tencentVoicePrint, .alibabaVoicePrint:
            return !secretId.isEmpty && !secretKey.isEmpty && endpoint != nil
        case .customREST:
            return endpoint != nil
        }
    }
}

/// Provider-agnostic events emitted by `CloudStreamingTranscriptionEngine`.
enum StreamingASREvent: Sendable, Equatable {
    case partial(track: AudioTrackKind, text: String, speakerClusterId: String?, timestamp: TimeInterval)
    case final(track: AudioTrackKind, text: String, speakerClusterId: String?, startTime: TimeInterval, endTime: TimeInterval, confidence: Float?)
    case speakerClusterDetected(clusterId: String, track: AudioTrackKind)
    case connected(track: AudioTrackKind)
    case disconnected(track: AudioTrackKind, reason: String)
    case error(track: AudioTrackKind, message: String)
    case speechmaticsSpeakersExported(track: AudioTrackKind, speakers: [SpeechmaticsSpeakerExport])
}

/// Errors thrown by the cloud streaming ASR and voiceprint engines.
enum CloudASRError: LocalizedError, Sendable {
    case invalidConfiguration(String)
    case unsupportedProvider(String)
    case networkFailure(String)
    case serverError(code: Int, message: String)
    case insufficientAudio(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail): "云端语音配置不完整：\(detail)"
        case .unsupportedProvider(let detail): "当前服务商模式不支持该操作：\(detail)"
        case .networkFailure(let detail): "云端连接异常：\(detail)"
        case .serverError(let code, let message): "云端接口返回错误（\(code)）：\(message)"
        case .insufficientAudio(let detail): "有效人声片段不足：\(detail)"
        case .invalidResponse(let detail): "无法解析云端返回数据：\(detail)"
        }
    }
}
