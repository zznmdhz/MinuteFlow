@preconcurrency import AVFoundation
import Foundation

@main struct MeetingRepairChecks {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try checkStorage(root.appending(path: "Export"))
        try await checkLiveFlow(root.appending(path: "Live"), volumeID: CommandLine.arguments[2])
        try await checkSpeakerSignal(root)
    }

    static func checkStorage(_ root: URL) throws {
        let repo = LocalMeetingRepository(rootDirectory: root)
        var session = try repo.createSession(title: "未命名会议 2026-12-01", sourceSelection: .both)
        session.recordingStatus = .completed
        try repo.save(session)
        var a = TranscriptSegment(startTime: 4, endTime: 6, text: "第二段", source: .microphone, isFinal: true, speakerID: "speaker-1")
        a.markdownSpeakerLabel = "名字不应进入无标签逐字稿"
        let b = TranscriptSegment(startTime: 0, endTime: 3, text: "第一段", source: .system, isFinal: true)
        let rows = [a, b]
        let canonical = try repo.saveTranscript(rows, sessionID: session.id)
        let readable = canonical.deletingLastPathComponent().appending(path: "逐字稿.md")
        let body = try String(contentsOf: readable, encoding: .utf8)
        guard body.range(of: "第一段")!.lowerBound < body.range(of: "第二段")!.lowerBound,
              !body.contains(a.markdownSpeakerLabel!), !body.contains("mf-segment"),
              try TranscriptMarkdown.decode(Data(contentsOf: canonical)).count == 2 else {
            throw Failure.export
        }
        _ = try repo.saveSummary("两条决定", sessionID: session.id)
        let renamed = try repo.renameSession(session, to: "两条决定的讨论")
        guard repo.sessionDirectory(for: renamed.id).lastPathComponent == renamed.title,
              try repo.loadSummary(sessionID: renamed.id) == "两条决定",
              try repo.loadTranscript(sessionID: renamed.id).count == 2 else { throw Failure.rename }
        print("PASS readable export, canonical transcript, summary and stable-ID folder rename")
    }

    @MainActor static func checkLiveFlow(_ root: URL, volumeID: String) async throws {
        let repo = LocalMeetingRepository(rootDirectory: root)
        let name = "MinuteFlowRepairFixture-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let standard = UserDefaults.standard
        let keys = ["recordMeetingLocation", "defaultAudioSource", "saveMeetingAudio"]
        let original = keys.map { standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, original) { standard.set(value, forKey: key) } }
        let settings = ModelSettingsStore(defaults: defaults, credentialStore: CredentialStoreAdapter(
            read: { _ in StoredCredentialResult(value: "fixture", backend: .protectedFile) },
            write: { _, _, _ in .protectedFile }
        ))
        settings.asrEnabled = true
        settings.asrModel = "fixture"
        settings.summaryEnabled = true
        settings.summaryModel = "fixture"
        settings.automaticSummary = true
        let service = RemoteRealtimeTranscriptionService(client: FixtureASR(),
            pendingDirectory: root.appending(path: "Pending"), chunkDirectory: root.appending(path: "Chunks"))
        let mic = FixtureCapture()
        let destination = root.appending(path: "Meetings")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let state = root.appending(path: "Queue/outbox.json")
        let transport = SSHMiniPushTransport(runner: FixtureReceiver())
        let push = MiniPushService(fileURL: state, transport: transport)
        let coordinator = RecordingCoordinator(systemAudioService: FixtureCapture(), microphoneService: mic,
            repository: repo, permissionManager: FixturePermission(), modelSettings: settings,
            transcriptionService: service, summaryClient: FixtureSummary(), miniPush: push)
        let target = MiniPushDestination(host: "receiver.example.invalid", user: "fixture", root: destination.path, expectedVolumeUUID: volumeID)
        push.saveDestination(target)
        coordinator.sourceSelection = .microphone
        coordinator.recordMeetingLocation = false
        coordinator.saveMeetingAudio = true
        await coordinator.startRecording()
        guard coordinator.status == .recording, let id = coordinator.currentSession?.id else { throw Failure.recording }
        let before = repo.sessionDirectory(for: id)
        try mic.emit(seconds: 2, amplitude: 0.4)
        try mic.emit(seconds: 1, amplitude: 0)
        try await wait("live summary") { coordinator.summaryMarkdown?.contains("草稿：决定保留会议原件") == true }
        let draftName = "会议纪要-实时.md"
        guard coordinator.status == .recording,
              try String(contentsOf: before.appending(path: draftName), encoding: .utf8).contains("草稿：决定保留会议原件") else { throw Failure.recording }
        await coordinator.stopRecording()
        try await wait("final summary and title") {
            coordinator.meetingTitle == "保留会议原件讨论" && coordinator.summaryMarkdown?.contains("最终：决定保留会议原件") == true
        }
        let after = repo.sessionDirectory(for: id)
        guard let session = coordinator.currentSession, session.transcriptionComplete == true,
              after != before, after.lastPathComponent == coordinator.meetingTitle,
              try repo.loadSummary(sessionID: id)?.contains("最终：决定保留会议原件") == true,
              try repo.loadTranscript(sessionID: id).map(\.text) == ["决定保留会议原件。"],
              FileManager.default.fileExists(atPath: after.appending(path: draftName).path),
              try String(contentsOf: after.appending(path: "逐字稿.md"), encoding: .utf8).contains("决定保留会议原件") else { throw Failure.recording }
        let export = try repo.exportMeetingDocuments(session, to: root)
        let exportedMinutes = try String(contentsOf: export.appending(path: "会议纪要.md"), encoding: .utf8)
        let exportedTranscript = try String(contentsOf: export.appending(path: "逐字稿.md"), encoding: .utf8)
        guard let row = try repo.loadTranscript(sessionID: id).first,
              exportedMinutes.contains("逐字稿.md#s-\(row.id.uuidString.lowercased())"),
              exportedMinutes.contains("待确认"),
              exportedTranscript.contains("id=\"s-\(row.id.uuidString.lowercased())\""),
              !exportedTranscript.contains("说话人") else { throw Failure.export }
        print("PASS recording → live draft → structured final → persisted export and matching anchor → automatic title")

        // Simulate one failed delivery, reopen the persisted queue, then retry.
        let box = try MiniPushOutbox(fileURL: state)
        guard let job = box.jobs.last, let files = job.textFiles, job.title == session.title,
              Set(files.keys) == MiniPushJob.allowedTextFiles else { throw Failure.delivery }
        try box.approveAndEnable(bindUnassigned: false)
        let now = Date()
        await box.drain(using: FixtureOffline(), now: now)
        let reopened = try MiniPushOutbox(fileURL: state)
        guard reopened.jobs.first?.attempts == 1, reopened.jobs.allSatisfy({ $0.deliveredAt == nil }) else { throw Failure.delivery }
        for offset in 1...reopened.jobs.count {
            await reopened.drain(using: transport, now: now.addingTimeInterval(Double(offset * 60)))
        }
        let receipt = try transportReceipt(destination, id: id)
        guard receipt["revision"] as? String == (try job.revisionHash),
              reopened.jobs.allSatisfy({ $0.deliveredAt != nil && $0.textFiles == nil }) else { throw Failure.delivery }
        let count = reopened.jobs.count
        try reopened.enqueueText(id: id, title: session.title, date: session.startTime, files: files, transcriptionComplete: true)
        guard reopened.jobs.count == count else { throw Failure.delivery }
        _ = try await transport.deliver(job, to: target)
        if let older = box.jobs.first {
            _ = try await transport.deliver(older, to: target)
        }
        guard try transportReceipt(destination, id: id)["revision"] as? String == receipt["revision"] as? String else { throw Failure.delivery }
        print("PASS bundle → persisted offline retry → receiver readback → duplicate/older retry preserves current revision")
    }

    private static func transportReceipt(_ root: URL, id: UUID) throws -> [String: Any] {
        let url = root.appending(path: id.uuidString.lowercased()).appending(path: "current.json")
        guard let result = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { throw Failure.delivery }
        return result
    }

    @MainActor static func wait(_ phase: String, _ predicate: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !predicate() {
            guard start.duration(to: .now) < .seconds(5) else { throw Failure.timeout(phase) }
            try await Task.sleep(for: .milliseconds(10))
        }
        print("\(phase): \(start.duration(to: .now)) (isolated fake transport)")
    }

    static func checkSpeakerSignal(_ root: URL) async throws {
        let fileURL = root.appending(path: "Sustained.wav")
        let signal = try wave(seconds: 8, amplitude: 0.025)
        do {
            let writer = try AVAudioFile(forWriting: fileURL, settings: signal.format.settings)
            try writer.write(from: signal)
        }
        let result = try await LocalSpeakerDiarizer().analyze(audioURL: fileURL)
        guard result.turns.last?.endTime ?? 0 >= 7.95 else { throw Failure.speaker }
        print("PASS quiet continuous voiced synthetic signal retained through the tail (not a real multi-person accuracy test)")
    }

    static func wave(seconds: Double, amplitude: Float) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 16000)) else { throw Failure.recording }
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = amplitude * sin(Float(i) * 0.08) }
        return buffer
    }

    enum Failure: Error { case export, rename, recording, speaker, delivery, timeout(String) }
}

private struct FixtureReceiver: MiniPushCommandRunning {
    func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval) async throws -> Data {
        try await MiniPushProcessRunner().run(executable: "/bin/sh", arguments: ["-s"], input: input, timeout: timeout)
    }
}

private struct FixtureOffline: MiniPushTransport {
    func deliver(_ job: MiniPushJob, to destination: MiniPushDestination) async throws -> String { throw MiniPushError.transport }
}

private final class FixtureCapture: AudioCaptureService, @unchecked Sendable {
    let displayName = "Fixture"
    var onLevelUpdate: (@Sendable (Float) -> Void)?
    var onAudioBuffer: (@Sendable (CapturedAudioBuffer) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    func start(outputURL: URL) async throws {}
    func pause() {}
    func resume() {}
    func stop() async {}
    func emit(seconds: Double, amplitude: Float) throws {
        onAudioBuffer?(CapturedAudioBuffer(buffer: try MeetingRepairChecks.wave(seconds: seconds, amplitude: amplitude), source: .microphone))
    }
}

private final class FixturePermission: PermissionManaging, Sendable {
    func authorizationStatus(for kind: PermissionKind) -> PermissionAuthorizationState { .authorized }
    func requestPermission(for kind: PermissionKind) async -> Bool { true }
    func verifyPermission(for kind: PermissionKind) async -> PermissionAuthorizationState { .authorized }
    @MainActor func openSettings(for kind: PermissionKind) {}
}

private struct FixtureASR: ASRClient {
    func transcribe(wavURL: URL, configuration: ASRConfiguration) async throws -> String { "决定保留会议原件。" }
}

private struct FixtureSummary: SummaryClient {
    func summarize(title: String, segments: [TranscriptSegment], configuration: SummaryConfiguration) async throws -> String {
        if configuration.prompt.hasPrefix("请只输出一个") { return "保留会议原件讨论" }
        if configuration.prompt.contains("更新会中草稿") { return "草稿：\(segments.map(\.text).joined())" }
        let row = segments[0]
        let item = ["text": "最终：决定保留会议原件", "segment": row.id.uuidString, "quote": row.text, "owner": "未在原文的某人"]
        let doc: [String: Any] = ["overview": [item], "decisions": [item], "actions": [item], "topics": [], "openIssues": []]
        return try String(decoding: JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
    }
}
