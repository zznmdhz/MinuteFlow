import SwiftUI

// Select the SwiftUI property wrapper explicitly for CLT SDK compatibility.
private typealias TranscriptViewState<Value> = SwiftUI.State<Value>

// MARK: - Transcript Section (Click-to-Edit + One-Click Voiceprint Enrollment Popover)

struct TranscriptSectionView: View {
    let transcript: TranscriptStore
    let library: SessionLibraryStore
    let recorder: RecorderStore
    @ObservedObject var models: ModelSettingsStore
    @Environment(\.openSettings) private var openSettings
    @TranscriptViewState private var speakerFilter: String?
    @TranscriptViewState private var editingSegmentID: UUID?

    private var visibleSegments: [TranscriptSegment] {
        guard let speakerFilter else { return transcript.segments }
        return transcript.segments.filter { $0.speakerID == speakerFilter }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("实时逐字稿", systemImage: "text.bubble.fill")
                    .font(.headline)
                Text(transcript.activityText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if transcript.canUndoSpeakerEdit {
                    Button("撤销改标") { transcript.undoSpeakerEdit() }
                        .controlSize(.small)
                }
                if !transcript.segments.isEmpty {
                    Button("标点整理") { transcript.normalizeAllSegments() }
                        .controlSize(.small)
                    if library.currentSession != nil {
                        Button("逐字稿文件") { library.revealTranscriptInFinder() }
                            .buttonStyle(.link)
                            .controlSize(.small)
                    }
                }
            }

            if !transcript.speakerIDs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        SpeakerFilterChip(title: "全部", active: speakerFilter == nil) {
                            speakerFilter = nil
                        }
                        ForEach(transcript.speakerIDs, id: \.self) { sid in
                            let role = transcript.speakerRoles[sid] ?? ""
                            let name = transcript.speakerDisplayName(for: sid)
                            let label = role.isEmpty ? name : "\(name) · \(role)"
                            SpeakerFilterChip(title: label, active: speakerFilter == sid) {
                                speakerFilter = (speakerFilter == sid) ? nil : sid
                            }
                        }
                    }
                }
            }

            if let errorMsg = transcript.lastErrorMessage {
                Text(errorMsg)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if visibleSegments.isEmpty {
                VStack(spacing: 8) {
                    Text(models.asrIsConfigured ? "开始录音后，实时文字与说话人标签会在这里出现。" : "尚未配置云端实时语音识别 API。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !models.asrIsConfigured {
                        Button("前往配置模型与 API") { openSettings() }
                            .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(visibleSegments) { segment in
                                TranscriptRowView(
                                    segment: segment,
                                    isEditing: editingSegmentID == segment.id,
                                    transcript: transcript,
                                    library: library,
                                    isRecordingActive: recorder.isActive,
                                    onBeginEditing: {
                                        if segment.isFinal { editingSegmentID = segment.id }
                                    },
                                    onEndEditing: {
                                        if editingSegmentID == segment.id { editingSegmentID = nil }
                                    }
                                )
                                .id(segment.id)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 240, maxHeight: 420)
                    .onChange(of: transcript.segments.last?.id) { _, lastID in
                        if recorder.isRecording, let lastID {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct SpeakerFilterChip: View {
    let title: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Lightweight read-only Text by default; mounts TextField ONLY for the single tapped segment.
private struct TranscriptRowView: View {
    let segment: TranscriptSegment
    let isEditing: Bool
    let transcript: TranscriptStore
    let library: SessionLibraryStore
    let isRecordingActive: Bool
    let onBeginEditing: () -> Void
    let onEndEditing: () -> Void

    @TranscriptViewState private var editDraft = ""
    @TranscriptViewState private var showSpeakerPopover = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(DurationFormatter.string(from: segment.startTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button { showSpeakerPopover = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: segment.source == .microphone ? "person.fill" : "person.wave.2")
                            .font(.caption2)
                        Text(speakerBadgeText)
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(speakerTint.opacity(0.14), in: Capsule())
                    .foregroundStyle(speakerTint)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showSpeakerPopover, arrowEdge: .bottom) {
                    SpeakerActionPopover(
                        segment: segment,
                        transcript: transcript,
                        onDismiss: { showSpeakerPopover = false }
                    )
                }
                .help("点击重命名、归并说话人或一键录入同事声纹")

                if !segment.isFinal {
                    Text("识别中")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                Spacer()

                if !isRecordingActive, library.canPlaySegment(segment) {
                    Button { library.playSegment(segment) } label: {
                        Image(systemName: "play.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("从此处回听")
                }
            }

            if isEditing {
                TextField("编辑逐字稿", text: $editDraft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .focused($fieldFocused)
                    .onAppear {
                        editDraft = segment.normalizedText ?? segment.text
                        fieldFocused = true
                    }
                    .onChange(of: fieldFocused) { wasFocused, nowFocused in
                        if wasFocused, !nowFocused { commitEdit() }
                    }
                    .onSubmit { commitEdit() }
            } else {
                Text(segment.normalizedText ?? segment.text)
                    .font(.system(size: 13))
                    .foregroundStyle(segment.isFinal ? .primary : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { onBeginEditing() }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
    }

    private var speakerBadgeText: String {
        guard let sid = segment.speakerID else { return segment.unattributedSpeakerLabel }
        let name = transcript.speakerDisplayName(for: sid)
        let role = transcript.speakerRoles[sid] ?? ""
        return role.isEmpty ? name : "\(name) · \(role)"
    }

    private var speakerTint: Color {
        if segment.source == .microphone || segment.speakerID == "me" { return .blue }
        guard let sid = segment.speakerID else { return .secondary }
        let palette: [Color] = [.teal, .purple, .indigo, .orange, .pink, .mint]
        let hash = abs(sid.utf8.reduce(0) { ($0 &* 31) &+ Int($1) })
        return palette[hash % palette.count]
    }

    private func commitEdit() {
        let trimmed = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != (segment.normalizedText ?? segment.text) {
            transcript.updateSegmentText(id: segment.id, newText: trimmed)
        }
        onEndEditing()
    }
}

// MARK: - One-Click Speaker & Voiceprint Enrollment Popover

private struct SpeakerActionPopover: View {
    let segment: TranscriptSegment
    let transcript: TranscriptStore
    let onDismiss: () -> Void

    @TranscriptViewState private var displayName = ""
    @TranscriptViewState private var roleText = ""
    @TranscriptViewState private var isEnrolling = false
    @TranscriptViewState private var feedbackMessage: String?
    @TranscriptViewState private var feedbackIsError = false

    private var clusterID: String {
        segment.speakerID ?? (segment.source == .microphone ? "me" : "S1")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("说话人与声纹").font(.headline)

            TextField("姓名（例如：王总）", text: $displayName)
                .textFieldStyle(.roundedBorder)
            TextField("角色/身份（可选，例如：客户CTO）", text: $roleText)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 8) {
                Button("改名（本场）") {
                    transcript.renameSpeaker(clusterID, to: displayName, role: roleText)
                    onDismiss()
                }
                .disabled(displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isEnrolling)

                Button {
                    Task { await enrollVoiceprint() }
                } label: {
                    if isEnrolling {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("记住声纹", systemImage: "person.wave.2.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || isEnrolling
                        || clusterID == "me"
                )
                .help("录入云端声纹档案，下次会议自动识别该同事姓名与角色")
            }

            if let feedbackMessage {
                Text(feedbackMessage)
                    .font(.caption)
                    .foregroundStyle(feedbackIsError ? .red : .green)
            }

            let otherSpeakers = transcript.speakerIDs.filter { $0 != clusterID }
            if !otherSpeakers.isEmpty || segment.speakerID != nil {
                Divider()
                HStack(spacing: 8) {
                    if !otherSpeakers.isEmpty {
                        Menu("归并到…") {
                            ForEach(otherSpeakers, id: \.self) { target in
                                Button(transcript.speakerDisplayName(for: target)) {
                                    transcript.mergeSpeaker(clusterID, into: target)
                                    onDismiss()
                                }
                            }
                        }
                        .controlSize(.small)

                        Menu("仅本段改归…") {
                            ForEach(otherSpeakers, id: \.self) { target in
                                Button(transcript.speakerDisplayName(for: target)) {
                                    transcript.reassignSpeaker(segmentID: segment.id, to: target)
                                    onDismiss()
                                }
                            }
                            Divider()
                            Button("新建说话人组") {
                                let next = "S\(transcript.speakerIDs.count + 1)"
                                transcript.reassignSpeaker(segmentID: segment.id, to: next)
                                onDismiss()
                            }
                        }
                        .controlSize(.small)
                    } else {
                        Button("新建说话人组") {
                            let next = "S\(transcript.speakerIDs.count + 1)"
                            transcript.reassignSpeaker(segmentID: segment.id, to: next)
                            onDismiss()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 280)
        .onAppear {
            displayName = transcript.speakerDisplayName(for: clusterID)
            roleText = transcript.speakerRoles[clusterID] ?? ""
        }
    }

    private func enrollVoiceprint() async {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let role = roleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        isEnrolling = true
        feedbackMessage = nil
        feedbackIsError = false
        defer { isEnrolling = false }
        do {
            let enrolled = try await transcript.enrollSpeakerCluster(
                clusterId: clusterID,
                displayName: name,
                role: role
            )
            feedbackMessage = "已录入声纹：\(enrolled.formattedTitle)"
            feedbackIsError = false
        } catch {
            feedbackMessage = "录入失败：\(error.localizedDescription)"
            feedbackIsError = true
        }
    }
}
