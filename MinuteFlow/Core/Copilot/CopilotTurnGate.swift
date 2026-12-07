import Foundation

// MARK: - Turn Gate Decision

enum CopilotGatePhase: String, Sendable, Equatable {
    case ignore
    case speculate
    case commit
    case cancelAndRestart
}

struct CopilotGateDecision: Sendable, Equatable {
    let generationID: UUID
    let phase: CopilotGatePhase
    let intent: CopilotIntent
    let action: CopilotCardAction
    let stableText: String
    let topicHint: String
    let searchTerms: [String]
    let cancelsPreviousGenerationID: UUID?

    static let ignored = CopilotGateDecision(
        generationID: UUID(),
        phase: .ignore,
        intent: .noise,
        action: .skip,
        stableText: "",
        topicHint: "",
        searchTerms: [],
        cancelsPreviousGenerationID: nil
    )
}

// MARK: - Pure-Swift Zero-ML Turn & Speculation State Machine (< 0.1 ms)

struct CopilotTurnGate: Sendable {
    private var customHotwords: [String]
    private var previousPartialText = ""
    private var stablePrefix = ""
    private var partialSpeakerKey = ""
    private var activeSpeculativeGenerationID: UUID?
    private var speculatedText = ""
    private var speculatedKeywords: Set<String> = []
    private var speculatedIntent: CopilotIntent = .noise

    private var activeCardKeywords: Set<String> = []
    private var lastCardCommitTime: Date = .distantPast
    private var lastSpeculativeTriggerTime: Date = .distantPast

    private let minimumSpeculativeLength = 12
    private let speculativeCooldownSeconds: TimeInterval = 1.6
    private let cardContinuityWindowSeconds: TimeInterval = 90

    init(customHotwords: [String] = []) {
        self.customHotwords = customHotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    mutating func updateCustomHotwords(_ hotwords: [String]) {
        customHotwords = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    mutating func resetTurn() {
        previousPartialText = ""
        stablePrefix = ""
        partialSpeakerKey = ""
        activeSpeculativeGenerationID = nil
        speculatedText = ""
        speculatedKeywords = []
        speculatedIntent = .noise
    }

    mutating func resetSession() {
        resetTurn()
        activeCardKeywords = []
        lastCardCommitTime = .distantPast
        lastSpeculativeTriggerTime = .distantPast
    }

    // MARK: - Observe Streaming Partial

    mutating func observePartial(
        speaker: String,
        text: String,
        isMe: Bool,
        now: Date = Date()
    ) -> CopilotGateDecision {
        // Never speculatively answer the user's own voice.
        guard !isMe else { return .ignored }
        let cleaned = Self.clean(text)
        guard !cleaned.isEmpty else { return .ignored }

        if partialSpeakerKey != speaker {
            partialSpeakerKey = speaker
            previousPartialText = cleaned
            stablePrefix = ""
            return .ignored
        }

        let common = Self.longestCommonPrefix(previousPartialText, cleaned)
        previousPartialText = cleaned
        if common.count > stablePrefix.count {
            stablePrefix = common
        }

        // Wait until we have enough stable content to avoid reacting to ASR jitter.
        let candidate = stablePrefix.count >= minimumSpeculativeLength ? stablePrefix : ""
        guard !candidate.isEmpty else { return .ignored }
        guard !Self.isBackchannelOrNoise(candidate, customHotwords: customHotwords) else {
            return .ignored
        }

        let intent = Self.classifyIntent(candidate, customHotwords: customHotwords)
        guard intent != .noise else { return .ignored }

        let keywords = Self.extractKeywords(candidate)
        guard !keywords.isEmpty else { return .ignored }

        // If already speculating on the same topic, let it finish instead of thrashing.
        if let existingID = activeSpeculativeGenerationID {
            let overlap = Self.keywordOverlap(speculatedKeywords, keywords)
            let pivoted = Self.hasTopicPivotCue(cleaned) && overlap < 0.45
            if !pivoted {
                return .ignored
            }
            // Topic pivoted mid-sentence: cancel old draft and start a fresh speculative draft.
            let nextID = UUID()
            activeSpeculativeGenerationID = nextID
            speculatedText = candidate
            speculatedKeywords = keywords
            speculatedIntent = intent
            lastSpeculativeTriggerTime = now
            let action = decideCardAction(keywords: keywords, now: now)
            return CopilotGateDecision(
                generationID: nextID,
                phase: .cancelAndRestart,
                intent: intent,
                action: action,
                stableText: candidate,
                topicHint: Self.extractTopicHint(candidate, intent: intent),
                searchTerms: Self.extractSearchTerms(candidate, customHotwords: customHotwords),
                cancelsPreviousGenerationID: existingID
            )
        }

        guard now.timeIntervalSince(lastSpeculativeTriggerTime) >= speculativeCooldownSeconds else {
            return .ignored
        }

        let generationID = UUID()
        activeSpeculativeGenerationID = generationID
        speculatedText = candidate
        speculatedKeywords = keywords
        speculatedIntent = intent
        lastSpeculativeTriggerTime = now
        let action = decideCardAction(keywords: keywords, now: now)

        return CopilotGateDecision(
            generationID: generationID,
            phase: .speculate,
            intent: intent,
            action: action,
            stableText: candidate,
            topicHint: Self.extractTopicHint(candidate, intent: intent),
            searchTerms: Self.extractSearchTerms(candidate, customHotwords: customHotwords),
            cancelsPreviousGenerationID: nil
        )
    }

    // MARK: - Observe Final Utterance (Cloud ASR sentence_end)

    mutating func observeFinal(
        speaker: String,
        text: String,
        isMe: Bool,
        now: Date = Date()
    ) -> CopilotGateDecision {
        defer { resetTurn() }
        guard !isMe else { return .ignored }

        let cleaned = Self.clean(text)
        guard !cleaned.isEmpty else { return .ignored }

        if Self.isBackchannelOrNoise(cleaned, customHotwords: customHotwords) {
            if let existingID = activeSpeculativeGenerationID {
                return CopilotGateDecision(
                    generationID: UUID(),
                    phase: .ignore,
                    intent: .noise,
                    action: .skip,
                    stableText: "",
                    topicHint: "",
                    searchTerms: [],
                    cancelsPreviousGenerationID: existingID
                )
            }
            return .ignored
        }

        let intent = Self.classifyIntent(cleaned, customHotwords: customHotwords)
        let keywords = Self.extractKeywords(cleaned)

        // If utterance ends on an obvious unfinished connector and has no strong intent,
        // wait for the next sentence instead of firing a fragmented card.
        if intent == .noise || (Self.endsWithUnfinishedConnector(cleaned) && intent == .requirementDump && cleaned.count < 16) {
            return CopilotGateDecision(
                generationID: UUID(),
                phase: .ignore,
                intent: .noise,
                action: .skip,
                stableText: "",
                topicHint: "",
                searchTerms: [],
                cancelsPreviousGenerationID: activeSpeculativeGenerationID
            )
        }

        let action = decideCardAction(keywords: keywords, now: now)
        let topicHint = Self.extractTopicHint(cleaned, intent: intent)
        let searchTerms = Self.extractSearchTerms(cleaned, customHotwords: customHotwords)

        if let existingID = activeSpeculativeGenerationID {
            let overlap = Self.keywordOverlap(speculatedKeywords, keywords)
            let pivoted = Self.hasTopicPivotCue(cleaned) && overlap < 0.60
            let lengthGrewSharply = cleaned.count > max(24, speculatedText.count * 2)

            if !pivoted && !lengthGrewSharply && overlap >= 0.50 {
                // Speculative hit: promote the pre-generated draft immediately!
                recordCommittedCard(keywords: keywords, now: now)
                return CopilotGateDecision(
                    generationID: existingID,
                    phase: .commit,
                    intent: intent,
                    action: action,
                    stableText: cleaned,
                    topicHint: topicHint,
                    searchTerms: searchTerms,
                    cancelsPreviousGenerationID: nil
                )
            } else {
                // Topic pivoted or expanded significantly in final words: cancel stale & restart fresh.
                let freshID = UUID()
                recordCommittedCard(keywords: keywords, now: now)
                return CopilotGateDecision(
                    generationID: freshID,
                    phase: .cancelAndRestart,
                    intent: intent,
                    action: action,
                    stableText: cleaned,
                    topicHint: topicHint,
                    searchTerms: searchTerms,
                    cancelsPreviousGenerationID: existingID
                )
            }
        }

        let freshID = UUID()
        recordCommittedCard(keywords: keywords, now: now)
        return CopilotGateDecision(
            generationID: freshID,
            phase: .commit,
            intent: intent,
            action: action,
            stableText: cleaned,
            topicHint: topicHint,
            searchTerms: searchTerms,
            cancelsPreviousGenerationID: nil
        )
    }

    // MARK: - Continuity & Heuristics

    private func decideCardAction(keywords: Set<String>, now: Date) -> CopilotCardAction {
        guard !activeCardKeywords.isEmpty,
              now.timeIntervalSince(lastCardCommitTime) <= cardContinuityWindowSeconds else {
            return .newCard
        }
        let overlap = Self.keywordOverlap(activeCardKeywords, keywords)
        return overlap >= 0.30 ? .updateActiveCard : .newCard
    }

    private mutating func recordCommittedCard(keywords: Set<String>, now: Date) {
        if now.timeIntervalSince(lastCardCommitTime) <= cardContinuityWindowSeconds,
           Self.keywordOverlap(activeCardKeywords, keywords) >= 0.30 {
            activeCardKeywords.formUnion(keywords)
        } else {
            activeCardKeywords = keywords
        }
        lastCardCommitTime = now
    }

    static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func longestCommonPrefix(_ lhs: String, _ rhs: String) -> String {
        var result = ""
        result.reserveCapacity(min(lhs.count, rhs.count))
        for (a, b) in zip(lhs, rhs) {
            if a == b { result.append(a) } else { break }
        }
        return result
    }

    static func isBackchannelOrNoise(_ text: String, customHotwords: [String]) -> Bool {
        let stripped = text
            .lowercased()
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .joined()
        if stripped.isEmpty { return true }
        if backchannels.contains(stripped) { return true }
        if stripped.count < 6 {
            let hasHotword = customHotwords.contains { stripped.contains($0) }
            let hasQuestionMark = text.contains("?") || text.contains("？")
            if !hasHotword && !hasQuestionMark { return true }
        }
        return false
    }

    static func endsWithUnfinishedConnector(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !trimmed.isEmpty else { return false }
        return unfinishedTrailingConnectors.contains { trimmed.hasSuffix($0) }
    }

    static func hasTopicPivotCue(_ text: String) -> Bool {
        let lower = text.lowercased()
        return topicPivotCues.contains { lower.contains($0) }
    }

    static func classifyIntent(_ text: String, customHotwords: [String]) -> CopilotIntent {
        let lower = text.lowercased()

        if text.contains("?") || text.contains("？")
            || questionCues.contains(where: { lower.contains($0) }) {
            return .directQuestion
        }
        if objectionCues.contains(where: { lower.contains($0) }) {
            return .objectionRisk
        }
        if decisionCues.contains(where: { lower.contains($0) }) {
            return .decisionCommitment
        }
        if requirementCues.contains(where: { lower.contains($0) })
            || customHotwords.contains(where: { lower.contains($0) }) {
            return .requirementDump
        }
        // Longer substantive monologue (> 28 chars) likely contains context/requirements.
        if text.count >= 28 {
            return .requirementDump
        }
        return .noise
    }

    static func extractTopicHint(_ text: String, intent: CopilotIntent) -> String {
        let lower = text.lowercased()
        let topicKeywords = [
            "本地部署大模型", "本地大模型", "私有化部署", "大模型",
            "外包", "报价", "预算", "选型", "并发", "合规", "安全",
            "排期", "工期", "架构", "运维", "迁移", "集成", "交付", "sla"
        ]
        if let hit = topicKeywords.first(where: { lower.contains($0) }) {
            return hit.uppercased() == "SLA" ? "SLA 边界" : hit
        }
        let compact = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.count <= 14 { return compact }
        return String(compact.prefix(12)) + "…"
    }

    static func extractSearchTerms(_ text: String, customHotwords: [String]) -> [String] {
        let lower = text.lowercased()
        var terms: [String] = []
        for word in customHotwords where lower.contains(word) {
            terms.append(word)
        }
        for word in domainEntities where lower.contains(word) {
            terms.append(word)
        }
        // Add English / numeric technical tokens (e.g., LLM, GPU, 4090, H20, SLA, RAG).
        let parts = lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
        for part in parts where part.count >= 2 && part.count <= 24 {
            if part.unicodeScalars.allSatisfy({ $0.isASCII }) {
                terms.append(part)
            }
        }
        var seen = Set<String>()
        return terms.filter { seen.insert($0).inserted }.prefix(8).map { $0 }
    }

    static func extractKeywords(_ text: String) -> Set<String> {
        let lower = text.lowercased()
        var tokens = Set<String>()
        var cjkBuffer: [Character] = []

        func flushCJK() {
            guard cjkBuffer.count >= 2 else {
                cjkBuffer.removeAll(keepingCapacity: true)
                return
            }
            for i in 0..<(cjkBuffer.count - 1) {
                let bigram = String([cjkBuffer[i], cjkBuffer[i + 1]])
                if !stopBigrams.contains(bigram) {
                    tokens.insert(bigram)
                }
            }
            cjkBuffer.removeAll(keepingCapacity: true)
        }

        var asciiWord = ""
        func flushASCII() {
            if asciiWord.count >= 2 {
                tokens.insert(asciiWord)
            }
            asciiWord.removeAll(keepingCapacity: true)
        }

        for char in lower {
            if let scalar = char.unicodeScalars.first, scalar.value >= 0x4E00 && scalar.value <= 0x9FFF {
                flushASCII()
                cjkBuffer.append(char)
            } else if char.isASCII && (char.isLetter || char.isNumber) {
                flushCJK()
                asciiWord.append(char)
            } else {
                flushCJK()
                flushASCII()
            }
        }
        flushCJK()
        flushASCII()
        return tokens
    }

    static func keywordOverlap(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let shared = lhs.intersection(rhs).count
        let denom = min(lhs.count, rhs.count)
        return denom > 0 ? Double(shared) / Double(denom) : 0
    }

    // MARK: - Static Lexicons (Zero Runtime Allocations)

    private static let backchannels: Set<String> = [
        "嗯", "嗯嗯", "哦", "噢", "啊", "好的", "好", "好滴", "明白", "明白了",
        "收到", "没问题", "对", "对对", "对的", "是的", "可以", "行", "行行",
        "了解", "知道了", "听得到吗", "能听到吗", "喂", "喂喂", "稍等", "等一下",
        "不好意思", "谢谢", "辛苦了", "ok", "okay", "yes", "yeah", "yep", "sure", "thanks"
    ]

    private static let unfinishedTrailingConnectors: [String] = [
        "但是", "不过", "然后", "而且", "并且", "因为", "所以", "如果", "假如",
        "那个", "就是", "另外", "还有", "或者", "以及", "虽然", "比如", "比如说",
        "and", "but", "so", "or", "if", "because"
    ]

    private static let topicPivotCues: [String] = [
        "不要", "不用", "算了", "换成", "改为", "改用", "不是", "别用", "先不说", "换个问题",
        "instead", "actually no", "never mind"
    ]

    private static let questionCues: [String] = [
        "多少钱", "报价", "费用", "预算", "价格", "成本", "怎么", "如何", "方案", "选型",
        "区别", "对比", "周期", "多久", "能不能", "可不可以", "是否", "有没有", "建议",
        "吗", "呢", "么", "how much", "pricing", "cost", "quote", "which option", "recommend"
    ]

    private static let objectionCues: [String] = [
        "太贵", "贵了", "超预算", "来不及", "工期太紧", "风险", "担心", "安全", "合规",
        "保密", "数据不出网", "不放心", "有问题", "兜底", "扯皮", "延期", "卡住", "瓶颈"
    ]

    private static let decisionCues: [String] = [
        "拍板", "定下来", "就这么定", "确认一下", "承诺", "签合同", "上线时间", "交付日期",
        "里程碑", "包干", "固定总价", "验收标准", "谁负责"
    ]

    private static let requirementCues: [String] = [
        "外包", "驻场", "团队", "几个人", "几十个系统", "套系统", "本地部署", "私有化",
        "大模型", "并发", "架构", "对接", "迁移", "运维", "接管", "需求", "场景",
        "需要", "希望", "打算", "计划", "痛点", "现状", "deploy", "llm", "rag", "gpu", "sla"
    ]

    private static let domainEntities: [String] = [
        "本地部署", "大模型", "私有化", "报价", "预算", "外包", "系统", "运维", "交接",
        "并发", "显卡", "算力", "集群", "单机", "量化", "微调", "知识库", "工期",
        "人天", "驻场", "总价", "验收", "合规", "安全", "权限", "审计", "混合云"
    ]

    private static let stopBigrams: Set<String> = [
        "我们", "你们", "他们", "这个", "那个", "就是", "然后", "的话", "一个",
        "一下", "可以", "可能", "应该", "比较", "其实", "现在", "目前", "这边", "那边"
    ]
}
