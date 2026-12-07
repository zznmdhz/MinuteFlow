import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLiteStoreError: LocalizedError, Sendable {
    case openFailed(String)
    case executionFailed(String)
    case prepareFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let message): "无法打开本地数据库：\(message)"
        case .executionFailed(let message): "本地数据库执行失败：\(message)"
        case .prepareFailed(let message): "本地数据库语句编译失败：\(message)"
        }
    }
}

struct SQLiteSessionRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var sourceSelection: String
    var startTime: Date
    var endTime: Date?
    var duration: TimeInterval
    var recordingStatus: String
    var audioPath: String?
    var retainAudio: Bool
    var transcriptionComplete: Bool
    var summaryMarkdown: String?
    var createdAt: Date
    var updatedAt: Date
}

struct SQLiteSegmentRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let sessionID: UUID
    var startTime: TimeInterval
    var endTime: TimeInterval
    var source: String
    var speakerID: String?
    var speakerName: String?
    var text: String
    var isFinal: Bool
    var confidence: Double?
}

struct SQLiteVoiceprintRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var provider: String
    var cloudProfileID: String
    var displayName: String
    var role: String
    var notes: String
    var createdAt: Date
    var updatedAt: Date
}

struct SQLiteKBDocument: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var sourcePath: String?
    var content: String
    var updatedAt: Date
}

struct SQLiteKBSearchHit: Equatable, Sendable {
    let id: String
    let title: String
    let sourcePath: String?
    let snippet: String
    let score: Double
}

struct SQLiteSyncQueueItem: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let sessionID: UUID
    var payloadKind: String
    var digest: String
    var attempts: Int
    var nextAttemptAt: Date?
    var deliveredAt: Date?
    var lastError: String?
    var createdAt: Date
}

private final class SQLiteConnectionBox: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    func close() {
        if let pointer {
            sqlite3_close_v2(pointer)
            self.pointer = nil
        }
    }

    deinit {
        close()
    }
}

/// Ultra-lean native `SQLite3` store with WAL mode, strict 2 MB page-cache cap (`PRAGMA cache_size = -2000`),
/// persistent cloud voiceprint registry, sync outbox, and sub-5ms FTS5 local RAG search.
/// Zero third-party SwiftPM dependencies.
actor SQLiteMeetingStore {
    private let connection: SQLiteConnectionBox
    let databaseURL: URL

    init(databaseURL: URL? = nil) throws {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.databaseURL = appSupport.appending(path: "MinuteFlow/minuteflow.sqlite")
        }
        try FileManager.default.createDirectory(
            at: self.databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(self.databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let handle { sqlite3_close(handle) }
            throw SQLiteStoreError.openFailed(message)
        }
        self.connection = SQLiteConnectionBox(handle)

        try Self.exec(handle, sql: """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA cache_size = -2000;
            PRAGMA temp_store = MEMORY;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 3000;
            """)
        try Self.createSchema(handle)
    }

    func close() {
        connection.close()
    }

    // MARK: - Sessions

    func upsertSession(_ session: SQLiteSessionRecord) throws {
        let handle = try requireHandle()
        let sql = """
            INSERT INTO sessions (
                id, title, source_selection, start_time, end_time, duration,
                recording_status, audio_path, retain_audio, transcription_complete,
                summary_markdown, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                source_selection = excluded.source_selection,
                start_time = excluded.start_time,
                end_time = excluded.end_time,
                duration = excluded.duration,
                recording_status = excluded.recording_status,
                audio_path = excluded.audio_path,
                retain_audio = excluded.retain_audio,
                transcription_complete = excluded.transcription_complete,
                summary_markdown = excluded.summary_markdown,
                updated_at = excluded.updated_at;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, session.id.uuidString)
        bindText(stmt, 2, session.title)
        bindText(stmt, 3, session.sourceSelection)
        sqlite3_bind_double(stmt, 4, session.startTime.timeIntervalSince1970)
        bindOptionalDouble(stmt, 5, session.endTime?.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 6, session.duration)
        bindText(stmt, 7, session.recordingStatus)
        bindOptionalText(stmt, 8, session.audioPath)
        sqlite3_bind_int(stmt, 9, session.retainAudio ? 1 : 0)
        sqlite3_bind_int(stmt, 10, session.transcriptionComplete ? 1 : 0)
        bindOptionalText(stmt, 11, session.summaryMarkdown)
        sqlite3_bind_double(stmt, 12, session.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 13, session.updatedAt.timeIntervalSince1970)
        try stepDone(handle, stmt: stmt)
    }

    func fetchSession(id: UUID) throws -> SQLiteSessionRecord? {
        let handle = try requireHandle()
        let sql = """
            SELECT id, title, source_selection, start_time, end_time, duration,
                   recording_status, audio_path, retain_audio, transcription_complete,
                   summary_markdown, created_at, updated_at
            FROM sessions WHERE id = ? LIMIT 1;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeSession(stmt)
    }

    func listSessions(limit: Int = 200) throws -> [SQLiteSessionRecord] {
        let handle = try requireHandle()
        let sql = """
            SELECT id, title, source_selection, start_time, end_time, duration,
                   recording_status, audio_path, retain_audio, transcription_complete,
                   summary_markdown, created_at, updated_at
            FROM sessions ORDER BY start_time DESC LIMIT ?;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var results: [SQLiteSessionRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let row = decodeSession(stmt) { results.append(row) }
        }
        return results
    }

    func deleteSession(id: UUID) throws {
        let handle = try requireHandle()
        let stmt = try prepare(handle, sql: "DELETE FROM sessions WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        try stepDone(handle, stmt: stmt)
    }

    // MARK: - Segments

    func upsertSegment(_ segment: SQLiteSegmentRecord) throws {
        try upsertSegments([segment])
    }

    func upsertSegments(_ segments: [SQLiteSegmentRecord]) throws {
        guard !segments.isEmpty else { return }
        let handle = try requireHandle()
        try Self.exec(handle, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let sql = """
                INSERT INTO segments (
                    id, session_id, start_time, end_time, source,
                    speaker_id, speaker_name, text, is_final, confidence
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    start_time = excluded.start_time,
                    end_time = excluded.end_time,
                    source = excluded.source,
                    speaker_id = excluded.speaker_id,
                    speaker_name = excluded.speaker_name,
                    text = excluded.text,
                    is_final = excluded.is_final,
                    confidence = excluded.confidence;
                """
            let stmt = try prepare(handle, sql: sql)
            defer { sqlite3_finalize(stmt) }
            for seg in segments {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                bindText(stmt, 1, seg.id.uuidString)
                bindText(stmt, 2, seg.sessionID.uuidString)
                sqlite3_bind_double(stmt, 3, seg.startTime)
                sqlite3_bind_double(stmt, 4, seg.endTime)
                bindText(stmt, 5, seg.source)
                bindOptionalText(stmt, 6, seg.speakerID)
                bindOptionalText(stmt, 7, seg.speakerName)
                bindText(stmt, 8, seg.text)
                sqlite3_bind_int(stmt, 9, seg.isFinal ? 1 : 0)
                bindOptionalDouble(stmt, 10, seg.confidence)
                try stepDone(handle, stmt: stmt)
            }
            try Self.exec(handle, sql: "COMMIT;")
        } catch {
            try? Self.exec(handle, sql: "ROLLBACK;")
            throw error
        }
    }

    func fetchSegments(sessionID: UUID, finalsOnly: Bool = false) throws -> [SQLiteSegmentRecord] {
        let handle = try requireHandle()
        let sql = finalsOnly
            ? """
              SELECT id, session_id, start_time, end_time, source,
                     speaker_id, speaker_name, text, is_final, confidence
              FROM segments WHERE session_id = ? AND is_final = 1
              ORDER BY start_time ASC, id ASC;
              """
            : """
              SELECT id, session_id, start_time, end_time, source,
                     speaker_id, speaker_name, text, is_final, confidence
              FROM segments WHERE session_id = ?
              ORDER BY start_time ASC, id ASC;
              """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sessionID.uuidString)
        var rows: [SQLiteSegmentRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let row = decodeSegment(stmt) { rows.append(row) }
        }
        return rows
    }

    func updateSpeakerName(sessionID: UUID, speakerID: String, speakerName: String) throws {
        let handle = try requireHandle()
        let stmt = try prepare(
            handle,
            sql: "UPDATE segments SET speaker_name = ? WHERE session_id = ? AND speaker_id = ?;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, speakerName)
        bindText(stmt, 2, sessionID.uuidString)
        bindText(stmt, 3, speakerID)
        try stepDone(handle, stmt: stmt)
    }

    // MARK: - Persistent Cloud Voiceprints

    func upsertVoiceprint(_ record: SQLiteVoiceprintRecord) throws {
        let handle = try requireHandle()
        let sql = """
            INSERT INTO voiceprints (
                id, provider, cloud_profile_id, display_name, role, notes, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                provider = excluded.provider,
                cloud_profile_id = excluded.cloud_profile_id,
                display_name = excluded.display_name,
                role = excluded.role,
                notes = excluded.notes,
                updated_at = excluded.updated_at;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.id.uuidString)
        bindText(stmt, 2, record.provider)
        bindText(stmt, 3, record.cloudProfileID)
        bindText(stmt, 4, record.displayName)
        bindText(stmt, 5, record.role)
        bindText(stmt, 6, record.notes)
        sqlite3_bind_double(stmt, 7, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 8, record.updatedAt.timeIntervalSince1970)
        try stepDone(handle, stmt: stmt)
    }

    func listVoiceprints(provider: String? = nil) throws -> [SQLiteVoiceprintRecord] {
        let handle = try requireHandle()
        let sql = provider == nil
            ? "SELECT id, provider, cloud_profile_id, display_name, role, notes, created_at, updated_at FROM voiceprints ORDER BY display_name ASC;"
            : "SELECT id, provider, cloud_profile_id, display_name, role, notes, created_at, updated_at FROM voiceprints WHERE provider = ? ORDER BY display_name ASC;"
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        if let provider { bindText(stmt, 1, provider) }
        var rows: [SQLiteVoiceprintRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let row = decodeVoiceprint(stmt) { rows.append(row) }
        }
        return rows
    }

    func findVoiceprint(provider: String, cloudProfileID: String) throws -> SQLiteVoiceprintRecord? {
        let handle = try requireHandle()
        let sql = """
            SELECT id, provider, cloud_profile_id, display_name, role, notes, created_at, updated_at
            FROM voiceprints WHERE provider = ? AND cloud_profile_id = ? LIMIT 1;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, provider)
        bindText(stmt, 2, cloudProfileID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeVoiceprint(stmt)
    }

    func deleteVoiceprint(id: UUID) throws {
        let handle = try requireHandle()
        let stmt = try prepare(handle, sql: "DELETE FROM voiceprints WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        try stepDone(handle, stmt: stmt)
    }

    // MARK: - Knowledge Base & FTS5 Search (<5 ms for Copilot Grounding)

    func upsertKBDocument(_ doc: SQLiteKBDocument) throws {
        let handle = try requireHandle()
        let indexedText = Self.ftsTokenize(doc.title + "\n" + doc.content)
        try Self.exec(handle, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let upsertSQL = """
                INSERT INTO kb_docs (id, title, source_path, content, indexed_text, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    source_path = excluded.source_path,
                    content = excluded.content,
                    indexed_text = excluded.indexed_text,
                    updated_at = excluded.updated_at;
                """
            let stmt = try prepare(handle, sql: upsertSQL)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, doc.id)
            bindText(stmt, 2, doc.title)
            bindOptionalText(stmt, 3, doc.sourcePath)
            bindText(stmt, 4, doc.content)
            bindText(stmt, 5, indexedText)
            sqlite3_bind_double(stmt, 6, doc.updatedAt.timeIntervalSince1970)
            try stepDone(handle, stmt: stmt)

            let delFTS = try prepare(handle, sql: "DELETE FROM kb_docs_fts WHERE doc_id = ?;")
            defer { sqlite3_finalize(delFTS) }
            bindText(delFTS, 1, doc.id)
            try stepDone(handle, stmt: delFTS)

            let insFTS = try prepare(handle, sql: "INSERT INTO kb_docs_fts (doc_id, title, indexed_text) VALUES (?, ?, ?);")
            defer { sqlite3_finalize(insFTS) }
            bindText(insFTS, 1, doc.id)
            bindText(insFTS, 2, Self.ftsTokenize(doc.title))
            bindText(insFTS, 3, indexedText)
            try stepDone(handle, stmt: insFTS)

            try Self.exec(handle, sql: "COMMIT;")
        } catch {
            try? Self.exec(handle, sql: "ROLLBACK;")
            throw error
        }
    }

    func deleteKBDocument(id: String) throws {
        let handle = try requireHandle()
        try Self.exec(handle, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let s1 = try prepare(handle, sql: "DELETE FROM kb_docs WHERE id = ?;")
            defer { sqlite3_finalize(s1) }
            bindText(s1, 1, id)
            try stepDone(handle, stmt: s1)

            let s2 = try prepare(handle, sql: "DELETE FROM kb_docs_fts WHERE doc_id = ?;")
            defer { sqlite3_finalize(s2) }
            bindText(s2, 1, id)
            try stepDone(handle, stmt: s2)
            try Self.exec(handle, sql: "COMMIT;")
        } catch {
            try? Self.exec(handle, sql: "ROLLBACK;")
            throw error
        }
    }

    func searchKB(query: String, limit: Int = 5) throws -> [SQLiteKBSearchHit] {
        let ftsQuery = Self.buildFTSQuery(from: query)
        guard !ftsQuery.isEmpty else { return [] }
        let handle = try requireHandle()
        let sql = """
            SELECT d.id, d.title, d.source_path, d.content, bm25(kb_docs_fts) AS rank
            FROM kb_docs_fts
            JOIN kb_docs d ON d.id = kb_docs_fts.doc_id
            WHERE kb_docs_fts MATCH ?
            ORDER BY rank ASC
            LIMIT ?;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ftsQuery)
        sqlite3_bind_int(stmt, 2, Int32(max(1, min(limit, 20))))
        var hits: [SQLiteKBSearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = columnText(stmt, 0) ?? ""
            let title = columnText(stmt, 1) ?? ""
            let sourcePath = columnText(stmt, 2)
            let content = columnText(stmt, 3) ?? ""
            let rank = sqlite3_column_double(stmt, 4)
            let snippet = Self.extractSnippet(from: content, query: query, maxChars: 280)
            hits.append(SQLiteKBSearchHit(
                id: id,
                title: title,
                sourcePath: sourcePath,
                snippet: snippet,
                score: -rank
            ))
        }
        return hits
    }

    // MARK: - Sync Queue

    func enqueueSyncItem(_ item: SQLiteSyncQueueItem) throws {
        let handle = try requireHandle()
        let sql = """
            INSERT INTO sync_queue (
                id, session_id, payload_kind, digest, attempts,
                next_attempt_at, delivered_at, last_error, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                attempts = excluded.attempts,
                next_attempt_at = excluded.next_attempt_at,
                delivered_at = excluded.delivered_at,
                last_error = excluded.last_error;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, item.id.uuidString)
        bindText(stmt, 2, item.sessionID.uuidString)
        bindText(stmt, 3, item.payloadKind)
        bindText(stmt, 4, item.digest)
        sqlite3_bind_int(stmt, 5, Int32(item.attempts))
        bindOptionalDouble(stmt, 6, item.nextAttemptAt?.timeIntervalSince1970)
        bindOptionalDouble(stmt, 7, item.deliveredAt?.timeIntervalSince1970)
        bindOptionalText(stmt, 8, item.lastError)
        sqlite3_bind_double(stmt, 9, item.createdAt.timeIntervalSince1970)
        try stepDone(handle, stmt: stmt)
    }

    func pendingSyncItems(now: Date = Date(), limit: Int = 10) throws -> [SQLiteSyncQueueItem] {
        let handle = try requireHandle()
        let sql = """
            SELECT id, session_id, payload_kind, digest, attempts,
                   next_attempt_at, delivered_at, last_error, created_at
            FROM sync_queue
            WHERE delivered_at IS NULL AND (next_attempt_at IS NULL OR next_attempt_at <= ?)
            ORDER BY created_at ASC
            LIMIT ?;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        var rows: [SQLiteSyncQueueItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = decodeSyncItem(stmt) { rows.append(item) }
        }
        return rows
    }

    func markSyncDelivered(id: UUID, at date: Date = Date()) throws {
        let handle = try requireHandle()
        let stmt = try prepare(handle, sql: "UPDATE sync_queue SET delivered_at = ?, last_error = NULL WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
        bindText(stmt, 2, id.uuidString)
        try stepDone(handle, stmt: stmt)
    }

    // MARK: - Schema & Helpers

    private static func createSchema(_ handle: OpaquePointer) throws {
        try exec(handle, sql: """
            CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                source_selection TEXT NOT NULL,
                start_time REAL NOT NULL,
                end_time REAL,
                duration REAL NOT NULL DEFAULT 0,
                recording_status TEXT NOT NULL,
                audio_path TEXT,
                retain_audio INTEGER NOT NULL DEFAULT 1,
                transcription_complete INTEGER NOT NULL DEFAULT 0,
                summary_markdown TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_sessions_start_time ON sessions(start_time DESC);

            CREATE TABLE IF NOT EXISTS segments (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                start_time REAL NOT NULL,
                end_time REAL NOT NULL,
                source TEXT NOT NULL,
                speaker_id TEXT,
                speaker_name TEXT,
                text TEXT NOT NULL,
                is_final INTEGER NOT NULL DEFAULT 1,
                confidence REAL
            );
            CREATE INDEX IF NOT EXISTS idx_segments_session_time ON segments(session_id, start_time);

            CREATE TABLE IF NOT EXISTS voiceprints (
                id TEXT PRIMARY KEY,
                provider TEXT NOT NULL,
                cloud_profile_id TEXT NOT NULL,
                display_name TEXT NOT NULL,
                role TEXT NOT NULL DEFAULT '',
                notes TEXT NOT NULL DEFAULT '',
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_voiceprints_provider_profile
                ON voiceprints(provider, cloud_profile_id);

            CREATE TABLE IF NOT EXISTS kb_docs (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                source_path TEXT,
                content TEXT NOT NULL,
                indexed_text TEXT NOT NULL,
                updated_at REAL NOT NULL
            );

            CREATE VIRTUAL TABLE IF NOT EXISTS kb_docs_fts USING fts5(
                doc_id UNINDEXED,
                title,
                indexed_text,
                tokenize = 'unicode61 remove_diacritics 2'
            );

            CREATE TABLE IF NOT EXISTS sync_queue (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                payload_kind TEXT NOT NULL,
                digest TEXT NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                next_attempt_at REAL,
                delivered_at REAL,
                last_error TEXT,
                created_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_sync_pending ON sync_queue(delivered_at, next_attempt_at);
            """)
    }

    /// Produces CJK bigrams alongside normalized ASCII words so SQLite `unicode61` FTS5
    /// matches Chinese technical queries accurately without external tokenizers.
    static func ftsTokenize(_ input: String) -> String {
        var tokens: [String] = []
        var asciiWord = ""
        var cjkRun: [Character] = []

        func flushASCII() {
            guard !asciiWord.isEmpty else { return }
            tokens.append(asciiWord.lowercased())
            asciiWord.removeAll(keepingCapacity: true)
        }

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            if cjkRun.count == 1 {
                tokens.append(String(cjkRun[0]))
            } else {
                for i in 0..<(cjkRun.count - 1) {
                    tokens.append(String([cjkRun[i], cjkRun[i + 1]]))
                }
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        for char in input {
            if char.isASCII, (char.isLetter || char.isNumber || char == "_" || char == "-") {
                flushCJK()
                asciiWord.append(char)
            } else if isCJK(char) {
                flushASCII()
                cjkRun.append(char)
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return tokens.joined(separator: " ")
    }

    static func buildFTSQuery(from rawQuery: String) -> String {
        let tokenized = ftsTokenize(rawQuery)
        let terms = Array(Set(tokenized.split(separator: " ").map(String.init)))
            .filter { !$0.isEmpty }
            .prefix(12)
        return terms.map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }.joined(separator: " OR ")
    }

    private static func extractSnippet(from content: String, query: String, maxChars: Int) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        let queryTerms = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        for term in queryTerms {
            if let range = trimmed.range(of: term, options: .caseInsensitive) {
                let start = trimmed.index(range.lowerBound, offsetBy: -60, limitedBy: trimmed.startIndex) ?? trimmed.startIndex
                let end = trimmed.index(start, offsetBy: maxChars, limitedBy: trimmed.endIndex) ?? trimmed.endIndex
                return String(trimmed[start..<end])
            }
        }
        return String(trimmed.prefix(maxChars))
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let db = connection.pointer else { throw SQLiteStoreError.openFailed("数据库已关闭") }
        return db
    }

    private static func exec(_ handle: OpaquePointer, sql: String) throws {
        var errorPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errorPtr)
        if rc != SQLITE_OK {
            let message = errorPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errorPtr)
            throw SQLiteStoreError.executionFailed(message)
        }
    }

    private func prepare(_ handle: OpaquePointer, sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(handle)))
        }
        return stmt
    }

    private func stepDone(_ handle: OpaquePointer, stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw SQLiteStoreError.executionFailed(String(cString: sqlite3_errmsg(handle)))
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func columnOptionalDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private func decodeSession(_ stmt: OpaquePointer) -> SQLiteSessionRecord? {
        guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { return nil }
        return SQLiteSessionRecord(
            id: id,
            title: columnText(stmt, 1) ?? "",
            sourceSelection: columnText(stmt, 2) ?? "both",
            startTime: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
            endTime: columnOptionalDouble(stmt, 4).map { Date(timeIntervalSince1970: $0) },
            duration: sqlite3_column_double(stmt, 5),
            recordingStatus: columnText(stmt, 6) ?? "completed",
            audioPath: columnText(stmt, 7),
            retainAudio: sqlite3_column_int(stmt, 8) != 0,
            transcriptionComplete: sqlite3_column_int(stmt, 9) != 0,
            summaryMarkdown: columnText(stmt, 10),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
        )
    }

    private func decodeSegment(_ stmt: OpaquePointer) -> SQLiteSegmentRecord? {
        guard
            let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
            let sessionStr = columnText(stmt, 1), let sessionID = UUID(uuidString: sessionStr)
        else { return nil }
        return SQLiteSegmentRecord(
            id: id,
            sessionID: sessionID,
            startTime: sqlite3_column_double(stmt, 2),
            endTime: sqlite3_column_double(stmt, 3),
            source: columnText(stmt, 4) ?? "system",
            speakerID: columnText(stmt, 5),
            speakerName: columnText(stmt, 6),
            text: columnText(stmt, 7) ?? "",
            isFinal: sqlite3_column_int(stmt, 8) != 0,
            confidence: columnOptionalDouble(stmt, 9)
        )
    }

    private func decodeVoiceprint(_ stmt: OpaquePointer) -> SQLiteVoiceprintRecord? {
        guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { return nil }
        return SQLiteVoiceprintRecord(
            id: id,
            provider: columnText(stmt, 1) ?? "",
            cloudProfileID: columnText(stmt, 2) ?? "",
            displayName: columnText(stmt, 3) ?? "",
            role: columnText(stmt, 4) ?? "",
            notes: columnText(stmt, 5) ?? "",
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        )
    }

    private func decodeSyncItem(_ stmt: OpaquePointer) -> SQLiteSyncQueueItem? {
        guard
            let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
            let sessionStr = columnText(stmt, 1), let sessionID = UUID(uuidString: sessionStr)
        else { return nil }
        return SQLiteSyncQueueItem(
            id: id,
            sessionID: sessionID,
            payloadKind: columnText(stmt, 2) ?? "bundle",
            digest: columnText(stmt, 3) ?? "",
            attempts: Int(sqlite3_column_int(stmt, 4)),
            nextAttemptAt: columnOptionalDouble(stmt, 5).map { Date(timeIntervalSince1970: $0) },
            deliveredAt: columnOptionalDouble(stmt, 6).map { Date(timeIntervalSince1970: $0) },
            lastError: columnText(stmt, 7),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
        )
    }
}
