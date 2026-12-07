import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var coordinator: RecordingCoordinator
    @ObservedObject private var models = DependencyContainer.shared.modelSettings
    @ObservedObject private var aiDiagnostics = DependencyContainer.shared.aiDiagnostics
    @ObservedObject private var recordingDiagnostics = DependencyContainer.shared.recordingDiagnostics

    var body: some View {
        TabView {
            recordingSettings
                .tabItem { Label("录音", systemImage: "waveform") }
            aiServiceSettings
                .tabItem { Label("AI 服务", systemImage: "cpu") }
            diagnosticsSettings
                .tabItem { Label("检测", systemImage: "stethoscope") }
            VStack(spacing: 0) {
                MiniPushSettingsView(service: DependencyContainer.shared.miniPush)
                Button("预览补同步已有会议文字…") { coordinator.previewHistoricalTextSync() }
                    .disabled(coordinator.status.isActive || coordinator.isPostTranscribing || coordinator.isAnalyzingSpeakers)
                    .padding(10)
            }
                .tabItem { Label("同步到 Mini", systemImage: "arrow.up.doc") }
            privacySettings
                .tabItem { Label("隐私", systemImage: "hand.raised") }
        }
        .frame(width: 700, height: 610)
        .sheet(isPresented: $coordinator.historicalSyncPreviewPresented) { historicalSyncPreviewSheet }
    }

    private var historicalSyncPreviewSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("补同步会议文字预览").font(.title2)
            Text("以下 \(coordinator.historicalSyncPreview.count) 场有已保存逐字稿。只传文字和必要元数据，不调用 AI、不发送音频、不删除原件。完整性未知会明确标注。")
            List(coordinator.historicalSyncPreview) { session in
                VStack(alignment: .leading) {
                    Text(session.title)
                    Text(session.startTime.formatted()).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("取消", role: .cancel) { coordinator.historicalSyncPreviewPresented = false }
                Spacer()
                Button("确认补同步以上会议") { coordinator.confirmHistoricalTextSync() }
                    .disabled(coordinator.historicalSyncPreview.isEmpty || !DependencyContainer.shared.miniPush.configuration.enabled)
            }
        }.padding(20).frame(width: 620, height: 440)
    }

    private var recordingSettings: some View {
        Form {
            Section("默认录音") {
                Picker("声音来源", selection: $coordinator.sourceSelection) {
                    ForEach(AudioSourceSelection.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                LabeledContent("录音质量", value: "标准（AAC · 48 kHz）")
                LabeledContent("麦克风", value: coordinator.microphoneName)
            }
            Section("防忘关保护") {
                Picker("连续无有效声音时暂停", selection: $coordinator.silencePauseMinutes) {
                    Text("30 分钟（推荐）").tag(30)
                    Text("60 分钟").tag(60)
                    Text("关闭").tag(0)
                }
                Text("根据两路音频的实际音量判断，不依赖 AI 或网络。暂停后需主动继续；背景音乐或持续噪音可能使保护不触发。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("音频保留") {
                Toggle("保存会议音频", isOn: $coordinator.saveMeetingAudio)
                    .disabled(coordinator.status.isActive)
                Text("关闭后，音频仅临时用于转写和说话人分析，完整文字保存后清除；无法回听或重新识别。只影响新会议，不清理旧录音。异常时保留待处理音频并提示。")
                    .font(.caption).foregroundStyle(.secondary)
                if !coordinator.pendingAudioSessions.isEmpty {
                    Text("待处理临时音频：\(coordinator.pendingAudioSessions.count) 场")
                    ForEach(coordinator.pendingAudioSessions) { session in
                        HStack {
                            Text(session.title).lineLimit(1)
                            Spacer()
                            Button("查看并处理") { coordinator.selectSession(session) }
                                .disabled(coordinator.status.isActive || coordinator.isPostTranscribing || coordinator.isAnalyzingSpeakers)
                        }
                    }
                }
            }
            Section("文件") {
                Toggle("记录会议开始位置", isOn: $coordinator.recordMeetingLocation)
                Text("每场会议使用与左侧标题一致的文件夹；录音、逐字稿、纪要和 AI 文稿直接放在同一层。位置仅在本机保存，可随时关闭。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button {
                        Task { await coordinator.organizeHistoricalMeetingTitles() }
                    } label: {
                        if coordinator.isOrganizingHistoricalTitles {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("整理历史会议主题", systemImage: "sparkles")
                        }
                    }
                    .disabled(
                        coordinator.status.isActive
                            || coordinator.isOrganizingHistoricalTitles
                            || !models.summaryIsConfigured
                    )
                    Spacer()
                    if coordinator.isOrganizingHistoricalTitles {
                        Text("\(Int(coordinator.historicalTitleProgress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if !coordinator.historicalTitleMessage.isEmpty {
                    Text(coordinator.historicalTitleMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var aiServiceSettings: some View {
        Form {
            Section("一个连接") {
                TextField("连接名称", text: $models.connectionName, prompt: Text("例如 MiMo Token Plan"))
                TextField("Base URL", text: $models.baseURL, prompt: Text("https://token-plan-cn.xiaomimimo.com/v1"))
                HStack {
                    SecureField(
                        "API Key / Token",
                        text: $models.apiKey,
                        prompt: Text(models.activeAPIKey.isEmpty ? "填写 Token" : "已保存（无需重复填写）")
                    )
                    Button("保存") { models.retrySavingCredential() }
                        .disabled(models.credentialPersistenceState != .unsaved || models.apiKey.isEmpty)
                    if !models.activeAPIKey.isEmpty {
                        Button("删除", role: .destructive) { models.clearSavedCredential() }
                    }
                }
                CredentialPersistenceRow(state: models.credentialPersistenceState)
                if !models.activeAPIKey.isEmpty {
                    Text("Token 使用本机加密文件保存，不访问系统钥匙串。输入框保持空白，重启后会自动读取。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if case .fallbackAvailable = models.credentialPersistenceState {
                    Button("改用本机加密文件保存") {
                        models.saveCredentialUsingProtectedFile()
                    }
                    Text("此方式需要你明确选择：文件仅限当前用户读取并使用 AES-GCM 加密，但密钥隔离强度低于 macOS 钥匙串。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                LabeledContent("已识别协议", value: models.detectedASRTransport.title)
            }

            Section("语音识别") {
                Toggle("录音时自动转写", isOn: $models.asrEnabled)
                if models.asrEnabled {
                    TextField("ASR 模型", text: $models.asrModel, prompt: Text("mimo-v2.5-asr"))
                    Picker("识别语言", selection: $models.transcriptionLanguage) {
                        Text("自动识别").tag("auto")
                        Text("中文").tag("zh")
                        Text("英文").tag("en")
                    }
                    HStack {
                        Text("连续讲话安全上限")
                        Spacer()
                        Stepper(
                            "\(models.maximumChunkDuration, specifier: "%.0f") 秒",
                            value: $models.maximumChunkDuration,
                            in: 10...30,
                            step: 1
                        )
                        .labelsHidden()
                        Text("\(models.maximumChunkDuration, specifier: "%.0f") 秒")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Text("约 1.2 秒开始请求预览，连续讲话每约 1.5 秒刷新音频窗口；MiMo 支持时逐步返回文字，停顿约 0.7 秒后整句定稿。实际延迟受网络与模型影响；预览刷新会增加音频调用量。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("会议纪要与命名") {
                Toggle("启用文本模型", isOn: $models.summaryEnabled)
                if models.summaryEnabled {
                    TextField("总结模型", text: $models.summaryModel, prompt: Text("填写当前套餐支持的文本模型"))


                    Toggle("自动生成会中与会后纪要", isOn: $models.automaticSummary)
                    Toggle("根据内容自动命名", isOn: $models.automaticMeetingTitle)
                    Text("纪要与命名使用已配置的文本模型；会中纪要只发送已定稿的文字，不发送音频。手工命名不会被替换。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("连接测试") {
                DiagnosticRow(title: "配置", state: aiDiagnostics.configurationState)
                DiagnosticRow(title: "语音识别", state: aiDiagnostics.asrState)
                DiagnosticRow(title: "文本模型", state: aiDiagnostics.summaryState)

                HStack {
                    Button {
                        Task {
                            await aiDiagnostics.testAll(settings: models)
                            if case .success = aiDiagnostics.asrState {
                                coordinator.activateCurrentASRConfiguration()
                            }
                        }
                    } label: {
                        if aiDiagnostics.isRunning {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("测试当前配置", systemImage: "bolt.horizontal.circle")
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

            Section {
                DisclosureGroup("高级信息") {
                    LabeledContent("ASR 请求地址") {
                        Text(models.resolvedASREndpoint?.absoluteString ?? "配置无效")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    LabeledContent("总结请求地址") {
                        Text(models.resolvedSummaryEndpoint?.absoluteString ?? "配置无效")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                Text("Base URL 和 Token 只填写一次。MiMo Token Plan 会自动使用 /chat/completions 和 input_audio 协议。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var diagnosticsSettings: some View {
        Form {
            Section("权限状态") {
                LabeledContent("当前运行的应用") {
                    Text(Bundle.main.bundleURL.lastPathComponent)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                LabeledContent("安装位置") {
                    Text(Bundle.main.bundleURL.path == "/Applications/MinuteFlow.app"
                         ? "正确：/Applications/MinuteFlow.app"
                         : "请将本版本固定放到 /Applications/MinuteFlow.app")
                        .font(.caption)
                        .foregroundStyle(Bundle.main.bundleURL.path == "/Applications/MinuteFlow.app" ? .green : .orange)
                        .textSelection(.enabled)
                }
                LabeledContent("版本与标识") {
                    Text("\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版") · com.minuteflow.app")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                PermissionRow(
                    title: "麦克风",
                    detail: "用于记录你的发言",
                    state: coordinator.microphonePermission,
                    request: { Task { await coordinator.requestPermission(.microphone) } },
                    openSettings: { coordinator.openPermissionSettings(.microphone) }
                )
                PermissionRow(
                    title: "屏幕与系统音频",
                    detail: "只捕获系统声音；打开系统开关后必须完全退出并重新打开本应用",
                    state: coordinator.systemAudioPermission,
                    request: { Task { await coordinator.requestPermission(.systemAudio) } },
                    openSettings: { coordinator.openPermissionSettings(.systemAudio) }
                )
                HStack {
                    Button("主动验证权限") {
                        Task { await coordinator.verifyPermissionStates() }
                    }
                    Button("完全退出 MinuteFlow") { NSApplication.shared.terminate(nil) }
                }
                Text("打开设置窗口不会申请权限。只有开始系统声录音、运行五秒自检或点击“主动验证权限”时，macOS 才可能显示授权提示。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("五秒录音自检") {
                Text("测试期间请播放一段电脑声音，同时对着麦克风说话。测试文件只保存在临时目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DiagnosticRow(title: "系统声音", state: recordingDiagnostics.systemState)
                DiagnosticRow(title: "麦克风", state: recordingDiagnostics.microphoneState)

                HStack {
                    Button {
                        Task {
                            await recordingDiagnostics.run()
                            await coordinator.verifyPermissionStates()
                        }
                    } label: {
                        if recordingDiagnostics.isRunning {
                            Label("测试中 · \(recordingDiagnostics.countdown)", systemImage: "record.circle")
                        } else {
                            Label("开始五秒自检", systemImage: "waveform.badge.magnifyingglass")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(recordingDiagnostics.isRunning || coordinator.status.isActive)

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

    private var privacySettings: some View {
        Form {
            Section("数据流向") {
                LabeledContent("新会议音频", value: coordinator.saveMeetingAudio ? "在本机保留" : "处理期间缓存，成功后清除")
                LabeledContent("会议文字同步", value: "按“同步到 Mini”设置发送；不发送音频")
                LabeledContent("语音片段") {
                    Text(models.asrEnabled ? "发送到 \(models.serviceDisplayName)" : "不发送")
                }
                LabeledContent("逐字稿") {
                    Text(models.summaryEnabled ? "仅总结时发送到 \(models.serviceDisplayName)" : "不发送")
                }
                LabeledContent("会议位置", value: coordinator.recordMeetingLocation ? "仅保存在本机会议记录" : "不记录")
            }
            Section {
                Label("Token 使用本机私有加密文件保存，不访问系统钥匙串，不写入会议文件或同步内容。", systemImage: "key.fill")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
        case .unsaved: .orange
        case .fallbackAvailable: .orange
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
