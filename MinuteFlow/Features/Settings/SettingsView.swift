import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Select the SwiftUI property wrapper explicitly for CLT SDK compatibility.
private typealias SettingsState<Value> = SwiftUI.State<Value>

struct SettingsView: View {
    let coordinator: RecordingCoordinator
    @ObservedObject private var models: ModelSettingsStore
    @ObservedObject private var aiDiagnostics = DependencyContainer.shared.aiDiagnostics
    @ObservedObject private var recordingDiagnostics = DependencyContainer.shared.recordingDiagnostics
    @SettingsState private var voiceprintActionMessage: String?

    init(coordinator: RecordingCoordinator) {
        self.coordinator = coordinator
        self.models = coordinator.modelSettings
    }

    var body: some View {
        SettingsTabsHost(
            coordinator: coordinator,
            library: coordinator.library,
            recorder: coordinator.recorder,
            transcript: coordinator.transcript,
            models: models,
            aiDiagnostics: aiDiagnostics,
            recordingDiagnostics: recordingDiagnostics,
            voiceprintActionMessage: $voiceprintActionMessage
        )
        .frame(width: 720, height: 640)
    }
}

private struct SettingsTabsHost: View {
    let coordinator: RecordingCoordinator
    @Bindable var library: SessionLibraryStore
    @Bindable var recorder: RecorderStore
    let transcript: TranscriptStore
    @ObservedObject var models: ModelSettingsStore
    @ObservedObject var aiDiagnostics: AIConnectionDiagnostics
    @ObservedObject var recordingDiagnostics: RecordingDiagnosticsService
    @Binding var voiceprintActionMessage: String?

    var body: some View {
        TabView {
            UnifiedAPISettingsTab(
                coordinator: coordinator,
                transcript: transcript,
                models: models,
                aiDiagnostics: aiDiagnostics,
                voiceprintActionMessage: $voiceprintActionMessage
            )
            .tabItem { Label("模型与 API", systemImage: "cpu") }

            RecordingAndPrivacyTab(
                recorder: recorder,
                models: models
            )
            .tabItem { Label("录音与隐私", systemImage: "waveform") }

            VStack(spacing: 0) {
                MiniPushSettingsView(service: DependencyContainer.shared.miniPush)
                Button("预览补同步已有会议文字…") { library.previewHistoricalTextSync() }
                    .disabled(recorder.isActive)
                    .padding(10)
            }
            .tabItem { Label("同步到 Mini", systemImage: "arrow.up.doc") }

            DiagnosticsTab(
                recorder: recorder,
                recordingDiagnostics: recordingDiagnostics
            )
            .tabItem { Label("检测", systemImage: "stethoscope") }
        }
        .sheet(isPresented: $library.historicalSyncPreviewPresented) {
            HistoricalSyncPreviewSheet(library: library)
        }
    }
}

// MARK: - Tab 1: Single Merged "模型与 API" Entry (3 Clear Grouped Sections + Test)

private struct UnifiedAPISettingsTab: View {
    let coordinator: RecordingCoordinator
    let transcript: TranscriptStore
    @ObservedObject var models: ModelSettingsStore
    @ObservedObject var aiDiagnostics: AIConnectionDiagnostics
    @Binding var voiceprintActionMessage: String?

    var body: some View {
        Form {
            // MARK: Section 1 · 大模型与实时回复建议（副驾驶 + 纪要共用）
            Section("1 · 大模型与实时回复建议（副驾驶 + 纪要共用）") {
                TextField("连接名称", text: $models.connectionName, prompt: Text("例如 MiMo Token Plan / OpenAI 兼容"))
                TextField("Base URL", text: $models.baseURL, prompt: Text("https://token-plan-cn.xiaomimimo.com/v1"))
                    .onChange(of: models.baseURL) { _, _ in syncCopilotSettings() }
                HStack {
                    SecureField(
                        "主 API Key / Token",
                        text: $models.apiKey,
                        prompt: Text(models.activeAPIKey.isEmpty ? "填写 Token" : "已加密保存（留空保持不变）")
                    )
                    Button("保存") {
                        models.retrySavingCredential()
                        syncCopilotSettings()
                    }
                    .disabled(models.credentialPersistenceState != .unsaved || models.apiKey.isEmpty)
                    if !models.activeAPIKey.isEmpty {
                        Button("删除", role: .destructive) {
                            models.clearSavedCredential()
                            syncCopilotSettings()
                        }
                    }
                }
                CredentialPersistenceRow(state: models.credentialPersistenceState)
                if case .fallbackAvailable = models.credentialPersistenceState {
                    Button("改用本机加密文件保存") {
                        models.saveCredentialUsingProtectedFile()
                        syncCopilotSettings()
                    }
                }

                Toggle("启用会后纪要与自动命名", isOn: $models.summaryEnabled)
                TextField("主文本模型（纪要 + 副驾驶默认共用）", text: $models.summaryModel, prompt: Text("例如 mimo-v2.6-flash / qwen-plus / deepseek-chat"))
                    .onChange(of: models.summaryModel) { _, _ in syncCopilotSettings() }
                if models.summaryEnabled {
                    Toggle("结束后自动生成结构化纪要", isOn: $models.automaticSummary)
                    Toggle("根据内容自动命名会议", isOn: $models.automaticMeetingTitle)
                    DisclosureGroup("自定义纪要提示词") {
                        TextEditor(text: $models.summaryPrompt)
                            .font(.caption)
                            .frame(height: 84)
                    }
                }

                Divider()

                Toggle("启用实时回复建议（会议副驾驶）", isOn: $models.copilotEnabled)
                    .onChange(of: models.copilotEnabled) { _, _ in syncCopilotSettings() }

                if models.copilotEnabled {
                    Toggle("单独配置副驾驶模型（默认关闭，直接复用上方主模型）", isOn: $models.copilotUseDedicatedModel)
                        .onChange(of: models.copilotUseDedicatedModel) { _, _ in syncCopilotSettings() }

                    if models.copilotUseDedicatedModel {
                        TextField("副驾驶 Base URL", text: $models.copilotBaseURL, prompt: Text("https://api.example.com/v1"))
                            .onChange(of: models.copilotBaseURL) { _, _ in syncCopilotSettings() }
                        TextField("副驾驶模型（推荐超低延迟 Flash 模型）", text: $models.copilotModel, prompt: Text("例如 gemini-2.5-flash / qwen-turbo"))
                            .onChange(of: models.copilotModel) { _, _ in syncCopilotSettings() }
                        V2SecretFieldRow(
                            title: "副驾驶专用 API Key",
                            text: $models.copilotApiKey,
                            slot: .copilotAPIKey,
                            models: models,
                            onChanged: syncCopilotSettings
                        )
                    }

                    Toggle("我开口说话时自动锁卡（防页面跳动）", isOn: $models.copilotAutoFreezeOnMic)
                        .onChange(of: models.copilotAutoFreezeOnMic) { _, _ in syncCopilotSettings() }
                    Toggle("共享屏幕/录屏时自动隐身（NSWindow 隐身）", isOn: $models.copilotStealthMode)
                        .onChange(of: models.copilotStealthMode) { _, _ in syncCopilotSettings() }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("会前背景 / 报价知识库文件（Markdown / TXT）")
                                .font(.subheadline)
                            Spacer()
                            Button("添加文件…") { pickCopilotBriefFiles() }
                                .controlSize(.small)
                        }
                        if models.copilotBriefPaths.isEmpty {
                            Text("可挂载项目背景、产品报价表或个人笔记，供副驾驶实时引用（0 额外依赖，本机 FTS5 秒搜）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(models.copilotBriefPaths, id: \.self) { path in
                                HStack(spacing: 6) {
                                    Image(systemName: "doc.text")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(URL(fileURLWithPath: path).lastPathComponent)
                                        .font(.caption)
                                        .help(path)
                                    Spacer()
                                    Button(role: .destructive) {
                                        models.copilotBriefPaths.removeAll { $0 == path }
                                        syncCopilotSettings()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }

            // MARK: Section 2 · 实时语音转写（ASR）
            Section("2 · 实时语音转写（ASR）") {
                Toggle("录音时自动转写", isOn: $models.asrEnabled)

                if models.asrEnabled {
                    Picker("传输模式", selection: $models.asrTransportMode) {
                        ForEach(ASRTransportMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Picker("云端 ASR 服务商", selection: $models.asrProvider) {
                        ForEach(ASRProviderOption.allCases) { provider in
                            Text(provider.title).tag(provider)
                        }
                    }

                    if models.asrTransportMode == .webSocket && models.asrProvider != .legacyOpenAIHTTP {
                        TextField(
                            "WebSocket URL",
                            text: $models.asrWebSocketURL,
                            prompt: Text(models.asrProvider.defaultWebSocketURL.isEmpty ? "wss://..." : models.asrProvider.defaultWebSocketURL)
                        )
                        TextField("ASR 模型 / 资源 ID", text: $models.asrModel, prompt: Text("例如 tingwu-realtime / qwen3-asr-flash-realtime"))
                        TextField("AppKey / AppID（按服务商选填）", text: $models.asrAppKey, prompt: Text("通义听悟 / 豆包 / 腾讯云必填"))
                        V2SecretFieldRow(
                            title: "ASR API Key / Token / SecretId",
                            text: $models.asrApiKey,
                            slot: .asrWebSocketAPIKey,
                            models: models
                        )
                        V2SecretFieldRow(
                            title: "ASR Access Secret（签名类服务商选填）",
                            text: $models.asrAccessSecret,
                            slot: .asrAccessSecret,
                            models: models
                        )
                        HStack {
                            Text("停顿断句阈值")
                            Spacer()
                            Stepper(
                                "\(models.asrMaxSentenceSilenceMs) ms",
                                value: $models.asrMaxSentenceSilenceMs,
                                in: 300...1_200,
                                step: 50
                            )
                            .labelsHidden()
                            Text("\(models.asrMaxSentenceSilenceMs) ms")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Toggle("麦克风静音门控（无人讲话不发包，省 ~65% 费用）", isOn: $models.asrMicGateEnabled)
                    } else {
                        TextField("HTTP ASR 模型", text: $models.asrModel, prompt: Text("mimo-v2.5-asr"))
                        HStack {
                            Text("连续讲话切分上限")
                            Spacer()
                            Stepper(
                                "\(models.maximumChunkDuration, specifier: "%.0f") 秒",
                                value: $models.maximumChunkDuration,
                                in: 10...30,
                                step: 1
                            )
                            .labelsHidden()
                            Text("\(models.maximumChunkDuration, specifier: "%.0f") 秒")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text("兼容 HTTP 模式自动复用第 1 节的主 Base URL 与 Token（\(models.detectedASRTransport.title)）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Picker("识别语言", selection: $models.transcriptionLanguage) {
                        Text("自动识别（中英混合）").tag("auto")
                        Text("中文").tag("zh")
                        Text("英文").tag("en")
                    }
                }
            }

            // MARK: Section 3 · 云端声纹识别（跨会议自动认人）
            Section("3 · 云端声纹识别（跨会议自动认人）") {
                Toggle("启用云端跨会议声纹识别", isOn: $models.voiceprintEnabled)

                if models.voiceprintEnabled {
                    Picker("声纹服务商", selection: $models.voiceprintProvider) {
                        ForEach(VoiceprintProviderOption.allCases) { provider in
                            Text(provider.title).tag(provider)
                        }
                    }

                    if models.voiceprintProvider != .disabled && models.voiceprintProvider != .speechmaticsNative {
                        TextField(
                            "声纹 Endpoint",
                            text: $models.voiceprintEndpoint,
                            prompt: Text(models.voiceprintProvider.defaultEndpoint.isEmpty ? "https://..." : models.voiceprintProvider.defaultEndpoint)
                        )
                        TextField("声纹分组 GroupId", text: $models.voiceprintGroupId, prompt: Text("minuteflow-colleagues"))
                        TextField("地域 Region", text: $models.voiceprintRegion, prompt: Text("ap-beijing"))
                        V2SecretFieldRow(
                            title: "声纹 SecretId / AccessKeyId",
                            text: $models.voiceprintSecretId,
                            slot: .voiceprintSecretId,
                            models: models
                        )
                        V2SecretFieldRow(
                            title: "声纹 SecretKey / AccessKeySecret",
                            text: $models.voiceprintSecretKey,
                            slot: .voiceprintSecretKey,
                            models: models
                        )
                    }

                    if models.voiceprintProvider != .disabled {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("自动认人置信度阈值")
                                Spacer()
                                Text("\(models.voiceprintThreshold) 分")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(models.voiceprintThreshold) },
                                    set: { models.voiceprintThreshold = Int($0.rounded()) }
                                ),
                                in: 50...95,
                                step: 1
                            )
                        }
                        Text("采用“每簇一次”懒匹配策略：仅在每位新说话人首次累计约 3 秒清晰人声时调用云端 1 次，0 本机模型、几乎零费用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // Embedded Enrolled Colleagues List
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("已录入同事声纹（\(transcript.enrolledVoiceprints.count) 人）")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button("刷新") {
                            Task { await transcript.loadEnrolledVoiceprints() }
                        }
                        .controlSize(.small)
                    }
                    if let voiceprintActionMessage {
                        Text(voiceprintActionMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if transcript.enrolledVoiceprints.isEmpty {
                        Text("暂无已录入同事。录音中或结束后点击任意逐字稿的说话人标签即可一键“记住声纹”。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(transcript.enrolledVoiceprints) { vp in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(vp.role.isEmpty ? vp.displayName : "\(vp.displayName) · \(vp.role)")
                                        .font(.subheadline)
                                    Text(vp.provider.displayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("删除", role: .destructive) {
                                    Task {
                                        do {
                                            try await transcript.deleteEnrolledVoiceprint(vp)
                                            voiceprintActionMessage = "已删除声纹：\(vp.displayName)"
                                        } catch {
                                            voiceprintActionMessage = "删除失败：\(error.localizedDescription)"
                                        }
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }

            // MARK: Connection Diagnostics
            Section("连接测试与凭据保存") {
                DiagnosticRow(title: "主连接配置", state: aiDiagnostics.configurationState)
                DiagnosticRow(title: "语音识别", state: aiDiagnostics.asrState)
                DiagnosticRow(title: "文本模型", state: aiDiagnostics.summaryState)

                HStack {
                    Button {
                        models.saveAllPendingV2Credentials()
                        syncCopilotSettings()
                        Task {
                            await aiDiagnostics.testAll(settings: models)
                        }
                    } label: {
                        if aiDiagnostics.isRunning {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("保存并测试当前配置", systemImage: "bolt.horizontal.circle")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(aiDiagnostics.isRunning)

                    Spacer()
                    if let date = aiDiagnostics.lastTestDate {
                        Text("最近测试：\(date.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            Task { await transcript.loadEnrolledVoiceprints() }
        }
    }

    private func syncCopilotSettings() {
        Task { await coordinator.copilot.applySettings(models) }
    }

    private func pickCopilotBriefFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加到副驾驶知识库"
        var types: [UTType] = [.plainText]
        if let md = UTType(filenameExtension: "md") {
            types.append(md)
        }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = url.path
            if !models.copilotBriefPaths.contains(path) {
                models.copilotBriefPaths.append(path)
            }
        }
        syncCopilotSettings()
    }
}

private struct V2SecretFieldRow: View {
    let title: String
    @Binding var text: String
    let slot: V2CredentialSlot
    @ObservedObject var models: ModelSettingsStore
    var onChanged: (() -> Void)? = nil

    var body: some View {
        let hasSaved = !models.activeSecret(for: slot).isEmpty
        let state = models.v2CredentialStates[slot] ?? .missing
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SecureField(
                    title,
                    text: $text,
                    prompt: Text(hasSaved ? "已加密保存（留空保持不变）" : "填写凭据")
                )
                Button("保存") {
                    models.saveV2Credential(slot)
                    onChanged?()
                }
                .disabled(text.isEmpty)
                if hasSaved {
                    Button("清除", role: .destructive) {
                        models.clearV2Credential(slot)
                        onChanged?()
                    }
                }
            }
            if state != .missing {
                CredentialPersistenceRow(state: state)
            }
        }
    }
}

// MARK: - Tab 2: Recording & Privacy

private struct RecordingAndPrivacyTab: View {
    @Bindable var recorder: RecorderStore
    @ObservedObject var models: ModelSettingsStore

    var body: some View {
        Form {
            Section("默认录音") {
                Picker("声音来源", selection: $recorder.sourceSelection) {
                    ForEach(AudioSourceSelection.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                LabeledContent("录音归档格式", value: "精简双声道 AAC · 24 kHz 48 kbps（~22 MB/小时）")
                LabeledContent("默认麦克风", value: recorder.microphoneName)
            }

            Section("防忘关保护") {
                Picker("连续无有效声音时自动暂停", selection: $recorder.silencePauseMinutes) {
                    Text("30 分钟（推荐）").tag(30)
                    Text("60 分钟").tag(60)
                    Text("关闭").tag(0)
                }
            }

            Section("音频保留") {
                Toggle("保存会议音频文件", isOn: $recorder.saveMeetingAudio)
                    .disabled(recorder.isActive)
                Text("关闭后不写录音文件（零磁盘占用），仅实时流式发送至云端 ASR 并将文字保存至本机 SQLite 与 Markdown。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("数据流向与隐私") {
                LabeledContent("会议音频", value: recorder.saveMeetingAudio ? "仅保存在本机（不上传归档）" : "不落盘")
                LabeledContent("实时语音流", value: models.asrEnabled ? "加密传输至 \(models.serviceDisplayName)" : "关闭")
                LabeledContent("实时副驾驶", value: models.copilotEnabled ? "仅发送近期对话文本至 \(models.effectiveCopilotModel.isEmpty ? "未配置" : models.effectiveCopilotModel)" : "关闭")
                LabeledContent("凭据保护", value: "本机 AES-GCM 加密文件（0600），不进会议目录或同步队列")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Tab 4: Diagnostics & Permissions

private struct DiagnosticsTab: View {
    let recorder: RecorderStore
    @ObservedObject var recordingDiagnostics: RecordingDiagnosticsService

    var body: some View {
        Form {
            Section("权限状态") {
                LabeledContent("版本与标识") {
                    Text("\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0-dev") · com.minuteflow.app")
                        .font(.caption.monospaced())
                }
                PermissionRow(
                    title: "麦克风",
                    detail: "用于记录你的发言并自动触发副驾驶锁卡",
                    state: recorder.microphonePermission,
                    request: { Task { await recorder.requestPermission(.microphone) } },
                    openSettings: { recorder.openPermissionSettings(.microphone) }
                )
                PermissionRow(
                    title: "系统音频捕获",
                    detail: "优先使用 Core Audio Process Tap（低功耗），兼容 ScreenCaptureKit",
                    state: recorder.systemAudioPermission,
                    request: { Task { await recorder.requestPermission(.systemAudio) } },
                    openSettings: { recorder.openPermissionSettings(.systemAudio) }
                )
                HStack {
                    Button("主动验证权限") { Task { await recorder.verifyPermissionStates() } }
                    Button("完全退出 MinuteFlow") { NSApplication.shared.terminate(nil) }
                }
            }

            Section("五秒录音自检") {
                DiagnosticRow(title: "系统声音", state: recordingDiagnostics.systemState)
                DiagnosticRow(title: "麦克风", state: recordingDiagnostics.microphoneState)

                HStack {
                    Button {
                        Task {
                            await recordingDiagnostics.run()
                            await recorder.verifyPermissionStates()
                        }
                    } label: {
                        if recordingDiagnostics.isRunning {
                            Label("测试中 · \(recordingDiagnostics.countdown)", systemImage: "record.circle")
                        } else {
                            Label("开始五秒自检", systemImage: "waveform.badge.magnifyingglass")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(recordingDiagnostics.isRunning || recorder.isActive)

                    if recordingDiagnostics.lastSystemURL != nil {
                        Button("播放系统声") { recordingDiagnostics.playSystemSample() }
                    }
                    if recordingDiagnostics.lastMicrophoneURL != nil {
                        Button("播放麦克风") { recordingDiagnostics.playMicrophoneSample() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Historical Sync Sheet & Reusable Rows

private struct HistoricalSyncPreviewSheet: View {
    @Bindable var library: SessionLibraryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("补同步会议文字预览").font(.title2)
            Text("以下 \(library.historicalSyncPreview.count) 场有已保存逐字稿。只传文字和必要元数据，不发送音频或凭据。")
                .font(.caption)
                .foregroundStyle(.secondary)
            List(library.historicalSyncPreview) { session in
                VStack(alignment: .leading) {
                    Text(session.title)
                    Text(session.startTime.formatted()).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("取消", role: .cancel) { library.historicalSyncPreviewPresented = false }
                Spacer()
                Button("确认补同步以上会议") { library.confirmHistoricalTextSync() }
                    .disabled(library.historicalSyncPreview.isEmpty || !DependencyContainer.shared.miniPush.configuration.enabled)
            }
        }
        .padding(20)
        .frame(width: 600, height: 420)
    }
}

private struct CredentialPersistenceRow: View {
    let state: CredentialPersistenceState

    var body: some View {
        Label(state.message, systemImage: icon)
            .font(.caption)
            .foregroundStyle(color)
            .textSelection(.enabled)
    }

    private var icon: String {
        switch state {
        case .missing: "key"
        case .unsaved: "pencil.circle.fill"
        case .fallbackAvailable: "exclamationmark.triangle.fill"
        case .savedToKeychain, .savedToProtectedFile: "checkmark.circle.fill"
        case .failure: "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch state {
        case .missing: .secondary
        case .unsaved, .fallbackAvailable: .orange
        case .savedToKeychain, .savedToProtectedFile: .green
        case .failure: .red
        }
    }
}

private struct DiagnosticRow: View {
    let title: String
    let state: DiagnosticState

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(state.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
        }
    }

    private var icon: String {
        switch state {
        case .idle: "circle"
        case .testing: "clock.arrow.circlepath"
        case .success: "checkmark.circle.fill"
        case .failure: "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch state {
        case .idle: .secondary
        case .testing: .blue
        case .success: .green
        case .failure: .red
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let state: PermissionAuthorizationState
    let request: () -> Void
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: state == .authorized ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                .foregroundStyle(state == .authorized ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(state.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(state == .authorized ? .green : .orange)
            if state != .authorized {
                Button(state == .notDetermined ? "请求" : "系统设置", action: state == .notDetermined ? request : openSettings)
            }
        }
    }
}
