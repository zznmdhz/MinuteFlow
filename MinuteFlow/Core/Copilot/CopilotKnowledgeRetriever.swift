import Foundation
import SQLite3

// MARK: - Zero-ML CJK Bigram + ASCII Tokenizer for SQLite FTS5

enum CopilotTextTokenizer {
    /// Emits space-separated ASCII words and overlapping 2-char CJK bigrams so
    /// macOS built-in SQLite FTS5 (`unicode61`) achieves strong Chinese recall
    /// with zero external NLP or embedding models.
    static func tokenize(_ text: String) -> String {
        let lower = text.lowercased()
        var output: [String] = []
        output.reserveCapacity(min(2_048, max(32, lower.count)))

        var cjkRun: [Character] = []
        var asciiRun = ""

        func flushCJK() {
            defer { cjkRun.removeAll(keepingCapacity: true) }
            guard !cjkRun.isEmpty else { return }
            if cjkRun.count == 1 {
                output.append(String(cjkRun[0]))
                return
            }
            for i in 0..<(cjkRun.count - 1) {
                output.append(String([cjkRun[i], cjkRun[i + 1]]))
            }
        }

        func flushASCII() {
            defer { asciiRun.removeAll(keepingCapacity: true) }
            if asciiRun.count >= 2 {
                output.append(asciiRun)
            }
        }

        for ch in lower {
            if let scalar = ch.unicodeScalars.first, scalar.value >= 0x4E00 && scalar.value <= 0x9FFF {
                flushASCII()
                cjkRun.append(ch)
            } else if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                flushCJK()
                asciiRun.append(ch)
            } else {
                flushCJK()
                flushASCII()
            }
        }
        flushCJK()
        flushASCII()
        return output.joined(separator: " ")
    }

    static func buildFTS5MatchQuery(query: String, extraTerms: [String]) -> String {
        let combined = ([query] + extraTerms).joined(separator: " ")
        let rawTokens = tokenize(combined)
            .split(separator: " ")
            .map(String.init)
        var seen = Set<String>()
        let unique = rawTokens.filter { $0.count >= 2 && seen.insert($0).inserted }
        guard !unique.isEmpty else { return "" }
        // Use OR across bounded top tokens so BM25 ranks documents with the most overlap highest.
        return unique.prefix(16)
            .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
            .joined(separator: " OR ")
    }
}

private final class SQLiteHandleBox: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer? = nil) {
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

// MARK: - Zero-ML Grounding Engine (L0 Static Prompt Prefix + L1 SQLite FTS5)

actor CopilotKnowledgeRetriever {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private struct CachedBriefFile {
        let modifiedAt: Date
        let content: String
    }

    private let dbBox = SQLiteHandleBox()
    private var db: OpaquePointer? {
        get { dbBox.pointer }
        set { dbBox.pointer = newValue }
    }
    private var openedDatabasePath: String?
    private var briefCache: [String: CachedBriefFile] = [:]
    private var cachedStaticBriefText = ""
    private var cachedStaticBriefNames: [String] = []

    // MARK: - L0 Static Pre-Meeting Pack (100% Prompt-Cached Prefix)

    func loadStaticBrief(paths: [String], maxTotalCharacters: Int = 8_000) -> (promptPrefix: String, loadedNames: [String]) {
        guard !paths.isEmpty else {
            cachedStaticBriefText = ""
            cachedStaticBriefNames = []
            return ("", [])
        }

        var sections: [String] = []
        var loadedNames: [String] = []
        var remainingBudget = maxTotalCharacters

        for rawPath in paths where remainingBudget > 120 {
            let expanded = (rawPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modDate = attrs[.modificationDate] as? Date else {
                continue
            }

            let text: String
            if let cached = briefCache[url.path], cached.modifiedAt == modDate {
                text = cached.content
            } else if let loaded = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
                briefCache[url.path] = CachedBriefFile(modifiedAt: modDate, content: trimmed)
                text = trimmed
            } else {
                continue
            }

            guard !text.isEmpty else { continue }
            let name = url.lastPathComponent
            let body = text.count > remainingBudget ? String(text.prefix(remainingBudget)) + "\n…(已截断)" : text
            sections.append("### 会前资料：\(name)\n\(body)")
            loadedNames.append(name)
            remainingBudget -= body.count
        }

        cachedStaticBriefText = sections.joined(separator: "\n\n")
        cachedStaticBriefNames = loadedNames
        return (cachedStaticBriefText, cachedStaticBriefNames)
    }

    func currentStaticBrief() -> (promptPrefix: String, loadedNames: [String]) {
        (cachedStaticBriefText, cachedStaticBriefNames)
    }

    // MARK: - L1 SQLite FTS5 Lifecycle (PRAGMA cache_size = -2000 -> 2 MB RAM Cap)

    func openInMemoryDatabase() throws {
        try openDatabase(at: URL(fileURLWithPath: ":memory:"))
    }

    func openDatabase(at url: URL? = nil) throws {
        let isInMemory = url?.lastPathComponent == ":memory:"
        let path = isInMemory ? ":memory:" : (url?.path ?? Self.defaultDatabaseURL().path)
        if openedDatabasePath == path, db != nil { return }

        if let existing = db {
            sqlite3_close_v2(existing)
            db = nil
            openedDatabasePath = nil
        }

        if !isInMemory {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close_v2(handle) }
            throw CopilotKnowledgeError.database(message)
        }

        db = handle
        openedDatabasePath = path

        let journalPragma = isInMemory ? "" : "PRAGMA journal_mode = WAL;\n"
        try exec("""
            \(journalPragma)PRAGMA synchronous = NORMAL;
            PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -2000;
            CREATE TABLE IF NOT EXISTS kb_docs (
                doc_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                source_path TEXT NOT NULL,
                source_kind TEXT NOT NULL,
                modified_at REAL NOT NULL,
                raw_content TEXT NOT NULL,
                tokenized_content TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS kb_docs_fts USING fts5(
                doc_id UNINDEXED,
                title,
                tokenized_content,
                tokenize = 'unicode61'
            );
            """)
    }

    // MARK: - Indexing Markdown Docs & Historical Summaries

    @discardableResult
    func indexMarkdownDirectories(_ directories: [String], sourceKind: String = "知识库") throws -> Int {
        if db == nil { try openDatabase() }
        var indexedChunks = 0

        for rawDir in directories {
            let expanded = (rawDir as NSString).expandingTildeInPath
            let dirURL = URL(fileURLWithPath: expanded)
            guard let enumerator = FileManager.default.enumerator(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                let ext = fileURL.pathExtension.lowercased()
                guard ext == "md" || ext == "txt" else { continue }
                guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      values.isRegularFile == true else { continue }
                let modDate = values.contentModificationDate ?? Date()
                guard let content = try? String(contentsOf: fileURL, encoding: .utf8),
                      !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

                let chunks = Self.chunkMarkdown(content, fallbackTitle: fileURL.deletingPathExtension().lastPathComponent)
                for (idx, chunk) in chunks.enumerated() {
                    let docID = "\(fileURL.path)#\(idx)"
                    try upsertDocument(
                        id: docID,
                        title: chunk.title,
                        sourcePath: fileURL.path,
                        sourceKind: sourceKind,
                        modifiedAt: modDate,
                        content: chunk.body
                    )
                    indexedChunks += 1
                }
            }
        }
        return indexedChunks
    }

    func upsertDocument(
        id: String,
        title: String,
        sourcePath: String,
        sourceKind: String,
        modifiedAt: Date = Date(),
        content: String
    ) throws {
        if db == nil { try openDatabase() }
        guard let db else { return }

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let tokenized = CopilotTextTokenizer.tokenize("\(title) \(trimmed)")

        // Skip unchanged rows to avoid write amplification on repeated launches.
        if let existingMod = existingModifiedAt(docID: id), abs(existingMod - modifiedAt.timeIntervalSince1970) < 0.5 {
            return
        }

        try exec("BEGIN IMMEDIATE;")
        do {
            try runPrepared(
                db: db,
                sql: "DELETE FROM kb_docs_fts WHERE doc_id = ?1;",
                bindings: [.text(id)]
            )
            try runPrepared(
                db: db,
                sql: """
                INSERT INTO kb_docs (doc_id, title, source_path, source_kind, modified_at, raw_content, tokenized_content)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                ON CONFLICT(doc_id) DO UPDATE SET
                    title = excluded.title,
                    source_path = excluded.source_path,
                    source_kind = excluded.source_kind,
                    modified_at = excluded.modified_at,
                    raw_content = excluded.raw_content,
                    tokenized_content = excluded.tokenized_content;
                """,
                bindings: [
                    .text(id),
                    .text(title),
                    .text(sourcePath),
                    .text(sourceKind),
                    .double(modifiedAt.timeIntervalSince1970),
                    .text(trimmed),
                    .text(tokenized)
                ]
            )
            try runPrepared(
                db: db,
                sql: "INSERT INTO kb_docs_fts (doc_id, title, tokenized_content) VALUES (?1, ?2, ?3);",
                bindings: [.text(id), .text(title), .text(tokenized)]
            )
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Sub-5ms FTS5 Search

    func search(query: String, terms: [String] = [], limit: Int = 3) -> [CopilotKnowledgeHit] {
        guard let db else { return [] }
        let matchQuery = CopilotTextTokenizer.buildFTS5MatchQuery(query: query, extraTerms: terms)
        guard !matchQuery.isEmpty else { return [] }

        let sql = """
            SELECT d.doc_id, d.title, d.source_kind, d.raw_content, bm25(kb_docs_fts) AS rank
            FROM kb_docs_fts
            JOIN kb_docs d ON d.doc_id = kb_docs_fts.doc_id
            WHERE kb_docs_fts MATCH ?1
            ORDER BY rank ASC
            LIMIT ?2;
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, matchQuery, -1, Self.sqliteTransient)
        sqlite3_bind_int(stmt, 2, Int32(max(1, min(limit, 8))))

        var hits: [CopilotKnowledgeHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let docID = columnText(stmt, index: 0)
            let title = columnText(stmt, index: 1)
            let sourceKind = columnText(stmt, index: 2)
            let raw = columnText(stmt, index: 3)
            let rank = sqlite3_column_double(stmt, 4)
            let snippet = raw.count > 360 ? String(raw.prefix(360)) + "…" : raw
            hits.append(CopilotKnowledgeHit(
                docID: docID,
                title: title,
                sourceKind: sourceKind,
                snippet: snippet,
                score: -rank
            ))
        }
        return hits
    }

    // MARK: - Private SQLite & Chunking Helpers

    private enum SQLBinding {
        case text(String)
        case double(Double)
    }

    private func existingModifiedAt(docID: String) -> Double? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT modified_at FROM kb_docs WHERE doc_id = ?1 LIMIT 1;", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, docID, -1, Self.sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_double(stmt, 0)
    }

    private func exec(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw CopilotKnowledgeError.database(message)
        }
    }

    private func runPrepared(db: OpaquePointer, sql: String, bindings: [SQLBinding]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CopilotKnowledgeError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in bindings.enumerated() {
            let col = Int32(idx + 1)
            switch value {
            case .text(let s):
                sqlite3_bind_text(stmt, col, s, -1, Self.sqliteTransient)
            case .double(let d):
                sqlite3_bind_double(stmt, col, d)
            }
        }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw CopilotKnowledgeError.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func columnText(_ stmt: OpaquePointer, index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: ptr)
    }

    private static func defaultDatabaseURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "MinuteFlow/copilot_kb.sqlite")
    }

    private static func chunkMarkdown(_ markdown: String, fallbackTitle: String, maxChunkChars: Int = 600) -> [(title: String, body: String)] {
        let lines = markdown.components(separatedBy: .newlines)
        var results: [(title: String, body: String)] = []
        var currentTitle = fallbackTitle
        var currentBody: [String] = []
        var currentLength = 0

        func flush() {
            let body = currentBody.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                results.append((title: currentTitle, body: body))
            }
            currentBody.removeAll(keepingCapacity: true)
            currentLength = 0
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                flush()
                let heading = trimmed.drop(while: { $0 == "#" || $0 == " " })
                currentTitle = heading.isEmpty ? fallbackTitle : "\(fallbackTitle) · \(heading)"
                continue
            }
            if currentLength + line.count > maxChunkChars && !currentBody.isEmpty {
                flush()
            }
            currentBody.append(line)
            currentLength += line.count + 1
        }
        flush()
        return results
    }
}

enum CopilotKnowledgeError: LocalizedError, Sendable {
    case database(String)

    var errorDescription: String? {
        switch self {
        case .database(let detail): "知识库检索异常：\(detail)"
        }
    }
}
