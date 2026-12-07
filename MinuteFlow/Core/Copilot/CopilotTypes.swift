import Foundation

// MARK: - Configuration

struct CopilotConfiguration: Sendable, Equatable {
    var endpoint: URL
    var apiKey: String
    var model: String
    var autoFreezeOnMic: Bool
    var stealthMode: Bool
    var briefMarkdownPaths: [String]
    var knowledgeDirectoryPaths: [String]
    var knowledgeDatabaseURL: URL?
    var enableMiMoDisableThinking: Bool
    var customHotwords: [String]
    var workingMemoryIntervalSeconds: TimeInterval
    var recentTranscriptWindowSeconds: TimeInterval
    var maxCharactersPerCard: Int

    init(
        endpoint: URL,
        apiKey: String,
        model: String,
        autoFreezeOnMic: Bool = true,
        stealthMode: Bool = true,
        briefMarkdownPaths: [String] = [],
        knowledgeDirectoryPaths: [String] = [],
        knowledgeDatabaseURL: URL? = nil,
        enableMiMoDisableThinking: Bool = true,
        customHotwords: [String] = [],
        workingMemoryIntervalSeconds: TimeInterval = 40,
        recentTranscriptWindowSeconds: TimeInterval = 120,
        maxCharactersPerCard: Int = 180
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.model = model
        self.autoFreezeOnMic = autoFreezeOnMic
        self.stealthMode = stealthMode
        self.briefMarkdownPaths = briefMarkdownPaths
        self.knowledgeDirectoryPaths = knowledgeDirectoryPaths
        self.knowledgeDatabaseURL = knowledgeDatabaseURL
        self.enableMiMoDisableThinking = enableMiMoDisableThinking
        self.customHotwords = customHotwords
        self.workingMemoryIntervalSeconds = max(15, workingMemoryIntervalSeconds)
        self.recentTranscriptWindowSeconds = max(30, recentTranscriptWindowSeconds)
        self.maxCharactersPerCard = max(100, min(maxCharactersPerCard, 360))
    }

    var isConfigured: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func chatCompletionsEndpoint(from baseURL: String) -> URL? {
        let trimmed = baseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let normalized = URL(string: trimmed),
              let scheme = normalized.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              normalized.host != nil else {
            return nil
        }
        let value = normalized.absoluteString
        if value.hasSuffix("chat/completions") {
            return normalized
        }
        return URL(string: "\(value)/chat/completions")
    }
}

// MARK: - Input Events

enum CopilotInputEvent: Sendable, Equatable {
    case partial(speaker: String, role: String?, text: String, isMe: Bool)
    case final(speaker: String, role: String?, text: String, isMe: Bool)
    case micActive(Bool)
}

// MARK: - Intent & Card Actions

enum CopilotIntent: String, Codable, Sendable, CaseIterable {
    case noise
    case directQuestion
    case requirementDump
    case objectionRisk
    case decisionCommitment

    var displayTitle: String {
        switch self {
        case .noise: "闲聊"
        case .directQuestion: "直接提问"
        case .requirementDump: "需求拆解"
        case .objectionRisk: "异议/风险"
        case .decisionCommitment: "决策边界"
        }
    }
}

enum CopilotCardAction: String, Codable, Sendable {
    case skip
    case newCard
    case updateActiveCard
}

// MARK: - Suggestion Card

struct CopilotSuggestionCard: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var topic: String
    var speakerDisplay: String
    var intent: CopilotIntent
    var directAnswer: String
    var followUpQuestions: [String]
    var referenceOptions: [String]
    var sourceBadges: [String]
    var isSpeculative: Bool
    var isStreaming: Bool
    var isLocked: Bool
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        topic: String,
        speakerDisplay: String,
        intent: CopilotIntent,
        directAnswer: String = "",
        followUpQuestions: [String] = [],
        referenceOptions: [String] = [],
        sourceBadges: [String] = [],
        isSpeculative: Bool = false,
        isStreaming: Bool = false,
        isLocked: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.topic = topic
        self.speakerDisplay = speakerDisplay
        self.intent = intent
        self.directAnswer = directAnswer
        self.followUpQuestions = followUpQuestions
        self.referenceOptions = referenceOptions
        self.sourceBadges = sourceBadges
        self.isSpeculative = isSpeculative
        self.isStreaming = isStreaming
        self.isLocked = isLocked
        self.updatedAt = updatedAt
    }

    var hasVisibleContent: Bool {
        !directAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !followUpQuestions.isEmpty
            || !referenceOptions.isEmpty
    }

    var copyableMarkdown: String {
        var lines: [String] = []
        if !topic.isEmpty {
            lines.append("### \(topic)")
        }
        if !directAnswer.isEmpty {
            lines.append("直接回答要点：\(directAnswer)")
        }
        if !followUpQuestions.isEmpty {
            lines.append("建议追问：")
            lines.append(contentsOf: followUpQuestions.map { "- \($0)" })
        }
        if !referenceOptions.isEmpty {
            lines.append("参考方案与报价：")
            lines.append(contentsOf: referenceOptions.map { "- \($0)" })
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Rolling Meeting Working Memory (~500-token compact state)

struct MeetingWorkingMemory: Codable, Equatable, Sendable {
    var knownFacts: [String]
    var constraints: [String]
    var openRisks: [String]
    var speakerRoles: [String: String]
    var summaryLine: String
    var updatedAt: Date

    init(
        knownFacts: [String] = [],
        constraints: [String] = [],
        openRisks: [String] = [],
        speakerRoles: [String: String] = [:],
        summaryLine: String = "",
        updatedAt: Date = Date()
    ) {
        self.knownFacts = knownFacts
        self.constraints = constraints
        self.openRisks = openRisks
        self.speakerRoles = speakerRoles
        self.summaryLine = summaryLine
        self.updatedAt = updatedAt
    }

    var isEmpty: Bool {
        knownFacts.isEmpty && constraints.isEmpty && openRisks.isEmpty
            && speakerRoles.isEmpty && summaryLine.isEmpty
    }

    /// Produces a compact JSON block bounded to ~500 tokens (~1,100 chars)
    /// so the live Copilot prompt stays fast even in 2-hour meetings.
    func compactJSONPromptBlock(maxCharacters: Int = 1_100) -> String {
        guard !isEmpty else { return "{}" }
        struct Payload: Encodable {
            let summary: String
            let knownFacts: [String]
            let constraints: [String]
            let openRisks: [String]
            let speakerRoles: [String: String]
        }
        let payload = Payload(
            summary: String(summaryLine.prefix(160)),
            knownFacts: Array(knownFacts.suffix(8)).map { String($0.prefix(80)) },
            constraints: Array(constraints.suffix(6)).map { String($0.prefix(80)) },
            openRisks: Array(openRisks.suffix(6)).map { String($0.prefix(80)) },
            speakerRoles: speakerRoles
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload),
              var json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        if json.count > maxCharacters {
            json = String(json.prefix(maxCharacters))
        }
        return json
    }
}

// MARK: - HUD Status & Snapshot

enum CopilotSpeculativeStatus: Equatable, Sendable {
    case idle
    case preparing(topic: String)
    case streaming(topic: String)
    case lockedByMic
    case lockedManually
    case error(String)

    var badgeText: String? {
        switch self {
        case .idle: nil
        case .preparing(let topic): "准备中：\(topic)"
        case .streaming(let topic): "生成中：\(topic)"
        case .lockedByMic: "正在回复 · 已锁卡"
        case .lockedManually: "已手动锁卡"
        case .error(let msg): msg
        }
    }
}

struct CopilotSnapshot: Equatable, Sendable {
    var activeCard: CopilotSuggestionCard?
    var recentCards: [CopilotSuggestionCard]
    var status: CopilotSpeculativeStatus
    var workingMemory: MeetingWorkingMemory
    var isMicFrozen: Bool
    var isManuallyLocked: Bool
    var stealthMode: Bool
    var pendingUpdateCount: Int

    init(
        activeCard: CopilotSuggestionCard? = nil,
        recentCards: [CopilotSuggestionCard] = [],
        status: CopilotSpeculativeStatus = .idle,
        workingMemory: MeetingWorkingMemory = MeetingWorkingMemory(),
        isMicFrozen: Bool = false,
        isManuallyLocked: Bool = false,
        stealthMode: Bool = true,
        pendingUpdateCount: Int = 0
    ) {
        self.activeCard = activeCard
        self.recentCards = recentCards
        self.status = status
        self.workingMemory = workingMemory
        self.isMicFrozen = isMicFrozen
        self.isManuallyLocked = isManuallyLocked
        self.stealthMode = stealthMode
        self.pendingUpdateCount = pendingUpdateCount
    }
}

// MARK: - Knowledge Retrieval Hit

struct CopilotKnowledgeHit: Equatable, Sendable {
    let docID: String
    let title: String
    let sourceKind: String
    let snippet: String
    let score: Double
}
