import Foundation
import os
import Testing
@testable import MinuteFlow

// MARK: - 1. CopilotTurnGate Tests

@Suite("CopilotTurnGate")
struct CopilotTurnGateTests {
    @Test("Filters chitchat and backchannels without triggering")
    func filtersBackchannels() {
        var gate = CopilotTurnGate()
        let noiseUtterances = ["嗯", "嗯好的", "听得到吗", "好的明白", "对对对", "OK", "稍等一下"]
        for utterance in noiseUtterances {
            let decision = gate.observeFinal(speaker: "张总", text: utterance, isMe: false)
            #expect(decision.phase == .ignore)
            #expect(decision.action == .skip)
        }
    }

    @Test("Suppresses user's own microphone track (isMe == true)")
    func suppressesOwnVoice() {
        var gate = CopilotTurnGate()
        let p1 = gate.observePartial(speaker: "我", text: "本地部署大模型有什么方案和报价？", isMe: true)
        let p2 = gate.observePartial(speaker: "我", text: "本地部署大模型有什么方案和报价？", isMe: true)
        let fin = gate.observeFinal(speaker: "我", text: "本地部署大模型有什么方案和报价？", isMe: true)
        #expect(p1.phase == .ignore)
        #expect(p2.phase == .ignore)
        #expect(fin.phase == .ignore)
    }

    @Test("Extracts stable prefix across noisy partial revisions and speculates")
    func stablePrefixSpeculationAndCommit() {
        var gate = CopilotTurnGate()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Frame 1: first sight of speech — must wait for stability across frames.
        let p1 = gate.observePartial(
            speaker: "王总",
            text: "我们想本地部署大模行",
            isMe: false,
            now: t0
        )
        #expect(p1.phase == .ignore)

        // Frame 2: noisy tail revised ("大模行" -> "大模型，有什么方案和报价"), stable prefix still < 12 chars.
        let p2 = gate.observePartial(
            speaker: "王总",
            text: "我们想本地部署大模型，有什么方案和报价",
            isMe: false,
            now: t0.addingTimeInterval(0.3)
        )
        #expect(p2.phase == .ignore)

        // Frame 3: stable prefix now >= 12 chars ("我们想本地部署大模型，有什么方案和报价") -> triggers speculate!
        let p3 = gate.observePartial(
            speaker: "王总",
            text: "我们想本地部署大模型，有什么方案和报价可以参考",
            isMe: false,
            now: t0.addingTimeInterval(0.6)
        )
        #expect(p3.phase == .speculate)
        #expect(p3.intent == .directQuestion)
        #expect(p3.action == .newCard)
        #expect(p3.searchTerms.contains("本地部署"))
        #expect(p3.searchTerms.contains("报价"))

        // Final utterance matches speculated keywords -> commits reusing exact generationID!
        let fin = gate.observeFinal(
            speaker: "王总",
            text: "我们想本地部署大模型，有什么方案和报价可以参考？",
            isMe: false,
            now: t0.addingTimeInterval(1.1)
        )
        #expect(fin.phase == .commit)
        #expect(fin.generationID == p3.generationID)
        #expect(fin.cancelsPreviousGenerationID == nil)
    }

    @Test("Guards unfinished trailing connectors against fragmented commits")
    func unfinishedTrailingConnectorGuard() {
        var gate = CopilotTurnGate()
        #expect(CopilotTurnGate.endsWithUnfinishedConnector("我们这个外包项目有十个人但是"))
        #expect(CopilotTurnGate.endsWithUnfinishedConnector("先做一期迁移，然后"))
        #expect(CopilotTurnGate.endsWithUnfinishedConnector("关于预算，那个"))
        #expect(!CopilotTurnGate.endsWithUnfinishedConnector("本地部署大模型大概多少钱？"))

        // Short requirement fragment ending with connector -> ignored (defers until next sentence).
        let shortFragment = gate.observeFinal(speaker: "李经理", text: "我们外包团队但是", isMe: false)
        #expect(shortFragment.phase == .ignore)
    }

    @Test("Cancels and restarts speculative draft when speaker pivots topic mid-sentence")
    func topicPivotCancelsPreviousGeneration() {
        var gate = CopilotTurnGate()
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)

        _ = gate.observePartial(
            speaker: "王总",
            text: "我们想本地部署大模型，预算大概多少",
            isMe: false,
            now: t0
        )
        let spec = gate.observePartial(
            speaker: "王总",
            text: "我们想本地部署大模型，预算大概多少钱",
            isMe: false,
            now: t0.addingTimeInterval(0.4)
        )
        #expect(spec.phase == .speculate)

        // Speaker pivots sharply at the end of the utterance.
        let pivotFinal = gate.observeFinal(
            speaker: "王总",
            text: "算了先不说大模型，聊聊5-10人外包团队接管几十个老系统的SLA兜底风险吧",
            isMe: false,
            now: t0.addingTimeInterval(1.5)
        )
        #expect(pivotFinal.phase == .cancelAndRestart)
        #expect(pivotFinal.cancelsPreviousGenerationID == spec.generationID)
        #expect(pivotFinal.generationID != spec.generationID)
        #expect(pivotFinal.intent == .objectionRisk)
    }

    @Test("Preserves card continuity within 90s for same topic and creates new card on topic switch")
    func cardContinuityWithinNinetySeconds() {
        var gate = CopilotTurnGate()
        let t0 = Date(timeIntervalSince1970: 1_700_000_200)

        let first = gate.observeFinal(
            speaker: "客户PM",
            text: "我们有个5-10人的外包项目，大概涉及几十个存量系统的日常运维和开发接管",
            isMe: false,
            now: t0
        )
        #expect(first.phase == .commit)
        #expect(first.action == .newCard)

        // 25s later, same outsourcing / multi-system topic -> update active card in place!
        let followUp = gate.observeFinal(
            speaker: "客户PM",
            text: "补充一下，这几十个存量系统里有不少外包交接文档缺失，运维压力很大",
            isMe: false,
            now: t0.addingTimeInterval(25)
        )
        #expect(followUp.phase == .commit)
        #expect(followUp.action == .updateActiveCard)

        // 40s later, completely unrelated topic -> new card!
        let newTopic = gate.observeFinal(
            speaker: "CTO",
            text: "另外问一下本地部署大模型有什么显卡算力方案和报价？",
            isMe: false,
            now: t0.addingTimeInterval(40)
        )
        #expect(newTopic.phase == .commit)
        #expect(newTopic.action == .newCard)

        // > 90s later, even same topic starts a fresh card.
        let expiredWindow = gate.observeFinal(
            speaker: "CTO",
            text: "刚才说的本地部署大模型显卡报价含不含推理网关实施？",
            isMe: false,
            now: t0.addingTimeInterval(145)
        )
        #expect(expiredWindow.phase == .commit)
        #expect(expiredWindow.action == .newCard)
    }
}

// MARK: - 2. CopilotStreamClient & Parser Tests

@Suite("CopilotStreamClient & Parser", .serialized)
struct CopilotStreamClientTests {
    @Test("Parses 3-section marker cards incrementally and filters placeholder bullets")
    func incrementalCardParser() {
        let partialStream = """
        TOPIC: 本地大模型报价
        ANSWER: 按**并发人数**分三档，单机试点约 **5-12 万**。
        FOLLOWUP:
        - 同时在线人数和响应延迟要求？
        """
        let mid = CopilotCardStreamParser.parse(partialStream, fallbackTopic: "默认", isComplete: false)
        #expect(mid.topic == "本地大模型报价")
        #expect(mid.directAnswer.contains("5-12 万"))
        #expect(mid.followUpQuestions == ["同时在线人数和响应延迟要求？"])
        #expect(mid.referenceOptions.isEmpty)
        #expect(!mid.isComplete)

        let completeStream = partialStream + """

        - 是否已有闲置 GPU 服务器？
        OPTIONS:
        - 轻量试点：Mac Studio / 双卡 4090，约 5-12 万
        - 部门级：4-8 卡推理机 + MoE，约 25-60 万
        - 无
        """
        let final = CopilotCardStreamParser.parse(completeStream, fallbackTopic: "默认", isComplete: true)
        #expect(final.isComplete)
        #expect(final.followUpQuestions.count == 2)
        #expect(final.referenceOptions.count == 2) // "无" filtered out
    }

    @Test("Places static rules and L0 brief prefix at the top of System Prompt for Prompt Caching")
    func staticFirstPromptCachingLayout() {
        let brief = "### 会前资料：报价表.md\n双卡 5090 单机参考价 8-12 万"
        let prompt = CopilotStreamClient.buildStaticSystemPrompt(briefPrefix: brief, maxCharacters: 180)
        #expect(prompt.hasPrefix("你是参会者的实时会议副驾驶"))
        #expect(prompt.contains("180 字以内"))
        #expect(prompt.contains("双卡 5090 单机参考价 8-12 万"))
        // Static rules precede L0 brief, and neither contains volatile timestamps.
        let rulesRange = prompt.range(of: "TOPIC:")
        let briefRange = prompt.range(of: "报价表.md")
        #expect(rulesRange != nil && briefRange != nil && rulesRange!.lowerBound < briefRange!.lowerBound)
    }

    @Test("Encodes MiMo thinking disabled + api-key header vs OpenAI Bearer auth and streams SSE")
    func requestEncodingAuthAndSSEStreaming() async throws {
        // Case A: MiMo endpoint -> `api-key` header + `thinking: { "type": "disabled" }`
        let mimoEndpoint = try #require(URL(string: "https://token-plan-cn.xiaomimimo.com/v1/chat/completions"))
        let ssePayload = makeSSEResponse(chunks: [
            "TOPIC: 本地大模型方案\n",
            "ANSWER: 先确认**并发人数**与数据密级，再定单机或集群档位。\n",
            "FOLLOWUP:\n- 峰值并发多少人？\n",
            "OPTIONS:\n- 单机试点：5-12 万\n"
        ])

        let mimoKey = "mimo-secret-\(UUID().uuidString)"
        let capturedMiMo = CapturedRequestBox()
        MockCopilotURLProtocol.register(apiKey: mimoKey) { request, body in
            capturedMiMo.record(request: request, body: body)
            return (200, "text/event-stream", ssePayload)
        }
        defer { MockCopilotURLProtocol.unregister(apiKey: mimoKey) }

        let client = CopilotStreamClient(session: MockCopilotURLProtocol.makeSession())
        let mimoConfig = CopilotConfiguration(
            endpoint: mimoEndpoint,
            apiKey: mimoKey,
            model: "mimo-v2.6-flash",
            enableMiMoDisableThinking: true
        )

        let card = try await client.streamSuggestionCard(
            systemPrompt: "sys",
            userContent: "user",
            fallbackTopic: "兜底",
            configuration: mimoConfig
        ) { _ in }

        #expect(card.isComplete)
        #expect(card.topic == "本地大模型方案")
        #expect(card.followUpQuestions == ["峰值并发多少人？"])
        #expect(card.referenceOptions == ["单机试点：5-12 万"])

        let reqA = try #require(capturedMiMo.request)
        #expect(reqA.value(forHTTPHeaderField: "api-key") == mimoKey)
        #expect(reqA.value(forHTTPHeaderField: "Authorization") == nil)
        let bodyA = try #require(capturedMiMo.body)
        let jsonA = try #require(try JSONSerialization.jsonObject(with: bodyA) as? [String: Any])
        #expect(jsonA["stream"] as? Bool == true)
        let thinking = jsonA["thinking"] as? [String: String]
        #expect(thinking?["type"] == "disabled")

        // Case B: Generic OpenAI-compatible endpoint -> `Authorization: Bearer` + no `thinking` field
        let openAIEndpoint = try #require(URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions"))
        let openAIKey = "sk-dashscope-\(UUID().uuidString)"
        let capturedOpenAI = CapturedRequestBox()
        MockCopilotURLProtocol.register(apiKey: openAIKey) { request, body in
            capturedOpenAI.record(request: request, body: body)
            return (200, "text/event-stream", ssePayload)
        }
        defer { MockCopilotURLProtocol.unregister(apiKey: openAIKey) }

        let openAIConfig = CopilotConfiguration(
            endpoint: openAIEndpoint,
            apiKey: openAIKey,
            model: "qwen-flash",
            enableMiMoDisableThinking: true
        )
        _ = try await client.streamSuggestionCard(
            systemPrompt: "sys",
            userContent: "user",
            fallbackTopic: "兜底",
            configuration: openAIConfig
        ) { _ in }

        let reqB = try #require(capturedOpenAI.request)
        #expect(reqB.value(forHTTPHeaderField: "Authorization") == "Bearer \(openAIKey)")
        #expect(reqB.value(forHTTPHeaderField: "api-key") == nil)
        let bodyB = try #require(capturedOpenAI.body)
        let jsonB = try #require(try JSONSerialization.jsonObject(with: bodyB) as? [String: Any])
        #expect(jsonB["thinking"] == nil)
    }
}

// MARK: - 3. CopilotKnowledgeRetriever Tests (L0 Brief + L1 SQLite3 FTS5)

@Suite("CopilotKnowledgeRetriever")
struct CopilotKnowledgeRetrieverTests {
    @Test("Loads L0 Markdown brief files with mtime caching and updates on modification")
    func staticBriefLoadingAndCache() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "MinuteFlowCopilotBriefTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let briefURL = dir.appending(path: "本地大模型报价表.md")
        try "轻量单机试点：Mac Studio / 双卡 4090，约 5-12 万。".write(to: briefURL, atomically: true, encoding: .utf8)

        let retriever = CopilotKnowledgeRetriever()
        let first = await retriever.loadStaticBrief(paths: [briefURL.path])
        #expect(first.loadedNames == ["本地大模型报价表.md"])
        #expect(first.promptPrefix.contains("5-12 万"))

        // Second call hits mtime cache cleanly.
        let cached = await retriever.loadStaticBrief(paths: [briefURL.path])
        #expect(cached.promptPrefix == first.promptPrefix)

        // Update file with a new mtime -> cache invalidates and reloads updated content.
        try "更新后报价：双卡 5090 单机试点 8-15 万。".write(to: briefURL, atomically: true, encoding: .utf8)
        let futureDate = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: briefURL.path)

        let reloaded = await retriever.loadStaticBrief(paths: [briefURL.path])
        #expect(reloaded.promptPrefix.contains("8-15 万"))
    }

    @Test("Ranks synthetic Chinese + English pricing and outsourcing docs via SQLite FTS5 in <10 ms")
    func sqliteFTS5SubTenMillisecondSearch() async throws {
        let retriever = CopilotKnowledgeRetriever()
        try await retriever.openInMemoryDatabase()

        try await retriever.upsertDocument(
            id: "doc-llm-pricing",
            title: "私有化本地大模型部署方案与报价",
            sourcePath: "/synthetic/llm-pricing.md",
            sourceKind: "知识库",
            content: "轻量试点（10-30人）：Mac Studio 或双卡 RTX 4090/5090 + 32B 量化模型，硬件 5-12 万；部门级（50-200人）：4-8 卡推理机 + Qwen MoE，约 25-60 万。"
        )
        try await retriever.upsertDocument(
            id: "doc-outsourcing-playbook",
            title: "5-10人外包接管几十个存量系统交付清单",
            sourcePath: "/synthetic/outsourcing.md",
            sourceKind: "知识库",
            content: "针对 5-10 人外包团队接管几十个系统：核心风险在源码与文档交接窗口、老系统历史 Bug SLA 边界、以及按优先级分批接管与运维自动化收口。"
        )
        try await retriever.upsertDocument(
            id: "doc-irrelevant",
            title: "办公室行政报销流程",
            sourcePath: "/synthetic/admin.md",
            sourceKind: "知识库",
            content: "差旅餐饮发票需在每月25日前提交财务审批。"
        )

        let clock = ContinuousClock()
        let t1 = clock.now
        let llmHits = await retriever.search(query: "本地部署大模型 报价", terms: ["本地部署", "大模型", "报价"], limit: 3)
        let d1 = t1.duration(to: clock.now)

        #expect(!llmHits.isEmpty)
        #expect(llmHits[0].docID == "doc-llm-pricing")
        #expect(d1 < .milliseconds(10))

        let t2 = clock.now
        let outsourcingHits = await retriever.search(query: "5-10人 外包 几十个系统", terms: ["外包", "系统"], limit: 3)
        let d2 = t2.duration(to: clock.now)

        #expect(!outsourcingHits.isEmpty)
        #expect(outsourcingHits[0].docID == "doc-outsourcing-playbook")
        #expect(d2 < .milliseconds(10))
    }
}

// MARK: - 4. CopilotEngine Orchestration Tests

@Suite("CopilotEngine", .serialized)
struct CopilotEngineTests {
    @Test("Mic-active auto-freeze locks current card, queues new card, and promotes on applyPendingUpdateNow")
    func micAutoFreezeAndPendingQueue() async throws {
        let key = "test-freeze-\(UUID().uuidString)"
        let counter = RequestCounter()
        MockCopilotURLProtocol.register(apiKey: key) { _, _ in
            let n = counter.next()
            let sse = makeSSEResponse(chunks: [
                "TOPIC: 话题\(n)\nANSWER: 回答要点第 **\(n)** 条。\nFOLLOWUP:\n- 追问\(n)？\n"
            ])
            return (200, "text/event-stream", sse)
        }
        defer { MockCopilotURLProtocol.unregister(apiKey: key) }

        let client = CopilotStreamClient(session: MockCopilotURLProtocol.makeSession())
        let engine = CopilotEngine(streamClient: client)
        let config = CopilotConfiguration(
            endpoint: try #require(URL(string: "https://api.example.com/v1/chat/completions")),
            apiKey: key,
            model: "fast-flash",
            autoFreezeOnMic: true,
            stealthMode: true
        )
        await engine.configure(config)
        await engine.startSession(meetingTitle: "售前需求沟通")

        // 1. First question generates Card #1.
        await engine.ingest(.final(
            speaker: "王总",
            role: "客户CTO",
            text: "我们想本地部署大模型，大概需要什么硬件方案和报价？",
            isMe: false
        ))
        try await waitUntil(timeoutMs: 1_500) {
            await engine.currentSnapshot().activeCard?.topic == "话题1"
        }
        let card1 = try #require(await engine.currentSnapshot().activeCard)
        #expect(card1.speakerDisplay == "王总 · 客户CTO")

        // 2. User starts replying (.micActive(true)) -> locks Card #1!
        await engine.ingest(.micActive(true))
        let frozenSnap = await engine.currentSnapshot()
        #expect(frozenSnap.isMicFrozen)
        #expect(frozenSnap.activeCard?.isLocked == true)
        #expect(frozenSnap.status == .lockedByMic)

        // 3. Another remote speaker asks a new question while user is still speaking -> queued, does NOT overwrite Card #1!
        await engine.ingest(.final(
            speaker: "李经理",
            role: "采购",
            text: "外包5-10人接管几十个老系统的总价怎么算？会不会超预算？",
            isMe: false
        ))
        try await waitUntil(timeoutMs: 1_500) {
            await engine.currentSnapshot().pendingUpdateCount == 1
        }
        let stillFrozen = await engine.currentSnapshot()
        #expect(stillFrozen.activeCard?.topic == "话题1")
        #expect(stillFrozen.pendingUpdateCount == 1)

        // 4. Applying pending update promotes Card #2 and archives Card #1 to recentCards.
        await engine.applyPendingUpdateNow()
        let updated = await engine.currentSnapshot()
        #expect(updated.activeCard?.topic == "话题2")
        #expect(updated.pendingUpdateCount == 0)
        #expect(updated.recentCards.first?.topic == "话题1")

        await engine.stopSession()
    }

    @Test("Manual lock toggle and forceSuggestNow escape hatch work cleanly")
    func manualLockAndForceSuggestNow() async throws {
        let key = "test-force-\(UUID().uuidString)"
        MockCopilotURLProtocol.register(apiKey: key) { _, _ in
            let sse = makeSSEResponse(chunks: [
                "TOPIC: 强触发建议\nANSWER: 立即给出的**核心口径**。\nFOLLOWUP:\n- 确认交付边界？\n"
            ])
            return (200, "text/event-stream", sse)
        }
        defer { MockCopilotURLProtocol.unregister(apiKey: key) }

        let client = CopilotStreamClient(session: MockCopilotURLProtocol.makeSession())
        let engine = CopilotEngine(streamClient: client)
        let config = CopilotConfiguration(
            endpoint: try #require(URL(string: "https://api.example.com/v1/chat/completions")),
            apiKey: key,
            model: "fast-flash"
        )
        await engine.configure(config)
        await engine.startSession(meetingTitle: "评审会")

        // Ingest a short neutral statement that would normally be skipped by gatekeeper.
        await engine.ingest(.final(speaker: "陈工", role: nil, text: "下周二先看第一批接口", isMe: false))
        try await Task.sleep(for: .milliseconds(80))
        #expect(await engine.currentSnapshot().activeCard == nil)

        // Manual lock toggle sets lockedManually status.
        await engine.toggleManualLock()
        #expect(await engine.currentSnapshot().isManuallyLocked == true)
        #expect(await engine.currentSnapshot().status == .lockedManually)

        // Manual escape hatch (⌘⇧Space) bypasses gatekeeper & releases lock to produce card immediately.
        await engine.forceSuggestNow()
        try await waitUntil(timeoutMs: 1_500) {
            await engine.currentSnapshot().activeCard?.topic == "强触发建议"
        }
        let snap = await engine.currentSnapshot()
        #expect(!snap.isManuallyLocked)
        #expect(snap.activeCard?.directAnswer.contains("核心口径") == true)

        await engine.stopSession()
    }

    @Test("Caps archived recentCards to at most 5 entries")
    func recentCardsCappedAtFive() async throws {
        let key = "test-cap-\(UUID().uuidString)"
        let counter = RequestCounter()
        MockCopilotURLProtocol.register(apiKey: key) { _, _ in
            let n = counter.next()
            let sse = makeSSEResponse(chunks: [
                "TOPIC: 独立主题\(n)\nANSWER: 建议内容\(n)\n"
            ])
            return (200, "text/event-stream", sse)
        }
        defer { MockCopilotURLProtocol.unregister(apiKey: key) }

        let client = CopilotStreamClient(session: MockCopilotURLProtocol.makeSession())
        let engine = CopilotEngine(streamClient: client)
        let config = CopilotConfiguration(
            endpoint: try #require(URL(string: "https://api.example.com/v1/chat/completions")),
            apiKey: key,
            model: "fast-flash"
        )
        await engine.configure(config)
        await engine.startSession(meetingTitle: "长会议压力测试")

        let distinctPrompts = [
            "数据库读写分离和分库分表方案怎么选？",
            "本地部署大模型显卡集群报价大概多少？",
            "跨境支付结算合规和牌照要求有哪些？",
            "工业物联网 MQTT 网关高可用怎么设计？",
            "移动端离线加密存储和生物识别安全策略？",
            "企业微信单点登录 OAuth2 对接周期多久？",
            "AI 客服知识库召回率偏低怎么优化评测？"
        ]

        for (index, prompt) in distinctPrompts.enumerated() {
            await engine.ingest(.final(speaker: "参会人\(index)", role: nil, text: prompt, isMe: false))
            let expectedTopic = "独立主题\(index + 1)"
            try await waitUntil(timeoutMs: 1_500) {
                let snap = await engine.currentSnapshot()
                return snap.activeCard?.topic == expectedTopic && snap.activeCard?.isStreaming == false
            }
        }

        let finalSnap = await engine.currentSnapshot()
        #expect(finalSnap.activeCard?.topic == "独立主题7")
        #expect(finalSnap.recentCards.count == 5)
        #expect(finalSnap.recentCards.first?.topic == "独立主题6")
        #expect(finalSnap.recentCards.last?.topic == "独立主题2")

        await engine.stopSession()
    }
}

// MARK: - Synthetic SSE & URLProtocol Test Harness (Zero Network I/O)

private final class CapturedRequestBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(URLRequest?, Data?)>(initialState: (nil, nil))
    func record(request: URLRequest, body: Data?) {
        lock.withLock { $0 = (request, body) }
    }
    var request: URLRequest? { lock.withLock { $0.0 } }
    var body: Data? { lock.withLock { $0.1 } }
}

private final class RequestCounter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    func next() -> Int {
        lock.withLock { value in
            value += 1
            return value
        }
    }
}

private final class MockCopilotURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, String, Data)
    private static let handlersLock = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(apiKey: String, handler: @escaping Handler) {
        handlersLock.withLock { $0[apiKey] = handler }
    }

    static func unregister(apiKey: String) {
        _ = handlersLock.withLock { $0.removeValue(forKey: apiKey) }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCopilotURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let bodyData = request.httpBody ?? Self.readStream(request.httpBodyStream)
        let key = Self.extractAPIKey(from: request)
        let handler = Self.handlersLock.withLock { dict in
            key.flatMap { dict[$0] }
        }
        let (status, contentType, payload) = handler?(request, bodyData) ?? (500, "text/plain", Data())

        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://mock.local")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func extractAPIKey(from request: URLRequest) -> String? {
        if let direct = request.value(forHTTPHeaderField: "api-key"), !direct.isEmpty {
            return direct
        }
        if let auth = request.value(forHTTPHeaderField: "Authorization"),
           auth.hasPrefix("Bearer ") {
            return String(auth.dropFirst(7))
        }
        return nil
    }

    private static func readStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 { data.append(buffer, count: read) } else { break }
        }
        return data
    }
}

private func makeSSEResponse(chunks: [String]) -> Data {
    var lines: [String] = []
    for text in chunks {
        let payload: [String: Any] = [
            "choices": [[
                "delta": ["content": text]
            ]]
        ]
        if let json = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: json, encoding: .utf8) {
            lines.append("data: \(str)\n\n")
        }
    }
    lines.append("data: [DONE]\n\n")
    return Data(lines.joined().utf8)
}

private func waitUntil(
    timeoutMs: Int,
    pollMs: Int = 20,
    condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(pollMs))
    }
}
