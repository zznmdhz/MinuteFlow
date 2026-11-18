@preconcurrency import AVFoundation
import Foundation

// Transport-only fixtures isolate these checks from application/UI settings,
// credentials and URLSession. The actual service, WAV writer, captured-buffer
// types, VAD and transcript model are compiled. Keep this seam aligned with
// ASRConfiguration / ASRClient in RemoteASRClient.swift.
struct ASRConfiguration: Sendable {
    let transport: ASRTransport
    let endpoint: URL
    let model: String
    let apiKey: String
    let language: String
}
enum ASRTransport: String, Sendable { case miMoChatAudio }
enum RemoteModelError: Error { case invalidResponse; case server(status: Int, message: String) }
protocol ASRClient: Sendable {
    func transcribe(wavURL: URL, configuration: ASRConfiguration) async throws -> String
    func transcribe(wavURL: URL, configuration: ASRConfiguration,
                    onPartial: @escaping @Sendable (String) -> Void) async throws -> String
}
extension ASRClient {
    func transcribe(wavURL: URL, configuration: ASRConfiguration,
                    onPartial: @escaping @Sendable (String) -> Void) async throws -> String {
        try await transcribe(wavURL: wavURL, configuration: configuration)
    }
}
struct RemoteASRClient: ASRClient {
    func transcribe(wavURL: URL, configuration: ASRConfiguration) async throws -> String {
        fatalError("These focused checks must never use the network")
    }
}

private final class Values<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []
    func append(_ value: T) { lock.withLock { storage.append(value) } }
    var values: [T] { lock.withLock { storage } }
}
private enum CheckFailure: Error { case synthetic; case assertion(String) }
private struct MockClient: ASRClient {
    enum Mode: Sendable { case firstHardCutFails; case previewFails; case succeed; case empty }
    var mode: Mode = .succeed
    let calls = Values<Double>()
    func transcribe(wavURL: URL, configuration: ASRConfiguration) async throws -> String {
        let file = try AVAudioFile(forReading: wavURL)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        calls.append(duration)
        if mode == .firstHardCutFails && duration > 9 { throw CheckFailure.synthetic }
        if mode == .previewFails && duration < 1.5 { throw CheckFailure.synthetic }
        if mode == .empty { return "  \n" }
        return "successful text"
    }
}
// Intentionally ignores task cancellation to reproduce a real late network
// callback. Test release, not elapsed wall time, controls when the WAV moves.
private actor HeldClient: ASRClient {
    private var continuation: CheckedContinuation<String, Never>?
    let calls = Values<Bool>()
    func transcribe(wavURL: URL, configuration: ASRConfiguration) async throws -> String {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            calls.append(true)
        }
    }
    func release() { continuation?.resume(returning: "late success"); continuation = nil }
}

@main enum RealtimeCompletionChecks {
    static let configuration = ASRConfiguration(transport: .miMoChatAudio,
        endpoint: URL(string: "https://synthetic.invalid")!, model: "synthetic",
        apiKey: "not-a-secret", language: "zh")
    static func buffer(_ duration: Double, amplitude: Float = 0.4,
                       source: TranscriptSource = .microphone) -> CapturedAudioBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(duration * 16000))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = amplitude * sin(Float(i) * 0.08)
        }
        return CapturedAudioBuffer(buffer: buffer, source: source)
    }
    static func log(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
    static func check(_ condition: Bool, _ label: String) throws {
        guard condition else { throw CheckFailure.assertion(label) }
        log("PASS: \(label)")
    }
    static func start(_ service: RemoteRealtimeTranscriptionService, id: UUID = UUID(), offset: Double = 0) throws {
        try service.start(sessionID: id, sources: [.microphone], configuration: configuration,
                          maximumChunkDuration: 10, timelineOffset: offset)
    }
    static func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CheckFailure.assertion("fixture callback did not drain") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    static func main() async {
        do { try await run(); log("Realtime completion checks passed") }
        catch { log("FAIL: \(error)"); exit(1) }
    }
    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "realtime-check-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = root.appending(path: "pending")
        let id = UUID()
        let statuses = Values<String>()
        let callbackSnapshots = Values<Bool>()
        let service = RemoteRealtimeTranscriptionService(client: MockClient(mode: .firstHardCutFails),
            pendingDirectory: pending, chunkDirectory: root.appending(path: "chunks"))
        service.onStatus = { statuses.append($0) }
        service.onSegment = { _ in callbackSnapshots.append(service.completionInfo.hasUnresolvedFinalAudio) }
        try check(!service.completionIsSafeToDiscardAudio, "Never-started service cannot authorize audio deletion")
        try start(service, id: id)
        service.append(buffer(10))
        service.append(buffer(1))
        let segments = await service.finish()
        try check(!segments.isEmpty, "Later successful fragment still returns recoverable text")
        try check(statuses.values.last != "转写完成", "Earlier final failure must not report complete after later success")
        try check(service.hasUnresolvedFinalAudio && !service.completionIsSafeToDiscardAudio,
                  "Partial group final text cannot hide earlier missing audio")
        try check(service.completionInfo.requiredFinalJobs == 2 && service.completionInfo.successfulFinalJobs == 1,
                  "Final job counts account for all fragments, not only displayed paragraphs")
        try check(callbackSnapshots.values == [true], "Completion info is queue-safe inside final callbacks")
        let fragments = try service.pendingAudioFragments(sessionID: id)
        try check(fragments.count == 1, "Failed final WAV and session manifest remain discoverable")
        try await cleanupChecks(service, root: root, pending: pending, id: id, original: fragments[0])
        try check(service.hasUnresolvedFinalAudio, "Pending cleanup does not erase unresolved ASR evidence")

        // Same session accounting survives both a restart and an aborted buffer.
        try start(service, id: id, offset: 11)
        service.append(buffer(0.8))
        service.abortForReconfiguration()
        try check(service.completionInfo.requiredFinalJobs == 3 && service.hasUnresolvedFinalAudio,
                  "Reconfiguration preserves prior failures and unsubmitted buffered audio")
        try start(service, id: id, offset: 12)
        service.append(buffer(1))
        _ = await service.finish()
        try check(service.completionInfo.requiredFinalJobs == 4 && service.completionInfo.successfulFinalJobs == 2
                    && !service.completionIsSafeToDiscardAudio,
                  "Later same-session success does not reset missing-audio evidence")
        try start(service)
        service.append(buffer(1))
        _ = await service.finish()
        try check(service.completionInfo.requiredFinalJobs == 1 && service.completionInfo.successfulFinalJobs == 1
                    && service.completionIsSafeToDiscardAudio,
                  "A genuinely new session resets counters and may finish safely")
        try start(service, offset: 7)
        service.append(buffer(1))
        _ = await service.finish()
        try check(!service.completionIsSafeToDiscardAudio && service.hasUnresolvedFinalAudio,
                  "Successful hot start cannot imply timeline coverage from zero")

        let previewClient = MockClient(mode: .previewFails)
        let preview = RemoteRealtimeTranscriptionService(client: previewClient,
            pendingDirectory: root.appending(path: "preview-pending"), chunkDirectory: root.appending(path: "preview-chunks"))
        try start(preview)
        preview.append(buffer(1.3))
        try await wait { !previewClient.calls.values.isEmpty }
        preview.append(buffer(1))
        let previewSegments = await preview.finish()
        try check(!previewSegments.isEmpty && preview.completionIsSafeToDiscardAudio
                    && preview.completionInfo.requiredFinalJobs == 1,
                  "Preview-only failure does not poison successful final audio")
        let empty = RemoteRealtimeTranscriptionService(client: MockClient(mode: .empty),
            pendingDirectory: root.appending(path: "empty-pending"), chunkDirectory: root.appending(path: "empty-chunks"))
        try start(empty)
        empty.append(buffer(1))
        _ = await empty.finish()
        try check(empty.hasUnresolvedFinalAudio && !empty.completionIsSafeToDiscardAudio,
                  "Empty final text is not successful final processing")

        try await heldChecks(root: root, abort: false, cancelFinish: false)
        try await heldChecks(root: root, abort: false, cancelFinish: true)
        try await heldChecks(root: root, abort: true, cancelFinish: false)
        try await writerFailureChecks(root: root)
    }

    static func cleanupChecks(_ service: RemoteRealtimeTranscriptionService, root: URL, pending: URL,
                              id: UUID, original: RemoteRealtimeTranscriptionService.PendingAudioFragment) async throws {
        let fm = FileManager.default
        let audio = try Data(contentsOf: original.audioURL)
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: original.manifestURL)) as! [String: Any]
        func fixture(_ name: String = UUID().uuidString, changes: [String: Any] = [:], audioData: Data? = nil) throws -> (URL, URL) {
            let json = pending.appending(path: name + ".json")
            let wav = pending.appending(path: name + ".wav")
            var updated = manifest
            changes.forEach { updated[$0.key] = $0.value }
            try JSONSerialization.data(withJSONObject: updated).write(to: json)
            try (audioData ?? audio).write(to: wav)
            return (json, wav)
        }
        let otherID = UUID()
        let other = try fixture(changes: ["sessionID": otherID.uuidString])
        let unknown = try fixture(changes: ["version": 999])
        let badAudio = try fixture(audioData: Data("not audio".utf8))
        let wrongName = try fixture("not-a-uuid")
        let symlink = try fixture()
        try fm.removeItem(at: symlink.1)
        let sentinel = root.appending(path: "outside.wav")
        try audio.write(to: sentinel)
        try fm.createSymbolicLink(at: symlink.1, withDestinationURL: sentinel)
        let linked = try fixture()
        try fm.removeItem(at: linked.1)
        try fm.linkItem(at: sentinel, to: linked.1)
        let directory = try fixture()
        try fm.removeItem(at: directory.1)
        try fm.createDirectory(at: directory.1, withIntermediateDirectories: false)
        let malformed = try fixture()
        try Data("{broken".utf8).write(to: malformed.0)
        let orphan = pending.appending(path: "\(UUID()).wav")
        try audio.write(to: orphan)
        let nested = pending.appending(path: "nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        let nestedJSON = nested.appending(path: original.manifestURL.lastPathComponent)
        let nestedWAV = nested.appending(path: original.audioURL.lastPathComponent)
        try fm.copyItem(at: original.manifestURL, to: nestedJSON)
        try audio.write(to: nestedWAV)
        try check(try service.pendingAudioFragments(sessionID: id).count == 1,
                  "Discovery excludes foreign, malformed, unsafe, non-WAV and nested entries")
        try service.removePendingAudio(sessionID: id)
        try check(!fm.fileExists(atPath: original.audioURL.path) && !fm.fileExists(atPath: original.manifestURL.path),
                  "Authorized cleanup deletes only exact manifest-matched WAV/JSON pair")
        let protected = [other.0, other.1, unknown.0, unknown.1, badAudio.0, badAudio.1,
                         wrongName.0, wrongName.1, symlink.0, symlink.1, linked.0, linked.1,
                         directory.0, directory.1, malformed.0, malformed.1, orphan, sentinel, nestedJSON, nestedWAV]
        try check(protected.allSatisfy { fm.fileExists(atPath: $0.path) },
                  "Other sessions and every unsafe/unpaired/nested sentinel remain untouched")
        try check(try Data(contentsOf: sentinel) == audio, "External sentinel audio remains byte-for-byte intact")
        let alias = root.appending(path: "pending-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: pending)
        let unsafe = RemoteRealtimeTranscriptionService(pendingDirectory: alias)
        do {
            try unsafe.removePendingAudio(sessionID: otherID)
            throw CheckFailure.assertion("symlink pending root accepted")
        } catch RemoteRealtimeTranscriptionService.PendingFragmentCleanupError.unsafePath {}
        try check(fm.fileExists(atPath: other.1.path), "Symlinked pending root is refused without deletion")
        try service.removePendingAudio(sessionID: id)
    }

    static func heldChecks(root: URL, abort: Bool, cancelFinish: Bool) async throws {
        let id = UUID()
        let client = HeldClient()
        let pending = root.appending(path: "held-pending-\(id)")
        let service = RemoteRealtimeTranscriptionService(client: client,
            finishTimeout: .milliseconds(25), pendingDirectory: pending,
            chunkDirectory: root.appending(path: "held-chunks-\(id)"))
        try start(service, id: id)
        service.append(buffer(1))
        service.splitCurrentUtterances(reason: .userPause)
        try await wait { !client.calls.values.isEmpty }
        if abort { service.abortForReconfiguration() }
        else if cancelFinish {
            let finishing = Task { await service.finish() }
            finishing.cancel()
            _ = await finishing.value
        } else { _ = await service.finish() }
        let label = abort ? "reconfiguration" : (cancelFinish ? "finish cancellation" : "finish timeout")
        try check(service.hasInFlightFinalAudio && service.hasUnresolvedFinalAudio
                    && !service.completionIsSafeToDiscardAudio,
                  "\(label) retains final in-flight identity and unresolved evidence")
        do {
            try service.removePendingAudio(sessionID: id)
            throw CheckFailure.assertion("cleanup raced outstanding final callback")
        } catch RemoteRealtimeTranscriptionService.PendingFragmentCleanupError.uploadsStillInFlight {}
        do {
            try start(service, id: id, offset: 2)
            throw CheckFailure.assertion("start ignored outstanding final callback")
        } catch is CheckFailure { throw CheckFailure.assertion("start ignored outstanding final callback") }
        catch {}
        await client.release()
        try await wait { !service.hasInFlightFinalAudio }
        try check(try service.pendingAudioFragments(sessionID: id).count == 1,
                  "\(label) late success is preserved, never mistaken for complete coverage")
        try service.removePendingAudio(sessionID: id)
        try check(try service.pendingAudioFragments(sessionID: id).isEmpty,
                  "\(label) cleanup succeeds only after all late file moves finish")
    }

    static func writerFailureChecks(root: URL) async throws {
        let fm = FileManager.default
        let chunks = root.appending(path: "failure-chunks")
        let held = root.appending(path: "failure-chunks-held")
        let service = RemoteRealtimeTranscriptionService(client: MockClient(),
            pendingDirectory: root.appending(path: "failure-pending"), chunkDirectory: chunks)
        let errors = Values<Bool>()
        service.onError = { _ in errors.append(true) }
        try start(service)
        service.append(buffer(1))
        _ = service.completionInfo // drain append before altering isolated fixture paths
        try fm.moveItem(at: chunks, to: held)
        try Data("blocks writer creation".utf8).write(to: chunks)
        service.splitCurrentUtterances(reason: .userPause)
        try check(!errors.values.isEmpty && service.hasUnresolvedFinalAudio,
                  "Split flush filesystem errors are surfaced and remembered")
        _ = await service.finish()
        try check(!service.completionIsSafeToDiscardAudio && service.hasUnresolvedFinalAudio,
                  "Stop flush failure cannot be silently treated as completion")
        try check(!(try fm.contentsOfDirectory(at: held, includingPropertiesForKeys: nil)).isEmpty,
                  "Failed flush does not delete the isolated original audio writers")
        try fm.removeItem(at: chunks)
        try fm.moveItem(at: held, to: chunks)
        try start(service)
        service.append(buffer(2.9, amplitude: 0))
        _ = service.completionInfo
        try fm.moveItem(at: chunks, to: held)
        try Data("blocks silent rotation".utf8).write(to: chunks)
        service.append(buffer(0.2, amplitude: 0))
        _ = service.completionInfo
        _ = await service.finish()
        try check(service.hasUnresolvedFinalAudio && !service.completionIsSafeToDiscardAudio,
                  "Silent writer rotation errors also prevent unsafe completion")
    }
}
