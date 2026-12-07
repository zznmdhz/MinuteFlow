import Foundation
import Darwin
import CryptoKit

protocol MeetingRepository {
    func createSession(title: String, sourceSelection: AudioSourceSelection) throws -> MeetingSession
    func save(_ session: MeetingSession) throws
    func renameSession(_ session: MeetingSession, to title: String) throws -> MeetingSession
    func loadRecentSessions() throws -> [MeetingSession]
    func deleteSession(id: UUID) throws
    func saveTranscript(_ segments: [TranscriptSegment], sessionID: UUID) throws -> URL
    func loadTranscript(sessionID: UUID) throws -> [TranscriptSegment]
    func saveSummary(_ markdown: String, sessionID: UUID) throws -> URL
    func loadSummary(sessionID: UUID) throws -> String?
    func saveFormattedDocument(_ markdown: String, sessionID: UUID) throws -> URL
    func loadFormattedDocument(sessionID: UUID) throws -> String?
    func saveDiarization(_ result: SpeakerDiarizationResult, sessionID: UUID) throws -> URL
    func loadDiarization(sessionID: UUID) throws -> SpeakerDiarizationResult?
    func sessionDirectory(for id: UUID) -> URL
    func transcriptMarkdownURL(for id: UUID) -> URL
    func summaryMarkdownURL(for id: UUID) -> URL
    func formattedDocumentURL(for id: UUID) -> URL
    func diarizationURL(for id: UUID) -> URL
    func mixedAudioURL(for id: UUID) -> URL
    func mixManifestURL(for id: UUID) -> URL
    func saveMixManifest(_ manifest: AudioMixTimelineManifest, sessionID: UUID) throws -> URL
    func loadMixManifest(sessionID: UUID) throws -> AudioMixTimelineManifest?
}

enum MeetingDocumentExport {
    enum Failure: LocalizedError {
        case missing, stale
        var errorDescription: String? {
            switch self {
            case .missing: "会后纪要或逐字稿还没有生成。"
            case .stale: "逐字稿已更新，请重新生成会后纪要。"
            }
        }
    }

    struct Row: Encodable {
        let id: UUID
        let startTime: Double
        let endTime: Double
        let source: TranscriptSource
        let text: String
        let isFinal = true
        init(_ s: TranscriptSegment) {
            id = s.id
            startTime = s.startTime
            endTime = s.endTime
            source = s.source
            text = (s.normalizedText ?? s.text).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
    }

    struct Payload: Encodable {
        let schema_version = 1
        let segments: [Row]
        let speaker_names: [String: String] = [:]
        let transcription_complete = true
    }

    static func rows(_ segments: [TranscriptSegment]) -> [Row] {
        segments.filter(\.isFinal).map(Row.init).sorted { ($0.startTime, $0.endTime, $0.id.uuidString) < ($1.startTime, $1.endTime, $1.id.uuidString) }
    }

    static func json<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    static func transcriptDigest(_ segments: [TranscriptSegment]) throws -> String {
        try SHA256.hash(data: json(rows(segments))).map { String(format: "%02x", $0) }.joined()
    }

    static func readable(_ segments: [TranscriptSegment], title: String) -> Data {
        let body = rows(segments).map { row in
            "<a id=\"s-\(row.id.uuidString.lowercased())\"></a>\n\n### \(DurationFormatter.string(from: row.startTime))\n\n\(row.text)"
        }.joined(separator: "\n\n")
        return Data("# \(title.components(separatedBy: .newlines).joined(separator: " ")) · 逐字稿\n\n\(body)\n".utf8)
    }
}

extension MeetingRepository {
    private func documentInputs(_ session: MeetingSession) throws -> ([TranscriptSegment], String)? {
        let urls = [summaryMarkdownURL(for: session.id), transcriptMarkdownURL(for: session.id)]
        guard urls.allSatisfy({ $0.resolvingSymlinksInPath().path == $0.standardizedFileURL.path }) else {
            throw AudioRetentionCleanup.Failure.unsafePath
        }
        guard let minutes = try loadSummary(sessionID: session.id), !minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let rows = try loadTranscript(sessionID: session.id)
        guard !rows.isEmpty, rows.allSatisfy(\.isFinal) else { return nil }
        return (rows, minutes)
    }

    func meetingBundle(_ session: MeetingSession) throws -> [String: Data]? {
        guard session.transcriptionComplete == true, let (rows, minutes) = try documentInputs(session) else { return nil }
        let provenance = try "<!-- mf-minutes-source:\(MeetingDocumentExport.transcriptDigest(rows)) -->\n# 会议纪要\n"
        guard minutes.hasPrefix(provenance) else { return nil }
        return ["transcript.md": MeetingDocumentExport.readable(rows, title: session.title),
                "transcript.json": try MeetingDocumentExport.json(MeetingDocumentExport.Payload(segments: MeetingDocumentExport.rows(rows))),
                "minutes.md": Data(minutes.replacingOccurrences(of: "](逐字稿.md#s-", with: "](transcript.md#s-").utf8)]
    }

    func exportMeetingDocuments(_ session: MeetingSession, to parent: URL) throws -> URL {
        guard let (rows, minutes) = try documentInputs(session) else { throw MeetingDocumentExport.Failure.missing }
        if minutes.hasPrefix("<!-- mf-minutes-source:"),
           try !minutes.hasPrefix("<!-- mf-minutes-source:\(MeetingDocumentExport.transcriptDigest(rows)) -->\n") {
            throw MeetingDocumentExport.Failure.stale
        }
        let fm = FileManager.default
        let stage = parent.appending(path: ".minuteflow-export-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        try MeetingDocumentExport.readable(rows, title: session.title).write(to: stage.appending(path: "逐字稿.md"), options: .atomic)
        try Data(minutes.utf8).write(to: stage.appending(path: "会议纪要.md"), options: .atomic)
        // Reserve suffix space even for a session directory close to the filename limit.
        let name = String(sessionDirectory(for: session.id).lastPathComponent.prefix(50))
        var target = parent.appending(path: "\(name) · 会议文档")
        if fm.fileExists(atPath: target.path) {
            target = parent.appending(path: "\(name) · 会议文档 \(UUID().uuidString.prefix(8))")
        }
        try fm.moveItem(at: stage, to: target)
        return target
    }
}

/// One meeting equals one readable, flat folder. UUID folders from earlier
/// versions are migrated on load while hidden metadata preserves the stable ID.
struct LocalMeetingRepository: MeetingRepository {
    private final class DirectoryIndex {
        var paths: [UUID: URL] = [:]
        var loaded: Set<UUID> = []
        var transcriptHeaders: [UUID: MeetingSession] = [:]
    }
    private let index = DirectoryIndex()
    private static let metadataName = ".minuteflow-session.json"
    private static let legacyMetadataName = "metadata.json"

    private let rootDirectory: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(rootDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let standardDirectory = applicationSupport.appending(path: "MinuteFlow/Sessions", directoryHint: .isDirectory)
            let legacySandboxDirectory = fileManager.homeDirectoryForCurrentUser.appending(
                path: "Library/Containers/com.minuteflow.app/Data/Library/Application Support/MinuteFlow/Sessions",
                directoryHint: .isDirectory
            )
            self.rootDirectory = fileManager.fileExists(atPath: legacySandboxDirectory.path)
                ? legacySandboxDirectory : standardDirectory
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { value in
            let string = try value.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: string) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: string) else {
                throw DecodingError.dataCorruptedError(in: try value.singleValueContainer(), debugDescription: "Invalid meeting date")
            }
            return date
        }
        self.decoder = decoder
    }

    func createSession(title: String, sourceSelection: AudioSourceSelection) throws -> MeetingSession {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let directory = uniqueDirectory(for: title)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        var session = MeetingSession(
            id: UUID(), title: directory.lastPathComponent, sourceSelection: sourceSelection,
            startTime: now, duration: 0, recordingStatus: .preparing,
            createdAt: now, updatedAt: now
        )
        let prefix = Self.fileDateFormatter.string(from: now)
        if sourceSelection.systemAudioEnabled {
            session.systemAudioURL = directory.appending(path: "\(prefix)_系统声音.m4a")
        }
        if sourceSelection.microphoneEnabled {
            session.microphoneAudioURL = directory.appending(path: "\(prefix)_麦克风.m4a")
        }
        try writeMetadata(session, in: directory)
        index.loaded.insert(session.id)
        return session
    }

    func save(_ session: MeetingSession) throws {
        try writeMetadata(session, in: sessionDirectory(for: session.id))
    }

    func renameSession(_ original: MeetingSession, to title: String) throws -> MeetingSession {
        let oldDirectory = sessionDirectory(for: original.id)
        let newDirectory = uniqueDirectory(for: title, excluding: oldDirectory)
        var session = original
        if newDirectory.standardizedFileURL != oldDirectory.standardizedFileURL {
            try fileManager.moveItem(at: oldDirectory, to: newDirectory)
            session = relocatingURLs(in: session, from: oldDirectory, to: newDirectory)
        }
        session.title = newDirectory.lastPathComponent
        session.updatedAt = Date()
        try writeMetadata(session, in: newDirectory)
        // Updating a generated heading must not rebuild or drop edited rows.
        // Older/custom headings are left alone.
        for (name, suffix) in [("transcript.md", ""), ("逐字稿.md", " · 逐字稿")] {
            let url = newDirectory.appending(path: name)
            guard !url.isSymbolicLink, let bytes = try? Data(contentsOf: url) else { continue }
            let oldHeading = Data("# \(original.title)\(suffix)\n".utf8)
            guard bytes.starts(with: oldHeading) else { continue }
            var updated = Data("# \(session.title)\(suffix)\n".utf8)
            updated.append(contentsOf: bytes.dropFirst(oldHeading.count))
            try? updated.write(to: url, options: .atomic)
        }
        return session
    }

    func loadRecentSessions() throws -> [MeetingSession] {
        guard fileManager.fileExists(atPath: rootDirectory.path) else { return [] }
        let entries = try fileManager.contentsOfDirectory(
            at: rootDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: []
        )
        var sessions: [MeetingSession] = []
        for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard var session = decodeSession(in: entry) else { continue }
            index.paths[session.id] = entry
            let firstLoad = index.loaded.insert(session.id).inserted
            if firstLoad && !fileManager.fileExists(atPath: entry.appending(path: "transcript.md").path) {
                session = (try? migrateToReadableFlatLayout(session, from: entry)) ?? session
            }
            if firstLoad && session.recordingStatus.isActive {
                session.recordingStatus = .interrupted
                session.endTime = session.endTime ?? session.updatedAt
                session.updatedAt = Date()
                try? save(session)
            }
            if firstLoad && (session.mixState == .queued || session.mixState == .processing) {
                let recovered = mixedAudioURL(for: session.id)
                let attributes = try? fileManager.attributesOfItem(atPath: recovered.path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                if size > 0 {
                    session.mixedAudioURL = recovered
                    session.mixState = .ready
                    session.mixMessage = "已恢复上次完成但尚未来得及登记的完整回放。"
                } else {
                    session.mixedAudioURL = nil
                    session.mixState = .failed
                    session.mixMessage = "上次生成完整回放时应用退出，原始分轨仍然安全，可重新生成。"
                }
                session.mixUpdatedAt = Date()
                session.updatedAt = Date()
                try? save(session)
            }
            sessions.append(session)
        }
        return sessions.sorted { $0.startTime > $1.startTime }
    }

    func deleteSession(id: UUID) throws {
        let directory = sessionDirectory(for: id)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        try fileManager.removeItem(at: directory)
        index.paths.removeValue(forKey: id)
        index.loaded.remove(id)
        index.transcriptHeaders.removeValue(forKey: id)
    }

    func saveTranscript(_ segments: [TranscriptSegment], sessionID: UUID) throws -> URL {
        let directory = sessionDirectory(for: sessionID)
        let url = directory.appending(path: "transcript.md")
        let session = index.transcriptHeaders[sessionID] ?? decodeSession(in: directory)
        let data = try TranscriptMarkdown.encode(segments, title: session?.title ?? directory.lastPathComponent,
            date: session?.startTime, names: session?.speakerNames ?? [:])
        guard !url.isSymbolicLink, url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else {
            throw AudioRetentionCleanup.Failure.unsafePath
        }
        let readable = directory.appending(path: "逐字稿.md")
        guard !readable.isSymbolicLink, readable.resolvingSymlinksInPath().path == readable.standardizedFileURL.path else {
            throw AudioRetentionCleanup.Failure.unsafePath
        }
        // This runs repeatedly while recording. Atomic writes protect readers;
        // audio cleanup independently reads and validates the saved transcript.
        try data.write(to: url, options: .atomic)
        if session?.recordingStatus == .completed || session == nil {
            try writeIfChanged(MeetingDocumentExport.readable(segments, title: session?.title ?? directory.lastPathComponent), to: readable)
        }
        return url
    }

    func loadTranscript(sessionID: UUID) throws -> [TranscriptSegment] {
        let markdown = sessionDirectory(for: sessionID).appending(path: "transcript.md")
        if fileManager.fileExists(atPath: markdown.path) { return try TranscriptMarkdown.decode(Data(contentsOf: markdown)) }
        let url = sessionDirectory(for: sessionID).appending(path: "逐字稿.json")
        if fileManager.fileExists(atPath: url.path) { return try decoder.decode([TranscriptSegment].self, from: Data(contentsOf: url)) }
        let legacy = transcriptMarkdownURL(for: sessionID)
        return fileManager.fileExists(atPath: legacy.path) ? try TranscriptMarkdown.decode(Data(contentsOf: legacy)) : []
    }

    func saveSummary(_ markdown: String, sessionID: UUID) throws -> URL {
        let url = summaryMarkdownURL(for: sessionID)
        try writeIfChanged(Data(markdown.utf8), to: url)
        return url
    }

    func loadSummary(sessionID: UUID) throws -> String? {
        let url = summaryMarkdownURL(for: sessionID)
        return fileManager.fileExists(atPath: url.path) ? try String(contentsOf: url, encoding: .utf8) : nil
    }

    func saveFormattedDocument(_ markdown: String, sessionID: UUID) throws -> URL {
        let url = formattedDocumentURL(for: sessionID)
        try writeIfChanged(Data(markdown.utf8), to: url)
        return url
    }

    func loadFormattedDocument(sessionID: UUID) throws -> String? {
        let url = formattedDocumentURL(for: sessionID)
        return fileManager.fileExists(atPath: url.path) ? try String(contentsOf: url, encoding: .utf8) : nil
    }

    func saveDiarization(_ result: SpeakerDiarizationResult, sessionID: UUID) throws -> URL {
        let url = diarizationURL(for: sessionID)
        try encoder.encode(result).write(to: url, options: .atomic)
        return url
    }

    func loadDiarization(sessionID: UUID) throws -> SpeakerDiarizationResult? {
        let url = diarizationURL(for: sessionID)
        return fileManager.fileExists(atPath: url.path)
            ? try decoder.decode(SpeakerDiarizationResult.self, from: Data(contentsOf: url)) : nil
    }

    func sessionDirectory(for id: UUID) -> URL {
        if let cached = index.paths[id], fileManager.fileExists(atPath: cached.path) { return cached }
        let directory = locateSessionDirectory(id: id) ?? rootDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
        index.paths[id] = directory
        return directory
    }

    func transcriptMarkdownURL(for id: UUID) -> URL {
        let directory = sessionDirectory(for: id)
        let current = directory.appending(path: "transcript.md")
        let legacy = directory.appending(path: "逐字稿.md")
        return !fileManager.fileExists(atPath: current.path) && fileManager.fileExists(atPath: legacy.path) ? legacy : current
    }
    func summaryMarkdownURL(for id: UUID) -> URL { sessionDirectory(for: id).appending(path: "会议纪要.md") }
    func formattedDocumentURL(for id: UUID) -> URL { sessionDirectory(for: id).appending(path: "AI排版文稿.md") }
    func diarizationURL(for id: UUID) -> URL { sessionDirectory(for: id).appending(path: "说话人时间轴.json") }
    func mixedAudioURL(for id: UUID) -> URL { sessionDirectory(for: id).appending(path: "完整回放.m4a") }
    func mixManifestURL(for id: UUID) -> URL { sessionDirectory(for: id).appending(path: "混音时间轴.json") }

    func saveMixManifest(_ manifest: AudioMixTimelineManifest, sessionID: UUID) throws -> URL {
        let url = mixManifestURL(for: sessionID)
        try encoder.encode(manifest).write(to: url, options: .atomic)
        return url
    }

    func loadMixManifest(sessionID: UUID) throws -> AudioMixTimelineManifest? {
        let url = mixManifestURL(for: sessionID)
        return fileManager.fileExists(atPath: url.path)
            ? try decoder.decode(AudioMixTimelineManifest.self, from: Data(contentsOf: url)) : nil
    }

    private func migrateToReadableFlatLayout(_ original: MeetingSession, from initial: URL) throws -> MeetingSession {
        var session = original
        var directory = initial
        let readable = uniqueDirectory(for: session.title, excluding: directory)
        if readable.standardizedFileURL != directory.standardizedFileURL {
            try fileManager.moveItem(at: directory, to: readable)
            session = relocatingURLs(in: session, from: directory, to: readable)
            directory = readable
        }
        session.title = directory.lastPathComponent
        let audio = directory.appending(path: "audio")
        session.systemAudioURL = try moveKnownFile(
            session.systemAudioURL, fallbacks: matchingFiles(in: audio, suffix: "_系统声.m4a"),
            to: directory.appending(path: session.systemAudioURL?.pathExtension.lowercased() == "wav" ? "系统声音.wav" : "系统声音.m4a")
        )
        session.microphoneAudioURL = try moveKnownFile(
            session.microphoneAudioURL, fallbacks: matchingFiles(in: audio, suffix: "_麦克风.m4a"),
            to: directory.appending(path: session.microphoneAudioURL?.pathExtension.lowercased() == "wav" ? "麦克风.wav" : "麦克风.m4a")
        )
        session.mixedAudioURL = try moveKnownFile(
            session.mixedAudioURL, fallbacks: [directory.appending(path: "audio/mixed.m4a")],
            to: directory.appending(path: session.mixedAudioURL?.pathExtension.lowercased() == "wav" ? "完整回放.wav" : "完整回放.m4a")
        )
        session.transcriptFileURL = try moveKnownFile(
            session.transcriptFileURL, fallbacks: [directory.appending(path: "transcript/segments.json")],
            to: directory.appending(path: "逐字稿.json")
        )
        session.summaryFileURL = try moveKnownFile(
            session.summaryFileURL, fallbacks: [directory.appending(path: "summary/summary.md")],
            to: directory.appending(path: "会议纪要.md")
        )
        session.formattedDocumentFileURL = try moveKnownFile(
            session.formattedDocumentFileURL, fallbacks: [directory.appending(path: "document/meeting-document.md")],
            to: directory.appending(path: "AI排版文稿.md")
        )
        session.diarizationFileURL = try moveKnownFile(
            session.diarizationFileURL, fallbacks: [directory.appending(path: "transcript/diarization.json")],
            to: directory.appending(path: "说话人时间轴.json")
        )
        _ = try moveKnownFile(directory.appending(path: "transcript/transcript.md"), fallbacks: [], to: directory.appending(path: "逐字稿.md"))
        _ = try moveKnownFile(directory.appending(path: "audio/mix-manifest.json"), fallbacks: [], to: directory.appending(path: "混音时间轴.json"))
        for name in ["audio", "summary", "transcript", "document"] {
            removeDirectoryIfEmpty(directory.appending(path: name))
        }
        try writeMetadata(session, in: directory)
        return session
    }

    private func moveKnownFile(_ primary: URL?, fallbacks: [URL], to destination: URL) throws -> URL? {
        if fileManager.fileExists(atPath: destination.path) { return destination }
        let source = ([primary].compactMap { $0 } + fallbacks).first {
            $0.standardizedFileURL != destination.standardizedFileURL && fileManager.fileExists(atPath: $0.path)
        }
        guard let source else { return primary.flatMap { fileManager.fileExists(atPath: $0.path) ? $0 : nil } }
        try fileManager.moveItem(at: source, to: destination)
        return destination
    }

    private func matchingFiles(in directory: URL, suffix: String) -> [URL] {
        (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasSuffix(suffix) } ?? []
    }

    private func removeDirectoryIfEmpty(_ directory: URL) {
        let finderMetadata = directory.appending(path: ".DS_Store")
        if fileManager.fileExists(atPath: finderMetadata.path) { try? fileManager.removeItem(at: finderMetadata) }
        guard let contents = try? fileManager.contentsOfDirectory(atPath: directory.path), contents.isEmpty else { return }
        try? fileManager.removeItem(at: directory)
    }

    private func relocatingURLs(in original: MeetingSession, from old: URL, to new: URL) -> MeetingSession {
        var session = original
        session.systemAudioURL = relocated(session.systemAudioURL, from: old, to: new)
        session.microphoneAudioURL = relocated(session.microphoneAudioURL, from: old, to: new)
        session.mixedAudioURL = relocated(session.mixedAudioURL, from: old, to: new)
        session.transcriptFileURL = relocated(session.transcriptFileURL, from: old, to: new)
        session.summaryFileURL = relocated(session.summaryFileURL, from: old, to: new)
        session.formattedDocumentFileURL = relocated(session.formattedDocumentFileURL, from: old, to: new)
        session.diarizationFileURL = relocated(session.diarizationFileURL, from: old, to: new)
        return session
    }

    private func relocated(_ url: URL?, from old: URL, to new: URL) -> URL? {
        guard let url else { return nil }
        let prefix = old.path.hasSuffix("/") ? old.path : old.path + "/"
        return url.path.hasPrefix(prefix) ? new.appending(path: String(url.path.dropFirst(prefix.count))) : url
    }

    private func locateSessionDirectory(id: UUID) -> URL? {
        let legacy = rootDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: legacy.path) { return legacy }
        guard let entries = try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
        return entries.first {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && decodeSession(in: $0)?.id == id
        }
    }

    private func decodeSession(in directory: URL) -> MeetingSession? {
        for name in [Self.metadataName, Self.legacyMetadataName] {
            if let data = try? Data(contentsOf: directory.appending(path: name)),
               var session = try? decoder.decode(MeetingSession.self, from: data) {
                session.systemAudioURL = resolvePortableFile(session.systemAudioURL, in: directory)
                session.microphoneAudioURL = resolvePortableFile(session.microphoneAudioURL, in: directory)
                session.mixedAudioURL = resolvePortableFile(session.mixedAudioURL, in: directory)
                session.transcriptFileURL = resolvePortableFile(session.transcriptFileURL, in: directory)
                session.summaryFileURL = resolvePortableFile(session.summaryFileURL, in: directory)
                session.formattedDocumentFileURL = resolvePortableFile(session.formattedDocumentFileURL, in: directory)
                session.diarizationFileURL = resolvePortableFile(session.diarizationFileURL, in: directory)
                return session
            }
        }
        let md = directory.appending(path: "transcript.md")
        if let id = UUID(uuidString: directory.lastPathComponent), !md.isSymbolicLink,
           md.resolvingSymlinksInPath().path == md.standardizedFileURL.path,
           let data = try? Data(contentsOf: md), let segments = try? TranscriptMarkdown.decode(data), !segments.isEmpty {
            let header = TranscriptMarkdown.header(data)
            let start = header.date ?? (try? md.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let duration = segments.map(\.endTime).max() ?? 0
            var session = MeetingSession(id: id, title: header.title ?? directory.lastPathComponent,
                sourceSelection: .both, startTime: start, duration: duration, recordingStatus: .completed,
                createdAt: start, updatedAt: start)
            session.transcriptFileURL = md
            session.endTime = start.addingTimeInterval(duration)
            session.speakerNames = segments.reduce(into: [:]) { names, segment in
                if let key = segment.speakerID, let label = segment.markdownSpeakerLabel { names[key] = label }
            }
            return session
        }
        return nil
    }

    /// Copied meetings use local files only, never another machine's absolute
    /// paths. Relative names and legacy file URLs are confined to this folder.
    private func resolvePortableFile(_ value: URL?, in directory: URL) -> URL? {
        guard let value else { return nil }
        let raw = value.relativeString.removingPercentEncoding ?? value.relativeString
        let components = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
        guard !components.contains(".."), value.scheme == nil || value.scheme == "file" else { return nil }
        if value.isFileURL, value.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") {
            return value
        }
        let fileName = components.last.map(String.init) ?? value.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", !fileName.contains(":"), !fileName.contains("\0") else { return nil }
        return directory.appending(path: fileName)
    }

    private func writeMetadata(_ session: MeetingSession, in directory: URL) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: Self.metadataName)
        let data = try encoder.encode(session)
        if (try? Data(contentsOf: destination)) != data { try data.write(to: destination, options: .atomic) }
        index.paths[session.id] = directory
        index.transcriptHeaders[session.id] = session
        let legacy = directory.appending(path: Self.legacyMetadataName)
        if fileManager.fileExists(atPath: legacy.path) { try? fileManager.removeItem(at: legacy) }
    }

    private func writeIfChanged(_ data: Data, to url: URL) throws {
        guard (try? Data(contentsOf: url)) != data else { return }
        try data.write(to: url, options: .atomic)
    }

    private func uniqueDirectory(for title: String, excluding excluded: URL? = nil) -> URL {
        let base = Self.safeFileName(title)
        var candidate = rootDirectory.appending(path: base, directoryHint: .isDirectory)
        var index = 2
        while fileManager.fileExists(atPath: candidate.path) && candidate.standardizedFileURL != excluded?.standardizedFileURL {
            candidate = rootDirectory.appending(path: "\(base) (\(index))", directoryHint: .isDirectory)
            index += 1
        }
        return candidate
    }

    private static func timestamp(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%02d:%02d:%02d", seconds / 3_600, (seconds % 3_600) / 60, seconds % 60)
    }

    private static func safeFileName(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let result = value.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((result.isEmpty ? "未命名会议" : result).prefix(80))
    }

    private static let fileDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        return formatter
    }()
}

/// Only explicit new-session opt-out authorizes removal. Never enumerate audio by suffix.
enum AudioRetentionCleanup {
    enum Failure: LocalizedError {
        case notReady, unsafePath, missingSavedText
        var errorDescription: String? {
            switch self {
            case .notReady: "转写或说话人处理未完成；临时音频继续保留。"
            case .unsafePath: "音频路径不属于当前会议的普通文件，未执行清理。"
            case .missingSavedText: "尚未确认完整逐字稿已保存，未执行音频清理。"
            }
        }
    }

    static func removeAudio(for original: MeetingSession, directory: URL,
                            savedSegments: [TranscriptSegment], explicitlyDiscardIncomplete: Bool = false) throws -> MeetingSession {
        guard original.retainAudio == false, !original.recordingStatus.isActive,
              explicitlyDiscardIncomplete || (original.recordingStatus == .completed && original.transcriptionComplete == true
                && original.speakerAnalysisCompleted == true) else {
            throw Failure.notReady
        }
        let fm = FileManager.default
        let base = directory.standardizedFileURL
        guard base.isFileURL, base.resolvingSymlinksInPath() == base else { throw Failure.unsafePath }
        let canonical = base.appendingPathComponent("transcript.md")
        let markdown = fm.fileExists(atPath: canonical.path) ? canonical : base.appendingPathComponent("逐字稿.md")
        if !explicitlyDiscardIncomplete {
            guard !savedSegments.isEmpty, savedSegments.allSatisfy(\.isFinal),
                  savedSegments.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  !markdown.isSymbolicLink, markdown.resolvingSymlinksInPath().path == markdown.path,
                  let bytes = try? Data(contentsOf: markdown), TranscriptMarkdown.isCurrent(bytes),
                  (try? TranscriptMarkdown.decode(bytes)) == savedSegments else { throw Failure.missingSavedText }
            let file = open(markdown.path, O_RDONLY | O_NOFOLLOW)
            guard file >= 0 else { throw Failure.missingSavedText }
            defer { close(file) }
            let folder = open(base.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard folder >= 0 else { throw Failure.missingSavedText }
            defer { close(folder) }
            guard fcntl(file, F_FULLFSYNC) == 0, fsync(folder) == 0 else { throw Failure.missingSavedText }
        }
        let urls = [original.systemAudioURL, original.microphoneAudioURL, original.mixedAudioURL].compactMap { $0 }
        // Preflight every candidate before deleting the first one. Missing paths are
        // tolerated so a crash during cleanup can be completed idempotently.
        for url in urls {
            guard url.isFileURL, url.standardizedFileURL.deletingLastPathComponent() == base,
                  ["m4a", "wav", "aac"].contains(url.pathExtension.lowercased()),
                  url.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL else { throw Failure.unsafePath }
            if let attributes = try? fm.attributesOfItem(atPath: url.path),
               attributes[.type] as? FileAttributeType != .typeRegular { throw Failure.unsafePath }
        }
        for url in Set(urls) where fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        var session = original
        session.systemAudioURL = nil
        session.microphoneAudioURL = nil
        session.mixedAudioURL = nil
        session.mixState = nil
        session.mixMessage = nil
        session.audioCleanupState = .discarded
        session.audioCleanupMessage = explicitlyDiscardIncomplete
            ? "已按你的确认清除待处理音频；现有文字仍保留，但缺失内容无法再从音频补全。"
            : "完整逐字稿已保存，按本场设置清除了临时音频；不可回放或重新识别。"
        session.updatedAt = Date()
        return session
    }
}

private extension URL {
    var isSymbolicLink: Bool { (try? resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true }
}
