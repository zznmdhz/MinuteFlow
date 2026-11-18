import Foundation

private struct LocalReceiver: MiniPushCommandRunning {
    func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval) async throws -> Data {
        precondition(executable == "/usr/bin/ssh" && arguments.contains("StrictHostKeyChecking=yes"))
        return try await MiniPushProcessRunner().run(executable: "/bin/sh", arguments: ["-s"], input: input, timeout: timeout)
    }
}

@main struct MarkdownFlowChecks {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let sessions = base.appendingPathComponent("Sessions", isDirectory: true)
        let dest = base.appendingPathComponent("Transcripts", isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        let repo = LocalMeetingRepository(rootDirectory: sessions)
        var session = try repo.createSession(title: "Synthetic", sourceSelection: .microphone)
        session.speakerNames = ["speaker-1": "测试甲"]
        session.recordingStatus = .completed
        session.retainAudio = false
        session.transcriptionComplete = true
        session.speakerAnalysisCompleted = true
        try repo.save(session)
        let segment = TranscriptSegment(startTime: 0.125, endTime: 3.75, text: "\n合成正文\n```\n### 01:12 · 标记\n", source: .microphone, isFinal: true, speakerID: "speaker-1")
        let md = try repo.saveTranscript([segment], sessionID: session.id)
        let bytes = try Data(contentsOf: md)
        let saved = try LocalMeetingRepository(rootDirectory: sessions).loadTranscript(sessionID: session.id)
        precondition(saved.count == 1 && saved[0].text == segment.text && saved[0].id == segment.id)
        precondition(saved[0].startTime == 0.125 && saved[0].endTime == 3.75 && saved[0].markdownSpeakerLabel == "测试甲")
        precondition(!fm.fileExists(atPath: md.deletingLastPathComponent().appendingPathComponent("逐字稿.json").path))
        let legacy = try TranscriptMarkdown.decode(Data("# Old\n\n### 01:02 · 甲\n\n合成旧稿\n".utf8))
        precondition(legacy.count == 1 && legacy[0].startTime == 62 && legacy[0].speakerID == "甲")
        let audio = session.microphoneAudioURL!
        try Data([1, 2, 3]).write(to: audio)
        var notReady = session
        notReady.speakerAnalysisCompleted = false
        do { _ = try AudioRetentionCleanup.removeAudio(for: notReady, directory: md.deletingLastPathComponent(), savedSegments: saved); fatalError("early cleanup") }
        catch AudioRetentionCleanup.Failure.notReady {}
        precondition(fm.fileExists(atPath: audio.path))
        _ = try AudioRetentionCleanup.removeAudio(for: session, directory: md.deletingLastPathComponent(), savedSegments: saved)
        precondition(!fm.fileExists(atPath: audio.path))
        print("PASS Markdown round-trip, speaker, fractional timestamps, legacy MD and audio readiness/durability gate")
        var target = MiniPushDestination()
        precondition(!target.isValid)
        target.host = "receiver.example.invalid"
        target.user = "fixture"
        target.root = dest.path
        target.expectedVolumeUUID = "11111111-1111-4111-8111-111111111111"
        let state = base.appendingPathComponent("Queue/outbox.json")
        var box = try MiniPushOutbox(fileURL: state)
        try box.enqueue(id: session.id, title: "legacy", date: .now, markdown: "do not send legacy")
        try box.saveDestination(target)
        try box.approveAndEnable(bindUnassigned: true)
        precondition(box.jobs[0].destination == nil)
        try box.enqueueText(id: session.id, title: "", date: .now, files: ["transcript.md": bytes], transcriptionComplete: true)
        let first = box.jobs[1]
        let transport = SSHMiniPushTransport(runner: LocalReceiver())
        await box.drain(using: transport)
        let received = dest.appendingPathComponent(session.id.uuidString.lowercased()).appendingPathComponent("transcript.md")
        precondition(box.jobs[1].deliveredAt != nil, box.jobs[1].lastError ?? "no delivery")
        let receivedBytes = try Data(contentsOf: received)
        precondition(receivedBytes == bytes && box.jobs[1].textFiles == nil && box.jobs[0].deliveredAt == nil)
        let restored = try LocalMeetingRepository(rootDirectory: dest).loadRecentSessions()
        precondition(restored.count == 1 && restored[0].id == session.id && restored[0].speakerNames?["speaker-1"] == "测试甲")
        let ack = try await transport.deliver(first, to: target)
        precondition(ack == first.markdownDigest)
        box = try MiniPushOutbox(fileURL: state)
        let change = Data("# Edited synthetic\n\nchanged".utf8)
        try box.enqueueText(id: session.id, title: "", date: .now, files: ["transcript.md": change], transcriptionComplete: true)
        await box.drain(using: transport)
        let changedBytes = try Data(contentsOf: received)
        precondition(changedBytes == change && box.jobs[2].deliveredAt != nil)
        var intruder = first
        intruder.sourceDevice = "other-synthetic-source"
        intruder.previousMarkdownDigest = box.jobs[2].markdownDigest
        intruder.sourceRevision = 3
        do { _ = try await transport.deliver(intruder, to: target); fatalError("source conflict overwritten") }
        catch MiniPushError.conflict {}
        let afterConflict = try Data(contentsOf: received)
        precondition(afterConflict == change)
        let files = try fm.contentsOfDirectory(atPath: received.deletingLastPathComponent().path)
        precondition(files == ["transcript.md"])
        print("PASS local sender/receiver simulation: exact bytes, restart, retry, isolation, same-source CAS, conflicting source, MD-only restoration")
    }
}
