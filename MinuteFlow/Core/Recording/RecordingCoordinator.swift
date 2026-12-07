import AppKit
import Combine
import Foundation

/// Thin composition façade owning the 4 focused `@Observable` stores:
/// - `recorder`: `RecorderStore` (Core Audio Process Tap + lazy mic + 24kHz dual-channel AAC + 1 Hz timer)
/// - `transcript`: `TranscriptStore` (Cloud WS Streaming ASR + Cluster-Once Voiceprint + SQLite)
/// - `copilot`: `CopilotStore` (Cloud SSE Copilot + stealth `NSPanel` HUD + mic-active lock)
/// - `library`: `SessionLibraryStore` (SQLite + Markdown export + MiniPush + auto-releasing `AVPlayer`)
///
/// New Wave 2B views observe individual `@Observable` stores directly to avoid full-tree redraws;
/// forwarding accessors remain only for transitional compatibility with legacy view bindings.
@MainActor
final class RecordingCoordinator: ObservableObject {
    let recorder: RecorderStore
    let transcript: TranscriptStore
    let copilot: CopilotStore
    let library: SessionLibraryStore
    let modelSettings: ModelSettingsStore
    let sqliteStore: SQLiteMeetingStore?

    private var settingsCancellables: Set<AnyCancellable> = []

    init(
        recorder: RecorderStore = RecorderStore(),
        sqliteStore: SQLiteMeetingStore? = try? SQLiteMeetingStore(),
        repository: any MeetingRepository = LocalMeetingRepository(),
        modelSettings: ModelSettingsStore = ModelSettingsStore(),
        miniPush: (any MeetingMinutesEnqueuing)? = nil
    ) {
        self.recorder = recorder
        self.sqliteStore = sqliteStore
        self.modelSettings = modelSettings
        self.transcript = TranscriptStore(sqliteStore: sqliteStore)
        self.copilot = CopilotStore()
        self.library = SessionLibraryStore(
            repository: repository,
            sqliteStore: sqliteStore,
            summaryClient: RemoteSummaryClient(),
            miniPush: miniPush
        )
        wireStores()
        observeSettingsChanges()
        Task { [weak self] in
            guard let self else { return }
            await self.copilot.applySettings(self.modelSettings)
        }
    }

    private func wireStores() {
        recorder.onAudioPacket = { [weak transcript] packet in
            transcript?.ingestAudioPacket(packet)
        }
        recorder.onMicActivityChanged = { [weak copilot] active in
            copilot?.ingest(.micActive(active))
        }
        transcript.onCopilotEvent = { [weak copilot] event in
            copilot?.ingest(event)
        }
        transcript.onPersistRequested = { [weak library] sessionID, finals in
            library?.persistTranscript(finals, sessionID: sessionID)
        }
    }

    private func observeSettingsChanges() {
        modelSettings.$runtimeConfigurationRevision
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.copilot.applySettings(self.modelSettings) }
            }
            .store(in: &settingsCancellables)
    }

    // MARK: - Primary Recording Lifecycle

    func startRecording() async {
        guard canStart else { return }
        library.userMessage = nil
        do {
            let session = try library.createSession(
                title: library.meetingTitle,
                sourceSelection: recorder.sourceSelection,
                retainAudio: recorder.saveMeetingAudio
            )
            let result = try await recorder.startCapture(archiveURL: session.mixedAudioURL)
            var activeSession = session
            activeSession.recordingStatus = .recording
            activeSession.mixedAudioURL = result.archiveURL
            library.saveSession(activeSession)

            await transcript.startLiveSession(
                sessionID: activeSession.id,
                activeTracks: result.activeTracks,
                settings: modelSettings
            )
            await copilot.startSession(meetingTitle: activeSession.title, settings: modelSettings)
            if !result.warnings.isEmpty {
                library.userMessage = result.warnings.joined(separator: "\n")
            }
            objectWillChange.send()
        } catch {
            library.userMessage = "无法开始录音：\(error.localizedDescription)"
            objectWillChange.send()
        }
    }

    func pauseRecording() {
        recorder.pause()
        if var session = library.currentSession {
            session.recordingStatus = .paused
            session.duration = recorder.elapsedTime
            library.saveSession(session)
        }
        objectWillChange.send()
    }

    func resumeRecording() {
        recorder.resume()
        if var session = library.currentSession {
            session.recordingStatus = .recording
            library.saveSession(session)
        }
        objectWillChange.send()
    }

    func stopRecording() async {
        guard recorder.isRecording || recorder.isPaused else { return }
        let (finalDuration, archiveURL) = await recorder.stopCapture()
        let finalSegments = await transcript.stopLiveSession()
        await copilot.stopSession()

        if var session = library.currentSession {
            session.endTime = Date()
            session.duration = finalDuration
            session.recordingStatus = .completed
            session.mixedAudioURL = archiveURL
            session.mixState = archiveURL == nil ? nil : .ready
            session.transcriptionComplete = !finalSegments.isEmpty
            library.saveSession(session)
            if !finalSegments.isEmpty {
                library.persistTranscript(finalSegments, sessionID: session.id)
                library.enqueueMiniPush(session)
                if modelSettings.automaticSummary {
                    Task { [weak self] in
                        guard let self else { return }
                        await self.library.generateFinalSummary(for: session, segments: finalSegments, settings: self.modelSettings)
                    }
                }
                if modelSettings.automaticMeetingTitle {
                    Task { [weak self] in
                        guard let self else { return }
                        await self.library.applyAutomaticTitleIfNeeded(for: session, segments: finalSegments, settings: self.modelSettings)
                    }
                }
            }
            library.reloadRecentSessions()
            library.userMessage = finalSegments.isEmpty
                ? "录音已保存；本次未生成逐字稿。"
                : "会议录音与逐字稿已保存。"
        }
        objectWillChange.send()
    }

    func finishActiveWorkForTermination() async {
        if recorder.isRecording || recorder.isPaused {
            await stopRecording()
        }
        copilot.teardown()
    }

    // MARK: - Transitional Forwarding Accessors (for Wave 2A compile compatibility before Wave 2B UI rewrite)

    var sourceSelection: AudioSourceSelection {
        get { recorder.sourceSelection }
        set { recorder.sourceSelection = newValue; objectWillChange.send() }
    }
    var saveMeetingAudio: Bool {
        get { recorder.saveMeetingAudio }
        set { recorder.saveMeetingAudio = newValue; objectWillChange.send() }
    }
    var recordMeetingLocation: Bool {
        get { false }
        set { _ = newValue }
    }
    var silencePauseMinutes: Int {
        get { recorder.silencePauseMinutes }
        set { recorder.silencePauseMinutes = newValue; objectWillChange.send() }
    }
    var silencePausePresented: Bool {
        get { recorder.silencePausePresented }
        set { recorder.silencePausePresented = newValue; objectWillChange.send() }
    }
    var audioModeLabel: String { recorder.audioModeLabel }
    var status: RecordingStatus { recorder.status }
    var elapsedTime: TimeInterval { recorder.elapsedTime }
    var levels: RecordingLevels { recorder.levels }
    var isRecording: Bool { recorder.isRecording }
    var isPaused: Bool { recorder.isPaused }
    var canStart: Bool { recorder.canStart }
    var microphoneName: String { recorder.microphoneName }
    var microphonePermission: PermissionAuthorizationState { recorder.microphonePermission }
    var systemAudioPermission: PermissionAuthorizationState { recorder.systemAudioPermission }
    var permissionIssue: PermissionIssue? { recorder.permissionIssue }

    var currentSession: MeetingSession? { library.currentSession }
    var recentSessions: [MeetingSession] { library.recentSessions }
    var meetingTitle: String {
        get { library.meetingTitle }
        set { library.meetingTitle = newValue; objectWillChange.send() }
    }
    var summaryMarkdown: String? { library.summaryMarkdown }
    var isGeneratingSummary: Bool { library.isGeneratingSummary }
    var liveSummaryMessage: String? { library.liveSummaryMessage }
    var formattedDocumentMarkdown: String? { nil }
    var userMessage: String? {
        get { library.userMessage ?? recorder.statusMessage }
        set { library.userMessage = newValue; objectWillChange.send() }
    }
    var historicalSyncPreview: [MeetingSession] { library.historicalSyncPreview }
    var historicalSyncPreviewPresented: Bool {
        get { library.historicalSyncPreviewPresented }
        set { library.historicalSyncPreviewPresented = newValue; objectWillChange.send() }
    }

    var transcriptSegments: [TranscriptSegment] { transcript.segments }
    var transcriptionActivity: String { transcript.activityText }
    var speakerAnalysisMessage: String { transcript.speakerStatusMessage }
    var speakerIDs: [String] { transcript.speakerIDs }
    var speakerTurns: [SpeakerTurn] { [] }
    var isAnalyzingSpeakers: Bool { false }
    var speakerPreviewMessage: String? { nil }
    var canAnalyzeSpeakers: Bool { false }
    var canEditSpeakers: Bool { !recorder.isActive }
    var canUndoSpeakerEdit: Bool { transcript.canUndoSpeakerEdit }
    var isPostTranscribing: Bool { false }
    var postTranscriptionProgress: Double { 0 }
    var postTranscriptionMessage: String { "" }
    var shouldOfferPostTranscription: Bool { false }
    var postTranscriptionButtonTitle: String { "" }
    var isOrganizingHistoricalTitles: Bool { false }
    var historicalTitleProgress: Double { 0 }
    var historicalTitleMessage: String { "" }
    var pendingAudioSessions: [MeetingSession] { [] }
    var canWaiveSpeakerAnalysis: Bool { false }

    func selectSession(_ session: MeetingSession) {
        guard !recorder.isActive else { return }
        let loaded = library.selectSession(session)
        transcript.loadSegments(loaded, sessionID: session.id, savedSpeakerNames: session.speakerNames)
        recorder.setDisplayedState(
            status: session.recordingStatus.isActive ? .interrupted : session.recordingStatus,
            duration: session.duration
        )
        objectWillChange.send()
    }

    func prepareNewRecording() {
        guard !recorder.isActive else { return }
        library.prepareNewSession()
        transcript.clear()
        recorder.resetToIdle()
        objectWillChange.send()
    }

    func deleteSession(_ session: MeetingSession) {
        guard !recorder.isActive else { return }
        library.deleteSession(session)
        if library.currentSession == nil {
            transcript.clear()
            recorder.resetToIdle()
        }
        objectWillChange.send()
    }

    func scheduleCurrentMeetingRename() {
        guard let session = library.currentSession, !recorder.isActive else { return }
        library.scheduleRename(for: session, newTitle: library.meetingTitle)
    }
    func commitPendingMeetingRename() { library.commitPendingRename() }
    func renameCurrentMeeting() {
        guard let session = library.currentSession, !recorder.isActive else { return }
        library.renameSession(session, to: library.meetingTitle)
    }
    func renameSession(_ session: MeetingSession, to title: String) { library.renameSession(session, to: title) }
    func openCurrentSessionFolder() { if let s = library.currentSession { library.openSessionFolder(s) } }
    func openSessionFolder(_ session: MeetingSession) { library.openSessionFolder(session) }
    func revealTranscriptInFinder() { library.revealTranscriptInFinder() }
    func revealSummaryInFinder() { library.revealSummaryInFinder() }
    func revealFormattedDocumentInFinder() {}
    func openAudioFile(_ url: URL) { library.openAudioFile(url) }
    func exportMeetingDocuments() { library.exportCurrentMeetingDocuments() }
    func generateSummary() async {
        guard let session = library.currentSession else { return }
        await library.generateFinalSummary(for: session, segments: transcript.segments, settings: modelSettings)
        objectWillChange.send()
    }
    func updateTranscriptSegment(id: UUID, text: String) { transcript.updateSegmentText(id: id, newText: text) }
    func restoreOriginalTranscriptSegment(id: UUID) {}
    func normalizeTranscript() { transcript.normalizeAllSegments() }
    func speakerDisplayName(for id: String) -> String { transcript.speakerDisplayName(for: id) }
    func renameSpeaker(_ id: String, to name: String) { transcript.renameSpeaker(id, to: name) }
    func reassignSpeaker(segmentID: UUID, to id: String?) { transcript.reassignSpeaker(segmentID: segmentID, to: id) }
    func splitSpeaker(segmentID: UUID) {
        let next = "S\(transcript.speakerIDs.count + 1)"
        transcript.reassignSpeaker(segmentID: segmentID, to: next)
    }
    func mergeSpeaker(_ from: String, into to: String) { transcript.mergeSpeaker(from, into: to) }
    func undoSpeakerEdit() { transcript.undoSpeakerEdit() }
    func canPlaySegment(_ row: TranscriptSegment) -> Bool { library.canPlaySegment(row) }
    func playSegment(_ row: TranscriptSegment) { library.playSegment(row) }
    func stopSegmentPlayback() { library.stopSegmentPlayback() }
    func openPermissionSettings(_ kind: PermissionKind? = nil) { recorder.openPermissionSettings(kind) }
    func verifyPermissionStates() async { await recorder.verifyPermissionStates(); objectWillChange.send() }
    func requestPermission(_ kind: PermissionKind) async { await recorder.requestPermission(kind); objectWillChange.send() }
    func previewHistoricalTextSync() { library.previewHistoricalTextSync(); objectWillChange.send() }
    func confirmHistoricalTextSync() { library.confirmHistoricalTextSync(); objectWillChange.send() }
    func dismissMessage() { library.userMessage = nil; recorder.statusMessage = nil; objectWillChange.send() }
    func flushPendingEdits() { library.commitPendingRename() }
    func activateCurrentASRConfiguration() { Task { await copilot.applySettings(modelSettings) } }

    // No-op stubs for removed legacy workflows (cleaned out of UI in Wave 2B)
    func startSpeakerAnalysis(preview: Bool = true) {}
    func cancelSpeakerAnalysis() {}
    func applySpeakerPreview() {}
    func startPostRecordingTranscription() {}
    func cancelPostRecordingTranscription() {}
    func retryCompletePlayback(sessionID: UUID) async {}
    func retryCurrentAudioProcessing() async {}
    func waiveSpeakerAnalysisAndCleanUp() {}
    func organizeHistoricalMeetingTitles() async {}
}
