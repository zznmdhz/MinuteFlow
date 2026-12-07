import Foundation

// MARK: - Real-Time Cloud Copilot Orchestrator (Pure-Swift Actor)

actor CopilotEngine {
    private struct TranscriptTurn: Sendable {
        let timestamp: Date
        let speakerDisplay: String
        let text: String
        let isMe: Bool
    }

    private struct SpeculativeRun {
        let generationID: UUID
        let cardID: UUID
        let action: CopilotCardAction
        let topicHint: String
        let speakerDisplay: String
        let intent: CopilotIntent
        let sourceBadges: [String]
        let task: Task<Void, Never>
        var latestDraft: CopilotSuggestionCard?
        var promotedToVisible: Bool
        var isCompleted: Bool
    }

    private let streamClient: CopilotStreamClient
    private let knowledgeRetriever: CopilotKnowledgeRetriever
    private var turnGate = CopilotTurnGate()
    private var configuration: CopilotConfiguration?

    private var meetingTitle = ""
    private var isSessionActive = false
    private var staticBriefPrefix = ""
    private var staticBriefNames: [String] = []

    private var recentTurns: [TranscriptTurn] = []
    private var latestPartialTurn: TranscriptTurn?
    private var workingMemory = MeetingWorkingMemory()
    private var turnsSinceLastMemoryUpdate = 0

    private var activeCard: CopilotSuggestionCard?
    private var recentCards: [CopilotSuggestionCard] = []
    private var pendingCardWhileFrozen: CopilotSuggestionCard?
    private var status: CopilotSpeculativeStatus = .idle

    private var isMicFrozen = false
    private var isManuallyLocked = false
    private var micUnfreezeTask: Task<Void, Never>?

    private var speculativeRun: SpeculativeRun?
    private var activeFinalGenerationID: UUID?
    private var activeFinalTask: Task<Void, Never>?
    private var workingMemoryLoopTask: Task<Void, Never>?

    private var onSnapshot: (@MainActor @Sendable (CopilotSnapshot) -> Void)?

    init(
        streamClient: CopilotStreamClient = CopilotStreamClient(),
        knowledgeRetriever: CopilotKnowledgeRetriever = CopilotKnowledgeRetriever()
    ) {
        self.streamClient = streamClient
        self.knowledgeRetriever = knowledgeRetriever
    }

    // MARK: - Binding & Configuration

    func setSnapshotHandler(_ handler: (@MainActor @Sendable (CopilotSnapshot) -> Void)?) {
        onSnapshot = handler
        emitSnapshot()
    }

    func configure(_ config: CopilotConfiguration) async {
        configuration = config
        turnGate.updateCustomHotwords(config.customHotwords)
        let loaded = await knowledgeRetriever.loadStaticBrief(paths: config.briefMarkdownPaths)
        staticBriefPrefix = loaded.promptPrefix
        staticBriefNames = loaded.loadedNames

        if !config.knowledgeDirectoryPaths.isEmpty || config.knowledgeDatabaseURL != nil {
            do {
                try await knowledgeRetriever.openDatabase(at: config.knowledgeDatabaseURL)
                if !config.knowledgeDirectoryPaths.isEmpty {
                    _ = try await knowledgeRetriever.indexMarkdownDirectories(config.knowledgeDirectoryPaths)
                }
            } catch {
                // Knowledge indexing failure must never block live Copilot streaming.
            }
        }
        emitSnapshot()
    }

    func indexKnowledgeDirectories(_ directories: [String]) async throws -> Int {
        try await knowledgeRetriever.openDatabase(at: configuration?.knowledgeDatabaseURL)
        return try await knowledgeRetriever.indexMarkdownDirectories(directories)
    }

    func startSession(meetingTitle: String) {
        stopSession()
        self.meetingTitle = meetingTitle
        isSessionActive = true
        turnGate.resetSession()
        recentTurns = []
        latestPartialTurn = nil
        workingMemory = MeetingWorkingMemory()
        turnsSinceLastMemoryUpdate = 0
        activeCard = nil
        recentCards = []
        pendingCardWhileFrozen = nil
        isMicFrozen = false
        isManuallyLocked = false
        status = .idle
        startWorkingMemoryLoop()
        emitSnapshot()
    }

    func stopSession() {
        isSessionActive = false
        speculativeRun?.task.cancel()
        speculativeRun = nil
        activeFinalTask?.cancel()
        activeFinalTask = nil
        activeFinalGenerationID = nil
        micUnfreezeTask?.cancel()
        micUnfreezeTask = nil
        workingMemoryLoopTask?.cancel()
        workingMemoryLoopTask = nil
        turnGate.resetSession()
        isMicFrozen = false
        status = .idle
        emitSnapshot()
    }

    func currentSnapshot() -> CopilotSnapshot {
        CopilotSnapshot(
            activeCard: activeCard,
            recentCards: recentCards,
            status: status,
            workingMemory: workingMemory,
            isMicFrozen: isMicFrozen,
            isManuallyLocked: isManuallyLocked,
            stealthMode: configuration?.stealthMode ?? true,
            pendingUpdateCount: pendingCardWhileFrozen == nil ? 0 : 1
        )
    }

    // MARK: - Live Event Ingestion

    func ingest(_ event: CopilotInputEvent) async {
        guard isSessionActive else { return }

        switch event {
        case .micActive(let active):
            handleMicActivity(active)

        case .partial(let speaker, let role, let text, let isMe):
            let display = Self.formatSpeaker(speaker, role: role, isMe: isMe)
            latestPartialTurn = TranscriptTurn(timestamp: Date(), speakerDisplay: display, text: text, isMe: isMe)
            if let role, !role.isEmpty {
                workingMemory.speakerRoles[speaker] = role
            }
            let decision = turnGate.observePartial(speaker: display, text: text, isMe: isMe)
            await handlePartialDecision(decision, speakerDisplay: display)

        case .final(let speaker, let role, let text, let isMe):
            let display = Self.formatSpeaker(speaker, role: role, isMe: isMe)
            latestPartialTurn = nil
            appendFinalTurn(TranscriptTurn(timestamp: Date(), speakerDisplay: display, text: text, isMe: isMe))
            if let role, !role.isEmpty {
                workingMemory.speakerRoles[speaker] = role
            }
            let decision = turnGate.observeFinal(speaker: display, text: text, isMe: isMe)
            await handleFinalDecision(decision, speakerDisplay: display)
        }
    }

    // MARK: - Manual Escape Hatch (⌘⇧Space) & Card Controls

    func forceSuggestNow() async {
        guard let config = configuration, config.isConfigured else {
            status = .error("请先在设置中配置副驾驶模型 API")
            emitSnapshot()
            return
        }

        // Release freeze so the user immediately sees the requested answer.
        micUnfreezeTask?.cancel()
        micUnfreezeTask = nil
        isMicFrozen = false
        isManuallyLocked = false
        pendingCardWhileFrozen = nil

        cancelSpeculativeRun()
        activeFinalTask?.cancel()

        let cutoff = Date().addingTimeInterval(-45)
        var recentLines = recentTurns
            .filter { $0.timestamp >= cutoff }
            .map { "[\($0.speakerDisplay)] \($0.text)" }
        if let partial = latestPartialTurn, !partial.text.isEmpty {
            recentLines.append("[\(partial.speakerDisplay)] \(partial.text)")
        }

        let triggerSpeaker: String
        let triggerText: String
        if let lastRemote = recentTurns.last(where: { !$0.isMe }) {
            triggerSpeaker = lastRemote.speakerDisplay
            triggerText = lastRemote.text
        } else if let partial = latestPartialTurn {
            triggerSpeaker = partial.speakerDisplay
            triggerText = partial.text
        } else if let lastAny = recentTurns.last {
            triggerSpeaker = lastAny.speakerDisplay
            triggerText = lastAny.text
        } else {
            status = .error("最近 45 秒暂无可回答的对话内容")
            emitSnapshot()
            return
        }

        let intent = CopilotTurnGate.classifyIntent(triggerText, customHotwords: config.customHotwords)
        let effectiveIntent: CopilotIntent = intent == .noise ? .directQuestion : intent
        let topicHint = CopilotTurnGate.extractTopicHint(triggerText, intent: effectiveIntent)
        let searchTerms = CopilotTurnGate.extractSearchTerms(triggerText, customHotwords: config.customHotwords)

        let decision = CopilotGateDecision(
            generationID: UUID(),
            phase: .commit,
            intent: effectiveIntent,
            action: .newCard,
            stableText: triggerText,
            topicHint: topicHint,
            searchTerms: searchTerms,
            cancelsPreviousGenerationID: nil
        )
        await launchVisibleStream(decision: decision, speakerDisplay: triggerSpeaker, overrideDialogue: recentLines)
    }

    func toggleManualLock() {
        isManuallyLocked.toggle()
        if isManuallyLocked {
            if var card = activeCard {
                card.isLocked = true
                activeCard = card
            }
            status = .lockedManually
        } else {
            if var card = activeCard {
                card.isLocked = isMicFrozen
                activeCard = card
            }
            if !isMicFrozen, let queued = pendingCardWhileFrozen {
                promoteCardToVisible(queued, action: .newCard)
                pendingCardWhileFrozen = nil
            }
            status = isMicFrozen ? .lockedByMic : .idle
        }
        emitSnapshot()
    }

    func promoteRecentCard(id: UUID) {
        guard let idx = recentCards.firstIndex(where: { $0.id == id }) else { return }
        let selected = recentCards.remove(at: idx)
        if let current = activeCard {
            recentCards.insert(current, at: 0)
            if recentCards.count > 5 { recentCards.removeLast() }
        }
        activeCard = selected
        emitSnapshot()
    }

    func applyPendingUpdateNow() {
        guard let queued = pendingCardWhileFrozen else { return }
        pendingCardWhileFrozen = nil
        isMicFrozen = false
        isManuallyLocked = false
        promoteCardToVisible(queued, action: .newCard)
        status = .idle
        emitSnapshot()
    }

    // MARK: - Mic Auto-Freeze

    private func handleMicActivity(_ active: Bool) {
        guard configuration?.autoFreezeOnMic ?? true else { return }

        if active {
            micUnfreezeTask?.cancel()
            micUnfreezeTask = nil
            guard !isMicFrozen else { return }
            isMicFrozen = true
            if var card = activeCard {
                card.isLocked = true
                activeCard = card
            }
            status = .lockedByMic
            emitSnapshot()
        } else if isMicFrozen {
            // Debounce unfreeze by 1.5s so short breathing pauses while the user speaks
            // never cause the card to jump mid-sentence.
            micUnfreezeTask?.cancel()
            micUnfreezeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1_500))
                guard !Task.isCancelled else { return }
                await self?.finishMicUnfreeze()
            }
        }
    }

    private func finishMicUnfreeze() {
        micUnfreezeTask = nil
        isMicFrozen = false
        if !isManuallyLocked {
            if var card = activeCard {
                card.isLocked = false
                activeCard = card
            }
            if let queued = pendingCardWhileFrozen {
                promoteCardToVisible(queued, action: .newCard)
                pendingCardWhileFrozen = nil
            }
            if status == .lockedByMic {
                status = .idle
            }
        }
        emitSnapshot()
    }

    // MARK: - Speculative & Final Pipeline

    private func handlePartialDecision(_ decision: CopilotGateDecision, speakerDisplay: String) async {
        guard configuration?.isConfigured == true else { return }
        switch decision.phase {
        case .ignore, .commit:
            return
        case .cancelAndRestart:
            cancelSpeculativeRun()
            await launchSpeculativeRun(decision: decision, speakerDisplay: speakerDisplay)
        case .speculate:
            await launchSpeculativeRun(decision: decision, speakerDisplay: speakerDisplay)
        }
    }

    private func handleFinalDecision(_ decision: CopilotGateDecision, speakerDisplay: String) async {
        guard configuration?.isConfigured == true else { return }

        switch decision.phase {
        case .ignore:
            if let cancelID = decision.cancelsPreviousGenerationID,
               speculativeRun?.generationID == cancelID {
                cancelSpeculativeRun()
                if case .preparing = status { status = .idle; emitSnapshot() }
            }

        case .commit:
            // Speculative Hit: promote the hidden draft immediately (0.4-0.8s latency!).
            if var run = speculativeRun, run.generationID == decision.generationID {
                run.promotedToVisible = true
                speculativeRun = run
                if let draft = run.latestDraft, draft.hasVisibleContent {
                    var committed = draft
                    committed.isSpeculative = false
                    committed.isStreaming = !run.isCompleted
                    committed.updatedAt = Date()
                    deliverOrQueue(committed, action: run.action)
                } else {
                    if !isCardFrozen {
                        status = .streaming(topic: decision.topicHint)
                        emitSnapshot()
                    }
                }
                if run.isCompleted {
                    speculativeRun = nil
                    if !isCardFrozen { status = .idle; emitSnapshot() }
                }
            } else {
                // Cold Start (no prior speculative draft): fire immediate SSE stream.
                cancelSpeculativeRun()
                await launchVisibleStream(decision: decision, speakerDisplay: speakerDisplay)
            }

        case .cancelAndRestart:
            cancelSpeculativeRun()
            await launchVisibleStream(decision: decision, speakerDisplay: speakerDisplay)

        case .speculate:
            await launchVisibleStream(decision: decision, speakerDisplay: speakerDisplay)
        }
    }

    private func launchSpeculativeRun(decision: CopilotGateDecision, speakerDisplay: String) async {
        guard let config = configuration, config.isConfigured else { return }
        cancelSpeculativeRun()

        let hits = await knowledgeRetriever.search(query: decision.stableText, terms: decision.searchTerms, limit: 3)
        let badges = Self.buildSourceBadges(staticBriefNames: staticBriefNames, hits: hits)
        let cardID = (decision.action == .updateActiveCard ? activeCard?.id : nil) ?? UUID()
        let updateBase = decision.action == .updateActiveCard ? activeCard : nil

        let systemPrompt = CopilotStreamClient.buildStaticSystemPrompt(
            briefPrefix: staticBriefPrefix,
            maxCharacters: config.maxCharactersPerCard
        )
        let userContent = CopilotStreamClient.buildUserPrompt(
            meetingTitle: meetingTitle,
            workingMemory: workingMemory,
            knowledgeHits: hits,
            recentDialogue: formattedRecentDialogue(),
            triggerSpeaker: speakerDisplay,
            triggerText: decision.stableText,
            intent: decision.intent,
            activeCardForUpdate: updateBase
        )

        if !isCardFrozen {
            status = .preparing(topic: decision.topicHint)
            emitSnapshot()
        }

        let generationID = decision.generationID
        let task = Task { [weak self, streamClient] in
            guard let self else { return }
            do {
                _ = try await streamClient.streamSuggestionCard(
                    systemPrompt: systemPrompt,
                    userContent: userContent,
                    fallbackTopic: decision.topicHint,
                    configuration: config
                ) { draft in
                    await self.receiveSpeculativeUpdate(generationID: generationID, draft: draft)
                }
                await self.finishSpeculativeRun(generationID: generationID, error: nil)
            } catch is CancellationError {
                return
            } catch {
                await self.finishSpeculativeRun(generationID: generationID, error: error)
            }
        }

        speculativeRun = SpeculativeRun(
            generationID: generationID,
            cardID: cardID,
            action: decision.action,
            topicHint: decision.topicHint,
            speakerDisplay: speakerDisplay,
            intent: decision.intent,
            sourceBadges: badges,
            task: task,
            latestDraft: nil,
            promotedToVisible: false,
            isCompleted: false
        )
    }

    private func receiveSpeculativeUpdate(generationID: UUID, draft: CopilotCardDraftUpdate) {
        guard var run = speculativeRun, run.generationID == generationID else { return }
        let card = CopilotSuggestionCard(
            id: run.cardID,
            topic: draft.topic,
            speakerDisplay: run.speakerDisplay,
            intent: run.intent,
            directAnswer: draft.directAnswer,
            followUpQuestions: draft.followUpQuestions,
            referenceOptions: draft.referenceOptions,
            sourceBadges: run.sourceBadges,
            isSpeculative: !run.promotedToVisible,
            isStreaming: !draft.isComplete,
            isLocked: false,
            updatedAt: Date()
        )
        run.latestDraft = card
        speculativeRun = run

        if run.promotedToVisible {
            deliverOrQueue(card, action: run.action)
        }
    }

    private func finishSpeculativeRun(generationID: UUID, error: Error?) {
        guard var run = speculativeRun, run.generationID == generationID else { return }
        run.isCompleted = true
        speculativeRun = run

        if run.promotedToVisible {
            if let error {
                if !isCardFrozen { status = .error(error.localizedDescription) }
            } else if var card = run.latestDraft {
                card.isSpeculative = false
                card.isStreaming = false
                deliverOrQueue(card, action: run.action)
                if !isCardFrozen { status = .idle }
            }
            speculativeRun = nil
            emitSnapshot()
        } else if error != nil {
            // Silent failure on unpromoted speculative run; wait for final turn.
            speculativeRun = nil
            if case .preparing = status {
                status = .idle
                emitSnapshot()
            }
        }
    }

    private func launchVisibleStream(
        decision: CopilotGateDecision,
        speakerDisplay: String,
        overrideDialogue: [String]? = nil
    ) async {
        guard let config = configuration, config.isConfigured else { return }
        activeFinalTask?.cancel()

        let hits = await knowledgeRetriever.search(query: decision.stableText, terms: decision.searchTerms, limit: 3)
        let badges = Self.buildSourceBadges(staticBriefNames: staticBriefNames, hits: hits)
        let cardID = (decision.action == .updateActiveCard ? activeCard?.id : nil) ?? UUID()
        let updateBase = decision.action == .updateActiveCard ? activeCard : nil

        let systemPrompt = CopilotStreamClient.buildStaticSystemPrompt(
            briefPrefix: staticBriefPrefix,
            maxCharacters: config.maxCharactersPerCard
        )
        let userContent = CopilotStreamClient.buildUserPrompt(
            meetingTitle: meetingTitle,
            workingMemory: workingMemory,
            knowledgeHits: hits,
            recentDialogue: overrideDialogue ?? formattedRecentDialogue(),
            triggerSpeaker: speakerDisplay,
            triggerText: decision.stableText,
            intent: decision.intent,
            activeCardForUpdate: updateBase
        )

        let generationID = decision.generationID
        activeFinalGenerationID = generationID
        if !isCardFrozen {
            status = .streaming(topic: decision.topicHint)
            emitSnapshot()
        }

        activeFinalTask = Task { [weak self, streamClient] in
            guard let self else { return }
            do {
                _ = try await streamClient.streamSuggestionCard(
                    systemPrompt: systemPrompt,
                    userContent: userContent,
                    fallbackTopic: decision.topicHint,
                    configuration: config
                ) { draft in
                    await self.receiveVisibleUpdate(
                        generationID: generationID,
                        cardID: cardID,
                        action: decision.action,
                        speakerDisplay: speakerDisplay,
                        intent: decision.intent,
                        sourceBadges: badges,
                        draft: draft
                    )
                }
                await self.finishVisibleStream(generationID: generationID, error: nil)
            } catch is CancellationError {
                return
            } catch {
                await self.finishVisibleStream(generationID: generationID, error: error)
            }
        }
    }

    private func receiveVisibleUpdate(
        generationID: UUID,
        cardID: UUID,
        action: CopilotCardAction,
        speakerDisplay: String,
        intent: CopilotIntent,
        sourceBadges: [String],
        draft: CopilotCardDraftUpdate
    ) {
        guard activeFinalGenerationID == generationID else { return }
        let card = CopilotSuggestionCard(
            id: cardID,
            topic: draft.topic,
            speakerDisplay: speakerDisplay,
            intent: intent,
            directAnswer: draft.directAnswer,
            followUpQuestions: draft.followUpQuestions,
            referenceOptions: draft.referenceOptions,
            sourceBadges: sourceBadges,
            isSpeculative: false,
            isStreaming: !draft.isComplete,
            isLocked: false,
            updatedAt: Date()
        )
        deliverOrQueue(card, action: action)
    }

    private func finishVisibleStream(generationID: UUID, error: Error?) {
        guard activeFinalGenerationID == generationID else { return }
        activeFinalTask = nil
        if let error {
            if !isCardFrozen {
                status = .error(error.localizedDescription)
            }
        } else if !isCardFrozen {
            status = .idle
        }
        emitSnapshot()
    }

    private func cancelSpeculativeRun() {
        speculativeRun?.task.cancel()
        speculativeRun = nil
    }

    // MARK: - Card Promotion & Freeze Protection

    private var isCardFrozen: Bool {
        isMicFrozen || isManuallyLocked
    }

    private func deliverOrQueue(_ card: CopilotSuggestionCard, action: CopilotCardAction) {
        if isCardFrozen, activeCard != nil {
            pendingCardWhileFrozen = card
            emitSnapshot()
            return
        }
        promoteCardToVisible(card, action: action)
    }

    private func promoteCardToVisible(_ card: CopilotSuggestionCard, action: CopilotCardAction) {
        if let current = activeCard, current.id != card.id, current.hasVisibleContent {
            recentCards.removeAll { $0.id == current.id }
            var archived = current
            archived.isStreaming = false
            archived.isLocked = false
            recentCards.insert(archived, at: 0)
            if recentCards.count > 5 {
                recentCards = Array(recentCards.prefix(5))
            }
        }
        activeCard = card
        emitSnapshot()
    }

    // MARK: - Slow-Track 40s Working Memory Loop

    private func startWorkingMemoryLoop() {
        workingMemoryLoopTask?.cancel()
        let interval = configuration?.workingMemoryIntervalSeconds ?? 40
        workingMemoryLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await self?.refreshWorkingMemoryIfNeeded()
            }
        }
    }

    private func refreshWorkingMemoryIfNeeded() async {
        guard isSessionActive,
              turnsSinceLastMemoryUpdate >= 2,
              let config = configuration,
              config.isConfigured else { return }

        let lines = formattedRecentDialogue()
        guard !lines.isEmpty else { return }
        turnsSinceLastMemoryUpdate = 0

        do {
            let updated = try await streamClient.updateWorkingMemory(
                meetingTitle: meetingTitle,
                current: workingMemory,
                recentDialogue: lines,
                configuration: config
            )
            workingMemory = updated
            emitSnapshot()
        } catch {
            // Non-fatal background refresh; retry on next cadence.
        }
    }

    // MARK: - Rolling 120s Window & Helpers

    private func appendFinalTurn(_ turn: TranscriptTurn) {
        recentTurns.append(turn)
        turnsSinceLastMemoryUpdate += 1
        let window = configuration?.recentTranscriptWindowSeconds ?? 120
        let cutoff = Date().addingTimeInterval(-window)
        recentTurns.removeAll { $0.timestamp < cutoff }
        if recentTurns.count > 40 {
            recentTurns = Array(recentTurns.suffix(40))
        }
    }

    private func formattedRecentDialogue() -> [String] {
        var lines = recentTurns.map { "[\($0.speakerDisplay)] \($0.text)" }
        if let partial = latestPartialTurn, !partial.text.isEmpty {
            lines.append("[\(partial.speakerDisplay)] \(partial.text)")
        }
        return Array(lines.suffix(24))
    }

    private func emitSnapshot() {
        guard let handler = onSnapshot else { return }
        let snapshot = currentSnapshot()
        Task { @MainActor in
            handler(snapshot)
        }
    }

    private static func formatSpeaker(_ speaker: String, role: String?, isMe: Bool) -> String {
        if isMe { return "我" }
        if let role, !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(speaker) · \(role)"
        }
        return speaker
    }

    private static func buildSourceBadges(staticBriefNames: [String], hits: [CopilotKnowledgeHit]) -> [String] {
        var badges: [String] = []
        if !staticBriefNames.isEmpty {
            badges.append("会前背景")
        }
        if !hits.isEmpty {
            badges.append("知识库")
        }
        if badges.isEmpty {
            badges.append("参考估算")
        }
        return badges
    }
}
