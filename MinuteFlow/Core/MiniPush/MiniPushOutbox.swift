import Foundation
import CryptoKit

struct MiniPushDestination: Codable, Equatable, Sendable {
    var host = ""
    var user = ""
    var root = ""
    var expectedVolumeUUID = ""

    var acceptsMeetingBundle: Bool { isValid && root.hasSuffix("/Meetings") }

    var isValid: Bool {
        func matches(_ value: String, _ pattern: String) -> Bool {
            value.range(of: pattern, options: .regularExpression) != nil
        }
        let parts = root.split(separator: "/", omittingEmptySubsequences: false)
        return (root.hasSuffix("/Meetings") || root.hasSuffix("/Transcripts")) && !root.hasPrefix("/Volumes/Data/")
            && matches(host, "\\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\\z")
            && matches(user, "\\A[A-Za-z_][A-Za-z0-9_-]{0,63}\\z")
            && root.hasPrefix("/") && parts.count > 2
            && parts.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            && matches(root, "\\A/[A-Za-z0-9_./ -]+\\z")
            && UUID(uuidString: expectedVolumeUUID) != nil
    }
}

struct MiniPushConfiguration: Codable, Sendable {
    var destination = MiniPushDestination()
    var enabled = false
    var approved = false
}

struct MiniPushJob: Codable, Sendable {
    let id: UUID
    let title: String
    let date: Date
    let markdown: String
    var provenance = "MinuteFlow/macOS"
    var generatedAt = Date()
    var sourceDevice = "macos-unassigned"
    var destination: MiniPushDestination? = nil
    var attempts = 0
    var nextAttemptAt: Date? = nil
    var deliveredAt: Date? = nil
    var lastError: String? = nil
    // Optional fields keep persisted v1 jobs decodable, with their exact v1 identity.
    var textFiles: [String: Data]? = nil
    var transcriptionComplete: Bool? = nil
    var sourceRevision: Int? = nil
    var markdownDigest: String? = nil
    var previousMarkdownDigest: String? = nil
    // Existing parked jobs never opt in merely because their target is supported again.
    var bundleDigest: String? = nil
    var bundleReceipt: String? = nil
    var isMeetingBundle: Bool { bundleDigest != nil && markdown.isEmpty }
    var isMarkdownOnly: Bool { markdownDigest != nil && markdown.isEmpty }
    func canDeliver(to target: MiniPushDestination) -> Bool {
        destination == target && (target.acceptsMeetingBundle ? isMeetingBundle : isMarkdownOnly)
    }
    static let allowedTextFiles: Set<String> = ["transcript.md", "transcript.json", "minutes.md"]
    var exportedFiles: [String: Data] { textFiles ?? ["minutes.md": Data(markdown.utf8)] }
    var contentHash: String { Self.hash(Data(markdown.utf8)) }
    /// Canonical exported bytes are shared by identity, publication and restart verification.
    var metadataData: Data {
        get throws {
            if let textFiles {
                struct TextMetadata: Encodable {
                    let schema_version = 2
                    let source = "minute-flow"
                    let id: UUID
                    let title: String
                    let date: Date
                    let generated_at: Date
                    let source_device: String
                    let source_revision: Int
                    let transcription_complete: Bool
                    let files: [String: String]
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                return try encoder.encode(TextMetadata(id: id, title: title, date: date,
                    generated_at: generatedAt, source_device: sourceDevice,
                    source_revision: sourceRevision ?? 0, transcription_complete: transcriptionComplete ?? false,
                    files: textFiles.mapValues(Self.hash)))
            }
            struct Metadata: Encodable {
                let schema_version = 1
                let source = "minute-flow"
                let id: UUID
                let title: String
                let date: Date
                let provenance: String
                let generated_at: Date
                let source_device: String
                let content_sha256: String
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(Metadata(id: id, title: title, date: date,
                provenance: provenance, generated_at: generatedAt,
                source_device: sourceDevice, content_sha256: contentHash))
        }
    }
    /// SHA-256(metadata.json bytes || minutes.md bytes); Markdown's SHA stays separate.
    var revisionHash: String {
        get throws {
            if let bundleReceipt { return bundleReceipt }
            if let markdownDigest { return markdownDigest }
            var bytes = try metadataData
            for name in exportedFiles.keys.sorted() { bytes.append(exportedFiles[name]!) }
            return Self.hash(bytes)
        }
    }
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

protocol MiniPushTransport: Sendable {
    /// Return the verified revision hash (metadata + minutes), never merely an SSH exit status.
    func deliver(_ job: MiniPushJob, to destination: MiniPushDestination) async throws -> String
}

enum MiniPushError: Error, LocalizedError {
    case invalidDestination, invalidPayload, busy, verification, transport, conflict
    var errorDescription: String? {
        switch self {
        case .invalidDestination: "目标无效：请核实主机、用户、绝对目录及卷 UUID。"
        case .invalidPayload: "文字快照无效：请核对正式纪要及逐字稿。"
        case .conflict: "同一 UUID 已有不同来源或不同版本；未覆盖，双方原件保留。"
        case .busy: "正在发送，请等待本批完成后更改目标。"
        case .verification: "远端校验未通过；原件保留，稍后重试。"
        case .transport: "SSH 发送失败或超时；请检查免交互认证、已信任主机及目标卷。"
        }
    }
}

@MainActor
final class MiniPushOutbox {
    private struct State: Codable {
        var configuration = MiniPushConfiguration()
        var sourceDevice = "macos-" + UUID().uuidString.lowercased()
        var jobs: [MiniPushJob] = []
    }
    private var state: State
    private let fileURL: URL
    private(set) var isDraining = false
    private(set) var storageError: String?
    var jobs: [MiniPushJob] { state.jobs }
    var configuration: MiniPushConfiguration { state.configuration }

    init(fileURL: URL) throws {
        self.fileURL = fileURL
        state = FileManager.default.fileExists(atPath: fileURL.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: fileURL)) : State()
    }

    func enqueue(id: UUID, title: String, date: Date, markdown: String) throws {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var job = MiniPushJob(id: id, title: title, date: date, markdown: markdown)
        job.sourceDevice = state.sourceDevice
        // Only a confirmed target can bind new jobs. Unassigned jobs require explicit adoption.
        if configuration.approved { job.destination = configuration.destination }
        // Match canonical export content across ALL bindings, ignoring only the new
        // enqueue timestamp. Reuse the first revision's frozen generation time so
        // later adoption/retargeting cannot manufacture conflicting metadata.
        if let original = try state.jobs.first(where: { existing in
            guard existing.markdown == job.markdown else { return false }
            var candidate = job
            candidate.generatedAt = existing.generatedAt
            return try candidate.metadataData == existing.metadataData
        }) {
            job.generatedAt = original.generatedAt
        }
        let revisionHash = try job.revisionHash
        guard try !state.jobs.contains(where: {
            try $0.id == id && $0.revisionHash == revisionHash && $0.destination == job.destination
        }) else { return }
        var next = state
        next.jobs.append(job)
        try persist(next)
    }

    /// Full snapshots only. A later return to older content still gets a newer source revision.
    func enqueueText(id: UUID, title: String, date: Date, files: [String: Data], transcriptionComplete: Bool) throws {
        if configuration.destination.acceptsMeetingBundle {
            try enqueueBundle(id: id, title: title, date: date, files: files, transcriptionComplete: transcriptionComplete)
            return
        }
        guard files.count == 1, let md = files["transcript.md"], md.count <= 64 * 1024 * 1024,
              let text = String(data: md, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw MiniPushError.invalidPayload }
        guard configuration.destination.isValid else { throw MiniPushError.invalidDestination }
        // Bind to the declared target even before approval; changing it never moves work.
        var job = MiniPushJob(id: id, title: "", date: date, markdown: "")
        job.sourceDevice = state.sourceDevice
        job.textFiles = files
        job.transcriptionComplete = transcriptionComplete
        job.destination = configuration.destination
        job.markdownDigest = MiniPushJob.hash(md)
        let prior = state.jobs.filter { $0.id == id && $0.sourceDevice == state.sourceDevice && $0.isMarkdownOnly && $0.destination == job.destination }
        let latest = prior.max { ($0.sourceRevision ?? 0) < ($1.sourceRevision ?? 0) }
        if latest?.markdownDigest == job.markdownDigest { return }
        let revision = latest?.sourceRevision ?? 0
        guard revision < Int.max else { throw MiniPushError.invalidPayload }
        job.sourceRevision = revision + 1
        job.previousMarkdownDigest = latest?.markdownDigest
        var next = state
        next.jobs.append(job)
        try persist(next)
    }

    private func enqueueBundle(id: UUID, title: String, date: Date, files: [String: Data], transcriptionComplete: Bool) throws {
        guard Set(files.keys) == MiniPushJob.allowedTextFiles, transcriptionComplete,
              let md = files["transcript.md"], let json = files["transcript.json"], let minutes = files["minutes.md"],
              md.count <= 64 * 1024 * 1024, json.count <= 8 * 1024 * 1024, minutes.count <= 2 * 1024 * 1024,
              [md, minutes].allSatisfy({ String(data: $0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }),
              (try? JSONSerialization.jsonObject(with: json)) is [String: Any] else { throw MiniPushError.invalidPayload }
        var job = MiniPushJob(id: id, title: title, date: date, markdown: "")
        job.destination = configuration.destination
        job.sourceDevice = state.sourceDevice
        job.transcriptionComplete = transcriptionComplete
        job.textFiles = files
        let prior = state.jobs.filter { $0.id == id && $0.sourceDevice == state.sourceDevice && $0.destination == job.destination && !$0.isMarkdownOnly }
        let latest = prior.max { ($0.sourceRevision ?? 0) < ($1.sourceRevision ?? 0) }
        job.generatedAt = date
        job.bundleDigest = MiniPushJob.hash(try job.metadataData)
        if latest?.bundleDigest == job.bundleDigest { return }
        let revision = latest?.sourceRevision ?? 0
        guard revision < Int.max else { throw MiniPushError.invalidPayload }
        job.generatedAt = Date()
        job.sourceRevision = revision + 1
        var next = state
        next.jobs.append(job)
        try persist(next)
    }

    func saveDestination(_ destination: MiniPushDestination) throws {
        guard !isDraining else { throw MiniPushError.busy }
        var next = state
        next.configuration = MiniPushConfiguration(destination: destination)
        try persist(next)
    }

    func approveAndEnable(bindUnassigned: Bool) throws {
        guard !isDraining else { throw MiniPushError.busy }
        guard configuration.destination.isValid else { throw MiniPushError.invalidDestination }
        var next = state
        next.configuration.enabled = true
        next.configuration.approved = true
        // Intentionally ignore adoption: no prior queue entry may be retargeted.
        try persist(next)
    }

    func disable() throws {
        var next = state
        next.configuration.enabled = false
        try persist(next)
    }

    /// Sequential, at most three attempts per pass; a failed pass cannot hold up recording.
    func drain(using transport: any MiniPushTransport, now: Date = Date()) async {
        guard !isDraining, configuration.enabled, configuration.approved,
              configuration.destination.isValid else { return }
        isDraining = true
        defer { isDraining = false }
        let destination = configuration.destination
        var firstForMeeting = Set<UUID>()
        let candidates = state.jobs.indices.filter {
            let job = state.jobs[$0]
            return job.canDeliver(to: destination) && job.deliveredAt == nil
                && firstForMeeting.insert(job.id).inserted && (job.nextAttemptAt ?? .distantPast) <= now
        }.prefix(3)
        for index in candidates {
            guard configuration.enabled, configuration.destination == destination, !Task.isCancelled else { break }
            let job = state.jobs[index]
            var next = state
            do {
                let receipt = try await transport.deliver(job, to: destination)
                guard receipt == (try job.revisionHash) else { throw MiniPushError.verification }
                // Enqueue may append while awaiting. Always merge into current state.
                next = state
                next.jobs[index].deliveredAt = now
                next.jobs[index].lastError = nil
                if job.isMeetingBundle { next.jobs[index].bundleReceipt = receipt }
                next.jobs[index].textFiles = nil  // receipts are hashes, never a persistent second body
            } catch {
                next = state
                next.jobs[index].attempts = min(job.attempts + 1, 30)
                next.jobs[index].nextAttemptAt = now.addingTimeInterval(min(3600, 30 * pow(2, Double(min(job.attempts, 7)))))
                // Never persist arbitrary transport stderr (may include private information).
                next.jobs[index].lastError = (error as? MiniPushError)?.localizedDescription
                    ?? MiniPushError.transport.localizedDescription
            }
            do { try persist(next) } catch {
                storageError = "推送队列保存失败；未确认项将在重启后重新校验。"
                break
            }
        }
    }

    private func persist(_ next: State) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let data = try JSONEncoder().encode(next)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        state = next
        storageError = nil
    }
}
