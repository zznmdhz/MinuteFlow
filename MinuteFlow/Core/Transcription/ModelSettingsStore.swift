import Combine
import Foundation

enum ASRTransport: String, Sendable {
    case miMoChatAudio
    case openAIAudioTranscription

    var title: String {
        switch self {
        case .miMoChatAudio: "MiMo Audio Chat"
        case .openAIAudioTranscription: "OpenAI Audio Transcription"
        }
    }
}

enum ASRTransportMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case webSocket
    case legacyHTTP

    var id: String { rawValue }

    var title: String {
        switch self {
        case .webSocket: "云端实时 WebSocket（推荐 · 低延迟）"
        case .legacyHTTP: "兼容 HTTP 切片（MiMo / OpenAI）"
        }
    }
}

enum ASRProviderOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case alibabaTingwu
    case alibabaDashScope
    case volcengineDoubao
    case tencentRTASR
    case speechmatics
    case customWebSocket
    case legacyOpenAIHTTP

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alibabaTingwu: "阿里通义听悟（WS · 无限分人）"
        case .alibabaDashScope: "阿里百炼 DashScope（Qwen3/Paraformer WS）"
        case .volcengineDoubao: "火山豆包 Seed-ASR（WS）"
        case .tencentRTASR: "腾讯云实时语音识别（WS）"
        case .speechmatics: "Speechmatics Real-Time（WS · 原生声纹）"
        case .customWebSocket: "自定义 WebSocket ASR"
        case .legacyOpenAIHTTP: "传统 HTTP（MiMo / OpenAI 兼容）"
        }
    }

    var defaultWebSocketURL: String {
        switch self {
        case .alibabaTingwu: "wss://tingwu-realtime-cn-beijing.aliyuncs.com/api/ws/v1"
        case .alibabaDashScope: "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
        case .volcengineDoubao: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel"
        case .tencentRTASR: "wss://asr.cloud.tencent.com/asr/v2/"
        case .speechmatics: "wss://eu2.rt.speechmatics.com/v2"
        case .customWebSocket: ""
        case .legacyOpenAIHTTP: ""
        }
    }
}

enum VoiceprintProviderOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case disabled
    case tencentVoicePrint
    case alibabaVoicePrint
    case speechmaticsNative
    case customREST

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled: "关闭（仅本场匿名分人）"
        case .tencentVoicePrint: "腾讯云声纹识别（VoicePrint API）"
        case .alibabaVoicePrint: "阿里云声纹识别（NLS Voiceprint）"
        case .speechmaticsNative: "Speechmatics 原生声纹（同 WS）"
        case .customREST: "自定义 REST 声纹服务"
        }
    }

    var defaultEndpoint: String {
        switch self {
        case .disabled, .speechmaticsNative: ""
        case .tencentVoicePrint: "https://asr.tencentcloudapi.com"
        case .alibabaVoicePrint: "https://nls-meta.cn-shanghai.aliyuncs.com"
        case .customREST: ""
        }
    }
}

enum V2CredentialSlot: String, CaseIterable, Sendable {
    case asrWebSocketAPIKey = "models.asr.wsApiKey"
    case asrAccessSecret = "models.asr.wsSecret"
    case voiceprintSecretId = "models.voiceprint.secretId"
    case voiceprintSecretKey = "models.voiceprint.secretKey"
    case copilotAPIKey = "models.copilot.apiKey"
}

enum CredentialPersistenceState: Equatable, Sendable {
    case missing
    case unsaved
    case fallbackAvailable(String)
    case savedToKeychain
    case savedToProtectedFile
    case failure(String)

    var message: String {
        switch self {
        case .missing: "尚未填写 Token"
        case .unsaved: "Token 已修改，点击“保存”后才会生效"
        case .fallbackAvailable(let message): "钥匙串保存失败：\(message)；尚未写入本机文件"
        case .savedToKeychain: "已安全保存到 macOS 钥匙串"
        case .savedToProtectedFile: "已加密保存在本机，仅当前用户可读；不使用钥匙串"
        case .failure(let message): message
        }
    }
}

@MainActor
final class ModelSettingsStore: ObservableObject {
    // MARK: - Unified Base Connection (Preserves existing MiMo Token Plan & credentials)
    @Published var connectionName: String { didSet { save(connectionName, key: Keys.connectionName) } }
    @Published var baseURL: String {
        didSet {
            save(baseURL, key: Keys.baseURL)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var apiKey: String {
        didSet {
            if apiKey != persistedAPIKey {
                credentialPersistenceState = apiKey.isEmpty && persistedAPIKey.isEmpty ? .missing : .unsaved
            }
        }
    }
    @Published private(set) var credentialPersistenceState: CredentialPersistenceState
    @Published private(set) var runtimeConfigurationRevision = 0

    // MARK: - Legacy & Shared ASR Fields (Preserved for compatibility)
    @Published var asrEnabled: Bool {
        didSet {
            save(asrEnabled, key: Keys.asrEnabled)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var asrModel: String {
        didSet {
            save(asrModel, key: Keys.asrModel)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var transcriptionLanguage: String {
        didSet {
            save(transcriptionLanguage, key: Keys.language)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var maximumChunkDuration: Double {
        didSet {
            save(maximumChunkDuration, key: Keys.maximumChunkDuration)
            runtimeConfigurationRevision &+= 1
        }
    }

    // MARK: - v2 Cloud WebSocket Streaming ASR Config
    @Published var asrTransportMode: ASRTransportMode {
        didSet {
            save(asrTransportMode.rawValue, key: Keys.asrTransportMode)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var asrProvider: ASRProviderOption {
        didSet {
            save(asrProvider.rawValue, key: Keys.asrProvider)
            if asrProvider == .legacyOpenAIHTTP {
                if asrTransportMode != .legacyHTTP { asrTransportMode = .legacyHTTP }
            } else if asrWebSocketURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                asrWebSocketURL = asrProvider.defaultWebSocketURL
            }
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var asrWebSocketURL: String {
        didSet {
            save(asrWebSocketURL, key: Keys.asrWebSocketURL)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var asrAppKey: String {
        didSet {
            save(asrAppKey, key: Keys.asrAppKey)
            runtimeConfigurationRevision &+= 1
        }
    }
    /// Draft input field for WS ASR API Key / AppId / AccessKeyId (persisted via CredentialStore `models.asr.wsApiKey`).
    @Published var asrApiKey: String {
        didSet { updateSlotState(.asrWebSocketAPIKey, draft: asrApiKey) }
    }
    /// Draft input field for WS ASR Access Secret (persisted via CredentialStore `models.asr.wsSecret`).
    @Published var asrAccessSecret: String {
        didSet { updateSlotState(.asrAccessSecret, draft: asrAccessSecret) }
    }
    @Published var asrMaxSentenceSilenceMs: Int {
        didSet {
            let clamped = min(max(asrMaxSentenceSilenceMs, 200), 2_000)
            if clamped != asrMaxSentenceSilenceMs {
                asrMaxSentenceSilenceMs = clamped
                return
            }
            save(clamped, key: Keys.asrMaxSentenceSilenceMs)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var asrMicGateEnabled: Bool {
        didSet {
            save(asrMicGateEnabled, key: Keys.asrMicGateEnabled)
            runtimeConfigurationRevision &+= 1
        }
    }
    var asrLanguage: String {
        get { transcriptionLanguage }
        set { transcriptionLanguage = newValue }
    }

    // MARK: - v2 Cloud Voiceprint Config
    @Published var voiceprintEnabled: Bool {
        didSet {
            save(voiceprintEnabled, key: Keys.voiceprintEnabled)
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var voiceprintProvider: VoiceprintProviderOption {
        didSet {
            save(voiceprintProvider.rawValue, key: Keys.voiceprintProvider)
            if voiceprintEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                voiceprintEndpoint = voiceprintProvider.defaultEndpoint
            }
            runtimeConfigurationRevision &+= 1
        }
    }
    @Published var voiceprintEndpoint: String {
        didSet { save(voiceprintEndpoint, key: Keys.voiceprintEndpoint) }
    }
    @Published var voiceprintGroupId: String {
        didSet { save(voiceprintGroupId, key: Keys.voiceprintGroupId) }
    }
    @Published var voiceprintRegion: String {
        didSet { save(voiceprintRegion, key: Keys.voiceprintRegion) }
    }
    /// Draft input field persisted via CredentialStore `models.voiceprint.secretId`.
    @Published var voiceprintSecretId: String {
        didSet { updateSlotState(.voiceprintSecretId, draft: voiceprintSecretId) }
    }
    /// Draft input field persisted via CredentialStore `models.voiceprint.secretKey`.
    @Published var voiceprintSecretKey: String {
        didSet { updateSlotState(.voiceprintSecretKey, draft: voiceprintSecretKey) }
    }
    @Published var voiceprintThreshold: Int {
        didSet {
            let clamped = min(max(voiceprintThreshold, 50), 95)
            if clamped != voiceprintThreshold {
                voiceprintThreshold = clamped
                return
            }
            save(clamped, key: Keys.voiceprintThreshold)
        }
    }

    // MARK: - Unified LLM Summary + Real-Time Copilot Config
    @Published var summaryEnabled: Bool { didSet { save(summaryEnabled, key: Keys.summaryEnabled) } }
    @Published var summaryModel: String { didSet { save(summaryModel, key: Keys.summaryModel) } }
    @Published var automaticSummary: Bool { didSet { save(automaticSummary, key: Keys.automaticSummary) } }
    @Published var automaticMeetingTitle: Bool { didSet { save(automaticMeetingTitle, key: Keys.automaticMeetingTitle) } }
    @Published var summaryPrompt: String { didSet { save(summaryPrompt, key: Keys.summaryPrompt) } }

    @Published var copilotEnabled: Bool { didSet { save(copilotEnabled, key: Keys.copilotEnabled) } }
    @Published var copilotUseDedicatedModel: Bool { didSet { save(copilotUseDedicatedModel, key: Keys.copilotUseDedicatedModel) } }
    @Published var copilotBaseURL: String { didSet { save(copilotBaseURL, key: Keys.copilotBaseURL) } }
    @Published var copilotModel: String { didSet { save(copilotModel, key: Keys.copilotModel) } }
    /// Draft input field persisted via CredentialStore `models.copilot.apiKey`.
    @Published var copilotApiKey: String {
        didSet { updateSlotState(.copilotAPIKey, draft: copilotApiKey) }
    }
    @Published var copilotAutoFreezeOnMic: Bool { didSet { save(copilotAutoFreezeOnMic, key: Keys.copilotAutoFreezeOnMic) } }
    @Published var copilotStealthMode: Bool { didSet { save(copilotStealthMode, key: Keys.copilotStealthMode) } }
    @Published var copilotBriefPaths: [String] { didSet { save(copilotBriefPaths, key: Keys.copilotBriefPaths) } }

    @Published private(set) var v2CredentialStates: [V2CredentialSlot: CredentialPersistenceState] = [:]

    init(
        defaults: UserDefaults = .standard,
        credentialStore: CredentialStoreAdapter = .live
    ) {
        self.defaults = defaults
        self.credentialStore = credentialStore
        Self.migrateSandboxedDefaultsIfNeeded(into: defaults)

        let migratedBaseURL = defaults.string(forKey: LegacyKeys.sttBaseURL)
        connectionName = defaults.string(forKey: Keys.connectionName) ?? "MiMo Token Plan"
        let resolvedConnectionURL = defaults.string(forKey: Keys.baseURL)
            ?? (migratedBaseURL?.isEmpty == false ? migratedBaseURL! : "https://token-plan-cn.xiaomimimo.com/v1")
        baseURL = resolvedConnectionURL

        var currentCredential = StoredCredentialResult(value: "", backend: nil)
        var legacyCredential = StoredCredentialResult(value: "", backend: nil)
        var credentialReadError: Error?
        do {
            currentCredential = try credentialStore.read(Keys.apiKey)
            if currentCredential.value.isEmpty {
                legacyCredential = try credentialStore.read(LegacyKeys.sttAPIKey)
            }
        } catch {
            credentialReadError = error
        }

        let resolvedCredential = currentCredential.value.isEmpty ? legacyCredential : currentCredential
        let resolvedKey = resolvedCredential.value
        // Never repopulate the editable field with the saved secret. Runtime calls
        // use persistedAPIKey; the field is only for replacing it explicitly.
        apiKey = ""
        persistedAPIKey = resolvedKey
        credentialPersistenceState = credentialReadError.map { .failure($0.localizedDescription) }
            ?? Self.persistenceState(for: resolvedCredential)

        asrEnabled = defaults.object(forKey: Keys.asrEnabled) as? Bool ?? true
        asrModel = defaults.string(forKey: Keys.asrModel)
            ?? defaults.string(forKey: LegacyKeys.sttModel)
            ?? "mimo-v2.5-asr"
        transcriptionLanguage = defaults.string(forKey: Keys.language)
            ?? defaults.string(forKey: LegacyKeys.language)
            ?? "auto"
        let savedMaximum = defaults.object(forKey: Keys.maximumChunkDuration) as? Double
        let resolvedMaximum: Double
        if let savedMaximum, savedMaximum >= 10 {
            resolvedMaximum = min(savedMaximum, 30)
        } else {
            resolvedMaximum = 15
        }
        maximumChunkDuration = resolvedMaximum
        if savedMaximum != resolvedMaximum {
            defaults.set(resolvedMaximum, forKey: Keys.maximumChunkDuration)
        }

        // v2 Streaming ASR defaults: preserve seamless legacy MiMo fallback until user switches to WS.
        let savedWSURL = defaults.string(forKey: Keys.asrWebSocketURL) ?? ""
        let savedProvider = defaults.string(forKey: Keys.asrProvider).flatMap(ASRProviderOption.init(rawValue:))
        let savedTransport = defaults.string(forKey: Keys.asrTransportMode).flatMap(ASRTransportMode.init(rawValue:))
        asrProvider = savedProvider ?? (savedWSURL.isEmpty ? .alibabaTingwu : .customWebSocket)
        asrTransportMode = savedTransport ?? (savedWSURL.isEmpty ? .legacyHTTP : .webSocket)
        asrWebSocketURL = savedWSURL
        asrAppKey = defaults.string(forKey: Keys.asrAppKey) ?? ""
        asrApiKey = ""
        asrAccessSecret = ""
        let savedSilenceMs = defaults.object(forKey: Keys.asrMaxSentenceSilenceMs) as? Int ?? 450
        asrMaxSentenceSilenceMs = min(max(savedSilenceMs, 200), 2_000)
        asrMicGateEnabled = defaults.object(forKey: Keys.asrMicGateEnabled) as? Bool ?? true

        // v2 Cloud Voiceprint defaults
        voiceprintEnabled = defaults.object(forKey: Keys.voiceprintEnabled) as? Bool ?? false
        voiceprintProvider = defaults.string(forKey: Keys.voiceprintProvider)
            .flatMap(VoiceprintProviderOption.init(rawValue:)) ?? .disabled
        voiceprintEndpoint = defaults.string(forKey: Keys.voiceprintEndpoint) ?? ""
        voiceprintGroupId = defaults.string(forKey: Keys.voiceprintGroupId) ?? "minuteflow-colleagues"
        voiceprintRegion = defaults.string(forKey: Keys.voiceprintRegion) ?? "ap-beijing"
        voiceprintSecretId = ""
        voiceprintSecretKey = ""
        let savedThreshold = defaults.object(forKey: Keys.voiceprintThreshold) as? Int ?? 75
        voiceprintThreshold = min(max(savedThreshold, 50), 95)

        // Summary + Copilot defaults
        summaryEnabled = defaults.object(forKey: Keys.summaryEnabled) as? Bool ?? false
        let savedSummaryModel = defaults.string(forKey: Keys.summaryModel)
            ?? defaults.string(forKey: LegacyKeys.summaryModel)
            ?? ""
        let migratedSummaryModel = Self.currentSummaryModel(savedSummaryModel, baseURL: resolvedConnectionURL)
        summaryModel = migratedSummaryModel
        if migratedSummaryModel != savedSummaryModel {
            defaults.set(migratedSummaryModel, forKey: Keys.summaryModel)
        }
        automaticSummary = defaults.object(forKey: Keys.automaticSummary) as? Bool ?? true
        automaticMeetingTitle = defaults.object(forKey: Keys.automaticMeetingTitle) as? Bool ?? true
        summaryPrompt = defaults.string(forKey: Keys.summaryPrompt)
            ?? defaults.string(forKey: LegacyKeys.summaryPrompt)
            ?? Self.defaultSummaryPrompt

        copilotEnabled = defaults.object(forKey: Keys.copilotEnabled) as? Bool ?? true
        copilotUseDedicatedModel = defaults.object(forKey: Keys.copilotUseDedicatedModel) as? Bool ?? false
        copilotBaseURL = defaults.string(forKey: Keys.copilotBaseURL) ?? ""
        copilotModel = defaults.string(forKey: Keys.copilotModel) ?? ""
        copilotApiKey = ""
        copilotAutoFreezeOnMic = defaults.object(forKey: Keys.copilotAutoFreezeOnMic) as? Bool ?? true
        copilotStealthMode = defaults.object(forKey: Keys.copilotStealthMode) as? Bool ?? true
        copilotBriefPaths = defaults.stringArray(forKey: Keys.copilotBriefPaths) ?? []

        // Load v2 credentials from encrypted CredentialStore (never populated back into text fields).
        for slot in V2CredentialSlot.allCases {
            do {
                let stored = try credentialStore.read(slot.rawValue)
                persistedV2Secrets[slot] = stored.value
                v2CredentialStates[slot] = Self.persistenceState(for: stored)
            } catch {
                persistedV2Secrets[slot] = ""
                v2CredentialStates[slot] = .failure(error.localizedDescription)
            }
        }

        if credentialReadError == nil, currentCredential.value.isEmpty, !legacyCredential.value.isEmpty {
            do {
                let backend = try credentialStore.write(legacyCredential.value, Keys.apiKey, false)
                credentialPersistenceState = Self.persistenceState(for: backend)
            } catch {
                credentialPersistenceState = .failure(error.localizedDescription)
            }
        }
    }

    // MARK: - Primary Connection Credential Actions (Preserved)

    func retrySavingCredential() {
        guard !apiKey.isEmpty else { return }
        persistCredential(allowProtectedFileFallback: false)
    }

    func saveCredentialUsingProtectedFile() {
        guard !apiKey.isEmpty else { return }
        persistCredential(allowProtectedFileFallback: true)
    }

    func clearSavedCredential() {
        do {
            _ = try credentialStore.write("", Keys.apiKey, false)
            _ = try credentialStore.write("", LegacyKeys.sttAPIKey, false)
            persistedAPIKey = ""
            apiKey = ""
            credentialPersistenceState = .missing
            runtimeConfigurationRevision &+= 1
        } catch {
            credentialPersistenceState = .failure(error.localizedDescription)
        }
    }

    // MARK: - v2 Credential Persistence (Zero Plaintext on Disk)

    func saveV2Credential(_ slot: V2CredentialSlot, allowProtectedFileFallback: Bool = true) {
        let value = draftValue(for: slot)
        guard !value.isEmpty else { return }
        do {
            let backend = try credentialStore.write(value, slot.rawValue, allowProtectedFileFallback)
            let readBack = try credentialStore.read(slot.rawValue).value
            guard readBack == value else {
                v2CredentialStates[slot] = .failure("凭据回读校验失败，请重试保存。")
                return
            }
            persistedV2Secrets[slot] = readBack
            clearDraft(for: slot)
            v2CredentialStates[slot] = Self.persistenceState(for: backend)
            runtimeConfigurationRevision &+= 1
        } catch {
            v2CredentialStates[slot] = .failure("凭据加密保存失败：\(error.localizedDescription)")
        }
    }

    func saveAllPendingV2Credentials() {
        for slot in V2CredentialSlot.allCases where !draftValue(for: slot).isEmpty {
            saveV2Credential(slot, allowProtectedFileFallback: true)
        }
    }

    func clearV2Credential(_ slot: V2CredentialSlot) {
        do {
            _ = try credentialStore.write("", slot.rawValue, true)
            persistedV2Secrets[slot] = ""
            clearDraft(for: slot)
            v2CredentialStates[slot] = .missing
            runtimeConfigurationRevision &+= 1
        } catch {
            v2CredentialStates[slot] = .failure(error.localizedDescription)
        }
    }

    func activeSecret(for slot: V2CredentialSlot) -> String {
        persistedV2Secrets[slot] ?? ""
    }

    // MARK: - Computed Configuration & Readiness

    var activeAPIKey: String { persistedAPIKey }
    var activeASRWebSocketAPIKey: String { activeSecret(for: .asrWebSocketAPIKey) }
    var activeASRAccessSecret: String { activeSecret(for: .asrAccessSecret) }
    var activeVoiceprintSecretId: String { activeSecret(for: .voiceprintSecretId) }
    var activeVoiceprintSecretKey: String { activeSecret(for: .voiceprintSecretKey) }
    var activeCopilotDedicatedAPIKey: String { activeSecret(for: .copilotAPIKey) }

    var connectionIsConfigured: Bool {
        resolvedBaseURL != nil && !persistedAPIKey.isEmpty
    }

    var resolvedASRWebSocketURL: URL? {
        let raw = asrWebSocketURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = raw.isEmpty ? asrProvider.defaultWebSocketURL : raw
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "wss" || scheme == "ws",
              url.host != nil else { return nil }
        return url
    }

    var streamingASRIsConfigured: Bool {
        guard asrEnabled, asrTransportMode == .webSocket, asrProvider != .legacyOpenAIHTTP else {
            return false
        }
        guard resolvedASRWebSocketURL != nil else { return false }
        let hasWSKey = !activeASRWebSocketAPIKey.isEmpty || !persistedAPIKey.isEmpty
        return hasWSKey
    }

    var asrIsConfigured: Bool {
        if asrTransportMode == .webSocket && asrProvider != .legacyOpenAIHTTP {
            return streamingASRIsConfigured
        }
        return asrEnabled && connectionIsConfigured && !asrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var voiceprintIsConfigured: Bool {
        guard voiceprintEnabled, voiceprintProvider != .disabled else { return false }
        switch voiceprintProvider {
        case .disabled:
            return false
        case .speechmaticsNative:
            return asrProvider == .speechmatics && streamingASRIsConfigured
        case .tencentVoicePrint, .alibabaVoicePrint:
            return !activeVoiceprintSecretId.isEmpty && !activeVoiceprintSecretKey.isEmpty
        case .customREST:
            let raw = voiceprintEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            return URL(string: raw)?.host != nil && (!activeVoiceprintSecretKey.isEmpty || !activeVoiceprintSecretId.isEmpty)
        }
    }

    var summaryIsConfigured: Bool {
        summaryEnabled && connectionIsConfigured && !summaryModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveCopilotBaseURL: String {
        if copilotUseDedicatedModel {
            let trimmed = copilotBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return baseURL
    }

    var effectiveCopilotEndpoint: URL? {
        Self.endpoint(baseURL: effectiveCopilotBaseURL, suffix: "chat/completions")
    }

    var effectiveCopilotModel: String {
        if copilotUseDedicatedModel {
            let trimmed = copilotModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return summaryModel
    }

    var effectiveCopilotAPIKey: String {
        if copilotUseDedicatedModel, !activeCopilotDedicatedAPIKey.isEmpty {
            return activeCopilotDedicatedAPIKey
        }
        return persistedAPIKey
    }

    var copilotIsConfigured: Bool {
        copilotEnabled
            && effectiveCopilotEndpoint != nil
            && !effectiveCopilotAPIKey.isEmpty
            && !effectiveCopilotModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var resolvedBaseURL: URL? {
        Self.normalizedBaseURL(baseURL)
    }

    var detectedASRTransport: ASRTransport {
        guard let host = resolvedBaseURL?.host?.lowercased() else {
            return .openAIAudioTranscription
        }
        return (host == "xiaomimimo.com" || host.hasSuffix(".xiaomimimo.com"))
            ? .miMoChatAudio
            : .openAIAudioTranscription
    }

    var resolvedASREndpoint: URL? {
        switch detectedASRTransport {
        case .miMoChatAudio:
            return Self.endpoint(baseURL: baseURL, suffix: "chat/completions")
        case .openAIAudioTranscription:
            return Self.endpoint(baseURL: baseURL, suffix: "audio/transcriptions")
        }
    }

    var resolvedSummaryEndpoint: URL? {
        Self.endpoint(baseURL: baseURL, suffix: "chat/completions")
    }

    var serviceDisplayName: String {
        if asrTransportMode == .webSocket && asrProvider != .legacyOpenAIHTTP {
            return asrProvider.title
        }
        let trimmed = connectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (resolvedBaseURL?.host ?? "AI 服务") : trimmed
    }

    static let defaultSummaryPrompt = """
    请根据会议逐字稿生成可靠的 Markdown 会议纪要，包含：会议概述、核心议题、主要讨论内容、已确认结论、待办事项表格、风险与待确认事项、关键原文。不得编造负责人或截止时间；原文未明确时写“待确认”。
    """

    // MARK: - Private Implementation

    private let defaults: UserDefaults
    private let credentialStore: CredentialStoreAdapter
    private var persistedAPIKey = ""
    private var persistedV2Secrets: [V2CredentialSlot: String] = [:]

    private func draftValue(for slot: V2CredentialSlot) -> String {
        switch slot {
        case .asrWebSocketAPIKey: asrApiKey
        case .asrAccessSecret: asrAccessSecret
        case .voiceprintSecretId: voiceprintSecretId
        case .voiceprintSecretKey: voiceprintSecretKey
        case .copilotAPIKey: copilotApiKey
        }
    }

    private func clearDraft(for slot: V2CredentialSlot) {
        switch slot {
        case .asrWebSocketAPIKey: asrApiKey = ""
        case .asrAccessSecret: asrAccessSecret = ""
        case .voiceprintSecretId: voiceprintSecretId = ""
        case .voiceprintSecretKey: voiceprintSecretKey = ""
        case .copilotAPIKey: copilotApiKey = ""
        }
    }

    private func updateSlotState(_ slot: V2CredentialSlot, draft: String) {
        let saved = persistedV2Secrets[slot] ?? ""
        if draft.isEmpty {
            if saved.isEmpty {
                v2CredentialStates[slot] = .missing
            } else if v2CredentialStates[slot] == .unsaved {
                v2CredentialStates[slot] = .savedToProtectedFile
            }
        } else if draft != saved {
            v2CredentialStates[slot] = .unsaved
        }
    }

    private func persistCredential(allowProtectedFileFallback: Bool) {
        do {
            let backend = try credentialStore.write(apiKey, Keys.apiKey, allowProtectedFileFallback)
            let storedValue = try credentialStore.read(Keys.apiKey).value
            guard storedValue == apiKey else {
                credentialPersistenceState = .failure("Token 回读验证失败，请点击“保存”重试。")
                return
            }
            persistedAPIKey = storedValue
            credentialPersistenceState = Self.persistenceState(for: backend)
            runtimeConfigurationRevision &+= 1
        } catch {
            credentialPersistenceState = .failure("Token 本机加密保存失败：\(error.localizedDescription)")
        }
    }

    private static func persistenceState(for result: StoredCredentialResult) -> CredentialPersistenceState {
        guard !result.value.isEmpty else { return .missing }
        return persistenceState(for: result.backend)
    }

    private static func persistenceState(for backend: CredentialStorageBackend?) -> CredentialPersistenceState {
        switch backend {
        case .keychain: .savedToKeychain
        case .protectedFile: .savedToProtectedFile
        case nil: .missing
        }
    }

    private func save(_ value: Any, key: String) {
        defaults.set(value, forKey: key)
    }

    private static func normalizedBaseURL(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// Token Plan stopped accepting the old text model IDs on 2026-10-21.
    /// Restrict migration to that service; custom providers and ASR are untouched.
    static func currentSummaryModel(_ model: String, baseURL: String) -> String {
        guard let host = URL(string: baseURL)?.host?.lowercased(),
              host.hasPrefix("token-plan-"), host.hasSuffix(".xiaomimimo.com") else { return model }
        switch model {
        case "mimo-v2.5": return "mimo-v2.6-flash"
        case "mimo-v2.5-pro": return "mimo-v2.6-pro"
        default: return model
        }
    }

    private static func endpoint(baseURL: String, suffix: String) -> URL? {
        guard let normalized = normalizedBaseURL(baseURL) else { return nil }
        let value = normalized.absoluteString
        if value.hasSuffix(suffix) { return normalized }
        return URL(string: "\(value)/\(suffix)")
    }

    private static func migrateSandboxedDefaultsIfNeeded(into defaults: UserDefaults) {
        let legacyURL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Containers/com.minuteflow.app/Data/Library/Preferences/com.minuteflow.app.plist")
        guard
            let dictionary = NSDictionary(contentsOf: legacyURL) as? [String: Any]
        else { return }

        for (key, value) in dictionary where defaults.object(forKey: key) == nil {
            if key.hasPrefix("models.") || key == "defaultAudioSource" {
                defaults.set(value, forKey: key)
            }
        }
    }

    private enum Keys {
        static let connectionName = "models.connection.name"
        static let baseURL = "models.connection.baseURL"
        static let apiKey = "models.connection.apiKey"
        static let asrEnabled = "models.asr.enabled"
        static let asrModel = "models.asr.model"
        static let language = "models.asr.language"
        static let maximumChunkDuration = "models.asr.maximumChunkDuration"
        static let summaryEnabled = "models.summary.enabled"
        static let summaryModel = "models.summary.unifiedModel"
        static let automaticSummary = "models.summary.automatic"
        static let automaticMeetingTitle = "models.summary.automaticMeetingTitle"
        static let summaryPrompt = "models.summary.prompt.unified"

        // v2 Streaming ASR
        static let asrTransportMode = "models.asr.v2.transportMode"
        static let asrProvider = "models.asr.v2.provider"
        static let asrWebSocketURL = "models.asr.v2.wsURL"
        static let asrAppKey = "models.asr.v2.appKey"
        static let asrMaxSentenceSilenceMs = "models.asr.v2.maxSentenceSilenceMs"
        static let asrMicGateEnabled = "models.asr.v2.micGateEnabled"

        // v2 Cloud Voiceprint
        static let voiceprintEnabled = "models.voiceprint.v2.enabled"
        static let voiceprintProvider = "models.voiceprint.v2.provider"
        static let voiceprintEndpoint = "models.voiceprint.v2.endpoint"
        static let voiceprintGroupId = "models.voiceprint.v2.groupId"
        static let voiceprintRegion = "models.voiceprint.v2.region"
        static let voiceprintThreshold = "models.voiceprint.v2.threshold"

        // v2 Real-Time Copilot
        static let copilotEnabled = "models.copilot.v2.enabled"
        static let copilotUseDedicatedModel = "models.copilot.v2.useDedicatedModel"
        static let copilotBaseURL = "models.copilot.v2.baseURL"
        static let copilotModel = "models.copilot.v2.model"
        static let copilotAutoFreezeOnMic = "models.copilot.v2.autoFreezeOnMic"
        static let copilotStealthMode = "models.copilot.v2.stealthMode"
        static let copilotBriefPaths = "models.copilot.v2.briefPaths"
    }

    private enum LegacyKeys {
        static let sttBaseURL = "models.stt.baseURL"
        static let sttModel = "models.stt.model"
        static let sttAPIKey = "models.stt.apiKey"
        static let language = "models.stt.language"
        static let summaryModel = "models.summary.model"
        static let summaryPrompt = "models.summary.prompt"
    }
}

struct CredentialStoreAdapter: Sendable {
    let read: @Sendable (String) throws -> StoredCredentialResult
    let write: @Sendable (String, String, Bool) throws -> CredentialStorageBackend?

    static let live = CredentialStoreAdapter(
        read: { try CredentialStore.read(key: $0) },
        write: { try CredentialStore.write($0, key: $1, allowProtectedFileFallback: $2) }
    )
}
