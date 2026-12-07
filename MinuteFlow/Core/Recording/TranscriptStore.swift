@preconcurrency import AVFoundation
import Foundation
import Observation
import os

private final class TranscriptAudioIngestPipeline: Sendable {
    private struct State {
        var usingLegacyHTTP = false
        var continuation: AsyncStream<CapturedAudioBuffer>.Continuation?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let workerTask: Task<Void, Never>

    init(
        streamingEngine: CloudStreamingTranscriptionEngine,
        legacyHTTPClient: LegacyHTTPASRClient
    ) {
        let (stream, continuation) = AsyncStream.makeStream(
            of: CapturedAudioBuffer.self,
            bufferingPolicy: .bufferingNewest(64)
        )
        let stateLock = self.lock
        stateLock.withLock { $0.continuation = continuation }

        self.workerTask = Task.detached(priority: .userInitiated) {
            for await packet in stream {
                let track: AudioTrackKind = packet.source == .microphone ? .microphone : .system
                let useLegacy = stateLock.withLock { $0.usingLegacyHTTP }
                if useLegacy {
                    await legacyHTTPClient.ingestBuffer(packet.buffer, track: track)
                } else {
                    await streamingEngine.ingestBuffer(packet.buffer, track: track)
                }
            }
        }
    }

    func setUseLegacyHTTP(_ legacy: Bool) {
        lock.withLock { $0.usingLegacyHTTP = legacy }
    }

    func yield(_ packet: CapturedAudioBuffer) {
        let cont = lock.withLock { $0.continuation }
        _ = cont?.yield(packet)
    }

    deinit {
        lock.withLock { state in
            state.continuation?.finish()
            state.continuation = nil
        }
        workerTask.cancel()
    }
}

/// Manages live streaming transcript segments, cloud voiceprint speaker resolution,
/// one-click colleague enrollment, and debounced SQLite persistence.
@MainActor
@Observable
final class TranscriptStore {
    private(set) var segments: [TranscriptSegment] = []
    private(set) var activityText = "未开始转写"
    private(set) var speakerStatusMessage = "实时云端说话人分离"
    private(set) var enrolledVoiceprints: [EnrolledVoiceprint] = []
    private(set) var speakerLabels: [String: String] = [:]
    private(set) var speakerRoles: [String: String] = [:]
    var lastErrorMessage: String?

    @ObservationIgnored var onCopilotEvent: (@Sendable (CopilotInputEvent) -> Void)?
    @ObservationIgnored var onPersistRequested: (@MainActor (UUID, [TranscriptSegment]) -> Void)?

    @ObservationIgnored private let streamingEngine: CloudStreamingTranscriptionEngine
    @ObservationIgnored private let legacyHTTPClient: LegacyHTTPASRClient
    @ObservationIgnored private let voiceprintEngine: CloudVoiceprintEngine
    @ObservationIgnored private let ingestPipeline: TranscriptAudioIngestPipeline
    @ObservationIgnored private let sqliteStore: SQLiteMeetingStore?
    @ObservationIgnored private var activeSessionID: UUID?
    @ObservationIgnored private var usingLegacyHTTP = false
    @ObservationIgnored private var isSpeechmaticsActive = false
    @ObservationIgnored private var cachedSpeechmaticsIdentifiers: [String: [String]] = [:]
    @ObservationIgnored private var activePartialIDByTrack: [AudioTrackKind: UUID] = [:]
    @ObservationIgnored private var saveDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var speakerUndoSnapshot: [TranscriptSegment]?

    var canUndoSpeakerEdit: Bool { speakerUndoSnapshot != nil }

    var speakerIDs: [String] {
        var seen = Set<String>()
        return segments.compactMap(\.speakerID).filter { seen.insert($0).inserted }
    }

    init(
        sqliteStore: SQLiteMeetingStore? = nil,
        streamingEngine: CloudStreamingTranscriptionEngine = CloudStreamingTranscriptionEngine(),
        legacyHTTPClient: LegacyHTTPASRClient = LegacyHTTPASRClient(),
        voiceprintEngine: CloudVoiceprintEngine = CloudVoiceprintEngine()
    ) {
        self.sqliteStore = sqliteStore
        self.streamingEngine = streamingEngine
        self.legacyHTTPClient = legacyHTTPClient
        self.voiceprintEngine = voiceprintEngine
        self.ingestPipeline = TranscriptAudioIngestPipeline(
            streamingEngine: streamingEngine,
            legacyHTTPClient: legacyHTTPClient
        )
        Task { await loadEnrolledVoiceprints() }
    }

    func loadEnrolledVoiceprints() async {
        guard let sqliteStore else { return }
        if let rows = try? await sqliteStore.listVoiceprints() {
            enrolledVoiceprints = rows.compactMap(Self.toEnrolledVoiceprint)
        }
    }

    func startLiveSession(
        sessionID: UUID,
        activeTracks: Set<AudioTrackKind>,
        settings: ModelSettingsStore
    ) async {
        activeSessionID = sessionID
        segments = []
        activePartialIDByTrack = [:]
        cachedSpeechmaticsIdentifiers = [:]
        isSpeechmaticsActive = (settings.asrTransportMode == .webSocket && settings.asrProvider == .speechmatics)
        speakerLabels = ["me": "我"]
        speakerRoles = [:]
        speakerUndoSnapshot = nil
        lastErrorMessage = nil

        await loadEnrolledVoiceprints()

        guard settings.asrEnabled else {
            activityText = "已关闭自动转写"
            return
        }

        let vpConfig = Self.buildVoiceprintConfig(from: settings)
        await voiceprintEngine.configure(vpConfig)
        await voiceprintEngine.resetSession(enrolledVoiceprints: enrolledVoiceprints)
        await voiceprintEngine.setMatchHandler { [weak self] match in
            Task { @MainActor [weak self] in
                self?.applyVoiceprintMatch(match)
            }
        }
        speakerStatusMessage = vpConfig.isConfigured
            ? "云端声纹识别已就绪（已录入 \(enrolledVoiceprints.count) 位同事）"
            : "实时多说话人分离已就绪"

        if settings.asrTransportMode == .webSocket, settings.streamingASRIsConfigured {
            usingLegacyHTTP = false
            ingestPipeline.setUseLegacyHTTP(false)
            let asrConfig = Self.buildStreamingASRConfig(from: settings, enrolled: enrolledVoiceprints)
            let copilotHandler = onCopilotEvent
            await streamingEngine.setCallbacks(
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleASREvent(event)
                    }
                },
                onMicActivityChanged: { active in
                    copilotHandler?(.micActive(active))
                },
                onClusterUtteranceAudio: { [weak self] clusterID, pcm16, duration in
                    guard let self else { return }
                    Task {
                        _ = await self.voiceprintEngine.observeClusterAudio(
                            clusterId: clusterID,
                            pcm16: pcm16,
                            duration: duration
                        )
                    }
                }
            )
            do {
                try await streamingEngine.start(config: asrConfig, activeTracks: activeTracks)
                activityText = "云端流式识别中（\(settings.asrProvider.title)）"
            } catch {
                lastErrorMessage = error.localizedDescription
                activityText = "流式转写启动失败，录音继续"
            }
        } else if let endpoint = settings.resolvedASREndpoint, settings.connectionIsConfigured {
            usingLegacyHTTP = true
            ingestPipeline.setUseLegacyHTTP(true)
            let httpConfig = ASRConfiguration(
                transport: settings.detectedASRTransport,
                endpoint: endpoint,
                model: settings.asrModel,
                apiKey: settings.activeAPIKey,
                language: settings.transcriptionLanguage
            )
            await legacyHTTPClient.setEventHandler { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleASREvent(event)
                }
            }
            await legacyHTTPClient.start(configuration: httpConfig, activeTracks: activeTracks)
            activityText = "兼容 HTTP 识别中（建议切换 WebSocket）"
        } else {
            activityText = "等待配置云端语音识别 API"
        }
    }

    nonisolated func ingestAudioPacket(_ packet: CapturedAudioBuffer) {
        ingestPipeline.yield(packet)
    }

    func stopLiveSession() async -> [TranscriptSegment] {
        saveDebounceTask?.cancel()
        saveDebounceTask = nil
        if usingLegacyHTTP {
            await legacyHTTPClient.stop()
        } else {
            if isSpeechmaticsActive {
                await streamingEngine.requestSpeechmaticsSpeakers(final: true)
                try? await Task.sleep(for: .milliseconds(250))
            }
            await streamingEngine.stop()
        }
        segments.removeAll { !$0.isFinal }
        activePartialIDByTrack = [:]
        activityText = segments.isEmpty ? "录音完成 · 尚无逐字稿" : "逐字稿已保存"
        if let sessionID = activeSessionID {
            await persistSegmentsNow(sessionID: sessionID)
        }
        return segments
    }

    func loadSegments(_ rows: [TranscriptSegment], sessionID: UUID?, savedSpeakerNames: [String: String]? = nil) {
        activeSessionID = sessionID
        segments = rows
        activePartialIDByTrack = [:]
        speakerLabels = savedSpeakerNames ?? [:]
        speakerLabels["me"] = speakerLabels["me"] ?? "我"
        for row in rows {
            if let sid = row.speakerID, let label = row.markdownSpeakerLabel, !label.isEmpty {
                speakerLabels[sid] = label
            }
        }
        speakerUndoSnapshot = nil
        activityText = rows.isEmpty ? "尚无逐字稿" : "已载入逐字稿（\(rows.count) 段）"
    }

    func clear() {
        activeSessionID = nil
        segments = []
        activePartialIDByTrack = [:]
        speakerLabels = [:]
        speakerRoles = [:]
        speakerUndoSnapshot = nil
        activityText = "未开始转写"
    }

    // MARK: - Editing & Speaker Management

    func updateSegmentText(id: UUID, newText: String) {
        guard let idx = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[idx].text = newText
        segments[idx].normalizedText = nil
        schedulePersistence()
    }

    func normalizeAllSegments() {
        guard !segments.isEmpty else { return }
        for idx in segments.indices {
            segments[idx].normalizedText = TranscriptNormalizer.normalize(segments[idx].text)
        }
        schedulePersistence(immediate: true)
    }

    func speakerDisplayName(for id: String) -> String {
        if let mapped = speakerLabels[id], !mapped.isEmpty { return mapped }
        if id == "me" { return "我" }
        if id.hasPrefix("S"), let n = Int(id.dropFirst()) { return "说话人 \(n)" }
        if id.hasPrefix("speaker-"), let n = Int(id.dropFirst(8)) { return "说话人 \(n)" }
        return id
    }

    func renameSpeaker(_ speakerID: String, to rawName: String, role: String = "") {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        speakerUndoSnapshot = segments
        speakerLabels[speakerID] = name
        if !role.isEmpty { speakerRoles[speakerID] = role }
        for idx in segments.indices where segments[idx].speakerID == speakerID {
            segments[idx].markdownSpeakerLabel = name
            segments[idx].speakerAttribution = .manual
        }
        schedulePersistence(immediate: true)
        if let sessionID = activeSessionID, let sqliteStore {
            Task { try? await sqliteStore.updateSpeakerName(sessionID: sessionID, speakerID: speakerID, speakerName: name) }
        }
    }

    func reassignSpeaker(segmentID: UUID, to speakerID: String?) {
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        speakerUndoSnapshot = segments
        segments[idx].speakerID = speakerID
        segments[idx].markdownSpeakerLabel = speakerID.map { speakerDisplayName(for: $0) }
        segments[idx].speakerAttribution = .manual
        schedulePersistence(immediate: true)
    }

    func mergeSpeaker(_ from: String, into to: String) {
        guard from != to else { return }
        speakerUndoSnapshot = segments
        let targetName = speakerDisplayName(for: to)
        for idx in segments.indices where segments[idx].speakerID == from {
            segments[idx].speakerID = to
            segments[idx].markdownSpeakerLabel = targetName
            segments[idx].speakerAttribution = .manual
        }
        schedulePersistence(immediate: true)
    }

    func undoSpeakerEdit() {
        guard let previous = speakerUndoSnapshot else { return }
        segments = previous
        speakerUndoSnapshot = nil
        schedulePersistence(immediate: true)
    }

    /// One-click colleague voiceprint enrollment from a live or recent meeting speaker cluster.
    func enrollSpeakerCluster(
        clusterId: String,
        displayName: String,
        role: String = "",
        notes: String = ""
    ) async throws -> EnrolledVoiceprint {
        if isSpeechmaticsActive && cachedSpeechmaticsIdentifiers[clusterId] == nil {
            await streamingEngine.requestSpeechmaticsSpeakers(final: false)
            try? await Task.sleep(for: .milliseconds(250))
        }
        let enrolled = try await voiceprintEngine.enrollCluster(
            clusterId,
            displayName: displayName,
            role: role,
            notes: notes,
            speechmaticsIdentifiers: cachedSpeechmaticsIdentifiers[clusterId]
        )
        if let sqliteStore {
            try await sqliteStore.upsertVoiceprint(Self.toSQLiteVoiceprint(enrolled))
        }
        await loadEnrolledVoiceprints()
        renameSpeaker(clusterId, to: displayName, role: role)
        speakerStatusMessage = "已录入声纹：\(enrolled.formattedTitle)"
        return enrolled
    }

    func deleteEnrolledVoiceprint(_ voiceprint: EnrolledVoiceprint) async throws {
        try? await voiceprintEngine.deleteVoiceprint(voiceprint)
        if let sqliteStore {
            try await sqliteStore.deleteVoiceprint(id: voiceprint.id)
        }
        await loadEnrolledVoiceprints()
    }

    // MARK: - Private Event Handling

    private func handleASREvent(_ event: StreamingASREvent) {
        switch event {
        case .connected(let track):
            activityText = "云端流式识别已连接（\(track.title)）"
        case .disconnected(_, let reason):
            if !reason.isEmpty {
                activityText = "转写连接已断开：\(reason)"
            }
        case .error(_, let message):
            lastErrorMessage = message
            activityText = "转写提示：\(message)"
        case .speakerClusterDetected(let clusterId, _):
            if speakerLabels[clusterId] == nil {
                speakerLabels[clusterId] = speakerDisplayName(for: clusterId)
            }
        case .partial(let track, let text, let clusterId, let timestamp):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            let resolvedSpeakerID = track == .microphone ? "me" : clusterId
            let displayName = resolvedSpeakerID.map { speakerDisplayName(for: $0) } ?? track.defaultSpeakerLabel
            let role = resolvedSpeakerID.flatMap { speakerRoles[$0] }

            let segmentID = activePartialIDByTrack[track] ?? UUID()
            activePartialIDByTrack[track] = segmentID
            let segment = TranscriptSegment(
                id: segmentID,
                startTime: timestamp,
                endTime: timestamp,
                text: cleaned,
                source: track == .microphone ? .microphone : .system,
                isFinal: false,
                originalText: nil,
                recognitionFragments: nil,
                speakerID: resolvedSpeakerID
            )
            var mutable = segment
            mutable.markdownSpeakerLabel = displayName
            mutable.speakerAttribution = resolvedSpeakerID == nil ? .unknown : .automatic

            if let idx = segments.firstIndex(where: { $0.id == segmentID }) {
                segments[idx] = mutable
            } else {
                segments.append(mutable)
            }
            activityText = "实时识别中…"
            onCopilotEvent?(.partial(speaker: displayName, role: role, text: cleaned, isMe: track == .microphone))

        case .final(let track, let text, let clusterId, let startTime, let endTime, let confidence):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            let resolvedSpeakerID = track == .microphone ? "me" : clusterId
            let displayName = resolvedSpeakerID.map { speakerDisplayName(for: $0) } ?? track.defaultSpeakerLabel
            let role = resolvedSpeakerID.flatMap { speakerRoles[$0] }

            let segmentID = activePartialIDByTrack.removeValue(forKey: track) ?? UUID()
            var finalSeg = TranscriptSegment(
                id: segmentID,
                startTime: startTime,
                endTime: max(startTime, endTime),
                text: cleaned,
                source: track == .microphone ? .microphone : .system,
                isFinal: true,
                confidence: confidence,
                originalText: nil,
                recognitionFragments: nil,
                speakerID: resolvedSpeakerID
            )
            finalSeg.markdownSpeakerLabel = displayName
            finalSeg.speakerAttribution = resolvedSpeakerID == nil ? .unknown : .automatic

            if let idx = segments.firstIndex(where: { $0.id == segmentID }) {
                segments[idx] = finalSeg
            } else {
                segments.append(finalSeg)
            }
            segments.sort { ($0.startTime, $0.id.uuidString) < ($1.startTime, $1.id.uuidString) }
            activityText = "已识别 \(segments.filter(\.isFinal).count) 段"
            onCopilotEvent?(.final(speaker: displayName, role: role, text: cleaned, isMe: track == .microphone))
            schedulePersistence()

        case .speechmaticsSpeakersExported(_, let speakers):
            for entry in speakers where !entry.speakerIdentifiers.isEmpty {
                cachedSpeechmaticsIdentifiers[entry.label] = entry.speakerIdentifiers
            }
        }
    }

    private func applyVoiceprintMatch(_ match: VoiceprintMatchResult) {
        guard let voiceprint = match.voiceprint else { return }
        speakerLabels[match.clusterId] = voiceprint.displayName
        if !voiceprint.role.isEmpty {
            speakerRoles[match.clusterId] = voiceprint.role
        }
        var changed = false
        for idx in segments.indices where segments[idx].speakerID == match.clusterId {
            guard segments[idx].speakerAttribution != .manual else { continue }
            segments[idx].markdownSpeakerLabel = voiceprint.displayName
            segments[idx].speakerAttribution = .automatic
            changed = true
        }
        speakerStatusMessage = "声纹识别：\(voiceprint.formattedTitle)（\(Int(match.score))%）"
        if changed {
            schedulePersistence()
        }
    }

    private func schedulePersistence(immediate: Bool = false) {
        guard let sessionID = activeSessionID else { return }
        saveDebounceTask?.cancel()
        saveDebounceTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(900))
            }
            guard !Task.isCancelled, let self else { return }
            await self.persistSegmentsNow(sessionID: sessionID)
        }
    }

    private func persistSegmentsNow(sessionID: UUID) async {
        let finals = segments.filter(\.isFinal)
        if let sqliteStore, !finals.isEmpty {
            let records = finals.map { seg in
                SQLiteSegmentRecord(
                    id: seg.id,
                    sessionID: sessionID,
                    startTime: seg.startTime,
                    endTime: seg.endTime,
                    source: seg.source.rawValue,
                    speakerID: seg.speakerID,
                    speakerName: seg.markdownSpeakerLabel,
                    text: seg.normalizedText ?? seg.text,
                    isFinal: true,
                    confidence: seg.confidence.map(Double.init)
                )
            }
            try? await sqliteStore.upsertSegments(records)
        }
        onPersistRequested?(sessionID, finals)
    }

    // MARK: - Config Mapping

    private static func buildStreamingASRConfig(
        from settings: ModelSettingsStore,
        enrolled: [EnrolledVoiceprint]
    ) -> StreamingASRConfig {
        let provider: StreamingASRProviderKind = switch settings.asrProvider {
        case .alibabaTingwu: .alibabaTingwu
        case .alibabaDashScope: .alibabaDashScope
        case .volcengineDoubao: .volcengineDoubao
        case .tencentRTASR: .tencentRTASR
        case .speechmatics: .speechmatics
        case .customWebSocket: .customWebSocket
        case .legacyOpenAIHTTP: .legacyHTTP
        }
        let apiKey = settings.activeASRWebSocketAPIKey.isEmpty
            ? settings.activeAPIKey
            : settings.activeASRWebSocketAPIKey
        return StreamingASRConfig(
            provider: provider,
            webSocketURL: settings.resolvedASRWebSocketURL,
            model: settings.asrModel,
            appKey: settings.asrAppKey,
            apiKey: apiKey,
            accessSecret: settings.activeASRAccessSecret,
            language: settings.transcriptionLanguage,
            maxSentenceSilenceMs: settings.asrMaxSentenceSilenceMs,
            enableDiarization: true,
            speakerCount: 0,
            enrolledSpeechmaticsSpeakers: enrolled.filter { $0.provider == .speechmaticsNative },
            micGateEnabled: settings.asrMicGateEnabled
        )
    }

    private static func buildVoiceprintConfig(from settings: ModelSettingsStore) -> CloudVoiceprintConfig {
        guard settings.voiceprintEnabled else {
            return CloudVoiceprintConfig(provider: .disabled)
        }
        let provider: CloudVoiceprintProviderKind = switch settings.voiceprintProvider {
        case .disabled: .disabled
        case .tencentVoicePrint: .tencentVoicePrint
        case .alibabaVoicePrint: .alibabaVoicePrint
        case .speechmaticsNative: .speechmaticsNative
        case .customREST: .customREST
        }
        let endpoint = URL(string: settings.voiceprintEndpoint.trimmingCharacters(in: .whitespacesAndNewlines))
        return CloudVoiceprintConfig(
            provider: provider,
            endpoint: endpoint,
            groupId: settings.voiceprintGroupId,
            region: settings.voiceprintRegion,
            secretId: settings.activeVoiceprintSecretId,
            secretKey: settings.activeVoiceprintSecretKey,
            threshold: Double(settings.voiceprintThreshold)
        )
    }

    private static func toEnrolledVoiceprint(_ row: SQLiteVoiceprintRecord) -> EnrolledVoiceprint? {
        let provider = CloudVoiceprintProviderKind(rawValue: row.provider) ?? .customREST
        return EnrolledVoiceprint(
            id: row.id,
            provider: provider,
            cloudProfileId: row.cloudProfileID,
            displayName: row.displayName,
            role: row.role,
            notes: row.notes,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt
        )
    }

    private static func toSQLiteVoiceprint(_ vp: EnrolledVoiceprint) -> SQLiteVoiceprintRecord {
        SQLiteVoiceprintRecord(
            id: vp.id,
            provider: vp.provider.rawValue,
            cloudProfileID: vp.cloudProfileId,
            displayName: vp.displayName,
            role: vp.role,
            notes: vp.notes,
            createdAt: vp.createdAt,
            updatedAt: vp.updatedAt
        )
    }
}
