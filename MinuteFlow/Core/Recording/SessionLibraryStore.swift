import AppKit
@preconcurrency import AVFoundation
import Foundation
import Observation

/// Manages meeting history (SQLite + legacy flat-folder backward compatibility),
/// Markdown export, MiniPush SSH sync, streaming post-meeting summary/auto-title,
/// and auto-releasing `AVPlayer` segment playback.
@MainActor
@Observable
final class SessionLibraryStore {
    var recentSessions: [MeetingSession] = []
    var currentSession: MeetingSession?
    var meetingTitle = ""
    var summaryMarkdown: String?
    var isGeneratingSummary = false
    var liveSummaryMessage: String?
    var userMessage: String?
    var historicalSyncPreview: [MeetingSession] = []
    var historicalSyncPreviewPresented = false

    @ObservationIgnored private let repository: any MeetingRepository
    @ObservationIgnored private let sqliteStore: SQLiteMeetingStore?
    @ObservationIgnored private let summaryClient: any SummaryClient
    @ObservationIgnored private let miniPush: (any MeetingMinutesEnqueuing)?
    @ObservationIgnored private var segmentPlayer: AVPlayer?
    @ObservationIgnored private var playerEndObserver: NSObjectProtocol?
    @ObservationIgnored private var renameDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRename: (session: MeetingSession, title: String)?

    init(
        repository: any MeetingRepository = LocalMeetingRepository(),
        sqliteStore: SQLiteMeetingStore? = nil,
        summaryClient: any SummaryClient = RemoteSummaryClient(),
        miniPush: (any MeetingMinutesEnqueuing)? = nil
    ) {
        self.repository = repository
        self.sqliteStore = sqliteStore
        self.summaryClient = summaryClient
        self.miniPush = miniPush
        reloadRecentSessions()
    }

    func reloadRecentSessions() {
        recentSessions = (try? repository.loadRecentSessions()) ?? []
    }

    func createSession(title: String, sourceSelection: AudioSourceSelection, retainAudio: Bool) throws -> MeetingSession {
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "未命名会议 \(Self.titleDateFormatter.string(from: Date()))"
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        var session = try repository.createSession(title: resolvedTitle, sourceSelection: sourceSelection)
        session.retainAudio = retainAudio
        session.transcriptionComplete = false
        session.systemAudioURL = nil
        session.microphoneAudioURL = nil
        if retainAudio {
            let prefix = Self.fileDateFormatter.string(from: session.startTime)
            session.mixedAudioURL = repository.sessionDirectory(for: session.id)
                .appending(path: "\(prefix)_会议录音.m4a")
        }
        try repository.save(session)
        currentSession = session
        meetingTitle = session.title
        summaryMarkdown = nil
        liveSummaryMessage = nil
        syncSessionToSQLite(session)
        return session
    }

    func saveSession(_ session: MeetingSession) {
        var updated = session
        updated.updatedAt = Date()
        try? repository.save(updated)
        if currentSession?.id == updated.id {
            currentSession = updated
        }
        syncSessionToSQLite(updated)
    }

    func persistTranscript(_ segments: [TranscriptSegment], sessionID: UUID) {
        guard !segments.isEmpty else { return }
        if let url = try? repository.saveTranscript(segments, sessionID: sessionID),
           var session = currentSession, session.id == sessionID {
            session.transcriptFileURL = url
            session.updatedAt = Date()
            try? repository.save(session)
            currentSession = session
            syncSessionToSQLite(session)
        }
    }

    func loadTranscript(sessionID: UUID) -> [TranscriptSegment] {
        (try? repository.loadTranscript(sessionID: sessionID)) ?? []
    }

    func selectSession(_ session: MeetingSession) -> [TranscriptSegment] {
        commitPendingRename()
        stopSegmentPlayback()
        currentSession = session
        meetingTitle = session.title
        summaryMarkdown = try? repository.loadSummary(sessionID: session.id)
        liveSummaryMessage = nil
        userMessage = nil
        return loadTranscript(sessionID: session.id)
    }

    func prepareNewSession() {
        commitPendingRename()
        stopSegmentPlayback()
        currentSession = nil
        meetingTitle = ""
        summaryMarkdown = nil
        liveSummaryMessage = nil
        userMessage = nil
    }

    func deleteSession(_ session: MeetingSession) {
        stopSegmentPlayback()
        do {
            try repository.deleteSession(id: session.id)
            if let sqliteStore {
                Task { try? await sqliteStore.deleteSession(id: session.id) }
            }
            if currentSession?.id == session.id {
                currentSession = nil
                meetingTitle = ""
                summaryMarkdown = nil
            }
            reloadRecentSessions()
            userMessage = "会议记录及其本地文件已删除。"
        } catch {
            userMessage = "删除失败：\(error.localizedDescription)"
        }
    }

    func scheduleRename(for session: MeetingSession, newTitle: String) {
        pendingRename = (session, newTitle)
        renameDebounceTask?.cancel()
        renameDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            self?.commitPendingRename()
        }
    }

    func commitPendingRename() {
        renameDebounceTask?.cancel()
        renameDebounceTask = nil
        guard let req = pendingRename else { return }
        pendingRename = nil
        renameSession(req.session, to: req.title)
    }

    func renameSession(_ original: MeetingSession, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != original.title else { return }
        do {
            var updated = try repository.renameSession(original, to: String(trimmed.prefix(100)))
            updated.titleWasAutomaticallyGenerated = false
            try repository.save(updated)
            if currentSession?.id == updated.id {
                currentSession = updated
                meetingTitle = updated.title
            }
            syncSessionToSQLite(updated)
            enqueueMiniPush(updated)
            reloadRecentSessions()
        } catch {
            userMessage = "重命名失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Streaming Post-Meeting Summary & Auto-Title

    func generateFinalSummary(
        for original: MeetingSession,
        segments: [TranscriptSegment],
        settings: ModelSettingsStore
    ) async {
        let finals = segments.filter(\.isFinal)
        guard !finals.isEmpty, !isGeneratingSummary else { return }
        guard settings.summaryIsConfigured, let endpoint = settings.resolvedSummaryEndpoint else {
            userMessage = "请先在设置 → AI 服务中配置文本模型。"
            return
        }
        isGeneratingSummary = true
        liveSummaryMessage = "正在流式生成会议纪要…"
        defer { isGeneratingSummary = false }

        let config = SummaryConfiguration(
            endpoint: endpoint,
            model: settings.summaryModel,
            apiKey: settings.activeAPIKey,
            prompt: settings.summaryPrompt + "\n\n以下为必须遵守的输出契约，其格式优先：\n" + MeetingMinutesDocument.prompt
        )
        do {
            let response = try await summaryClient.streamSummarize(
                title: original.title,
                segments: finals,
                configuration: config
            ) { _ in }
            let complete = original.transcriptionComplete == true
            let rendered: String
            if let structured = try? MeetingMinutesDocument.render(response, rows: finals, complete: complete) {
                rendered = structured
            } else {
                rendered = response
            }
            let digest = (try? MeetingDocumentExport.transcriptDigest(finals)) ?? ""
            let persisted = digest.isEmpty ? rendered : "<!-- mf-minutes-source:\(digest) -->\n" + rendered
            var updated = original
            updated.summaryFileURL = try repository.saveSummary(persisted, sessionID: original.id)
            updated.summaryGenerationError = nil
            try repository.save(updated)
            if currentSession?.id == updated.id {
                currentSession = updated
                summaryMarkdown = rendered
                liveSummaryMessage = nil
            }
            syncSessionToSQLite(updated, summaryMarkdown: rendered)
            enqueueMiniPush(updated)
            reloadRecentSessions()
        } catch {
            liveSummaryMessage = "纪要生成失败：\(error.localizedDescription)"
        }
    }

    func applyAutomaticTitleIfNeeded(
        for original: MeetingSession,
        segments: [TranscriptSegment],
        settings: ModelSettingsStore
    ) async {
        guard settings.automaticMeetingTitle,
              original.title.hasPrefix("未命名会议 "),
              settings.summaryIsConfigured,
              let endpoint = settings.resolvedSummaryEndpoint else { return }
        let finals = segments.filter(\.isFinal)
        guard !finals.isEmpty else { return }

        let sample = Array(finals.prefix(12)) + Array(finals.suffix(8))
        let config = SummaryConfiguration(
            endpoint: endpoint,
            model: settings.summaryModel,
            apiKey: settings.activeAPIKey,
            prompt: "请只输出一个准确、具体的中文会议主题，不要解释、不要 Markdown、不要日期，6到20个汉字。"
        )
        guard let raw = try? await summaryClient.summarize(title: original.title, segments: sample, configuration: config) else {
            return
        }
        let cleaned = raw.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)) ?? ""
        guard cleaned.count >= 2 else { return }
        if var renamed = try? repository.renameSession(original, to: String(cleaned.prefix(28))) {
            renamed.titleWasAutomaticallyGenerated = true
            try? repository.save(renamed)
            if currentSession?.id == renamed.id {
                currentSession = renamed
                meetingTitle = renamed.title
            }
            syncSessionToSQLite(renamed)
            enqueueMiniPush(renamed)
            reloadRecentSessions()
        }
    }

    // MARK: - Export, Finder & MiniPush

    func exportCurrentMeetingDocuments() {
        guard let session = currentSession else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do {
            let output = try repository.exportMeetingDocuments(session, to: parent)
            NSWorkspace.shared.activateFileViewerSelecting([output])
        } catch {
            userMessage = "未导出：\(error.localizedDescription)"
        }
    }

    func openSessionFolder(_ session: MeetingSession) {
        NSWorkspace.shared.activateFileViewerSelecting([repository.sessionDirectory(for: session.id)])
    }

    func revealTranscriptInFinder() {
        guard let id = currentSession?.id else { return }
        let url = repository.transcriptMarkdownURL(for: id)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealSummaryInFinder() {
        guard let id = currentSession?.id else { return }
        let url = repository.summaryMarkdownURL(for: id)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openAudioFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func enqueueMiniPush(_ session: MeetingSession) {
        guard !session.recordingStatus.isActive, session.transcriptionComplete == true, let miniPush else { return }
        if let files = try? repository.meetingBundle(session) {
            miniPush.meetingTextSaved(
                id: session.id,
                title: session.title,
                date: session.startTime,
                files: files,
                transcriptionComplete: true
            )
        }
    }

    func previewHistoricalTextSync() {
        historicalSyncPreview = recentSessions.filter {
            !$0.recordingStatus.isActive && !loadTranscript(sessionID: $0.id).isEmpty
        }
        historicalSyncPreviewPresented = true
    }

    func confirmHistoricalTextSync() {
        for session in historicalSyncPreview { enqueueMiniPush(session) }
        historicalSyncPreview = []
        historicalSyncPreviewPresented = false
        userMessage = "已请求补同步预览中的会议文字。"
    }

    // MARK: - Auto-Releasing Segment Audio Playback (Zero MediaToolbox RAM Leak)

    func canPlaySegment(_ segment: TranscriptSegment) -> Bool {
        audioURL(for: segment) != nil
    }

    func playSegment(_ segment: TranscriptSegment) {
        guard let url = audioURL(for: segment), segment.startTime.isFinite else { return }
        stopSegmentPlayback()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        segmentPlayer = player
        playerEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopSegmentPlayback()
            }
        }
        player.seek(to: CMTime(seconds: max(0, segment.startTime - 0.3), preferredTimescale: 600))
        player.play()
    }

    func stopSegmentPlayback() {
        if let observer = playerEndObserver {
            NotificationCenter.default.removeObserver(observer)
            playerEndObserver = nil
        }
        segmentPlayer?.pause()
        segmentPlayer?.replaceCurrentItem(with: nil)
        segmentPlayer = nil
    }

    private func audioURL(for segment: TranscriptSegment) -> URL? {
        guard let session = currentSession else { return nil }
        let candidates: [URL?] = switch segment.source {
        case .microphone: [session.mixedAudioURL, session.microphoneAudioURL]
        case .system: [session.mixedAudioURL, session.systemAudioURL]
        case .mixed: [session.mixedAudioURL, session.systemAudioURL, session.microphoneAudioURL]
        }
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func syncSessionToSQLite(_ session: MeetingSession, summaryMarkdown: String? = nil) {
        guard let sqliteStore else { return }
        let record = SQLiteSessionRecord(
            id: session.id,
            title: session.title,
            sourceSelection: session.sourceSelection.rawValue,
            startTime: session.startTime,
            endTime: session.endTime,
            duration: session.duration,
            recordingStatus: session.recordingStatus.rawValue,
            audioPath: session.mixedAudioURL?.path ?? session.systemAudioURL?.path ?? session.microphoneAudioURL?.path,
            retainAudio: session.keepsAudio,
            transcriptionComplete: session.transcriptionComplete ?? false,
            summaryMarkdown: summaryMarkdown,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt
        )
        Task { try? await sqliteStore.upsertSession(record) }
    }

    private static let titleDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let fileDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return f
    }()
}
