import AppKit
import SwiftUI

// Select the SwiftUI property wrapper explicitly for CLT SDK compatibility.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct MainView: View {
    let coordinator: RecordingCoordinator

    var body: some View {
        SilencePauseAlertHost(recorder: coordinator.recorder, coordinator: coordinator) {
            HSplitView {
                SidebarView(
                    library: coordinator.library,
                    recorder: coordinator.recorder,
                    coordinator: coordinator
                )
                .frame(minWidth: 250, idealWidth: 280, maxWidth: 340)

                RecorderWorkspaceView(
                    coordinator: coordinator,
                    recorder: coordinator.recorder,
                    transcript: coordinator.transcript,
                    copilot: coordinator.copilot,
                    library: coordinator.library,
                    models: coordinator.modelSettings
                )
                .frame(minWidth: 560)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

private struct SilencePauseAlertHost<Content: View>: View {
    @Bindable var recorder: RecorderStore
    let coordinator: RecordingCoordinator
    @ViewBuilder let content: Content

    var body: some View {
        content
            .alert("录音已自动暂停", isPresented: $recorder.silencePausePresented) {
                Button("继续录音") { coordinator.resumeRecording() }
                Button("结束并保存") { Task { await coordinator.stopRecording() } }
                Button("保持暂停", role: .cancel) {}
            } message: {
                Text("连续 \(recorder.silencePauseMinutes) 分钟未检测到有效声音。已有录音仍然保留；只有主动继续才会恢复录音。")
            }
    }
}

// MARK: - Sidebar (Observes ONLY library + recorder.isActive; never timer ticks)

private struct SidebarView: View {
    let library: SessionLibraryStore
    let recorder: RecorderStore
    let coordinator: RecordingCoordinator
    @Environment(\.openSettings) private var openSettings
    @ViewState private var sessionPendingDeletion: MeetingSession?
    @ViewState private var sessionPendingRename: MeetingSession?
    @ViewState private var renameDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("MinuteFlow")
                        .font(.system(size: 16, weight: .semibold))
                    Text("云端流式会议助手")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 16)

            Button { coordinator.prepareNewRecording() } label: {
                Label("新建录音", systemImage: "record.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(recorder.isActive)
            .padding(.horizontal, 12)

            Text("最近会议")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 20)
                .padding(.bottom, 6)

            if library.recentSessions.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text("录音完成后会显示在这里")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(library.recentSessions) { session in
                            RecentSessionRow(
                                session: session,
                                selected: library.currentSession?.id == session.id,
                                disabled: recorder.isActive,
                                onSelect: { coordinator.selectSession(session) },
                                onRename: {
                                    renameDraft = session.title
                                    sessionPendingRename = session
                                },
                                onReveal: { library.openSessionFolder(session) },
                                onDelete: { sessionPendingDeletion = session }
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            Spacer(minLength: 10)
            Divider()
            Button { openSettings() } label: {
                Label("模型与设置", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(14)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        .confirmationDialog(
            "删除“\(sessionPendingDeletion?.title ?? "这条会议")”？",
            isPresented: Binding(
                get: { sessionPendingDeletion != nil },
                set: { if !$0 { sessionPendingDeletion = nil } }
            )
        ) {
            Button("删除录音、逐字稿和纪要", role: .destructive) {
                if let target = sessionPendingDeletion {
                    coordinator.deleteSession(target)
                }
                sessionPendingDeletion = nil
            }
            Button("取消", role: .cancel) { sessionPendingDeletion = nil }
        } message: {
            Text("此操作会删除该会议目录中的全部本地文件，无法撤销。")
        }
        .alert(
            "重命名会议",
            isPresented: Binding(
                get: { sessionPendingRename != nil },
                set: {
                    if !$0 {
                        sessionPendingRename = nil
                        renameDraft = ""
                    }
                }
            )
        ) {
            TextField("会议名称", text: $renameDraft)
            Button("保存") {
                if let target = sessionPendingRename {
                    library.renameSession(target, to: renameDraft)
                }
                sessionPendingRename = nil
                renameDraft = ""
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {
                sessionPendingRename = nil
                renameDraft = ""
            }
        }
    }
}

private struct RecentSessionRow: View {
    let session: MeetingSession
    let selected: Bool
    let disabled: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Image(systemName: session.transcriptFileURL == nil ? "waveform.circle" : "text.bubble.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Text("\(session.startTime.formatted(date: .abbreviated, time: .shortened)) · \(DurationFormatter.string(from: session.duration))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help("删除这条会议")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button("重命名…", systemImage: "pencil", action: onRename).disabled(disabled)
            Button("在 Finder 中显示", systemImage: "folder", action: onReveal)
            Divider()
            Button("删除会议", role: .destructive, action: onDelete).disabled(disabled)
        }
    }
}

// MARK: - Main Workspace (Child views observe ONLY their own store)

private struct RecorderWorkspaceView: View {
    let coordinator: RecordingCoordinator
    let recorder: RecorderStore
    let transcript: TranscriptStore
    let copilot: CopilotStore
    let library: SessionLibraryStore
    @ObservedObject var models: ModelSettingsStore

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                TopCopilotToolbar(
                    recorder: recorder,
                    copilot: copilot,
                    models: models
                )

                BannerStack(recorder: recorder, library: library, coordinator: coordinator)

                RecorderControlCard(
                    recorder: recorder,
                    library: library,
                    coordinator: coordinator
                )

                AudioSourcePanel(recorder: recorder)

                if let session = library.currentSession,
                   session.recordingStatus == .completed,
                   let audioURL = session.mixedAudioURL {
                    RecordingAudioFileCard(audioURL: audioURL, library: library)
                }

                TranscriptSectionView(
                    transcript: transcript,
                    library: library,
                    recorder: recorder,
                    models: models
                )

                if library.currentSession != nil {
                    SummarySection(
                        library: library,
                        transcript: transcript,
                        recorder: recorder,
                        models: models,
                        coordinator: coordinator
                    )
                }

                FooterStatusLine(models: models, transcript: transcript)
            }
            .frame(maxWidth: 740)
            .padding(.horizontal, 26)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Top Copilot Toolbar

private struct TopCopilotToolbar: View {
    let recorder: RecorderStore
    let copilot: CopilotStore
    @ObservedObject var models: ModelSettingsStore

    var body: some View {
        HStack(spacing: 10) {
            StatusBadge(status: recorder.status)

            if let badge = copilotStatusBadge {
                Label(badge.text, systemImage: badge.icon)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(badge.color.opacity(0.11), in: Capsule())
            }

            Spacer(minLength: 8)

            Button {
                Task { await copilot.forceSuggestNow() }
            } label: {
                Label("立刻建议 ⌘⇧Space", systemImage: "sparkles")
            }
            .controlSize(.small)
            .disabled(!copilot.isEnabled || !models.copilotIsConfigured)
            .help("基于最近对话立即生成回复建议与追问（⌘⇧Space）")

            Button {
                copilot.toggleHUD()
            } label: {
                Label(
                    copilot.isHUDVisible ? "隐藏浮窗" : "建议浮窗",
                    systemImage: copilot.isStealthMode ? "eye.slash" : "rectangle.on.rectangle"
                )
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .help(copilot.isStealthMode ? "切换悬浮副驾驶窗（共享屏幕时自动隐身 · ⌘⇧H）" : "切换悬浮副驾驶窗（⌘⇧H）")
        }
    }

    private var copilotStatusBadge: (text: String, icon: String, color: Color)? {
        if let liveText = copilot.snapshot.status.badgeText {
            return (liveText, "sparkles", copilot.snapshot.isMicFrozen ? .orange : .accentColor)
        }
        if copilot.isHUDVisible {
            return copilot.isStealthMode
                ? ("副驾驶隐身中", "eye.slash.fill", .green)
                : ("副驾驶已显示", "sparkles", .blue)
        }
        return nil
    }
}

private struct StatusBadge: View {
    let status: RecordingStatus

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(status.title)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(dotColor.opacity(0.12), in: Capsule())
    }

    private var dotColor: Color {
        switch status {
        case .recording: .red
        case .paused, .preparing, .saving: .orange
        case .completed: .green
        case .interrupted, .failed: .pink
        case .idle: .secondary
        }
    }
}

private struct BannerStack: View {
    let recorder: RecorderStore
    let library: SessionLibraryStore
    let coordinator: RecordingCoordinator

    var body: some View {
        if let issue = recorder.permissionIssue {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(issue.title).font(.subheadline.weight(.semibold))
                    Text(issue.detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("系统设置") { recorder.openPermissionSettings(issue.kind) }
                    .controlSize(.small)
            }
            .padding(12)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }

        if let message = library.userMessage ?? recorder.statusMessage {
            HStack(spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("关闭") { coordinator.dismissMessage() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

// MARK: - Recorder Control Card (Isolated 1 Hz timer leaf, zero blur/pulse GPU cost)

private struct RecorderControlCard: View {
    let recorder: RecorderStore
    @Bindable var library: SessionLibraryStore
    let coordinator: RecordingCoordinator
    @FocusState private var titleFocused: Bool
    @ViewState private var isEditingTitle = false

    var body: some View {
        HStack(spacing: 18) {
            ElapsedTimerLeaf(recorder: recorder)

            VStack(alignment: .leading, spacing: 12) {
                if library.currentSession == nil || isEditingTitle {
                    TextField("会议名称（可选）", text: $library.meetingTitle)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 14, weight: .medium))
                        .disabled(recorder.isActive)
                        .focused($titleFocused)
                        .onChange(of: library.meetingTitle) { _, _ in
                            guard titleFocused, let session = library.currentSession else { return }
                            library.scheduleRename(for: session, newTitle: library.meetingTitle)
                        }
                        .onChange(of: titleFocused) { wasFocused, isFocused in
                            if wasFocused, !isFocused {
                                library.commitPendingRename()
                                isEditingTitle = false
                            }
                        }
                        .onSubmit {
                            if let session = library.currentSession {
                                library.renameSession(session, to: library.meetingTitle)
                            }
                            titleFocused = false
                            isEditingTitle = false
                        }
                        .onAppear {
                            if isEditingTitle { titleFocused = true }
                        }
                } else {
                    Text(library.meetingTitle)
                        .font(.system(size: 15, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            guard !recorder.isActive else { return }
                            isEditingTitle = true
                        }
                        .help("双击编辑会议名称")
                }

                RecorderActionButtons(recorder: recorder, library: library, coordinator: coordinator)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
        .onDisappear { library.commitPendingRename() }
        .onChange(of: library.currentSession?.id) { _, _ in
            isEditingTitle = false
            titleFocused = false
        }
    }
}

/// ONLY view in the entire app that observes `recorder.elapsedTime` (1 Hz).
private struct ElapsedTimerLeaf: View {
    let recorder: RecorderStore

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: recorder.isPaused ? "pause.fill" : (recorder.isRecording ? "waveform" : "mic"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(recorder.isRecording ? Color.red : Color.accentColor)
            Text(DurationFormatter.string(from: recorder.elapsedTime))
                .font(.system(size: 20, weight: .semibold, design: .monospaced))
        }
        .frame(width: 108, height: 76)
        .background(
            (recorder.isRecording ? Color.red.opacity(0.08) : Color.primary.opacity(0.04)),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }
}

private struct RecorderActionButtons: View {
    let recorder: RecorderStore
    let library: SessionLibraryStore
    let coordinator: RecordingCoordinator

    var body: some View {
        HStack(spacing: 10) {
            if recorder.isRecording {
                Button { coordinator.pauseRecording() } label: {
                    Label("暂停", systemImage: "pause.fill").frame(minWidth: 76)
                }
                .controlSize(.regular)

                Button(role: .destructive) {
                    Task { await coordinator.stopRecording() }
                } label: {
                    Label("停止并保存", systemImage: "stop.fill").frame(minWidth: 108)
                }
                .controlSize(.regular)
            } else if recorder.isPaused {
                Button { coordinator.resumeRecording() } label: {
                    Label("继续", systemImage: "play.fill").frame(minWidth: 76)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button(role: .destructive) {
                    Task { await coordinator.stopRecording() }
                } label: {
                    Label("停止并保存", systemImage: "stop.fill").frame(minWidth: 108)
                }
                .controlSize(.regular)
            } else if recorder.status == .saving || recorder.status == .preparing {
                ProgressView().controlSize(.small)
                Text(recorder.status.title).font(.caption).foregroundStyle(.secondary)
            } else {
                Button {
                    Task { await coordinator.startRecording() }
                } label: {
                    Label("开始录音", systemImage: "record.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(minWidth: 112)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.regular)

                if let session = library.currentSession, recorder.status == .completed {
                    Button("打开目录") { library.openSessionFolder(session) }
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
            }
        }
    }
}

// MARK: - Audio Source & Levels

private struct AudioSourcePanel: View {
    @Bindable var recorder: RecorderStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("声音来源")
                    .font(.subheadline.weight(.semibold))
                Text("· \(recorder.audioModeLabel)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("声音来源", selection: $recorder.sourceSelection) {
                    ForEach(AudioSourceSelection.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(recorder.isActive)
                .frame(width: 210)
            }

            HStack(spacing: 12) {
                SourceLevelStrip(
                    icon: "macbook.and.iphone",
                    title: "系统声音",
                    enabled: recorder.sourceSelection.systemAudioEnabled,
                    levels: recorder.levels,
                    isMicrophone: false
                )
                SourceLevelStrip(
                    icon: "mic.fill",
                    title: recorder.microphoneName,
                    enabled: recorder.sourceSelection.microphoneEnabled,
                    levels: recorder.levels,
                    isMicrophone: true
                )
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct SourceLevelStrip: View {
    let icon: String
    let title: String
    let enabled: Bool
    @ObservedObject var levels: RecordingLevels
    let isMicrophone: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(enabled ? Color.accentColor : .secondary)
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(enabled ? "启用" : "关闭")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            AudioLevelView(level: enabled ? (isMicrophone ? levels.microphone : levels.system) : 0, barCount: 18)
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
        .opacity(enabled ? 1 : 0.55)
    }
}

// MARK: - Completed Recording Audio File (Async off-body file size lookup)

private struct RecordingAudioFileCard: View {
    let audioURL: URL
    let library: SessionLibraryStore
    @ViewState private var fileSizeText = "计算大小…"
    @ViewState private var fileExists = false

    var body: some View {
        if fileExists {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(audioURL.lastPathComponent)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text("24 kHz 双声道 AAC · \(fileSizeText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { library.openAudioFile(audioURL) } label: {
                    Label("播放", systemImage: "play.fill")
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .task(id: audioURL) { await loadFileAttributes() }
        } else {
            Color.clear
                .frame(height: 0)
                .task(id: audioURL) { await loadFileAttributes() }
        }
    }

    private func loadFileAttributes() async {
        let url = audioURL
        let result: (Bool, String) = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return (false, "")
            }
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value {
                return (true, ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
            return (true, "未知大小")
        }.value
        fileExists = result.0
        fileSizeText = result.1
    }
}

// MARK: - Summary Section

private struct SummarySection: View {
    let library: SessionLibraryStore
    let transcript: TranscriptStore
    let recorder: RecorderStore
    @ObservedObject var models: ModelSettingsStore
    let coordinator: RecordingCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("会议纪要", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                Spacer()
                if library.summaryMarkdown != nil {
                    Button("导出纪要与逐字稿") { library.exportCurrentMeetingDocuments() }
                        .controlSize(.small)
                    Button("纪要文件") { library.revealSummaryInFinder() }
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
                Button {
                    Task { await coordinator.generateSummary() }
                } label: {
                    if library.isGeneratingSummary {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(library.summaryMarkdown == nil ? "生成纪要" : "重新生成", systemImage: "sparkles")
                    }
                }
                .controlSize(.small)
                .disabled(
                    recorder.isActive
                        || library.isGeneratingSummary
                        || transcript.segments.isEmpty
                        || !models.summaryIsConfigured
                )
            }

            if let liveMsg = library.liveSummaryMessage {
                Text(liveMsg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let markdown = library.summaryMarkdown, !markdown.isEmpty {
                Text(markdown)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color(nsColor: .windowBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text(models.summaryIsConfigured ? "会议结束后将自动生成带原文锚点的结构化纪要。" : "请在「模型与 API」中配置文本总结模型。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct FooterStatusLine: View {
    @ObservedObject var models: ModelSettingsStore
    let transcript: TranscriptStore

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: models.asrEnabled ? "bolt.horizontal.fill" : "lock.shield.fill")
                .foregroundStyle(models.asrEnabled ? Color.accentColor : .green)
            Text(
                models.asrEnabled
                    ? "云端流式：\(models.serviceDisplayName) · \(transcript.speakerStatusMessage)"
                    : "录音与文字仅保存在本机"
            )
            .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}
