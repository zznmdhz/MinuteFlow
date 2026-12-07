import AppKit
@preconcurrency import AVFoundation
import Foundation
import Observation
import os

private final class RecorderAudioBridge: Sendable {
    private struct State: @unchecked Sendable {
        var onAudioPacket: (@Sendable (CapturedAudioBuffer) -> Void)?
        var onMicRMS: (@Sendable (Float) -> Void)?
        var onMicActivityChanged: (@Sendable (Bool) -> Void)?
        var dualArchiveWriter: DualChannelAACArchiveWriter?
        var isMicActive = false
        var lastMicSpeechUptime: TimeInterval = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let speechThresholdRMS: Float = 0.015
    private let hangoverSeconds: TimeInterval = 0.65

    var onAudioPacket: (@Sendable (CapturedAudioBuffer) -> Void)? {
        get { lock.withLock { $0.onAudioPacket } }
        set { lock.withLock { $0.onAudioPacket = newValue } }
    }

    var onMicRMS: (@Sendable (Float) -> Void)? {
        get { lock.withLock { $0.onMicRMS } }
        set { lock.withLock { $0.onMicRMS = newValue } }
    }

    var onMicActivityChanged: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { $0.onMicActivityChanged } }
        set { lock.withLock { $0.onMicActivityChanged = newValue } }
    }

    func setDualArchiveWriter(_ writer: DualChannelAACArchiveWriter?) {
        let old = lock.withLock { state -> DualChannelAACArchiveWriter? in
            let prev = state.dualArchiveWriter
            state.dualArchiveWriter = writer
            return prev
        }
        old?.close()
    }

    func closeArchiveWriter() {
        setDualArchiveWriter(nil)
    }

    func handleAudioPacket(_ packet: CapturedAudioBuffer) {
        let (writer, handler) = lock.withLock { ($0.dualArchiveWriter, $0.onAudioPacket) }
        try? writer?.append(packet.buffer, source: packet.source)
        handler?(packet)
    }

    /// Edge-triggered mic activity with hangover: fires `onMicActivityChanged(true)` ONCE on
    /// silence→speech and `onMicActivityChanged(false)` ONCE on speech→silence (zero 47 Hz MainActor floods).
    func handleMicRMS(_ rms: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        let (rmsHandler, activityTransition, activityHandler) = lock.withLock {
            state -> ((@Sendable (Float) -> Void)?, Bool?, (@Sendable (Bool) -> Void)?) in
            var transition: Bool?
            if rms >= speechThresholdRMS {
                state.lastMicSpeechUptime = now
                if !state.isMicActive {
                    state.isMicActive = true
                    transition = true
                }
            } else if state.isMicActive && (now - state.lastMicSpeechUptime) >= hangoverSeconds {
                state.isMicActive = false
                transition = false
            }
            return (state.onMicRMS, transition, state.onMicActivityChanged)
        }
        rmsHandler?(rms)
        if let activityTransition {
            activityHandler?(activityTransition)
        }
    }

    func resetMicActivity() {
        let (wasActive, handler) = lock.withLock { state -> (Bool, (@Sendable (Bool) -> Void)?) in
            let prev = state.isMicActive
            state.isMicActive = false
            state.lastMicSpeechUptime = 0
            return (prev, state.onMicActivityChanged)
        }
        if wasActive {
            handler?(false)
        }
    }
}

@MainActor
final class RecordingLevels: ObservableObject {
    @Published var system: Float = 0
    @Published var microphone: Float = 0
}

@MainActor
@Observable
final class RecorderStore {
    var sourceSelection: AudioSourceSelection {
        didSet { UserDefaults.standard.set(sourceSelection.rawValue, forKey: Self.sourceDefaultsKey) }
    }
    var saveMeetingAudio: Bool {
        didSet { UserDefaults.standard.set(saveMeetingAudio, forKey: "saveMeetingAudio") }
    }
    var silencePauseMinutes: Int {
        didSet {
            UserDefaults.standard.set(silencePauseMinutes, forKey: "silencePauseMinutes")
            recordingActivity.reset()
        }
    }
    var silencePausePresented = false
    private(set) var status: RecordingStatus = .idle
    private(set) var elapsedTime: TimeInterval = 0
    private(set) var systemAudioStarted = false
    private(set) var microphoneStarted = false
    private(set) var microphonePermission: PermissionAuthorizationState = .notDetermined
    private(set) var systemAudioPermission: PermissionAuthorizationState = .notDetermined
    var permissionIssue: PermissionIssue?
    var statusMessage: String?

    @ObservationIgnored let levels = RecordingLevels()
    @ObservationIgnored var onAudioPacket: (@Sendable (CapturedAudioBuffer) -> Void)? {
        get { audioBridge.onAudioPacket }
        set { audioBridge.onAudioPacket = newValue }
    }
    @ObservationIgnored var onMicRMS: (@Sendable (Float) -> Void)? {
        get { audioBridge.onMicRMS }
        set { audioBridge.onMicRMS = newValue }
    }
    @ObservationIgnored var onMicActivityChanged: (@Sendable (Bool) -> Void)? {
        get { audioBridge.onMicActivityChanged }
        set { audioBridge.onMicActivityChanged = newValue }
    }
    @ObservationIgnored var onSilenceAutoPause: (@MainActor () -> Void)?

    var microphoneName: String { microphoneService.displayName }
    var isRecording: Bool { status == .recording }
    var isPaused: Bool { status == .paused }
    var isActive: Bool { status.isActive }
    var canStart: Bool { !status.isActive }
    var audioModeLabel: String { saveMeetingAudio ? "保留精简录音 (24kHz AAC)" : "仅保留文字（零音频落盘）" }

    @ObservationIgnored private let systemAudioService: any AudioCaptureService
    @ObservationIgnored private let microphoneService: MicrophoneCaptureService
    @ObservationIgnored private let permissionManager: any PermissionManaging
    @ObservationIgnored private let recordingActivity = RecordingActivityMonitor()
    @ObservationIgnored private let audioBridge = RecorderAudioBridge()
    @ObservationIgnored private var archiveURL: URL?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var accumulatedDuration: TimeInterval = 0
    @ObservationIgnored private var currentRunStartedAt: TimeInterval?

    private static let sourceDefaultsKey = "defaultAudioSource"

    init(
        systemAudioService: any AudioCaptureService = AdaptiveSystemAudioCaptureService(
            preferProcessTap: true,
            archiveProfile: .compactSpeechMono
        ),
        microphoneService: MicrophoneCaptureService = MicrophoneCaptureService(archiveProfile: .compactSpeechMono),
        permissionManager: any PermissionManaging = PermissionManager()
    ) {
        self.systemAudioService = systemAudioService
        self.microphoneService = microphoneService
        self.permissionManager = permissionManager

        if let saved = UserDefaults.standard.string(forKey: Self.sourceDefaultsKey),
           let parsed = AudioSourceSelection(rawValue: saved) {
            self.sourceSelection = parsed
        } else {
            self.sourceSelection = .both
        }
        self.saveMeetingAudio = UserDefaults.standard.object(forKey: "saveMeetingAudio") as? Bool ?? true
        let storedPause = UserDefaults.standard.object(forKey: "silencePauseMinutes") as? Int ?? 30
        self.silencePauseMinutes = [0, 30, 60].contains(storedPause) ? storedPause : 30

        configureCaptureCallbacks()
        refreshPermissionStates()
    }

    struct StartResult: Sendable {
        let activeTracks: Set<AudioTrackKind>
        let archiveURL: URL?
        let warnings: [String]
    }

    func startCapture(archiveURL: URL?) async throws -> StartResult {
        guard !status.isActive else {
            throw AudioCaptureError.invalidAudioFormat
        }
        status = .preparing
        permissionIssue = nil
        statusMessage = nil
        elapsedTime = 0
        accumulatedDuration = 0
        systemAudioStarted = false
        microphoneStarted = false
        levels.system = 0
        levels.microphone = 0
        recordingActivity.reset()

        var warnings: [String] = []
        var activeTracks: Set<AudioTrackKind> = []

        var micAllowed = true
        if sourceSelection.microphoneEnabled {
            micAllowed = await permissionManager.requestPermission(for: .microphone)
            microphonePermission = micAllowed ? .authorized : .denied
            if !micAllowed {
                permissionIssue = PermissionIssue(
                    kind: .microphone,
                    detail: "用于单独录制你的发言并驱动副驾驶自动锁卡。开启后重新开始即可。"
                )
                warnings.append("麦克风未录制：缺少麦克风权限。")
            }
        }

        // Single-file 24 kHz 48 kbps stereo AAC (L=Mic, R=System, ~21.6 MB/hr) when retaining audio.
        let resolvedArchiveURL = saveMeetingAudio ? archiveURL : nil
        if let resolvedArchiveURL {
            do {
                try FileManager.default.createDirectory(
                    at: resolvedArchiveURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let writer = try DualChannelAACArchiveWriter(
                    url: resolvedArchiveURL,
                    profile: .compactDualChannelStereo
                )
                audioBridge.setDualArchiveWriter(writer)
                self.archiveURL = resolvedArchiveURL
            } catch {
                audioBridge.closeArchiveWriter()
                self.archiveURL = nil
                warnings.append("精简录音文件创建失败：\(error.localizedDescription)")
            }
        } else {
            audioBridge.closeArchiveWriter()
            self.archiveURL = nil
        }

        if sourceSelection.systemAudioEnabled {
            do {
                if let adaptive = systemAudioService as? AdaptiveSystemAudioCaptureService {
                    try await adaptive.startStreamingOnly()
                } else if #available(macOS 14.2, *), let tapService = systemAudioService as? ProcessTapAudioCaptureService {
                    try await tapService.startStreamingOnly()
                } else if let sckService = systemAudioService as? SystemAudioCaptureService {
                    try await sckService.startStreamingOnly()
                } else {
                    let scratchURL = FileManager.default.temporaryDirectory
                        .appending(path: "mf-sys-\(UUID().uuidString).m4a")
                    try await systemAudioService.start(outputURL: scratchURL)
                }
                systemAudioStarted = true
                systemAudioPermission = .authorized
                activeTracks.insert(.system)
            } catch {
                let failure = SystemAudioFailure(error: error)
                if failure.isPermissionRelated {
                    systemAudioPermission = .denied
                    permissionIssue = PermissionIssue(kind: .systemAudio, detail: failure.recoverySuggestion)
                }
                warnings.append(failure.userMessage)
            }
        }

        if sourceSelection.microphoneEnabled, micAllowed {
            do {
                try await microphoneService.startStreamingOnly()
                microphoneStarted = true
                microphonePermission = .authorized
                activeTracks.insert(.microphone)
            } catch {
                warnings.append("麦克风未能启动：\(error.localizedDescription)")
            }
        }

        guard !activeTracks.isEmpty else {
            audioBridge.closeArchiveWriter()
            status = .failed
            statusMessage = warnings.joined(separator: "\n")
            throw AudioCaptureError.microphoneUnavailable
        }

        status = .recording
        silencePausePresented = false
        currentRunStartedAt = ProcessInfo.processInfo.systemUptime
        startOneHertzTimer()
        if !warnings.isEmpty {
            statusMessage = warnings.joined(separator: "\n")
        }
        return StartResult(activeTracks: activeTracks, archiveURL: self.archiveURL, warnings: warnings)
    }

    func pause() {
        guard status == .recording else { return }
        updateElapsedTime()
        currentRunStartedAt = nil
        if systemAudioStarted { systemAudioService.pause() }
        if microphoneStarted { microphoneService.pause() }
        accumulatedDuration = elapsedTime
        status = .paused
        audioBridge.resetMicActivity()
        levels.system = 0
        levels.microphone = 0
    }

    func resume() {
        guard status == .paused else { return }
        silencePausePresented = false
        statusMessage = nil
        recordingActivity.reset()
        if systemAudioStarted { systemAudioService.resume() }
        if microphoneStarted { microphoneService.resume() }
        currentRunStartedAt = ProcessInfo.processInfo.systemUptime
        status = .recording
    }

    func stopCapture() async -> (duration: TimeInterval, archiveURL: URL?) {
        updateElapsedTime()
        timer?.invalidate()
        timer = nil
        currentRunStartedAt = nil
        status = .saving
        silencePausePresented = false

        if systemAudioStarted {
            await systemAudioService.stop()
            systemAudioStarted = false
        }
        if microphoneStarted {
            await microphoneService.stop()
            microphoneStarted = false
        }
        audioBridge.closeArchiveWriter()
        audioBridge.resetMicActivity()
        let savedArchive = archiveURL
        archiveURL = nil
        levels.system = 0
        levels.microphone = 0
        let finalDuration = elapsedTime
        status = .completed
        return (finalDuration, savedArchive)
    }

    func resetToIdle() {
        guard !status.isActive else { return }
        status = .idle
        elapsedTime = 0
        accumulatedDuration = 0
        statusMessage = nil
    }

    func setDisplayedState(status: RecordingStatus, duration: TimeInterval) {
        guard !self.status.isActive else { return }
        self.status = status
        self.elapsedTime = duration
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
                    ? "请前往系统设置授予音频录制权限后重新打开 MinuteFlow。"
                    : "用于录制你的发言；开启后即可使用。"
            )
        }
    }

    func openPermissionSettings(_ kind: PermissionKind? = nil) {
        guard let target = kind ?? permissionIssue?.kind else { return }
        permissionManager.openSettings(for: target)
    }

    // MARK: - Private

    private func configureCaptureCallbacks() {
        systemAudioService.onLevelUpdate = { [recordingActivity] level in
            recordingActivity.receive(level, microphone: false)
        }
        microphoneService.onLevelUpdate = { [recordingActivity] level in
            recordingActivity.receive(level, microphone: true)
        }
        microphoneService.onRMSUpdate = { [audioBridge] rms in
            audioBridge.handleMicRMS(rms)
        }
        let packetHandler: @Sendable (CapturedAudioBuffer) -> Void = { [audioBridge] packet in
            audioBridge.handleAudioPacket(packet)
        }
        systemAudioService.onAudioBuffer = packetHandler
        microphoneService.onAudioBuffer = packetHandler

        systemAudioService.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.statusMessage = "系统音频异常：\(error.localizedDescription)"
            }
        }
        microphoneService.onError = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.statusMessage = "麦克风异常：\(error.localizedDescription)"
            }
        }
    }

    /// 1 Hz timer (down from legacy 4 Hz polling) — cuts timer wakeups & SwiftUI redraws by 75%.
    private func startOneHertzTimer() {
        timer?.invalidate()
        let newTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickOneSecond()
            }
        }
        newTimer.tolerance = 0.15
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func tickOneSecond() {
        guard status == .recording else { return }
        updateElapsedTime()
        let sample = recordingActivity.sample(at: ProcessInfo.processInfo.systemUptime)
        let quantizedSys = (sample.system * 10).rounded() / 10
        let quantizedMic = (sample.microphone * 10).rounded() / 10
        if levels.system != quantizedSys { levels.system = quantizedSys }
        if levels.microphone != quantizedMic { levels.microphone = quantizedMic }

        if silencePauseMinutes > 0, sample.silentFor >= Double(silencePauseMinutes * 60) {
            pause()
            silencePausePresented = true
            statusMessage = "连续 \(silencePauseMinutes) 分钟未检测到有效声音，已自动暂停。"
            NSApp?.requestUserAttention(.criticalRequest)
            onSilenceAutoPause?()
        }
    }

    private func updateElapsedTime() {
        guard let startedAt = currentRunStartedAt else {
            elapsedTime = accumulatedDuration
            return
        }
        elapsedTime = accumulatedDuration + max(0, ProcessInfo.processInfo.systemUptime - startedAt)
    }
}
