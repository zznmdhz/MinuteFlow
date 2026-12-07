import AppKit
import AVFoundation
import Combine
import Foundation
import OSLog

@MainActor
final class RecordingLevels: ObservableObject {
    @Published var system: Float = 0
    @Published var microphone: Float = 0
}

@MainActor
final class RecordingCoordinator: ObservableObject {
    @Published var sourceSelection: AudioSourceSelection {
        didSet { UserDefaults.standard.set(sourceSelection.rawValue, forKey: Self.sourceDefaultsKey) }
    }
    @Published var recordMeetingLocation: Bool = UserDefaults.standard.object(forKey: "recordMeetingLocation") as? Bool ?? true {
        didSet { UserDefaults.standard.set(recordMeetingLocation, forKey: "recordMeetingLocation") }
    }
    @Published var saveMeetingAudio: Bool = UserDefaults.standard.object(forKey: "saveMeetingAudio") as? Bool ?? true {
        didSet { UserDefaults.standard.set(saveMeetingAudio, forKey: "saveMeetingAudio") }
    }
    var audioModeLabel: String {
        let keep = status.isActive ? (currentSession?.keepsAudio ?? saveMeetingAudio) : saveMeetingAudio
        return keep ? "保留音频" : "仅保留文字"
    }
    var pendingAudioSessions: [MeetingSession] {
        recentSessions.filter { !$0.keepsAudio && $0.audioCleanupState == .pending && !$0.recordingStatus.isActive }
    }
    @Published private(set) var status: RecordingStatus = .idle
    @Published private(set) var elapsedTime: TimeInterval = 0
    let levels = RecordingLevels()
    private(set) var systemLevel: Float {
        get { levels.system }
        set { if levels.system != newValue { levels.system = newValue } }
    }
    private(set) var microphoneLevel: Float {
        get { levels.microphone }
        set { if levels.microphone != newValue { levels.microphone = newValue } }
    }
    @Published var silencePausePresented = false
    @Published var silencePauseMinutes: Int = {
        let stored = UserDefaults.standard.object(forKey: "silencePauseMinutes") as? Int ?? 30
        return [0, 30, 60].contains(stored) ? stored : 30
    }() {
        didSet {
            UserDefaults.standard.set(silencePauseMinutes, forKey: "silencePauseMinutes")
            recordingActivity.reset()
        }
    }
    @Published private(set) var currentSession: MeetingSession?
    @Published private(set) var recentSessions: [MeetingSession] = []
    @Published private(set) var transcriptSegments: [TranscriptSegment] = []
    @Published private(set) var transcriptionActivity = "未开始转写"
    @Published private(set) var summaryMarkdown: String?
    @Published private var summaryJobs: Set<UUID> = []
    var isGeneratingSummary: Bool { currentSession.map { summaryJobs.contains($0.id) } ?? false }
    @Published private(set) var liveSummaryMessage: String?
    @Published private(set) var formattedDocumentMarkdown: String?
    @Published private(set) var isGeneratingDocument = false
    @Published private(set) var speakerTurns: [SpeakerTurn] = []
    @Published private(set) var isAnalyzingSpeakers = false
    @Published private(set) var speakerAnalysisMessage = "尚未分析说话人"
    @Published private(set) var isPostTranscribing = false
    @Published private(set) var postTranscriptionProgress: Double = 0
    @Published private(set) var postTranscriptionMessage = ""
    @Published private(set) var isOrganizingHistoricalTitles = false
    @Published private(set) var historicalTitleProgress: Double = 0
    @Published private(set) var historicalTitleMessage = ""
    @Published private(set) var historicalSyncPreview: [MeetingSession] = []
    @Published var historicalSyncPreviewPresented = false
    @Published var meetingTitle = ""
    @Published var userMessage: String?
    @Published var permissionIssue: PermissionIssue?
    @Published private(set) var microphonePermission: PermissionAuthorizationState = .notDetermined
    @Published private(set) var systemAudioPermission: PermissionAuthorizationState = .notDetermined

    var microphoneName: String { microphoneService.displayName }
    let modelSettings: ModelSettingsStore
    var isRecording: Bool { status == .recording }
    var isPaused: Bool { status == .paused }
    var canStart: Bool { !status.isActive && !isPostTranscribing }

    private static let sourceDefaultsKey = "defaultAudioSource"

    private let systemAudioService: AudioCaptureService
    private let microphoneService: AudioCaptureService
    private let repository: MeetingRepository
    private let permissionManager: PermissionManaging
    private let transcriptionService: RemoteRealtimeTranscriptionService
    private let postTranscriptionService: any PostRecordingTranscribing
    private let summaryClient: any SummaryClient
    private let documentFormattingClient: any DocumentFormattingClient
    private let speakerDiarizer: any SpeakerDiarizing
    private let audioMixer: any AudioMixing
    private let locationProvider: any MeetingLocationProviding
    private let miniPush: (any MeetingMinutesEnqueuing)?
    private let recordingTimeline = RecordingTimelineBuilder()
    private let recordingActivity = RecordingActivityMonitor()
    private var lastPersistedSegments: [TranscriptSegment] = []
    private var lastPersistedSessionID: UUID?
    private var systemAudioStarted = false
    private var microphoneStarted = false
    private var timer: Timer?
    private var accumulatedDuration: TimeInterval = 0
    private var currentRunStartedAt: TimeInterval?
    private var transcriptionRunning = false
    private var recordingASRCoverageStartedAtZero = false
    private var recordingASRHadGap = false
    private var liveSummaryTask: Task<Void, Never>?
    private var liveCoveredRows: [UUID: String] = [:]
    private var titleJobs: Set<UUID> = []
    private var mixingJobs: Set<UUID> = []
    private var documentSessionID: UUID?
    private var speakerAnalysisToken: UUID?
    private var speakerAnalysisTask: Task<Void, Never>?
    private var speakerPreview: (session: MeetingSession, result: SpeakerDiarizationResult, rows: [TranscriptSegment])?
    @Published private(set) var speakerPreviewMessage: String?
    private var speakerUndo: [TranscriptSegment]?
    private var segmentPlayer: AVPlayer?
    private var transcriptSaveTask: Task<Void, Never>?
    private var postTranscriptionTask: Task<Void, Never>?
    private var pendingMeetingRenameTask: Task<Void, Never>?
    private var pendingMeetingRename: (session: MeetingSession, title: String)?
    private var locationCaptureTask: Task<Void, Never>?
    private var settingsCancellables: Set<AnyCancellable> = []

    init(
        systemAudioService: AudioCaptureService,
        microphoneService: AudioCaptureService,
        repository: MeetingRepository,
        permissionManager: PermissionManaging,
        modelSettings: ModelSettingsStore = ModelSettingsStore(),
        transcriptionService: RemoteRealtimeTranscriptionService = RemoteRealtimeTranscriptionService(),
        postTranscriptionService: any PostRecordingTranscribing = PostRecordingTranscriptionService(),
        summaryClient: any SummaryClient = RemoteSummaryClient(),
        documentFormattingClient: any DocumentFormattingClient = RemoteDocumentFormattingClient(),
        speakerDiarizer: any SpeakerDiarizing = LocalSpeakerDiarizer(),
        audioMixer: any AudioMixing = AVFoundationOfflineAudioMixer(),
        locationProvider: any MeetingLocationProviding = MeetingLocationProvider(),
        miniPush: (any MeetingMinutesEnqueuing)? = nil
    ) {
        self.systemAudioService = systemAudioService
        self.microphoneService = microphoneService
        self.repository = repository
        self.permissionManager = permissionManager
        self.modelSettings = modelSettings
        self.transcriptionService = transcriptionService
        self.postTranscriptionService = postTranscriptionService
        self.summaryClient = summaryClient
        self.documentFormattingClient = documentFormattingClient
        self.speakerDiarizer = speakerDiarizer
        self.audioMixer = audioMixer
        self.locationProvider = locationProvider
        self.miniPush = miniPush

        if
            let savedValue = UserDefaults.standard.string(forKey: Self.sourceDefaultsKey),
            let savedSelection = AudioSourceSelection(rawValue: savedValue)
        {
            sourceSelection = savedSelection
        } else {
            sourceSelection = .both
        }

        configureCallbacks()
        observeRuntimeModelConfiguration()
        reloadRecentSessions()
        refreshPermissionStates()
    }

    func startRecording() async {
        guard canStart else { return }
        guard saveMeetingAudio || (modelSettings.asrEnabled && modelSettings.asrIsConfigured) else {
            userMessage = "仅保留文字模式需要先配置并开启自动转写；否则没有可保留的会议内容。请开启转写，或打开“保存会议音频”。"
            return
        }

        leaveSpeakerAnalysis()
        status = .preparing
        userMessage = nil
        permissionIssue = nil
        elapsedTime = 0
        accumulatedDuration = 0
        systemLevel = 0
        microphoneLevel = 0
        transcriptSegments = []
        summaryMarkdown = nil
        liveSummaryTask?.cancel()
        liveSummaryTask = nil
        liveCoveredRows = [:]
        liveSummaryMessage = nil
        formattedDocumentMarkdown = nil
        speakerTurns = []
        speakerAnalysisMessage = "录音完成后分析说话人"
        transcriptionActivity = "准备转写…"
        transcriptionRunning = false
        recordingASRCoverageStartedAtZero = false
        recordingASRHadGap = false
        systemAudioStarted = false
        microphoneStarted = false
        recordingTimeline.reset()

        let title = resolvedMeetingTitle()
        var warnings: [String] = []

        do {
            var session = try repository.createSession(
                title: title,
                sourceSelection: sourceSelection
            )
            session.retainAudio = saveMeetingAudio
            session.transcriptionComplete = false
            session.audioCleanupState = saveMeetingAudio ? nil : .pending
            session.audioCleanupMessage = saveMeetingAudio ? nil : "临时音频用于转写和说话人分析；成功保存完整文字后清除。"
            try repository.save(session)
            currentSession = session
            beginLocationCapture(for: session.id)

            // Resolve all potentially interactive permission prompts before either
            // recorder starts. This prevents one source from running for several
            // seconds while the user is still answering the other source's prompt.
            var microphoneAllowed = true
            if sourceSelection.microphoneEnabled {
                microphoneAllowed = await permissionManager.requestPermission(for: .microphone)
                microphonePermission = microphoneAllowed ? .authorized : .denied
                if !microphoneAllowed {
                    session.microphoneAudioURL = nil
                    permissionIssue = PermissionIssue(
                        kind: .microphone,
                        detail: "用于单独录制你在会议中的发言。开启后重新开始录音即可。"
                    )
                    warnings.append("麦克风未录制：缺少麦克风权限。")
                }
            }

            recordingTimeline.beginActivePeriod(logicalStart: 0)

            if sourceSelection.systemAudioEnabled, let url = session.systemAudioURL {
                let passiveStatus = permissionManager.authorizationStatus(for: .systemAudio)
                if passiveStatus == .authorized {
                    do {
                        try await systemAudioService.start(outputURL: url)
                        systemAudioStarted = true
                        systemAudioPermission = .authorized
                    } catch {
                        session.systemAudioURL = nil
                        let failure = SystemAudioFailure(error: error)
                        if failure.isPermissionRelated {
                            systemAudioPermission = .denied
                            permissionIssue = PermissionIssue(kind: .systemAudio, detail: failure.recoverySuggestion)
                        }
                        warnings.append(failure.userMessage)
                    }
                } else {
                    let granted = await permissionManager.requestPermission(for: .systemAudio)
                    session.systemAudioURL = nil
                    permissionIssue = PermissionIssue(
                        kind: .systemAudio,
                        detail: granted
                            ? "权限已提交给 macOS。请完全退出 MinuteFlow 后重新打开，再开始录音。"
                            : "请在系统设置中允许当前这一个 MinuteFlow.app，然后完全退出并重新打开。"
                    )
                    systemAudioPermission = granted ? .restartRequired : .denied
                    warnings.append(granted
                        ? "系统声音权限已授予，但需要重新启动应用后生效。"
                        : "系统声音未录制：当前应用身份尚未获得权限。")
                }
            }

            if sourceSelection.microphoneEnabled, microphoneAllowed, let url = session.microphoneAudioURL {
                do {
                    try await microphoneService.start(outputURL: url)
                    microphoneStarted = true
                    microphonePermission = .authorized
                } catch {
                    session.microphoneAudioURL = nil
                    warnings.append("麦克风未能启动：\(error.localizedDescription)")
                }
            }

            guard systemAudioStarted || microphoneStarted else {
                recordingTimeline.endActivePeriod()
                if transcriptionRunning {
                    _ = await transcriptionService.finish()
                    transcriptionRunning = false
                }
                session.recordingStatus = .failed
                session.updatedAt = Date()
                try? repository.save(session)
                currentSession = session
                status = .failed
                userMessage = warnings.joined(separator: "\n")
                return
            }

            session.recordingStatus = .recording
            session.updatedAt = Date()
            try repository.save(session)
            currentSession = session
            status = .recording
            silencePausePresented = false
            recordingActivity.reset()
            currentRunStartedAt = ProcessInfo.processInfo.systemUptime
            startTimer()
            startTranscriptionIfConfigured(timelineOffset: 0)

            if !warnings.isEmpty {
                userMessage = warnings.joined(separator: "\n") + "\n另一路录音仍在继续。"
            }
        } catch {
            await stopActiveServices()
            recordingTimeline.endActivePeriod()
            if transcriptionRunning {
                _ = await transcriptionService.finish()
                transcriptionRunning = false
            }
            status = .failed
            userMessage = "无法创建会议录音：\(error.localizedDescription)"
        }
    }

    func pauseRecording() {
        guard status == .recording else { return }
        updateElapsedTime()
        currentRunStartedAt = nil
        if systemAudioStarted { systemAudioService.pause() }
        if microphoneStarted { microphoneService.pause() }
        if transcriptionRunning {
            transcriptionService.splitCurrentUtterances(reason: .userPause)
        }
        let timelineDuration = recordingTimeline.endActivePeriod()
        accumulatedDuration = timelineDuration > 0 ? timelineDuration : elapsedTime
        elapsedTime = accumulatedDuration
        status = .paused
        systemLevel = 0
        microphoneLevel = 0
        updateSessionStatus(.paused)
    }

    func resumeRecording() {
        guard status == .paused else { return }
        silencePausePresented = false
        userMessage = nil
        recordingActivity.reset()
        recordingTimeline.beginActivePeriod(logicalStart: accumulatedDuration)
        if systemAudioStarted { systemAudioService.resume() }
        if microphoneStarted { microphoneService.resume() }
        currentRunStartedAt = ProcessInfo.processInfo.systemUptime
        status = .recording
        updateSessionStatus(.recording)
    }

    func stopRecording() async {
        guard status == .recording || status == .paused else { return }
        silencePausePresented = false
        updateElapsedTime()
        timer?.invalidate()
        timer = nil
        currentRunStartedAt = nil
        status = .saving
        updateSessionStatus(.saving)
        liveSummaryTask?.cancel()
        liveSummaryTask = nil
        transcriptSaveTask?.cancel()
        transcriptSaveTask = nil

        await stopActiveServices()
        let recordingEndedAt = Date()
        let tailStartedAt = ContinuousClock.now
        let timelineDuration = recordingTimeline.endActivePeriod()
        if timelineDuration > 0 {
            elapsedTime = timelineDuration
            accumulatedDuration = timelineDuration
        }

        if transcriptionRunning {
            transcriptionActivity = "正在完成剩余片段…"
            let completed = await transcriptionService.finish()
            for segment in completed {
                if let index = transcriptSegments.firstIndex(where: { $0.id == segment.id }) {
                    transcriptSegments[index] = segment
                } else { transcriptSegments.append(segment) }
            }
            transcriptionRunning = false
        }
        transcriptSegments.removeAll { !$0.isFinal }
        transcriptSegments.sort { $0.startTime < $1.startTime }

        if var session = currentSession {
            session.endTime = recordingEndedAt
            session.duration = elapsedTime
            session.recordingStatus = .completed
            session.transcriptionComplete = recordingASRCoverageStartedAtZero && !recordingASRHadGap
                && transcriptionService.completionIsSafeToDiscardAudio
            if session.sourceSelection == .both {
                session.mixState = .queued
            }
            session.updatedAt = Date()
            do {
                // Checkpoint metadata first so the repository also emits the
                // readable, anchored export on this final write.
                try repository.save(session)
                if !transcriptSegments.isEmpty {
                    session.transcriptFileURL = try repository.saveTranscript(
                        transcriptSegments.sorted { $0.startTime < $1.startTime },
                        sessionID: session.id
                    )
                    lastPersistedSessionID = session.id
                    lastPersistedSegments = transcriptSegments.filter(\.isFinal)
                }
                try repository.save(session)
                currentSession = session
                Logger(subsystem: "com.minuteflow.app", category: "performance").info("stop-to-transcript \(String(describing: tailStartedAt.duration(to: .now)), privacy: .public)")
                if session.sourceSelection == .both { mixingJobs.insert(session.id) }
                scheduleMeetingTextProducts(session, rows: transcriptSegments)

                if session.sourceSelection == .both {
                    transcriptionActivity = "正在生成完整回放…"
                    session = await generateCompletePlayback(for: session)
                    if let current = currentSession, current.id == session.id {
                        session.summaryFileURL = current.summaryFileURL
                        session.summaryGenerationError = current.summaryGenerationError
                    }
                    try repository.save(session)
                    currentSession = session
                    mixingJobs.remove(session.id)
                }

                status = .completed
                if session.mixState == .ready || session.mixState == .degraded {
                    userMessage = transcriptSegments.isEmpty
                        ? "原始分轨和完整回放已安全保存；本次没有生成逐字稿。"
                        : "原始分轨、完整回放和逐字稿已安全保存。"
                } else if session.sourceSelection == .both, session.mixState == .failed {
                    userMessage = "原始分轨已安全保存，但完整回放暂未生成。\n\(session.mixMessage ?? "可以继续播放原始分轨。")"
                } else {
                    userMessage = transcriptSegments.isEmpty
                        ? "录音已安全保存；本次没有生成逐字稿。"
                        : "录音和逐字稿已安全保存。"
                }
                if let warning = sourceHealthWarning(for: session) {
                    userMessage = (userMessage ?? "录音已保存。") + "\n" + warning
                }
                if let warning = Self.generationWarning(for: session) {
                    userMessage = (userMessage ?? "录音已保存。") + "\n" + warning
                }
                transcriptionActivity = transcriptSegments.isEmpty
                    ? "录音完成 · 尚无逐字稿"
                    : "逐字稿已保存"
                if !session.keepsAudio {
                    userMessage = session.audioCleanupMessage
                    if let warning = Self.generationWarning(for: session) {
                        userMessage = (userMessage ?? "文字已保存。") + "\n" + warning
                    }
                }
                reloadRecentSessions()
                if !transcriptSegments.isEmpty { startSpeakerAnalysis(preview: false) }

            } catch {
                mixingJobs.remove(session.id)
                currentSession = session
                status = .failed
                userMessage = "音频已停止，但会议信息保存失败：\(error.localizedDescription)"
            }
        } else {
            status = .completed
        }
    }

    func finishActiveWorkForTermination() async {
        while status == .preparing {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if status == .recording || status == .paused {
            await stopRecording()
        }
        while status == .saving {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func openPermissionSettings() {
        guard let permissionIssue else { return }
        permissionManager.openSettings(for: permissionIssue.kind)
    }

    func openPermissionSettings(_ kind: PermissionKind) {
        permissionManager.openSettings(for: kind)
    }

    func refreshPermissionStates() {
        microphonePermission = permissionManager.authorizationStatus(for: .microphone)
        systemAudioPermission = permissionManager.authorizationStatus(for: .systemAudio)
    }

    func verifyPermissionStates() async {
        microphonePermission = await permissionManager.verifyPermission(for: .microphone)
        systemAudioPermission = await permissionManager.verifyPermission(for: .systemAudio)
    }

    func requestPermission(_ kind: PermissionKind) async {
        let granted = await permissionManager.requestPermission(for: kind)
        refreshPermissionStates()
        if kind == .systemAudio, granted, systemAudioPermission != .authorized {
            systemAudioPermission = .restartRequired
        }
        if !granted || permissionManager.authorizationStatus(for: kind) != .authorized {
            permissionIssue = PermissionIssue(
                kind: kind,
                detail: kind == .systemAudio
                    ? "开启后必须完全退出并重新打开 MinuteFlow，macOS 才会让当前应用使用录屏与系统音频权限。"
                    : "用于录制你的发言；开启后可以立即重新测试。"
            )
        }
    }

    func openCurrentSessionFolder() {
        guard let currentSession else { return }
        openSessionFolder(currentSession)
    }

    func openSessionFolder(_ session: MeetingSession) {
        NSWorkspace.shared.activateFileViewerSelecting([repository.sessionDirectory(for: session.id)])
    }

    func revealTranscriptInFinder() {
        guard let id = currentSession?.id else { return }
        let readable = repository.sessionDirectory(for: id).appending(path: "逐字稿.md")
        revealInFinder(FileManager.default.fileExists(atPath: readable.path) ? readable : repository.transcriptMarkdownURL(for: id), sessionID: id)
    }

    func revealSummaryInFinder() {
        guard let id = currentSession?.id else { return }
        let final = repository.summaryMarkdownURL(for: id)
        revealInFinder(FileManager.default.fileExists(atPath: final.path) ? final : liveSummaryURL(id), sessionID: id)
    }

    func exportMeetingDocuments() {
        guard let session = currentSession, !status.isActive, !isPostTranscribing else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do {
            let output = try repository.exportMeetingDocuments(session, to: parent)
            NSWorkspace.shared.activateFileViewerSelecting([output])
        } catch { userMessage = "未导出：\(error.localizedDescription)" }
    }

    func revealFormattedDocumentInFinder() {
        guard let id = currentSession?.id else { return }
        revealInFinder(repository.formattedDocumentURL(for: id), sessionID: id)
    }

    func openAudioFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    private func revealInFinder(_ url: URL, sessionID: UUID) {
        let target = FileManager.default.fileExists(atPath: url.path)
            ? url
            : repository.sessionDirectory(for: sessionID)
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func retryCompletePlayback(sessionID: UUID) async {
        guard !status.isActive else {
            userMessage = "请先完成当前录音，再重新生成完整回放。"
            return
        }
        guard var session = (currentSession?.id == sessionID ? currentSession : nil)
            ?? recentSessions.first(where: { $0.id == sessionID }) else { return }
        guard mixingJobs.insert(sessionID).inserted else { return }
        defer { mixingJobs.remove(sessionID) }

        let sourceURLs: [(TranscriptSource, URL)] = [
            session.systemAudioURL.map { (.system, $0) },
            session.microphoneAudioURL.map { (.microphone, $0) }
        ].compactMap { $0 }
        .filter { FileManager.default.fileExists(atPath: $0.1.path) }
        guard !sourceURLs.isEmpty else {
            userMessage = "找不到可读取的原始分轨，无法重新生成完整回放。"
            return
        }

        let manifest = (try? Data(contentsOf: repository.mixManifestURL(for: session.id)))
            .flatMap { try? JSONDecoder().decode(AudioMixTimelineManifest.self, from: $0) }
        let epochsBySource = Dictionary(uniqueKeysWithValues: (manifest?.tracks ?? []).map { ($0.source, $0.epochs) })
        let inputs = sourceURLs.map { source, url in
            AudioMixInput(source: source, url: url, epochs: epochsBySource[source] ?? [])
        }

        session.mixState = .processing
        session.mixMessage = manifest == nil
            ? "正在按原始文件起点近似生成完整回放。"
            : "正在按录音时间轴重新生成完整回放。"
        session.mixUpdatedAt = Date()
        try? repository.save(session)
        if currentSession?.id == sessionID { currentSession = session }

        do {
            let result = try await audioMixer.mix(AudioMixRequest(
                inputs: inputs,
                outputURL: repository.mixedAudioURL(for: session.id),
                expectedDuration: session.duration
            ))
            session.mixedAudioURL = result.outputURL
            session.mixState = result.degraded ? .degraded : .ready
            session.mixMessage = result.degraded
                ? "完整回放仅包含成功录制的声音来源；原始分轨均已保留。"
                : "完整回放已重新生成。"
            userMessage = "完整回放已重新生成。"
        } catch {
            session.mixedAudioURL = nil
            session.mixState = .failed
            session.mixMessage = "重新生成失败：\(error.localizedDescription) 原始分轨未受影响。"
            userMessage = session.mixMessage
        }
        session.mixUpdatedAt = Date()
        session.updatedAt = Date()
        if let latest = sessionForTextProduct(sessionID) {
            session.summaryFileURL = latest.summaryFileURL
            session.summaryGenerationError = latest.summaryGenerationError
        }
        try? repository.save(session)
        if currentSession?.id == sessionID { currentSession = session }
        reloadRecentSessions()
    }

    func renameCurrentMeeting() {
        if pendingMeetingRename != nil {
            commitPendingMeetingRename()
            return
        }
        guard let session = currentSession, !status.isActive else { return }
        renameSession(session, to: meetingTitle)
    }

    func scheduleCurrentMeetingRename() {
        guard let session = currentSession, !status.isActive else { return }
        let requestedTitle = meetingTitle
        pendingMeetingRename = (session, requestedTitle)
        pendingMeetingRenameTask?.cancel()
        pendingMeetingRenameTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(650))
            } catch {
                return
            }
            self?.commitPendingMeetingRename()
        }
    }

    func commitPendingMeetingRename() {
        pendingMeetingRenameTask?.cancel()
        pendingMeetingRenameTask = nil
        guard let request = pendingMeetingRename else { return }
        pendingMeetingRename = nil
        renameSession(request.session, to: request.title)
    }

    func renameSession(_ original: MeetingSession, to newTitle: String) {
        if pendingMeetingRename?.session.id == original.id {
            pendingMeetingRenameTask?.cancel()
            pendingMeetingRenameTask = nil
            pendingMeetingRename = nil
        }
        guard !isPostTranscribing, !isAnalyzingSpeakers, !mixingJobs.contains(original.id) else {
            userMessage = "正在处理会议文件，请完成后再重命名，避免文件路径改变。"
            if currentSession?.id == original.id { meetingTitle = currentSession?.title ?? original.title }
            return
        }
        let original = currentSession?.id == original.id ? (currentSession ?? original) : original
        guard !status.isActive || currentSession?.id != original.id else {
            userMessage = "录音进行中，结束保存后才能重命名这条会议。"
            return
        }
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            if currentSession?.id == original.id {
                meetingTitle = original.title
            }
            userMessage = "会议名称不能为空，已恢复原名称。"
            return
        }
        guard title != original.title else {
            if currentSession?.id == original.id {
                meetingTitle = original.title
            }
            return
        }
        do {
            var session = try repository.renameSession(original, to: String(title.prefix(100)))
            session.titleWasAutomaticallyGenerated = false
            try repository.save(session)
            enqueueMeetingText(session)
            if currentSession?.id == session.id {
                currentSession = session
                meetingTitle = session.title
            }
            reloadRecentSessions()
            userMessage = "会议和对应文件夹已同步重命名。"
        } catch {
            if currentSession?.id == original.id {
                meetingTitle = original.title
            }
            userMessage = "会议名称保存失败：\(error.localizedDescription)"
        }
    }

    func organizeHistoricalMeetingTitles() async {
        guard !status.isActive, !isOrganizingHistoricalTitles else { return }
        guard
            modelSettings.summaryIsConfigured,
            let endpoint = modelSettings.resolvedSummaryEndpoint
        else {
            userMessage = "请先在设置 → AI 服务中配置并测试文本模型。"
            return
        }

        let candidates = recentSessions.filter { $0.title.hasPrefix("未命名会议 ") }
        guard !candidates.isEmpty else {
            userMessage = "现有会议都已经有主题。"
            return
        }

        isOrganizingHistoricalTitles = true
        historicalTitleProgress = 0
        var renamedCount = 0
        var skippedCount = 0
        var failedCount = 0
        defer { isOrganizingHistoricalTitles = false }

        for (index, original) in candidates.enumerated() {
            historicalTitleMessage = "正在整理 \(index + 1)/\(candidates.count)：\(original.title)"
            var evidence = (try? repository.loadTranscript(sessionID: original.id))?.filter(\.isFinal) ?? []
            if evidence.isEmpty,
               let summary = try? repository.loadSummary(sessionID: original.id),
               !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                evidence = [TranscriptSegment(
                    startTime: 0,
                    endTime: original.duration,
                    text: summary,
                    source: .mixed,
                    isFinal: true
                )]
            }
            guard !evidence.isEmpty else {
                skippedCount += 1
                historicalTitleProgress = Double(index + 1) / Double(candidates.count)
                continue
            }

            do {
                let response = try await summaryClient.summarize(
                    title: original.title,
                    segments: Self.representativeTitleEvidence(evidence),
                    configuration: SummaryConfiguration(
                        endpoint: endpoint,
                        model: modelSettings.summaryModel,
                        apiKey: modelSettings.activeAPIKey,
                        prompt: "请只输出一个准确、具体的中文会议主题，不要解释、不要 Markdown、不要日期。长度 6 到 20 个汉字，必须基于内容，不得编造。"
                    )
                )
                guard let title = Self.cleanedAutomaticTitle(response) else {
                    failedCount += 1
                    historicalTitleProgress = Double(index + 1) / Double(candidates.count)
                    continue
                }
                guard let latest = sessionForTextProduct(original.id), latest.title == original.title,
                      !titleJobs.contains(original.id), !mixingJobs.contains(original.id),
                      !(currentSession?.id == original.id && (isAnalyzingSpeakers || isPostTranscribing)) else {
                    skippedCount += 1
                    historicalTitleProgress = Double(index + 1) / Double(candidates.count)
                    continue
                }
                var renamed = try repository.renameSession(latest, to: title)
                renamed.titleWasAutomaticallyGenerated = true
                try repository.save(renamed)

                if currentSession?.id == renamed.id {
                    currentSession = renamed
                    meetingTitle = renamed.title
                }
                renamedCount += 1
            } catch {
                failedCount += 1
            }
            historicalTitleProgress = Double(index + 1) / Double(candidates.count)
        }

        reloadRecentSessions()
        historicalTitleMessage = "整理完成：已命名 \(renamedCount) 场，缺少文字依据 \(skippedCount) 场，失败 \(failedCount) 场。"
        userMessage = historicalTitleMessage
    }

    func selectSession(_ session: MeetingSession) {
        commitPendingMeetingRename()
        guard !isPostTranscribing else {
            userMessage = "正在事后转写当前会议；完成或取消后再切换会议。"
            return
        }
        guard !status.isActive else {
            userMessage = "录音进行中，暂时不能切换会议。"
            return
        }
        transcriptSaveTask?.cancel()
        transcriptSaveTask = nil
        persistCurrentTranscript()
        leaveSpeakerAnalysis()
        currentSession = session
        meetingTitle = session.title
        status = session.recordingStatus.isActive ? .interrupted : session.recordingStatus
        elapsedTime = session.duration
        transcriptSegments = (try? repository.loadTranscript(sessionID: session.id)) ?? []
        // Loaded content is already saved. Merely viewing or leaving a meeting
        // must not rewrite its transcript or advance its modification date.
        lastPersistedSessionID = session.id
        lastPersistedSegments = transcriptSegments.filter(\.isFinal)
        summaryMarkdown = try? repository.loadSummary(sessionID: session.id)
        liveSummaryMessage = nil
        if summaryMarkdown == nil, let draft = try? String(contentsOf: liveSummaryURL(session.id), encoding: .utf8) {
            summaryMarkdown = draft
            liveSummaryMessage = "会中草稿 · 最终纪要尚未生成"
        }
        formattedDocumentMarkdown = try? repository.loadFormattedDocument(sessionID: session.id)
        if let diarization = try? repository.loadDiarization(sessionID: session.id) {
            speakerTurns = diarization.turns
            speakerAnalysisMessage = "本机分出 \(diarization.speakerCount) 个候选组；待确认 \(transcriptSegments.filter { $0.speakerID == nil }.count) 段"
        } else {
            speakerTurns = []
            speakerAnalysisMessage = "尚未分析说话人"
        }
        transcriptionActivity = transcriptSegments.isEmpty ? "尚无逐字稿" : "已载入逐字稿"
        userMessage = Self.generationWarning(for: session)
    }

    func prepareNewRecording() {
        commitPendingMeetingRename()
        guard !isPostTranscribing else {
            userMessage = "正在事后转写当前会议；完成或取消后再新建录音。"
            return
        }
        guard !status.isActive else {
            userMessage = "当前录音仍在进行，请先停止并保存。"
            return
        }
        transcriptSaveTask?.cancel()
        transcriptSaveTask = nil
        persistCurrentTranscript()
        leaveSpeakerAnalysis()
        currentSession = nil
        meetingTitle = ""
        transcriptSegments = []
        summaryMarkdown = nil
        formattedDocumentMarkdown = nil
        speakerTurns = []
        speakerAnalysisMessage = "尚未分析说话人"
        elapsedTime = 0
        status = .idle
        transcriptionActivity = "未开始转写"
        userMessage = nil
    }

    var canPostTranscribeCurrentMeeting: Bool {
        guard
            !status.isActive,
            !isPostTranscribing,
            let session = currentSession,
            let (_, source) = postTranscriptionAudio(for: session),
            modelSettings.asrIsConfigured
        else { return false }
        if let complete = session.transcriptionComplete { return !complete }
        if (session.postTranscriptionCompletedDuration ?? 0) >= max(0, session.duration - 1) {
            return false
        }
        let completedTime = transcriptSegments
            .filter { $0.isFinal && $0.source == source }
            .map(\.endTime)
            .max() ?? 0
        return completedTime < max(0, session.duration - 1)
    }

    var shouldOfferPostTranscription: Bool {
        guard
            !status.isActive,
            let session = currentSession,
            let (_, source) = postTranscriptionAudio(for: session)
        else { return false }
        if let complete = session.transcriptionComplete { return !complete }
        if (session.postTranscriptionCompletedDuration ?? 0) >= max(0, session.duration - 1) {
            return false
        }
        let completedTime = transcriptSegments
            .filter { $0.isFinal && $0.source == source }
            .map(\.endTime)
            .max() ?? 0
        return completedTime < max(0, session.duration - 1)
    }

    var postTranscriptionButtonTitle: String {
        if currentSession?.transcriptionComplete == false && !transcriptSegments.isEmpty { return "从头补全（保留旧稿）" }
        if transcriptSegments.isEmpty { return "转写这段录音" }
        return transcriptSegments.contains(where: { $0.source == .mixed })
            ? "继续事后转写"
            : "补全整段录音"
    }

    func startPostRecordingTranscription() {
        guard !status.isActive, !isPostTranscribing, !isAnalyzingSpeakers else { return }
        if let id = currentSession?.id, mixingJobs.contains(id) { return }
        guard
            modelSettings.asrIsConfigured,
            let endpoint = modelSettings.resolvedASREndpoint
        else {
            userMessage = "请先在设置 → AI 服务中配置并测试语音识别模型。"
            return
        }
        guard
            let session = currentSession,
            let (audioURL, source) = postTranscriptionAudio(for: session)
        else {
            userMessage = PostTranscriptionError.noSavedAudio.localizedDescription
            return
        }

        let requestSessionID = session.id
        let fullRepair = session.transcriptionComplete == false
        if fullRepair, protectLegacySpeakerNames(transcriptSegments, in: session).contains(where: { $0.speakerAttribution == .manual }) {
            userMessage = "本场已有手工说话人修正。为避免用整段重转写覆盖它，保留现有逐字稿和音频。"
            return
        }
        leaveSpeakerAnalysis()
        let previousSegments = transcriptSegments
        let resumeTime = fullRepair ? 0 : (transcriptSegments
            .filter { $0.isFinal && $0.source == source }
            .map(\.endTime)
            .max() ?? 0)
        do {
            var preparing = session
            preparing.transcriptionComplete = false
            preparing.postTranscriptionCompletedAt = nil
            preparing.postTranscriptionCompletedDuration = nil
            try repository.save(preparing)
            currentSession = preparing
            if fullRepair { transcriptSegments = [] }
        } catch { userMessage = "无法保全旧稿，未开始补全：\(error.localizedDescription)"; return }
        let collector = PostTranscriptCollector()
        let configuration = ASRConfiguration(
            transport: modelSettings.detectedASRTransport,
            endpoint: endpoint,
            model: modelSettings.asrModel,
            apiKey: modelSettings.activeAPIKey,
            language: modelSettings.transcriptionLanguage
        )

        isPostTranscribing = true
        postTranscriptionProgress = session.duration > 0 ? min(1, resumeTime / session.duration) : 0
        postTranscriptionMessage = resumeTime > 0
            ? "从 \(DurationFormatter.string(from: resumeTime)) 继续转写…"
            : "正在分析录音并按说话停顿分段…"
        userMessage = nil

        postTranscriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.postTranscriptionService.transcribe(
                    audioURL: audioURL,
                    sessionID: requestSessionID,
                    source: source,
                    startingAt: resumeTime,
                    configuration: configuration,
                    maximumChunkDuration: self.modelSettings.maximumChunkDuration,
                    onSegment: { [weak self] segment in
                        collector.append(segment)
                        Task { @MainActor [weak self] in
                            guard
                                let self,
                                self.currentSession?.id == requestSessionID,
                                self.isPostTranscribing,
                                !self.transcriptSegments.contains(where: { $0.id == segment.id })
                            else { return }
                            self.transcriptSegments.append(segment)
                            self.transcriptSegments.sort { $0.startTime < $1.startTime }
                            if !fullRepair { self.persistCurrentTranscript() }
                        }
                    },
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard self?.currentSession?.id == requestSessionID else { return }
                            self?.postTranscriptionProgress = progress.fraction
                            self?.postTranscriptionMessage =
                                "已转写 \(progress.completedChunks)/\(progress.totalChunks) 段 · \(DurationFormatter.string(from: progress.completedTime))"
                        }
                    }
                )
                try Task.checkCancellation()
                guard self.currentSession?.id == requestSessionID else { return }
                self.mergePostSegments(collector.snapshot())
                if var updated = self.currentSession {
                    guard !self.transcriptSegments.isEmpty else { throw TranscriptMarkdown.Failure.malformed }
                    updated.transcriptFileURL = try self.repository.saveTranscript(self.transcriptSegments, sessionID: updated.id)
                    let sourceCount = [updated.systemAudioURL, updated.microphoneAudioURL].compactMap { $0 }.count
                    let allCapturedSources = sourceCount <= 1 || (source == .mixed && updated.mixState == .ready)
                    updated.transcriptionComplete = resumeTime == 0 && allCapturedSources && !self.transcriptSegments.isEmpty
                    updated.recordingStatus = .completed
                    updated.postTranscriptionCompletedAt = Date()
                    updated.postTranscriptionCompletedDuration = updated.duration
                    updated.speakerAnalysisCompleted = false
                    try self.repository.save(updated)
                    self.currentSession = updated
                    self.lastPersistedSessionID = updated.id
                    self.lastPersistedSegments = self.transcriptSegments.filter(\.isFinal)
                    self.enqueueMeetingText(updated)
                    self.scheduleMeetingTextProducts(updated, rows: self.transcriptSegments)
                }
                self.postTranscriptionProgress = 1
                self.postTranscriptionMessage = "整段录音转写完成"
                self.transcriptionActivity = "事后逐字稿已保存"
                self.userMessage = self.currentSession?.keepsAudio == false
                    ? self.currentSession?.audioCleanupMessage : "事后转写结果和说话人处理状态已保存。"
                self.reloadRecentSessions()
            } catch is CancellationError {
                if fullRepair { self.transcriptSegments = previousSegments }
                else { self.mergePostSegments(collector.snapshot()); self.persistCurrentTranscript() }
                self.postTranscriptionMessage = "已取消；保留已落盘逐字稿与重试音频"
                self.userMessage = "事后转写已取消。"
            } catch {
                if fullRepair { self.transcriptSegments = (try? self.repository.loadTranscript(sessionID: requestSessionID)) ?? previousSegments }
                else { self.mergePostSegments(collector.snapshot()); self.persistCurrentTranscript() }
                self.postTranscriptionMessage = "转写中断；保留已落盘逐字稿与重试音频"
                self.userMessage = "事后转写未完成：\(error.localizedDescription)"
            }
            self.isPostTranscribing = false
            self.postTranscriptionTask = nil
            if self.postTranscriptionProgress == 1, self.currentSession?.id == requestSessionID {
                self.startSpeakerAnalysis(preview: false)
            }
        }
    }

    func cancelPostRecordingTranscription() {
        postTranscriptionTask?.cancel()
    }

    func deleteSession(_ session: MeetingSession) {
        guard !isPostTranscribing, !isAnalyzingSpeakers, !summaryJobs.contains(session.id),
              !titleJobs.contains(session.id), !mixingJobs.contains(session.id),
              !isOrganizingHistoricalTitles else {
            userMessage = "正在处理会议文件，请完成或取消任务后再删除。"
            return
        }
        if status.isActive, currentSession?.id == session.id {
            userMessage = "请先停止当前录音，再删除这条会议记录。"
            return
        }
        do {
            try repository.deleteSession(id: session.id)
            if currentSession?.id == session.id {
                currentSession = nil
                transcriptSegments = []
                summaryMarkdown = nil
                formattedDocumentMarkdown = nil
                speakerTurns = []
                speakerAnalysisMessage = "尚未分析说话人"
                elapsedTime = 0
                status = .idle
            }
            reloadRecentSessions()
            userMessage = "会议记录及其录音文件已删除。"
        } catch {
            userMessage = "删除失败：\(error.localizedDescription)"
        }
    }

    func generateSummary() async {
        guard !status.isActive, !isPostTranscribing, let session = currentSession else { return }
        await saveFinalSummary(session, rows: transcriptSegments)
    }

    private func liveSummaryURL(_ id: UUID) -> URL {
        repository.sessionDirectory(for: id).appending(path: "会议纪要-实时.md")
    }

    private func summaryConfiguration(prompt: String) -> SummaryConfiguration? {
        guard modelSettings.summaryIsConfigured, let endpoint = modelSettings.resolvedSummaryEndpoint else { return nil }
        return SummaryConfiguration(endpoint: endpoint, model: modelSettings.summaryModel,
                                    apiKey: modelSettings.activeAPIKey, prompt: prompt)
    }

    private func scheduleLiveSummary() {
        guard (status == .recording || status == .paused), modelSettings.automaticSummary,
              modelSettings.summaryIsConfigured, let session = currentSession, liveSummaryTask == nil else { return }
        let id = session.id
        liveSummaryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var attempted: [UUID: String] = [:]
            defer {
                if !Task.isCancelled {
                    self.liveSummaryTask = nil
                    if !attempted.isEmpty, self.transcriptSegments.contains(where: {
                        let text = $0.normalizedText ?? $0.text
                        return $0.isFinal && self.liveCoveredRows[$0.id] != text && attempted[$0.id] != text
                    }) { self.scheduleLiveSummary() }
                }
            }
            do {
                guard self.currentSession?.id == id, (self.status == .recording || self.status == .paused),
                      self.modelSettings.automaticSummary else { return }
                let delta = self.transcriptSegments.filter { $0.isFinal && self.liveCoveredRows[$0.id] != ($0.normalizedText ?? $0.text) }
                guard !delta.isEmpty else { return }
                if !self.liveCoveredRows.isEmpty { try await Task.sleep(for: .seconds(10)) }
                guard self.currentSession?.id == id, self.status == .recording || self.status == .paused else { return }
                let current = self.transcriptSegments.filter { $0.isFinal && self.liveCoveredRows[$0.id] != ($0.normalizedText ?? $0.text) }
                guard !current.isEmpty else { return }
                let prompt = "更新会中草稿：仅用本批新增发言，以简短列表写新增议题、决定或待确认事项。不要重写之前的草稿或编造。"
                guard let config = self.summaryConfiguration(prompt: prompt) else { return }
                for row in current { attempted[row.id] = row.normalizedText ?? row.text }
                self.liveSummaryMessage = "正在更新会中纪要…"
                let fragment = try await self.summaryClient.summarize(title: session.title, segments: current, configuration: config)
                try Task.checkCancellation()
                guard self.currentSession?.id == id, (self.status == .recording || self.status == .paused) else { return }
                let url = self.liveSummaryURL(id)
                guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else { throw AudioRetentionCleanup.Failure.unsafePath }
                let through = DurationFormatter.string(from: self.transcriptSegments.filter { attempted[$0.id] != nil || self.liveCoveredRows[$0.id] != nil }.map(\.endTime).max() ?? 0)
                let block = "### 处理到 \(through)（不表示前段无缺口）\n\n\(fragment)"
                let markdown = [self.summaryMarkdown, block].compactMap { $0 }.joined(separator: "\n\n")
                try Data(("# 会中纪要（草稿）\n\n" + markdown + "\n").utf8).write(to: url, options: .atomic)
                self.summaryMarkdown = markdown
                self.liveCoveredRows.merge(attempted) { _, new in new }
                self.liveSummaryMessage = "会中草稿 · 会后另存最终纪要"
            } catch is CancellationError { return }
            catch {
                if !Task.isCancelled, self.currentSession?.id == id {
                    self.liveSummaryMessage = "会中纪要未更新：\(self.safeGenerationError(error))"
                }
            }
        }
    }

    private func sessionForTextProduct(_ id: UUID) -> MeetingSession? {
        if let currentSession, currentSession.id == id { return currentSession }
        return recentSessions.first { $0.id == id }
    }

    private func saveFinalSummary(_ original: MeetingSession, rows: [TranscriptSegment]) async {
        let final = rows.filter(\.isFinal)
        guard !final.isEmpty, !summaryJobs.contains(original.id) else { return }
        guard let config = summaryConfiguration(prompt: modelSettings.summaryPrompt + "\n\n以下为必须遵守的输出契约，其格式优先：\n" + MeetingMinutesDocument.prompt) else {
            if currentSession?.id == original.id { userMessage = "请先在设置 → AI 服务中配置文本模型。" }
            return
        }
        summaryJobs.insert(original.id)
        defer { summaryJobs.remove(original.id) }
        do {
            let startedAt = ContinuousClock.now
            let response = try await summaryClient.summarize(title: original.title, segments: final, configuration: config)
            guard var session = sessionForTextProduct(original.id) else { return }
            let frozen = try MeetingDocumentExport.transcriptDigest(final)
            guard try MeetingDocumentExport.transcriptDigest(repository.loadTranscript(sessionID: original.id)) == frozen,
                  session.transcriptionComplete == original.transcriptionComplete else { throw MeetingDocumentExport.Failure.stale }
            let complete = session.transcriptionComplete == true
            let parsed = try MeetingMinutesDocument.render(response, rows: final, complete: complete)
            let result = "<!-- mf-minutes-source:\(frozen) -->\n" + parsed
            session.summaryFileURL = try repository.saveSummary(result, sessionID: original.id)
            session.summaryGenerationError = nil
            try repository.save(session)
            if currentSession?.id == original.id { currentSession = session; summaryMarkdown = parsed; liveSummaryMessage = nil }
            enqueueMeetingText(session)
            Logger(subsystem: "com.minuteflow.app", category: "performance").info("final-minutes \(String(describing: startedAt.duration(to: .now)), privacy: .public)")
            reloadRecentSessions()
        } catch {
            guard var session = sessionForTextProduct(original.id) else { return }
            session.summaryGenerationError = safeGenerationError(error)
            try? repository.save(session)
            if currentSession?.id == original.id { currentSession = session; liveSummaryMessage = Self.generationWarning(for: session) }
        }
    }

    private func scheduleMeetingTextProducts(_ session: MeetingSession, rows: [TranscriptSegment]) {
        guard !rows.isEmpty, modelSettings.summaryIsConfigured else { return }
        if modelSettings.automaticSummary {
            Task { [weak self] in await self?.saveFinalSummary(session, rows: rows) }
        }
        guard modelSettings.automaticMeetingTitle, session.title.hasPrefix("未命名会议 "),
              !titleJobs.contains(session.id) else { return }
        titleJobs.insert(session.id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.titleJobs.remove(session.id) }
            await self.applyAutomaticTitleIfNeeded(to: session, rows: rows)
        }
    }

    func generateFormattedDocument() async {
        userMessage = "不再生成 AI 排版文稿；已有文稿仅供查看。"
    }

    func updateTranscriptSegment(id: UUID, text: String) {
        guard let index = transcriptSegments.firstIndex(where: { $0.id == id }) else { return }
        if transcriptSegments[index].originalText == nil {
            transcriptSegments[index].originalText = transcriptSegments[index].text
        }
        transcriptSegments[index].text = text
        transcriptSegments[index].normalizedText = nil
        scheduleTranscriptSave()
    }

    func restoreOriginalTranscriptSegment(id: UUID) {
        guard
            let index = transcriptSegments.firstIndex(where: { $0.id == id }),
            let original = transcriptSegments[index].originalText
        else { return }
        transcriptSegments[index].text = original
        transcriptSegments[index].normalizedText = nil
        persistCurrentTranscript()
    }

    func normalizeTranscript() {
        guard !transcriptSegments.isEmpty else { return }
        for index in transcriptSegments.indices {
            transcriptSegments[index].normalizedText = TranscriptNormalizer.normalize(transcriptSegments[index].text)
        }
        persistCurrentTranscript()
        userMessage = "已在本地完成空格、标点和断句校正，没有调用 AI。Markdown 只保存当前文字。"
    }

    var canAnalyzeSpeakers: Bool {
        guard !status.isActive, let session = currentSession else { return false }
        return [session.systemAudioURL, session.microphoneAudioURL].compactMap { $0 }
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    var canEditSpeakers: Bool { !status.isActive && !isAnalyzingSpeakers && !isPostTranscribing && speakerPreview == nil }
    var canUndoSpeakerEdit: Bool { canEditSpeakers && speakerUndo != nil }
    var speakerIDs: [String] {
        var seen = Set<String>()
        return transcriptSegments.compactMap(\.speakerID).filter { seen.insert($0).inserted }
    }

    func startSpeakerAnalysis(preview: Bool = true) {
        guard !status.isActive, !isPostTranscribing, !isAnalyzingSpeakers, speakerPreview == nil,
              let session = currentSession, transcriptSegments.contains(where: \.isFinal) else { return }
        let token = UUID()
        speakerAnalysisToken = token
        isAnalyzingSpeakers = true
        speakerAnalysisMessage = "正在本机区分说话人…"
        let rows = protectLegacySpeakerNames(transcriptSegments, in: session)
        speakerAnalysisTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (checked, result) = try await self.analyzeTracks(session, protecting: rows)
                guard self.speakerAnalysisToken == token, let current = self.currentSession, current.id == session.id else { return }
                // Keep metadata changes made while audio inference was running.
                var updated = current
                updated.silentSources = checked.silentSources
                let currentRows = self.protectLegacySpeakerNames(self.transcriptSegments, in: current)
                let aligned = TranscriptSpeakerAligner.align(segments: currentRows, with: result)
                if preview && rows.contains(where: { $0.speakerID != nil || $0.speakerAttribution != nil }) {
                    self.speakerPreview = (updated, result, aligned)
                    let byID = Dictionary(uniqueKeysWithValues: currentRows.map { ($0.id, $0) })
                    let changed = aligned.filter { row in
                        byID[row.id]?.speakerID != row.speakerID || byID[row.id]?.speakerAttribution != row.speakerAttribution
                    }.count
                    self.speakerPreviewMessage = "预计更新 \(changed) 段标签；人工修正和正文保持不变。"
                    self.speakerAnalysisMessage = "已生成分析预览，尚未写入"
                } else { self.saveSpeakerAnalysis(updated, result: result, rows: aligned) }
            } catch {
                guard self.speakerAnalysisToken == token else { return }
                self.speakerAnalysisMessage = "说话人分析未完成：\(error.localizedDescription)"
                self.enqueueMeetingText(session)
            }
            if self.speakerAnalysisToken == token {
                self.speakerAnalysisToken = nil
                self.speakerAnalysisTask = nil
                self.isAnalyzingSpeakers = false
            }
        }
    }

    func cancelSpeakerAnalysis() {
        if isAnalyzingSpeakers, let session = currentSession { enqueueMeetingText(session) }
        speakerAnalysisToken = nil
        speakerAnalysisTask?.cancel()
        speakerAnalysisTask = nil
        isAnalyzingSpeakers = false
        speakerPreview = nil
        speakerPreviewMessage = nil
        speakerAnalysisMessage = "已保留现有逐字稿；可重新分析（需有音频）"
    }

    private func leaveSpeakerAnalysis() {
        cancelSpeakerAnalysis()
        speakerUndo = nil
        stopSegmentPlayback()
    }

    func applySpeakerPreview() {
        guard let preview = speakerPreview, var session = currentSession, session.id == preview.session.id else { return }
        speakerPreview = nil
        speakerPreviewMessage = nil
        session.silentSources = preview.session.silentSources
        saveSpeakerAnalysis(session, result: preview.result, rows: overlayAttributions(from: preview.rows))
    }

    private func saveSpeakerAnalysis(_ original: MeetingSession, result: SpeakerDiarizationResult, rows: [TranscriptSegment]) {
        var session = original
        do {
            session.diarizationFileURL = try repository.saveDiarization(result, sessionID: session.id)
            let hasMissingTrack = !(session.silentSources ?? []).isEmpty
            let partial = hasMissingTrack || rows.isEmpty || rows.contains { $0.isFinal && $0.speakerID == nil }
            session.speakerAnalysisCompleted = !partial
            session.speakerAnalysisWaived = false
            try saveSpeakerRows(rows, session: &session)
            speakerTurns = result.turns
            speakerUndo = nil
            speakerAnalysisMessage = "\(hasMissingTrack ? "缺轨或无法分析 · " : "")本机分出 \(result.speakerCount) 组；待确认 \(rows.filter { $0.speakerID == nil }.count) 段"
            session = finishAudioRetention(for: session)
            currentSession = session
            if let warning = sourceHealthWarning(for: session) { userMessage = warning }
            reloadRecentSessions()
        } catch {
            speakerAnalysisMessage = "说话人结果未能完整保存；保留音频供重试"
            userMessage = "说话人结果保存失败：\(error.localizedDescription)"
        }
    }

    private func protectLegacySpeakerNames(_ rows: [TranscriptSegment], in session: MeetingSession) -> [TranscriptSegment] {
        rows.map { row in
            guard row.speakerAttribution == nil, let id = row.speakerID else { return row }
            let label = row.markdownSpeakerLabel ?? session.speakerNames?[id]
            guard let label, label != id, label != defaultSpeakerName(id) else { return row }
            var copy = row
            copy.speakerAttribution = .manual
            copy.markdownSpeakerLabel = label
            return copy
        }
    }

    private func defaultSpeakerName(_ id: String) -> String {
        guard id.hasPrefix("speaker-"), let number = Int(id.dropFirst(8)) else { return id }
        return "说话人 \(number)"
    }

    func speakerDisplayName(for id: String) -> String {
        transcriptSegments.first(where: { $0.speakerID == id && $0.markdownSpeakerLabel != nil })?.markdownSpeakerLabel
            ?? currentSession?.speakerNames?[id] ?? defaultSpeakerName(id)
    }

    func renameSpeaker(_ id: String, to rawName: String) {
        let name = rawName.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        editSpeakerRows(where: { $0.speakerID == id }, to: id, label: String(name.prefix(40)))
    }

    func reassignSpeaker(segmentID: UUID, to id: String?) {
        editSpeakerRows(where: { $0.id == segmentID }, to: id, label: id.map { speakerDisplayName(for: $0) })
    }

    func splitSpeaker(segmentID: UUID) {
        let id = nextSpeakerID(excluding: Set(speakerIDs))
        editSpeakerRows(where: { $0.id == segmentID }, to: id, label: defaultSpeakerName(id))
    }

    func mergeSpeaker(_ from: String, into to: String) {
        guard from != to else { return }
        editSpeakerRows(where: { $0.speakerID == from || $0.speakerID == to }, to: to, label: speakerDisplayName(for: to))
    }

    func undoSpeakerEdit() {
        guard canUndoSpeakerEdit, let rows = speakerUndo, var session = currentSession else { return }
        do { try saveSpeakerRows(overlayAttributions(from: rows), session: &session); speakerUndo = nil }
        catch { userMessage = "撤销失败：\(error.localizedDescription)" }
    }

    private func overlayAttributions(from prior: [TranscriptSegment]) -> [TranscriptSegment] {
        let byID = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0) })
        return transcriptSegments.map { row in
            guard let saved = byID[row.id] else { return row }
            var copy = row
            copy.speakerID = saved.speakerID
            copy.speakerAttribution = saved.speakerAttribution
            copy.markdownSpeakerLabel = saved.markdownSpeakerLabel
            return copy
        }
    }

    private func editSpeakerRows(where selects: (TranscriptSegment) -> Bool, to id: String?, label: String?) {
        guard canEditSpeakers, var session = currentSession else { return }
        let before = transcriptSegments
        let after = before.map { row in
            guard row.isFinal, selects(row) else { return row }
            var copy = row
            copy.speakerID = id
            copy.markdownSpeakerLabel = label
            copy.speakerAttribution = .manual
            return copy
        }
        guard after != before else { return }
        do { try saveSpeakerRows(after, session: &session); speakerUndo = before }
        catch { userMessage = "标签保存失败：\(error.localizedDescription)" }
    }

    private func saveSpeakerRows(_ rows: [TranscriptSegment], session: inout MeetingSession) throws {
        let final = rows.filter(\.isFinal)
        session.transcriptFileURL = try repository.saveTranscript(final, sessionID: session.id)
        transcriptSegments = rows
        lastPersistedSessionID = session.id
        lastPersistedSegments = final
        session.updatedAt = Date()
        try repository.save(session)
        currentSession = session
        enqueueMeetingText(session)
    }

    private func nextSpeakerID(excluding used: Set<String>) -> String {
        var index = 1
        while used.contains("speaker-\(index)") { index += 1 }
        return "speaker-\(index)"
    }

    func dismissMessage() {
        userMessage = nil
    }

    /// Read only saved text, never audio/credentials/location or private file paths.
    private func enqueueMeetingText(_ session: MeetingSession) {
        guard !session.recordingStatus.isActive, session.transcriptionComplete == true, let miniPush else { return }
        do {
            guard let files = try repository.meetingBundle(session) else { return }
            miniPush.meetingTextSaved(id: session.id, title: session.title, date: session.startTime,
                files: files, transcriptionComplete: true)
        } catch { userMessage = "会议文字同步准备失败；本地原件保留：\(error.localizedDescription)" }
    }

    private func finishAudioRetention(for original: MeetingSession) -> MeetingSession {
        guard !original.keepsAudio, original.audioCleanupState != .discarded else { return original }
        var session = original
        session.audioCleanupState = .pending
        session.audioCleanupMessage = session.transcriptionComplete == true
            ? "文字已保存，说话人处理或音频清理仍待完成；临时音频继续保留。"
            : "转写未完成，临时音频继续保留，供补全转写。"
        do {
            try repository.save(session)
            guard session.transcriptionComplete == true,
                  session.speakerAnalysisCompleted == true || session.speakerAnalysisWaived == true,
                  !transcriptionService.hasInFlightFinalAudio else { return session }
            let saved = try repository.loadTranscript(sessionID: session.id)
            let cleaned = try AudioRetentionCleanup.removeAudio(for: session,
                directory: repository.sessionDirectory(for: session.id), savedSegments: saved)
            try transcriptionService.removePendingAudio(sessionID: session.id)
            try repository.save(cleaned)
            return cleaned
        } catch {
            session.audioCleanupMessage = "临时音频清理未完成：\(error.localizedDescription)"
            try? repository.save(session)
            return session
        }
    }

    func retryCurrentAudioProcessing() async {
        guard !status.isActive, !isPostTranscribing, !isAnalyzingSpeakers, let session = currentSession else { return }
        if session.transcriptionComplete != true { startPostRecordingTranscription(); return }
        if session.speakerAnalysisCompleted != true, session.speakerAnalysisWaived != true { startSpeakerAnalysis(); return }
        let updated = finishAudioRetention(for: session)
        currentSession = updated
        userMessage = updated.audioCleanupMessage
        reloadRecentSessions()
    }


    var canWaiveSpeakerAnalysis: Bool {
        guard canEditSpeakers, let session = currentSession else { return false }
        return !session.keepsAudio && session.audioCleanupState == .pending && session.transcriptionComplete == true
            && session.speakerAnalysisCompleted != true && transcriptSegments.contains(where: \.isFinal)
    }

    func waiveSpeakerAnalysisAndCleanUp() {
        guard canWaiveSpeakerAnalysis, var session = currentSession else { return }
        session.speakerAnalysisWaived = true
        let updated = finishAudioRetention(for: session)
        currentSession = updated
        userMessage = updated.audioCleanupMessage
        enqueueMeetingText(updated)
        reloadRecentSessions()
    }

    func previewHistoricalTextSync() {
        guard !status.isActive, !isPostTranscribing, !isAnalyzingSpeakers else { return }
        historicalSyncPreview = recentSessions.filter {
            !$0.recordingStatus.isActive && !((try? repository.loadTranscript(sessionID: $0.id)) ?? []).isEmpty
        }
        historicalSyncPreviewPresented = true
    }

    func confirmHistoricalTextSync() {
        guard !status.isActive, !isPostTranscribing else { return }
        for session in historicalSyncPreview { enqueueMeetingText(session) }
        historicalSyncPreview = []
        historicalSyncPreviewPresented = false
        userMessage = "已请求补同步预览中的会议文字；是否送达请查看“同步到 Mini”。未调用 AI、未发送音频。"
    }

    private func mergePostSegments(_ segments: [TranscriptSegment]) {
        for segment in segments where !transcriptSegments.contains(where: { $0.id == segment.id }) { transcriptSegments.append(segment) }
        transcriptSegments.sort { $0.startTime < $1.startTime }
    }

    private func configureCallbacks() {
        systemAudioService.onLevelUpdate = { [recordingActivity] level in
            recordingActivity.receive(level, microphone: false)
        }
        microphoneService.onLevelUpdate = { [recordingActivity] level in
            recordingActivity.receive(level, microphone: true)
        }
        systemAudioService.onAudioBuffer = { [weak self] packet in
            self?.recordingTimeline.record(packet)
            self?.transcriptionService.append(packet)
        }
        microphoneService.onAudioBuffer = { [weak self] packet in
            self?.recordingTimeline.record(packet)
            self?.transcriptionService.append(packet)
        }
        systemAudioService.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                await self?.handleRuntimeCaptureFailure(source: .system, error: error)
            }
        }
        microphoneService.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                await self?.handleRuntimeCaptureFailure(source: .microphone, error: error)
            }
        }
        transcriptionService.onSegment = { [weak self] segment in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let index = self.transcriptSegments.firstIndex(where: { $0.id == segment.id }) {
                    self.transcriptSegments[index] = segment
                } else {
                    self.transcriptSegments.append(segment)
                }
                self.transcriptSegments.sort { $0.startTime < $1.startTime }
                self.scheduleTranscriptSave()
                self.scheduleLiveSummary()
            }
        }
        transcriptionService.onPreview = { [weak self] preview in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let index = self.transcriptSegments.firstIndex(where: { $0.id == preview.id }) {
                    guard !self.transcriptSegments[index].isFinal else { return }
                    self.transcriptSegments[index] = preview
                } else {
                    self.transcriptSegments.append(preview)
                    self.transcriptSegments.sort { $0.startTime < $1.startTime }
                }
            }
        }
        transcriptionService.onStatus = { [weak self] activity in
            Task { @MainActor [weak self] in self?.transcriptionActivity = activity }
        }
        transcriptionService.onError = { [weak self] error in
            let message = error.localizedDescription
            Task { @MainActor [weak self] in
                self?.transcriptionActivity = "转写异常，录音仍在继续"
                self?.userMessage = "转写失败：\(message)\n录音仍在继续，可在设置中检查模型配置。"
            }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshRecordingActivity() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    func refreshRecordingActivity(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard status == .recording else { return }
        let sample = recordingActivity.sample(at: time)
        // Quantization avoids publishing imperceptible differences on every audio buffer.
        let system = (sample.system * 20).rounded() / 20
        let microphone = (sample.microphone * 20).rounded() / 20
        if systemLevel != system { systemLevel = system }
        if microphoneLevel != microphone { microphoneLevel = microphone }
        if let start = currentRunStartedAt,
           Int(accumulatedDuration + ProcessInfo.processInfo.systemUptime - start) != Int(elapsedTime) {
            updateElapsedTime()
        }
        if silencePauseMinutes > 0, sample.silentFor >= Double(silencePauseMinutes * 60) {
            pauseRecording()
            silencePausePresented = true
            userMessage = "长时间未检测到有效声音，录音已自动暂停。请主动选择继续录音或结束保存。"
            NSApp?.requestUserAttention(.criticalRequest)
        }
    }

    private func updateElapsedTime() {
        guard let currentRunStartedAt else {
            elapsedTime = accumulatedDuration
            return
        }
        elapsedTime = accumulatedDuration + max(0, ProcessInfo.processInfo.systemUptime - currentRunStartedAt)
    }

    private func stopActiveServices() async {
        if systemAudioStarted {
            await systemAudioService.stop()
            systemAudioStarted = false
        }
        if microphoneStarted {
            await microphoneService.stop()
            microphoneStarted = false
        }
        systemLevel = 0
        microphoneLevel = 0
    }

    private func handleRuntimeCaptureFailure(source: TranscriptSource, error: any Error) async {
        guard status == .recording || status == .paused else { return }

        let stoppedAt = DurationFormatter.string(from: elapsedTime)
        switch source {
        case .system:
            guard systemAudioStarted else { return }
            await systemAudioService.stop()
            systemAudioStarted = false
            systemLevel = 0
            if transcriptionRunning {
                transcriptionService.splitCurrentUtterances(reason: .sourceInterrupted, sources: [.system])
            }
        case .microphone:
            guard microphoneStarted else { return }
            await microphoneService.stop()
            microphoneStarted = false
            microphoneLevel = 0
            if transcriptionRunning {
                transcriptionService.splitCurrentUtterances(reason: .sourceInterrupted, sources: [.microphone])
            }
        case .mixed:
            return
        }

        if !systemAudioStarted && !microphoneStarted {
            await stopRecording()
            userMessage = "所有录音来源均已在 \(stoppedAt) 中断，现有音频和逐字稿已保存。最后错误：\(error.localizedDescription)"
            return
        }

        if source == .system {
            let failure = SystemAudioFailure(error: error)
            userMessage = "系统声音已在 \(stoppedAt) 停止；麦克风仍在继续。\n\(failure.userMessage) \(failure.recoverySuggestion)"
        } else {
            userMessage = "麦克风已在 \(stoppedAt) 停止；系统声音仍在继续。\n\(error.localizedDescription)"
        }
    }

    private func updateSessionStatus(_ newStatus: RecordingStatus) {
        guard var session = currentSession else { return }
        session.recordingStatus = newStatus
        session.duration = elapsedTime
        session.updatedAt = Date()
        currentSession = session
        try? repository.save(session)
    }

    private func reloadRecentSessions() {
        recentSessions = (try? repository.loadRecentSessions()) ?? []
    }

    private func startTranscriptionIfConfigured(timelineOffset: TimeInterval = 0) {
        guard modelSettings.asrEnabled else {
            transcriptionActivity = "已关闭自动转写"
            return
        }
        guard
            modelSettings.asrIsConfigured,
            let endpoint = modelSettings.resolvedASREndpoint
        else {
            transcriptionActivity = "等待配置语音识别模型"
            userMessage = "录音会正常进行；请在设置 → AI 服务中填写 Base URL、Token 和 ASR 模型后启用自动转写。"
            return
        }

        var sources = Set<TranscriptSource>()
        if systemAudioStarted || microphoneStarted {
            if systemAudioStarted { sources.insert(.system) }
            if microphoneStarted { sources.insert(.microphone) }
        } else {
            if sourceSelection.systemAudioEnabled { sources.insert(.system) }
            if sourceSelection.microphoneEnabled { sources.insert(.microphone) }
        }
        do {
            try transcriptionService.start(
                sessionID: currentSession?.id ?? UUID(),
                sources: sources,
                configuration: ASRConfiguration(
                    transport: modelSettings.detectedASRTransport,
                    endpoint: endpoint,
                    model: modelSettings.asrModel,
                    apiKey: modelSettings.activeAPIKey,
                    language: modelSettings.transcriptionLanguage
                ),
                maximumChunkDuration: modelSettings.maximumChunkDuration,
                timelineOffset: timelineOffset
            )
            transcriptionRunning = true
            if timelineOffset == 0 { recordingASRCoverageStartedAtZero = true }
        } catch {
            recordingASRHadGap = true
            transcriptionActivity = "转写启动失败"
            userMessage = "转写未能启动：\(error.localizedDescription)\n录音仍可正常进行。"
        }
    }

    func activateCurrentASRConfiguration() {
        guard status == .recording || status == .paused else { return }
        updateElapsedTime()
        recordingASRHadGap = true
        if transcriptionRunning {
            transcriptionService.abortForReconfiguration()
            transcriptionRunning = false
        }
        guard modelSettings.asrIsConfigured else {
            transcriptionActivity = "语音识别配置尚未生效"
            return
        }
        let offset = elapsedTime
        startTranscriptionIfConfigured(timelineOffset: offset)
        if transcriptionRunning {
            userMessage = offset > 0
                ? "新的语音识别配置已生效，将从 \(DurationFormatter.string(from: offset)) 开始实时转写；之前的部分可在录音结束后补齐。"
                : "新的语音识别配置已生效。"
        }
    }

    private func observeRuntimeModelConfiguration() {
        modelSettings.$runtimeConfigurationRevision
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.activateCurrentASRConfiguration()
            }
            .store(in: &settingsCancellables)
    }

    private func postTranscriptionAudio(
        for session: MeetingSession
    ) -> (URL, TranscriptSource)? {
        let candidates: [(URL?, TranscriptSource)] = [
            (session.mixedAudioURL, .mixed),
            (session.microphoneAudioURL, .microphone),
            (session.systemAudioURL, .system)
        ]
        for (optionalURL, source) in candidates {
            guard
                let url = optionalURL,
                FileManager.default.fileExists(atPath: url.path),
                ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
            else { continue }
            return (url, source)
        }
        return nil
    }

    private func persistCurrentTranscript() {
        let finalSegments = transcriptSegments.filter(\.isFinal)
        guard var session = currentSession, !finalSegments.isEmpty else { return }
        guard lastPersistedSessionID != session.id || lastPersistedSegments != finalSegments else { return }
        do {
            session.transcriptFileURL = try repository.saveTranscript(
                finalSegments,
                sessionID: session.id
            )
            session.updatedAt = Date()
            try repository.save(session)
            currentSession = session
            lastPersistedSessionID = session.id
            lastPersistedSegments = finalSegments
            if !isPostTranscribing { enqueueMeetingText(session) }
        } catch {
            userMessage = "逐字稿自动保存失败：\(error.localizedDescription)"
        }
    }

    private func scheduleTranscriptSave() {
        guard transcriptSaveTask == nil else { return }
        let interval = status == .recording ? 2_000 : 700
        transcriptSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(interval))
            guard !Task.isCancelled else { return }
            self?.transcriptSaveTask = nil
            self?.persistCurrentTranscript()
        }
    }

    func flushPendingEdits() {
        transcriptSaveTask?.cancel()
        transcriptSaveTask = nil
        persistCurrentTranscript()
        commitPendingMeetingRename()
    }

    private func analyzeTracks(_ original: MeetingSession, protecting rows: [TranscriptSegment]) async throws
        -> (MeetingSession, SpeakerDiarizationResult) {
        var session = original
        let manifest = try? repository.loadMixManifest(sessionID: session.id)
        let expected: [(TranscriptSource, URL?)] =
            (session.sourceSelection.microphoneEnabled ? [(.microphone, session.microphoneAudioURL)] : []) +
            (session.sourceSelection.systemAudioEnabled ? [(.system, session.systemAudioURL)] : [])
        var missing: [TranscriptSource] = []
        var allTurns: [SpeakerTurn] = []
        var used = Set(rows.filter { $0.speakerAttribution == .manual }.compactMap(\.speakerID))
        used.formUnion((session.speakerNames ?? [:]).keys.filter { id in
            session.speakerNames?[id] != defaultSpeakerName(id)
        })
        for (source, input) in expected {
            try Task.checkCancellation()
            guard let url = input, FileManager.default.fileExists(atPath: url.path),
                  let report = await AudioSignalInspector.inspect(url), report.hasAudibleSignal else {
                missing.append(source)
                continue
            }
            do {
                let result = try await speakerDiarizer.analyze(audioURL: url)
                try Task.checkCancellation()
                var ids: [String: String] = [:]
                let track = manifest?.tracks.first(where: { $0.source == source })
                for turn in result.turns {
                    let id = ids[turn.speakerID] ?? nextSpeakerID(excluding: used)
                    ids[turn.speakerID] = id
                    used.insert(id)
                    var raw = SpeakerTurn(startTime: turn.startTime, endTime: turn.endTime, speakerID: id, confidence: turn.confidence)
                    raw.source = source
                    // The existing per-source ASR uses captured-file offsets. Only
                    // mixed ASR uses the combined playback's logical timeline.
                    allTurns.append(raw)
                    if let track, let rate = manifest?.timelineSampleRate, rate > 0 {
                        for epoch in track.epochs {
                            let start = Double(epoch.sourceStartFrame) / rate
                            let end = start + Double(epoch.frameCount) / rate
                            let lower = max(turn.startTime, start)
                            let upper = min(turn.endTime, end)
                            guard upper > lower else { continue }
                            let offset = Double(epoch.logicalStartFrame) / rate - start
                            var mapped = SpeakerTurn(startTime: lower + offset, endTime: upper + offset, speakerID: id, confidence: turn.confidence)
                            mapped.source = .mixed
                            allTurns.append(mapped)
                        }
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { missing.append(source) }
        }
        try Task.checkCancellation()
        guard !allTurns.isEmpty else { throw SpeakerDiarizationError.insufficientSpeech }
        session.silentSources = missing.isEmpty ? nil : missing
        return (session, SpeakerDiarizationResult(version: 3, generatedAt: Date(), sourceFileName: "separate-tracks",
            method: "track-aware", speakerCount: Set(allTurns.map(\.speakerID)).count, turns: allTurns))
    }

    func canPlaySegment(_ row: TranscriptSegment) -> Bool { segmentAudioURL(row) != nil }

    func playSegment(_ row: TranscriptSegment) {
        guard let url = segmentAudioURL(row), row.startTime.isFinite else { return }
        stopSegmentPlayback()
        let player = AVPlayer(url: url)
        segmentPlayer = player
        player.seek(to: CMTime(seconds: max(0, row.startTime - 0.3), preferredTimescale: 600))
        player.play()
    }

    func stopSegmentPlayback() {
        segmentPlayer?.pause()
        segmentPlayer = nil
    }

    private func segmentAudioURL(_ row: TranscriptSegment) -> URL? {
        guard !status.isActive, let session = currentSession else { return nil }
        let url = switch row.source {
        case .microphone: session.microphoneAudioURL
        case .system: session.systemAudioURL
        case .mixed: session.mixedAudioURL
        }
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    private func sourceHealthWarning(for session: MeetingSession) -> String? {
        guard let silentSources = session.silentSources, !silentSources.isEmpty else { return nil }
        let names = silentSources.map(\.title).joined(separator: "、")
        return "注意：\(names)整段没有检测到有效声音。若对方声音来自电脑，请检查会议应用输出和系统录音来源。"
    }

    private func generateCompletePlayback(for originalSession: MeetingSession) async -> MeetingSession {
        var session = originalSession
        let sourceURLs: [(TranscriptSource, URL)] = [
            session.systemAudioURL.map { (.system, $0) },
            session.microphoneAudioURL.map { (.microphone, $0) }
        ].compactMap { $0 }
        .filter { FileManager.default.fileExists(atPath: $0.1.path) }

        guard !sourceURLs.isEmpty else {
            session.mixedAudioURL = nil
            session.mixState = .failed
            session.mixMessage = "没有找到可读取的原始分轨。"
            session.mixUpdatedAt = Date()
            return session
        }

        let sessionDirectory = repository.sessionDirectory(for: session.id)
        let relativePaths = Dictionary(uniqueKeysWithValues: sourceURLs.map { source, url in
            let prefix = sessionDirectory.path.hasSuffix("/") ? sessionDirectory.path : sessionDirectory.path + "/"
            let path = url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.lastPathComponent
            return (source, path)
        })
        let manifest = recordingTimeline.manifest(
            logicalDuration: session.duration,
            relativePaths: relativePaths,
            channelCounts: [.system: 2, .microphone: 1]
        )

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: repository.mixManifestURL(for: session.id), options: .atomic)

            let epochsBySource = Dictionary(uniqueKeysWithValues: manifest.tracks.map { ($0.source, $0.epochs) })
            let inputs = sourceURLs.map { source, url in
                AudioMixInput(source: source, url: url, epochs: epochsBySource[source] ?? [])
            }
            session.mixState = .processing
            session.mixMessage = "正在从原始分轨生成完整回放。"
            session.mixUpdatedAt = Date()
            try repository.save(session)

            let result = try await audioMixer.mix(AudioMixRequest(
                inputs: inputs,
                outputURL: repository.mixedAudioURL(for: session.id),
                expectedDuration: session.duration
            ))
            session.mixedAudioURL = result.outputURL
            session.mixState = result.degraded ? .degraded : .ready
            session.mixMessage = result.degraded
                ? "完整回放仅包含成功录制的声音来源；原始分轨均已保留。"
                : "系统声音与麦克风已按录音时间轴合成为完整回放。"
            if !result.warnings.isEmpty {
                session.mixMessage = ([session.mixMessage].compactMap { $0 } + result.warnings).joined(separator: " ")
            }
            session.mixUpdatedAt = Date()
        } catch {
            session.mixedAudioURL = nil
            session.mixState = .failed
            session.mixMessage = "完整回放生成失败：\(error.localizedDescription) 原始分轨未受影响。"
            session.mixUpdatedAt = Date()
        }
        return session
    }

    private func beginLocationCapture(for sessionID: UUID) {
        locationCaptureTask?.cancel()
        guard recordMeetingLocation else { return }
        locationCaptureTask = Task { @MainActor [weak self] in
            guard let self, let location = await self.locationProvider.captureLocation(), !Task.isCancelled else { return }
            guard var session = self.currentSession, session.id == sessionID else { return }
            session.location = location
            session.updatedAt = Date()
            try? self.repository.save(session)
            self.currentSession = session
            self.reloadRecentSessions()
        }
    }

    private func applyAutomaticTitleIfNeeded(to original: MeetingSession, rows: [TranscriptSegment]) async {
        guard
            modelSettings.automaticMeetingTitle,
            original.title.hasPrefix("未命名会议 "),
            modelSettings.summaryIsConfigured,
            let endpoint = modelSettings.resolvedSummaryEndpoint
        else { return }
        let finalSegments = rows.filter(\.isFinal)
        guard !finalSegments.isEmpty else { return }

        do {
            let response = try await summaryClient.summarize(
                title: original.title,
                segments: Self.representativeTitleEvidence(finalSegments),
                configuration: SummaryConfiguration(
                    endpoint: endpoint,
                    model: modelSettings.summaryModel,
                    apiKey: modelSettings.activeAPIKey,
                    prompt: "请只输出一个准确、具体的中文会议主题，不要解释、不要 Markdown、不要日期。长度 6 到 20 个汉字，必须基于逐字稿，不得编造。"
                )
            )
            guard let title = Self.cleanedAutomaticTitle(response) else { throw RemoteModelError.emptyResult }
            while mixingJobs.contains(original.id) || (currentSession?.id == original.id && (isAnalyzingSpeakers || isPostTranscribing)) {
                try await Task.sleep(for: .milliseconds(150))
            }
            guard let latest = sessionForTextProduct(original.id), latest.title == original.title,
                  pendingMeetingRename?.session.id != original.id else { return }
            var session = try repository.renameSession(latest, to: title)
            session.titleWasAutomaticallyGenerated = true
            session.titleGenerationError = nil
            try repository.save(session)
            if currentSession?.id == session.id { currentSession = session; meetingTitle = session.title }
            enqueueMeetingText(session)
            reloadRecentSessions()
        } catch is CancellationError {
            return
        } catch {
            guard var session = sessionForTextProduct(original.id), session.title == original.title else { return }
            session.titleGenerationError = safeGenerationError(error)
            try? repository.save(session)
            if currentSession?.id == original.id { currentSession = session; userMessage = Self.generationWarning(for: session) }
        }
    }

    private func safeGenerationError(_ error: Error) -> String {
        let token = modelSettings.activeAPIKey
        let message = token.isEmpty ? error.localizedDescription
            : error.localizedDescription.replacingOccurrences(of: token, with: "[已隐藏]")
        return String(message.prefix(400))
    }

    private static func generationWarning(for session: MeetingSession) -> String? {
        let messages = [
            session.titleGenerationError.map { "自动生成会议主题失败：\($0)" },
            session.summaryGenerationError.map { "会议纪要生成失败：\($0)" }
        ].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    private static func cleanedAutomaticTitle(_ response: String) -> String? {
        var title = response.split(whereSeparator: \.isNewline).first.map(String.init) ?? response
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "“", with: "")
            .replacingOccurrences(of: "”", with: "")
        for prefix in ["会议主题：", "会议主题:", "主题：", "主题:"] where title.hasPrefix(prefix) {
            title.removeFirst(prefix.count)
        }
        title = title.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard title.count >= 2 else { return nil }
        return String(title.prefix(28))
    }

    private static func representativeTitleEvidence(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let ordered = segments.sorted { $0.startTime < $1.startTime }
        let totalCharacters = ordered.reduce(0) { $0 + $1.text.count }
        guard totalCharacters > 12_000, ordered.count > 24 else { return ordered }
        let middleStart = max(0, ordered.count / 2 - 5)
        let middleEnd = min(ordered.count, middleStart + 10)
        var sampled = Array(ordered.prefix(10))
        sampled.append(contentsOf: ordered[middleStart..<middleEnd])
        sampled.append(contentsOf: ordered.suffix(10))
        var seen = Set<UUID>()
        return sampled.filter { seen.insert($0.id).inserted }.sorted { $0.startTime < $1.startTime }
    }

    private func resolvedMeetingTitle() -> String {
        let trimmed = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty else { return trimmed }
        return "未命名会议 \(Self.titleDateFormatter.string(from: Date()))"
    }

    private static let titleDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

private final class PostTranscriptCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var segments: [TranscriptSegment] = []
    func append(_ segment: TranscriptSegment) { lock.withLock { segments.append(segment) } }
    func snapshot() -> [TranscriptSegment] { lock.withLock { segments } }
}
