@preconcurrency import AVFoundation
import Foundation

final class RemoteRealtimeTranscriptionService: @unchecked Sendable {
    var onSegment: (@Sendable (TranscriptSegment) -> Void)?
    /// A replaceable, non-final result. It is never added to `finish()` output
    /// or persisted by this service. The final segment uses the same ID.
    var onPreview: (@Sendable (TranscriptSegment) -> Void)?
    var onStatus: (@Sendable (String) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    private let queue = DispatchQueue(label: "com.minuteflow.remote-asr", qos: .userInitiated)
    private let client: any ASRClient
    private let resultsLock = NSLock()
    private var maximumChunkDuration: TimeInterval = 15
    private let minimumChunkDuration: TimeInterval = 0.8
    private let silenceToFlush: TimeInterval = 0.7
    private let silentWriterRotation: TimeInterval = 3
    private let previewDelay: TimeInterval = 1.2
    private let continuationOverlap: TimeInterval = 0.45
    /// A transport hard cut may continue one utterance, but a display paragraph
    /// is never allowed to grow for an entire meeting when VAD is uncertain.
    private let maximumParagraphDuration: TimeInterval = 40
    private var configuration: ASRConfiguration?
    private var accumulators: [TranscriptSource: ChunkAccumulator] = [:]
    private var running = false
    private var completedSegments: [TranscriptSegment] = []
    private var recognitionGroups: [UUID: RecognitionGroupState] = [:]
    private var pendingUploads: [UploadJob] = []
    private var activeUploads: [UUID: Task<Void, Never>] = [:]
    private var activeUploadKinds: [UUID: UploadKind] = [:]
    private var activePreviewSources: [UUID: TranscriptSource] = [:]
    private var displayedPreviewEnds: [UUID: TimeInterval] = [:]
    // At most one preview per source is produced, so a third slot always leaves
    // capacity for a final result from either source.
    private let maximumConcurrentUploads = 3
    private let maximumPendingUploads = 8
    private let finishTimeout: Duration
    private let pendingDirectory: URL
    private let chunkDirectory: URL
    private var currentGeneration: UUID?
    private var finalizedGroupIDs: Set<UUID> = []
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var accountingSessionID: UUID?
    private var startedAtZero = false
    private var unresolvedEvidence = false
    private var finishCompleted = false
    private var requiredFinalJobIDs: Set<UUID> = []
    private var successfulFinalJobIDs: Set<UUID> = []

    struct CompletionInfo: Sendable {
        let sessionID: UUID?
        let requiredFinalJobs: Int
        let successfulFinalJobs: Int
        let hasUnresolvedFinalAudio: Bool
        let hasInFlightUploads: Bool
        let completionIsSafeToDiscardAudio: Bool
    }

    /// ASR-only evidence, NOT permission to delete a meeting's audio. The caller
    /// must also verify no disabled/unobserved ASR intervals or capture gaps,
    /// successful diarization, and durable text/metadata saves for this session.
    /// Neither returned text nor its latest timestamp proves full coverage.
    /// A same-session reconfiguration never clears unresolved evidence; only a
    /// genuinely new session resets accounting. Offline replacement is a
    /// separate parent-owned proof and does not retroactively change this one.
    var completionInfo: CompletionInfo {
        withQueueState {
            let unresolved = unresolvedEvidence || !startedAtZero
                || !requiredFinalJobIDs.isSubset(of: successfulFinalJobIDs)
                || accumulators.values.contains { $0.hasSpeech && $0.activeDuration > 0 }
            let inFlight = !activeUploads.isEmpty || !pendingUploads.isEmpty
            return CompletionInfo(
                sessionID: accountingSessionID,
                requiredFinalJobs: requiredFinalJobIDs.count,
                successfulFinalJobs: successfulFinalJobIDs.count,
                hasUnresolvedFinalAudio: unresolved,
                hasInFlightUploads: inFlight,
                completionIsSafeToDiscardAudio: accountingSessionID != nil
                    && finishCompleted && !running && !unresolved && !inFlight
                    && recognitionGroups.isEmpty
            )
        }
    }

    var hasUnresolvedFinalAudio: Bool { completionInfo.hasUnresolvedFinalAudio }
    var hasInFlightUploads: Bool { completionInfo.hasInFlightUploads }
    var completionIsSafeToDiscardAudio: Bool { completionInfo.completionIsSafeToDiscardAudio }

    /// Includes cancellation callbacks: a cancelled final job can still move a
    /// WAV into PendingTranscriptions until its callback has finished.
    var hasInFlightFinalAudio: Bool {
        withQueueState {
            pendingUploads.contains { $0.kind == .final }
                || activeUploadKinds.values.contains(.final)
        }
    }

    struct PendingAudioFragment: Sendable {
        let manifestURL: URL
        let audioURL: URL
    }

    /// Nonrecursive, manifest-bound discovery. Unpaired, malformed, symlinked,
    /// hard-linked, unknown-version, or non-WAV entries are left untouched.
    func pendingAudioFragments(sessionID: UUID) throws -> [PendingAudioFragment] {
        try withQueueState { try matchedPendingAudio(sessionID: sessionID) }
    }

    /// Caller MUST independently verify full offline processing + saved text
    /// and diarization, or obtain an explicit user discard. This removes only
    /// pending copies; it neither proves coverage nor clears failure accounting.
    /// It throws until recording and all final upload/cancellation callbacks
    /// have stopped, so a late callback cannot recreate deleted fragments.
    func removePendingAudio(sessionID: UUID) throws {
        try withQueueState {
            guard !running, accumulators.isEmpty, !hasInFlightFinalAudio else {
                throw PendingFragmentCleanupError.uploadsStillInFlight
            }
            for fragment in try matchedPendingAudio(sessionID: sessionID) {
                // Revalidate each pair immediately before its two exact deletes.
                guard try matchingPendingAudio(manifestURL: fragment.manifestURL,
                                               sessionID: sessionID) != nil else { continue }
                try FileManager.default.removeItem(at: fragment.audioURL)
                try FileManager.default.removeItem(at: fragment.manifestURL)
            }
        }
    }

    private func matchedPendingAudio(sessionID: UUID) throws -> [PendingAudioFragment] {
        guard FileManager.default.fileExists(atPath: pendingDirectory.path) else { return [] }
        try Self.validatePendingDirectory(pendingDirectory)
        return try FileManager.default.contentsOfDirectory(at: pendingDirectory,
            includingPropertiesForKeys: nil).compactMap {
                try matchingPendingAudio(manifestURL: $0, sessionID: sessionID)
            }.sorted { $0.manifestURL.lastPathComponent < $1.manifestURL.lastPathComponent }
    }

    private func matchingPendingAudio(manifestURL: URL, sessionID: UUID) throws -> PendingAudioFragment? {
        guard manifestURL.pathExtension == "json",
              manifestURL.deletingLastPathComponent().standardizedFileURL == pendingDirectory.standardizedFileURL,
              let fileID = UUID(uuidString: manifestURL.deletingPathExtension().lastPathComponent),
              fileID.uuidString.caseInsensitiveCompare(manifestURL.deletingPathExtension().lastPathComponent) == .orderedSame,
              try Self.isRegularUnlinkedFile(manifestURL) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: manifestURL.path)
        guard let size = attributes[.size] as? NSNumber, size.intValue <= 65_536,
              let manifest = try? JSONDecoder().decode(PendingTranscriptionManifest.self,
                                                       from: Data(contentsOf: manifestURL)),
              manifest.version == 1, manifest.sessionID == sessionID,
              TranscriptSource(rawValue: manifest.source) != nil,
              manifest.startTime.isFinite, manifest.startTime >= 0,
              manifest.duration.isFinite, manifest.duration > 0 else { return nil }
        let audioURL = manifestURL.deletingPathExtension().appendingPathExtension("wav")
        guard try Self.isRegularUnlinkedFile(audioURL) else { return nil }
        let file = try FileHandle(forReadingFrom: audioURL)
        defer { try? file.close() }
        let header = try file.read(upToCount: 12) ?? Data()
        guard header.count == 12, header.prefix(4) == Data("RIFF".utf8),
              header.suffix(4) == Data("WAVE".utf8) else { return nil }
        return PendingAudioFragment(manifestURL: manifestURL, audioURL: audioURL)
    }

    private static func validatePendingDirectory(_ directory: URL) throws {
        let normalized = directory.standardizedFileURL
        guard directory.isFileURL,
              normalized == normalized.resolvingSymlinksInPath(),
              try FileManager.default.attributesOfItem(atPath: normalized.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw PendingFragmentCleanupError.unsafePath
        }
    }

    private static func isRegularUnlinkedFile(_ url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return attributes[.type] as? FileAttributeType == .typeRegular
            && (attributes[.referenceCount] as? NSNumber)?.intValue == 1
    }

    enum PendingFragmentCleanupError: Error {
        case uploadsStillInFlight
        case unsafePath
    }

    // Callbacks run on the state queue too: synchronous public reads from a
    // callback must not deadlock by synchronously entering the same queue.
    private func withQueueState<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try body() }
        return try queue.sync(execute: body)
    }

    init(
        client: any ASRClient = RemoteASRClient(),
        finishTimeout: Duration = .seconds(15),
        pendingDirectory: URL? = nil,
        chunkDirectory: URL? = nil
    ) {
        self.client = client
        self.finishTimeout = finishTimeout
        self.chunkDirectory = chunkDirectory ?? Self.temporaryDirectory()
        self.pendingDirectory = pendingDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!.appending(path: "MinuteFlow/PendingTranscriptions", directoryHint: .isDirectory)
        queue.setSpecific(key: queueKey, value: 1)
    }

    func start(
        sessionID: UUID,
        sources: Set<TranscriptSource>,
        configuration: ASRConfiguration,
        maximumChunkDuration: TimeInterval,
        timelineOffset: TimeInterval = 0
    ) throws {
        let directory = chunkDirectory
        try queue.sync {
            guard !running, activeUploads.isEmpty, pendingUploads.isEmpty else {
                throw ASRQueueError.previousCleanupPending
            }
            let newSession = accountingSessionID != sessionID
            if newSession {
                accountingSessionID = sessionID
                startedAtZero = timelineOffset == 0
                unresolvedEvidence = false
                requiredFinalJobIDs = []
                successfulFinalJobIDs = []
                resultsLock.withLock { completedSegments = [] }
            } else {
                // A second start is not a new recording. We cannot certify the
                // interval between the old and new runtime configurations.
                unresolvedEvidence = true
            }
            finishCompleted = false
            if sources.isEmpty || !timelineOffset.isFinite || timelineOffset < 0 {
                unresolvedEvidence = true
            }
            self.configuration = configuration
            self.maximumChunkDuration = min(max(maximumChunkDuration, 10), 30)
            accumulators = [:]
            recognitionGroups = [:]
            finalizedGroupIDs = []
            displayedPreviewEnds = [:]
            pendingUploads = []
            currentGeneration = UUID()
            do {
                for source in sources {
                    accumulators[source] = try ChunkAccumulator(
                        sessionID: sessionID,
                        source: source,
                        directory: directory,
                        timelineOffset: timelineOffset.isFinite ? max(0, timelineOffset) : 0
                    )
                }
            } catch {
                unresolvedEvidence = true
                accumulators.values.forEach { $0.removeUnusedWriters() }
                accumulators.removeAll()
                throw error
            }
            running = true
        }
        if timelineOffset.isFinite && timelineOffset > 0 {
            onStatus?("已从 \(Int(timelineOffset)) 秒热启动转写 · 停顿后定稿")
        } else {
            onStatus?("智能分段已启动 · 停顿后定稿")
        }
    }

    /// Immediately abandons the old runtime configuration so a newly saved
    /// credential can take effect without stopping the recording.
    func abortForReconfiguration() {
        queue.sync {
            if accountingSessionID != nil { unresolvedEvidence = true }
            finishCompleted = false
            running = false
            currentGeneration = nil
            cancelOutstandingPreviews()
            pendingUploads.forEach { job in
                if job.kind == .preview {
                    try? FileManager.default.removeItem(at: job.url)
                } else {
                    preserveFailedChunk(job, reason: "模型配置已更新，可使用事后转写补齐")
                }
            }
            pendingUploads.removeAll()
            activeUploads.values.forEach { $0.cancel() }
            // Keep task identities until their completion callbacks have moved
            // any failed WAVs. Cleanup/start cannot race a late file move.
            for accumulator in accumulators.values {
                preserveUnsubmittedAudio(accumulator, reason: "模型配置已更新，未提交音频需事后补齐")
                accumulator.removeUnusedWriters(preserveAudio: accumulator.writer.duration > 0)
            }
            accumulators.removeAll()
            recognitionGroups.removeAll()
            finalizedGroupIDs.removeAll()
        }
    }

    func append(_ packet: CapturedAudioBuffer) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            guard let accumulator = self.accumulators[packet.source] else {
                self.unresolvedEvidence = true
                return
            }
            do {
                try accumulator.append(packet.buffer)
                let inputDuration = packet.buffer.format.sampleRate > 0
                    ? Double(packet.buffer.frameLength) / packet.buffer.format.sampleRate
                    : 0
                let level = AudioLevelMeter.normalizedLevel(for: packet.buffer)
                accumulator.observe(level: level, duration: inputDuration)

                let shouldFlushForSilence = accumulator.hasSpeech
                    && accumulator.activeDuration >= self.minimumChunkDuration
                    && accumulator.trailingSilence >= self.silenceToFlush
                let reachedMaximum = accumulator.hasSpeech
                    && accumulator.activeDuration >= self.maximumChunkDuration

                if shouldFlushForSilence {
                    try self.flush(accumulator, boundaryReason: .naturalPause, isTerminal: true)
                } else if reachedMaximum {
                    let closesParagraph = accumulator.groupDuration >= self.maximumParagraphDuration
                        || accumulator.trailingSilence >= 0.25
                    let reason: TranscriptBoundaryReason = accumulator.trailingSilence >= 0.25
                        ? .lowEnergyHardLimit
                        : .forcedHardLimit
                    try self.flush(accumulator, boundaryReason: reason, isTerminal: closesParagraph)
                } else if !accumulator.hasSpeech && accumulator.writer.duration >= self.silentWriterRotation {
                    try self.discardSilentChunk(accumulator)
                } else if accumulator.hasSpeech,
                          accumulator.activeDuration >= max(self.previewDelay, accumulator.nextPreviewAt) {
                    // Preview failures do not imply loss of final audio.
                    do { try self.submitPreview(accumulator) }
                    catch { self.onError?(error) }
                }
            } catch {
                self.unresolvedEvidence = true
                accumulator.needsRecovery = true
                self.onError?(error)
            }
        }
    }

    /// Ends the current utterance without stopping the transcription session.
    /// Used for explicit pause/resume boundaries and a single-source failure so
    /// text from opposite sides of that boundary is never merged silently.
    func splitCurrentUtterances(
        reason: TranscriptBoundaryReason,
        sources: Set<TranscriptSource>? = nil
    ) {
        queue.sync {
            guard running else { return }
            for (source, accumulator) in accumulators where sources?.contains(source) ?? true {
                do {
                    if accumulator.hasSpeech, accumulator.activeDuration > 0 {
                        try flush(accumulator, boundaryReason: reason, isTerminal: true)
                    } else if accumulator.writer.duration > 0 {
                        try discardSilentChunk(accumulator)
                    }
                } catch {
                    unresolvedEvidence = true
                    accumulator.needsRecovery = true
                    onError?(error)
                }
            }
        }
    }

    func finish() async -> [TranscriptSegment] {
        queue.sync {
            finishCompleted = false
            running = false
            cancelOutstandingPreviews()
            for accumulator in accumulators.values {
                if accumulator.hasSpeech, accumulator.activeDuration > 0 {
                    do {
                        try flush(accumulator, boundaryReason: .recordingStopped, isTerminal: true)
                    } catch {
                        unresolvedEvidence = true
                        preserveUnsubmittedAudio(accumulator, reason: error.localizedDescription)
                        onError?(error)
                    }
                } else if accumulator.needsRecovery {
                    preserveUnsubmittedAudio(accumulator, reason: "音频写入或轮换失败，需事后补齐")
                } else {
                    accumulator.writer.close()
                    try? FileManager.default.removeItem(at: accumulator.writer.url)
                }
                accumulator.removeUnusedWriters(preserveAudio: accumulator.hasSpeech || accumulator.needsRecovery)
            }
            accumulators.removeAll()
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: finishTimeout)
        while queue.sync(execute: { !pendingUploads.isEmpty || !activeUploads.isEmpty }) {
            if Task.isCancelled || clock.now >= deadline {
                queue.sync {
                    finishCompleted = true
                    cancelOutstandingUploads(reason: "停止录音时转写取消或达到收尾上限")
                }
                onStatus?("录音已保存；未完成的转写片段已留在本机待处理目录")
                return resultsLock.withLock { completedSegments.sorted { $0.startTime < $1.startTime } }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        queue.sync { finishCompleted = true }
        onStatus?(completionIsSafeToDiscardAudio ? "转写完成" : "转写尚有未完成音频；请保留录音并使用事后转写补齐")
        return resultsLock.withLock { completedSegments.sorted { $0.startTime < $1.startTime } }
    }

    private func submitPreview(_ accumulator: ChunkAccumulator) throws {
        // Avoid encoding and uploading another growing audio snapshot while
        // finalized speech is waiting for an upload slot.
        guard !pendingUploads.contains(where: { $0.kind == .final }),
              !activePreviewSources.values.contains(accumulator.source) else { return }
        guard let configuration, let previewWriter = try accumulator.takePreviewWriter() else { return }
        let duration = previewWriter.duration
        previewWriter.close()
        guard duration > 0.25 else {
            try? FileManager.default.removeItem(at: previewWriter.url)
            return
        }
        let job = UploadJob(
            id: UUID(),
            sessionID: accumulator.sessionID,
            generation: currentGeneration ?? UUID(),
            url: previewWriter.url,
            duration: duration,
            startTime: accumulator.writerStartTime,
            source: accumulator.source,
            configuration: configuration,
            utteranceGroupID: accumulator.utteranceGroupID,
            sequence: accumulator.sequence,
            boundaryReason: .legacyUnknown,
            overlapBefore: accumulator.overlapBefore,
            isTerminal: false,
            kind: .preview
        )
        // Drop obsolete queued previews, never final audio. At most one active
        // and one latest pending preview exist per source.
        let stale = pendingUploads.filter { $0.kind == .preview && $0.source == job.source }
        pendingUploads.removeAll { $0.kind == .preview && $0.source == job.source }
        stale.forEach { try? FileManager.default.removeItem(at: $0.url) }
        guard pendingUploads.count < maximumPendingUploads else {
            try? FileManager.default.removeItem(at: job.url)
            return
        }
        pendingUploads.append(job)
        pumpUploads()
        onStatus?("正在生成临时预览…")
    }

    private func flush(
        _ accumulator: ChunkAccumulator,
        boundaryReason: TranscriptBoundaryReason,
        isTerminal: Bool
    ) throws {
        guard let configuration else { throw RemoteModelError.invalidResponse }
        let oldWriter = accumulator.writer
        let duration = oldWriter.duration
        let startTime = accumulator.writerStartTime
        let groupID = accumulator.utteranceGroupID
        let sequence = accumulator.sequence
        let jobOverlapBefore = accumulator.overlapBefore
        let endTime = startTime + duration

        let nextWriter = try WAVChunkWriter(directory: chunkDirectory)
        var advanced = false
        defer {
            if !advanced {
                nextWriter.close()
                try? FileManager.default.removeItem(at: nextWriter.url)
            }
        }
        let nextPreviewWriter = try WAVChunkWriter(directory: chunkDirectory, retainSnapshot: true)
        defer {
            if !advanced {
                nextPreviewWriter.close()
                try? FileManager.default.removeItem(at: nextPreviewWriter.url)
            }
        }
        oldWriter.close()
        accumulator.discardPreviewWriter()
        var overlapBefore: TimeInterval = 0
        if !isTerminal,
           let overlapBuffer = try WAVChunkWriter.readTail(from: oldWriter.url, duration: continuationOverlap) {
            try nextWriter.append(overlapBuffer)
            try nextPreviewWriter.append(overlapBuffer)
            overlapBefore = nextWriter.duration
        }
        accumulator.advance(
            to: nextWriter,
            nextStartTime: endTime - overlapBefore,
            continuingGroup: !isTerminal,
            overlapDuration: overlapBefore,
            nextPreviewWriter: nextPreviewWriter
        )
        advanced = true

        onStatus?("正在识别 \(Int(startTime))–\(Int(startTime + duration)) 秒…")
        let job = UploadJob(
            id: UUID(),
            sessionID: accumulator.sessionID,
            generation: currentGeneration ?? UUID(),
            url: oldWriter.url,
            duration: duration,
            startTime: startTime,
            source: accumulator.source,
            configuration: configuration,
            utteranceGroupID: groupID,
            sequence: sequence,
            boundaryReason: boundaryReason,
            overlapBefore: jobOverlapBefore,
            isTerminal: isTerminal,
            kind: .final
        )
        requiredFinalJobIDs.insert(job.id)
        var group = recognitionGroups[groupID] ?? RecognitionGroupState(source: accumulator.source)
        group.enqueuedSequences.insert(sequence)
        if isTerminal { group.terminalSequence = sequence }
        recognitionGroups[groupID] = group
        // The final request supersedes the preview for this source. Keep its
        // last displayed text up, but free its request and queue entry.
        let superseded = pendingUploads.filter { $0.kind == .preview && $0.source == job.source }
        pendingUploads.removeAll { $0.kind == .preview && $0.source == job.source }
        superseded.forEach { try? FileManager.default.removeItem(at: $0.url) }
        for (id, source) in activePreviewSources where source == job.source {
            activeUploads[id]?.cancel()
        }
        guard pendingUploads.count < maximumPendingUploads else {
            preserveFailedChunk(job, reason: "等待队列达到上限")
            markJobComplete(job, result: .failure(ASRQueueError.backlogLimitReached))
            onError?(ASRQueueError.backlogLimitReached)
            return
        }
        if let firstPreview = pendingUploads.firstIndex(where: { $0.kind == .preview }) {
            pendingUploads.insert(job, at: firstPreview)
        } else {
            pendingUploads.append(job)
        }
        pumpUploads()
    }

    private func discardSilentChunk(_ accumulator: ChunkAccumulator) throws {
        let duration = accumulator.writer.duration
        let oldURL = accumulator.writer.url
        let nextWriter = try WAVChunkWriter(directory: chunkDirectory)
        var advanced = false
        defer {
            if !advanced {
                nextWriter.close()
                try? FileManager.default.removeItem(at: nextWriter.url)
            }
        }
        let nextPreviewWriter = try WAVChunkWriter(directory: chunkDirectory, retainSnapshot: true)
        accumulator.writer.close()
        accumulator.discardAndAdvance(to: nextWriter, previewWriter: nextPreviewWriter, duration: duration)
        advanced = true
        try? FileManager.default.removeItem(at: oldURL)
    }

    private func pumpUploads() {
        while activeUploads.count < maximumConcurrentUploads, !pendingUploads.isEmpty {
            guard let index = pendingUploads.firstIndex(where: {
                $0.kind == .final || !activePreviewSources.values.contains($0.source)
            }) else { break }
            let job = pendingUploads.remove(at: index)
            let task = Task { [weak self] in
                guard let self else { return }
                let result: Result<String, Error>
                do {
                    result = .success(try await self.transcribeWithRetry(job))
                } catch {
                    result = .failure(error)
                }
                self.queue.async { [weak self] in
                    self?.completeUpload(job, result: result)
                }
            }
            activeUploads[job.id] = task
            activeUploadKinds[job.id] = job.kind
            if job.kind == .preview { activePreviewSources[job.id] = job.source }
        }
        let backlog = pendingUploads.count + activeUploads.count
        if backlog > maximumConcurrentUploads {
            onStatus?("网络较慢，已有 \(backlog) 段排队；录音不会中断")
        }
    }

    private func transcribeWithRetry(_ job: UploadJob) async throws -> String {
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                return try await client.transcribe(wavURL: job.url, configuration: job.configuration) { [weak self] text in
                    self?.queue.async { [weak self] in self?.publishPartial(job, text: text) }
                }
            } catch {
                lastError = error
                guard job.kind == .final, attempt < 2, Self.isRetryable(error) else { throw error }
                let delay = UInt64(500 * (1 << attempt)) * 1_000_000
                try await Task.sleep(nanoseconds: delay)
            }
        }
        throw lastError ?? RemoteModelError.invalidResponse
    }

    private func completeUpload(_ job: UploadJob, result: Result<String, Error>) {
        activeUploads[job.id] = nil
        activeUploadKinds[job.id] = nil
        activePreviewSources[job.id] = nil
        guard job.generation == currentGeneration else {
            if job.kind == .preview {
                try? FileManager.default.removeItem(at: job.url)
            } else {
                preserveFailedChunk(job, reason: "转写任务已取消或属于上一条会议")
            }
            return
        }
        if job.kind == .preview {
            completePreview(job, result: result)
            pumpUploads()
            return
        }
        let result = result.flatMap { text -> Result<String, Error> in
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .failure(RemoteModelError.invalidResponse) : .success(text)
        }
        switch result {
        case .success(let text):
            try? FileManager.default.removeItem(at: job.url)
            publishPartial(job, text: text, requiresActive: false)
            markJobComplete(job, result: .success(text))
            onStatus?("已识别至 \(Int(job.startTime + job.duration)) 秒，等待下一段…")
        case .failure(let error):
            preserveFailedChunk(job, reason: error.localizedDescription)
            markJobComplete(job, result: .failure(error))
            onError?(error)
        }

        pumpUploads()
    }

    private func completePreview(_ job: UploadJob, result: Result<String, Error>) {
        try? FileManager.default.removeItem(at: job.url)
        guard !finalizedGroupIDs.contains(job.utteranceGroupID) else { return }
        guard case .success(let text) = result else {
            onStatus?("临时预览暂不可用；最终转写仍在继续")
            return
        }
        guard running else { return }
        publishPartial(job, text: text, requiresActive: false)
    }

    private func publishPartial(_ job: UploadJob, text: String, requiresActive: Bool = true) {
        guard job.generation == currentGeneration,
              (job.kind == .final || running),
              (!requiresActive || activeUploads[job.id] != nil),
              !finalizedGroupIDs.contains(job.utteranceGroupID), !text.isEmpty else { return }
        let end = job.startTime + job.duration
        guard end >= (displayedPreviewEnds[job.utteranceGroupID] ?? 0) else { return }
        displayedPreviewEnds[job.utteranceGroupID] = end
        // Earlier hard-cut results remain visible when the next window grows.
        var units = recognitionGroups[job.utteranceGroupID]?.results
            .filter { $0.key < job.sequence }.map(\.value) ?? []
        units.append(RecognitionResult(id: job.id, startTime: job.startTime, endTime: end,
                                      rawText: text, boundaryReason: job.boundaryReason, overlapBefore: job.overlapBefore))
        units.sort { $0.startTime < $1.startTime }
        let assembled = TranscriptTextAssembler.assemble(units)
        let preview = TranscriptSegment(
            id: job.utteranceGroupID,
            startTime: units.first?.startTime ?? job.startTime,
            endTime: end,
            text: assembled,
            source: job.source,
            isFinal: false,
            originalText: assembled
        )
        onPreview?(preview)
        onStatus?("文字正在更新 · 停顿后定稿")
    }

    private func markJobComplete(_ job: UploadJob, result: Result<String, Error>) {
        if job.kind == .final, job.sessionID == accountingSessionID {
            switch result {
            case .success: successfulFinalJobIDs.insert(job.id)
            case .failure: unresolvedEvidence = true
            }
        }
        guard var group = recognitionGroups[job.utteranceGroupID] else { return }
        switch result {
        case .success(let rawText):
            group.results[job.sequence] = RecognitionResult(
                id: job.id,
                startTime: job.startTime,
                endTime: job.startTime + job.duration,
                rawText: rawText,
                boundaryReason: job.boundaryReason,
                overlapBefore: job.overlapBefore
            )
        case .failure:
            group.failedSequences.insert(job.sequence)
        }
        recognitionGroups[job.utteranceGroupID] = group
        finalizeGroupIfReady(job.utteranceGroupID)
    }

    private func finalizeGroupIfReady(_ groupID: UUID) {
        guard let group = recognitionGroups[groupID], let terminal = group.terminalSequence else { return }
        let expected = Set(0...terminal)
        let completed = Set(group.results.keys).union(group.failedSequences)
        guard expected.isSubset(of: completed) else { return }
        recognitionGroups[groupID] = nil
        finalizedGroupIDs.insert(groupID)
        displayedPreviewEnds[groupID] = nil

        let units = group.results.values.sorted {
            if $0.startTime == $1.startTime { return $0.id.uuidString < $1.id.uuidString }
            return $0.startTime < $1.startTime
        }
        guard !units.isEmpty else { return }
        let assembledText = TranscriptTextAssembler.assemble(units)
        let rawText = units.map(\.rawText).joined(separator: "\n")
        let fragments = units.map {
            TranscriptRecognitionFragment(
                id: $0.id,
                startTime: $0.startTime,
                endTime: $0.endTime,
                originalText: $0.rawText,
                boundaryReason: $0.boundaryReason,
                overlapBefore: $0.overlapBefore
            )
        }
        let segment = TranscriptSegment(
            id: groupID,
            startTime: units.map(\.startTime).min() ?? 0,
            endTime: units.map(\.endTime).max() ?? 0,
            text: assembledText,
            source: group.source,
            isFinal: true,
            originalText: rawText,
            recognitionFragments: fragments,
            boundaryReason: units.last?.boundaryReason
        )
        resultsLock.withLock {
            completedSegments.append(segment)
            completedSegments.sort {
                if $0.startTime == $1.startTime { return $0.id.uuidString < $1.id.uuidString }
                return $0.startTime < $1.startTime
            }
        }
        onSegment?(segment)
    }

    private func preserveFailedChunk(_ job: UploadJob, reason: String) {
        guard job.kind == .final else {
            try? FileManager.default.removeItem(at: job.url)
            return
        }
        if job.sessionID == accountingSessionID {
            requiredFinalJobIDs.insert(job.id)
            unresolvedEvidence = true
        }
        let directory = pendingDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.validatePendingDirectory(directory)
            let destination = directory.appending(path: job.url.lastPathComponent)
            if FileManager.default.fileExists(atPath: job.url.path) {
                try FileManager.default.moveItem(at: job.url, to: destination)
            }
            guard try Self.isRegularUnlinkedFile(destination) else {
                throw PendingFragmentCleanupError.unsafePath
            }
            let manifest = PendingTranscriptionManifest(
                version: 1,
                sessionID: job.sessionID,
                source: job.source.rawValue,
                startTime: job.startTime,
                duration: job.duration,
                endpoint: job.configuration.endpoint.absoluteString,
                model: job.configuration.model,
                language: job.configuration.language,
                transport: job.configuration.transport.rawValue,
                reason: String(reason.prefix(300)),
                createdAt: Date()
            )
            let manifestURL = destination.deletingPathExtension().appendingPathExtension("json")
            try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)
            onStatus?("有片段暂未识别，已连同处理清单保存在本机")
        } catch {
            onError?(error)
        }
    }

    private func preserveUnsubmittedAudio(_ accumulator: ChunkAccumulator, reason: String) {
        guard accumulator.writer.duration > 0, let configuration else { return }
        accumulator.writer.close()
        preserveFailedChunk(UploadJob(
            id: UUID(), sessionID: accumulator.sessionID,
            generation: currentGeneration ?? UUID(), url: accumulator.writer.url,
            duration: accumulator.writer.duration, startTime: accumulator.writerStartTime,
            source: accumulator.source, configuration: configuration,
            utteranceGroupID: accumulator.utteranceGroupID, sequence: accumulator.sequence,
            boundaryReason: .sourceInterrupted, overlapBefore: accumulator.overlapBefore,
            isTerminal: true, kind: .final
        ), reason: reason)
    }

    private func cancelOutstandingUploads(reason: String) {
        if pendingUploads.contains(where: { $0.kind == .final })
            || activeUploadKinds.values.contains(.final) {
            unresolvedEvidence = true
        }
        let queued = pendingUploads
        pendingUploads.removeAll()
        queued.forEach { preserveFailedChunk($0, reason: reason) }
        currentGeneration = nil
        activeUploads.values.forEach { $0.cancel() }
    }

    private func cancelOutstandingPreviews() {
        let previews = pendingUploads.filter { $0.kind == .preview }
        pendingUploads.removeAll { $0.kind == .preview }
        previews.forEach { try? FileManager.default.removeItem(at: $0.url) }
        for (id, kind) in activeUploadKinds where kind == .preview {
            activeUploads[id]?.cancel()
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if let remote = error as? RemoteModelError,
           case .server(let status, _) = remote {
            return status == 408 || status == 429 || (500...599).contains(status)
        }
        if let urlError = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost]
                .contains(urlError.code)
        }
        return false
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "MinuteFlow-ASR", directoryHint: .isDirectory)
    }
}

private struct UploadJob: Sendable {
    let id: UUID
    let sessionID: UUID
    let generation: UUID
    let url: URL
    let duration: TimeInterval
    let startTime: TimeInterval
    let source: TranscriptSource
    let configuration: ASRConfiguration
    let utteranceGroupID: UUID
    let sequence: Int
    let boundaryReason: TranscriptBoundaryReason
    let overlapBefore: TimeInterval
    let isTerminal: Bool
    let kind: UploadKind
}

private enum UploadKind: Sendable {
    case preview
    case final
}

private struct PendingTranscriptionManifest: Codable {
    let version: Int
    let sessionID: UUID
    let source: String
    let startTime: TimeInterval
    let duration: TimeInterval
    let endpoint: String
    let model: String
    let language: String
    let transport: String
    let reason: String
    let createdAt: Date
}

private enum ASRQueueError: LocalizedError {
    case backlogLimitReached
    case previousCleanupPending

    var errorDescription: String? {
        switch self {
        case .backlogLimitReached:
            "网络识别队列已满；该语音片段和处理清单已保存在本机，原始会议录音不受影响。"
        case .previousCleanupPending:
            "上一条会议的网络转写仍在取消中；本次只录音，不启动远程转写。"
        }
    }
}

private final class ChunkAccumulator: @unchecked Sendable {
    let sessionID: UUID
    let source: TranscriptSource
    var writer: WAVChunkWriter
    var previewWriter: WAVChunkWriter?
    var writerStartTime: TimeInterval = 0
    var groupStartTime: TimeInterval = 0
    var hasSpeech = false
    var needsRecovery = false
    var trailingSilence: TimeInterval = 0
    var speechStartedAtWriterDuration: TimeInterval?
    var voiceActivity = AdaptiveVoiceActivityDetector()
    var utteranceGroupID = UUID()
    var sequence = 0
    var overlapBefore: TimeInterval = 0
    var nextPreviewAt: TimeInterval = 1.2

    var activeDuration: TimeInterval {
        guard let speechStartedAtWriterDuration else { return 0 }
        return max(0, writer.duration - speechStartedAtWriterDuration)
    }

    var groupDuration: TimeInterval {
        max(0, writerStartTime + writer.duration - groupStartTime)
    }

    init(
        sessionID: UUID,
        source: TranscriptSource,
        directory: URL,
        timelineOffset: TimeInterval = 0
    ) throws {
        self.sessionID = sessionID
        self.source = source
        writer = try WAVChunkWriter(directory: directory)
        previewWriter = try WAVChunkWriter(directory: directory, retainSnapshot: true)
        writerStartTime = timelineOffset
        groupStartTime = timelineOffset
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        try writer.append(buffer)
        // Redundant preview failure cannot invalidate the final writer or VAD.
        do { try previewWriter?.append(buffer) }
        catch { discardPreviewWriter() }
    }

    func takePreviewWriter() throws -> WAVChunkWriter? {
        // The first request still starts at 1.2s and streams its response. Later
        // snapshots resend the prefix, so space them farther apart as it grows.
        nextPreviewAt = activeDuration + max(2.5, activeDuration * 0.65)
        return try previewWriter?.snapshot()
    }

    func discardPreviewWriter() {
        previewWriter?.close()
        if let previewURL = previewWriter?.url {
            try? FileManager.default.removeItem(at: previewURL)
        }
        previewWriter = nil
    }

    func observe(level: Float, duration: TimeInterval) {
        let observation = voiceActivity.observe(level: level, duration: duration)
        trailingSilence = observation.trailingSilence
        if observation.speechStarted, !hasSpeech {
            hasSpeech = true
            // Capture callbacks are normally short, but tests, imports and
            // some aggregate devices can deliver multi-second buffers. The
            // whole observed buffer may contain the speech that opened VAD.
            speechStartedAtWriterDuration = max(0, writer.duration - duration)
        }
    }

    func advance(
        to nextWriter: WAVChunkWriter,
        nextStartTime: TimeInterval,
        continuingGroup: Bool,
        overlapDuration: TimeInterval,
        nextPreviewWriter: WAVChunkWriter?
    ) {
        writer = nextWriter
        previewWriter = nextPreviewWriter
        writerStartTime = nextStartTime
        overlapBefore = overlapDuration
        trailingSilence = 0
        speechStartedAtWriterDuration = continuingGroup ? 0 : nil
        hasSpeech = continuingGroup
        voiceActivity.reset(continuingSpeech: continuingGroup)
        nextPreviewAt = 1.2
        if continuingGroup {
            sequence += 1
        } else {
            utteranceGroupID = UUID()
            sequence = 0
            groupStartTime = nextStartTime
        }
    }

    func discardAndAdvance(
        to nextWriter: WAVChunkWriter,
        previewWriter nextPreviewWriter: WAVChunkWriter,
        duration: TimeInterval
    ) {
        discardPreviewWriter()
        writer = nextWriter
        previewWriter = nextPreviewWriter
        writerStartTime += duration
        hasSpeech = false
        trailingSilence = 0
        speechStartedAtWriterDuration = nil
        groupStartTime = writerStartTime
        voiceActivity.reset(continuingSpeech: false)
        overlapBefore = 0
        nextPreviewAt = 1.2
    }

    func removeUnusedWriters(preserveAudio: Bool = false) {
        writer.close()
        if !preserveAudio { try? FileManager.default.removeItem(at: writer.url) }
        discardPreviewWriter()
    }
}

private struct RecognitionResult: Sendable {
    let id: UUID
    let startTime: TimeInterval
    let endTime: TimeInterval
    let rawText: String
    let boundaryReason: TranscriptBoundaryReason
    let overlapBefore: TimeInterval
}

private struct RecognitionGroupState: Sendable {
    let source: TranscriptSource
    var enqueuedSequences: Set<Int> = []
    var terminalSequence: Int?
    var results: [Int: RecognitionResult] = [:]
    var failedSequences: Set<Int> = []
}

private enum TranscriptTextAssembler {
    static func assemble(_ units: [RecognitionResult]) -> String {
        units.reduce(into: "") { assembled, unit in
            let next = unit.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !next.isEmpty else { return }
            guard !assembled.isEmpty else {
                assembled = next
                return
            }
            if unit.overlapBefore > 0 {
                assembled = stitch(assembled, next)
            } else {
                assembled += separator(between: assembled, and: next) + next
            }
        }
    }

    private static func stitch(_ previous: String, _ next: String) -> String {
        let left = Array(previous)
        let right = Array(next)
        let maximum = min(40, left.count, right.count)
        if maximum >= 2 {
            for count in stride(from: maximum, through: 2, by: -1) {
                let suffix = String(left.suffix(count)).lowercased()
                let prefix = String(right.prefix(count)).lowercased()
                guard suffix == prefix else { continue }
                let remainder = String(right.dropFirst(count))
                return previous + separator(between: previous, and: remainder) + remainder
            }
        }
        return previous + separator(between: previous, and: next) + next
    }

    private static func separator(between previous: String, and next: String) -> String {
        guard let left = previous.last, let right = next.first else { return "" }
        return isASCIIWordCharacter(left) && isASCIIWordCharacter(right) ? " " : ""
    }

    private static func isASCIIWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_")
        }
    }
}
