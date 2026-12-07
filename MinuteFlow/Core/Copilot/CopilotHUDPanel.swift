import AppKit
import Combine
import SwiftUI

// Keep explicit SwiftUI.State alias for CLT macOS 27.2 SDK compatibility.
private typealias CopilotViewState<Value> = SwiftUI.State<Value>

// MARK: - Isolated HUD State (Never Invalidated by 1 Hz Recorder Timers)

@MainActor
final class CopilotHUDState: ObservableObject {
    @Published var snapshot: CopilotSnapshot = CopilotSnapshot()
    @Published var panelOpacity: Double = 0.96
    @Published var showRecentCards = false
}

// MARK: - Stealth Floating NSPanel Controller (sharingType = .none)

@MainActor
final class CopilotHUDPanelController {
    let state = CopilotHUDState()

    var onForceSuggest: (() -> Void)?
    var onToggleLock: (() -> Void)?
    var onPromoteRecentCard: ((UUID) -> Void)?
    var onApplyPendingUpdate: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    private var panel: NSPanel?
    private var closeDelegate: CopilotPanelCloseDelegate?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var isStealthMode = true
    private var lastReportedVisibility = false

    init(stealthMode: Bool = true) {
        self.isStealthMode = stealthMode
    }

    func update(snapshot: CopilotSnapshot) {
        state.snapshot = snapshot
        if isStealthMode != snapshot.stealthMode {
            setStealthMode(snapshot.stealthMode)
        }
    }

    func setStealthMode(_ enabled: Bool) {
        isStealthMode = enabled
        panel?.sharingType = enabled ? .none : .readOnly
    }

    func show() {
        let panel = ensurePanel()
        panel.sharingType = isStealthMode ? .none : .readOnly
        panel.alphaValue = state.panelOpacity
        panel.orderFrontRegardless()
        installHotkeysIfNeeded()
        reportVisibility(true)
    }

    func hide() {
        panel?.orderOut(nil)
        reportVisibility(false)
    }

    func toggleVisibility() {
        if let panel, panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func setOpacity(_ opacity: Double) {
        let clamped = min(max(opacity, 0.55), 1.0)
        state.panelOpacity = clamped
        panel?.alphaValue = clamped
    }

    func installHotkeysIfNeeded() {
        guard globalKeyMonitor == nil && localKeyMonitor == nil else { return }

        // Global monitor receives ⌘⇧Space / ⌘⇧L / ⌘⇧H while Zoom/Feishu/Teams is frontmost.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor [weak self] in
                _ = self?.handleHotkeyEvent(event)
            }
        }
        // Local monitor handles the same shortcuts when MinuteFlow itself is focused.
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleHotkeyEvent(event) ? nil : event
        }
    }

    func teardown() {
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        panel?.delegate = nil
        closeDelegate = nil
        panel?.close()
        panel = nil
        reportVisibility(false)
    }

    private func reportVisibility(_ visible: Bool) {
        guard lastReportedVisibility != visible else { return }
        lastReportedVisibility = visible
        onVisibilityChanged?(visible)
    }

    @discardableResult
    private func handleHotkeyEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.command, .shift] else { return false }

        switch event.keyCode {
        case 49: // ⌘⇧Space — Force suggest now
            show()
            onForceSuggest?()
            return true
        case 37: // ⌘⇧L — Lock / unlock active card
            onToggleLock?()
            return true
        case 4:  // ⌘⇧H — Hide / show stealth HUD
            toggleVisibility()
            return true
        default:
            return false
        }
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel { return existing }

        let initialRect = Self.defaultRightEdgeFrame()
        let panel = NSPanel(
            contentRect: initialRect,
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "会议副驾驶"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 300, height: 240)
        panel.maxSize = NSSize(width: 520, height: 820)
        panel.backgroundColor = NSColor.windowBackgroundColor
        // Prevent macOS ScreenCaptureKit / Zoom / Feishu / Tencent Meeting screen shares from capturing the HUD.
        panel.sharingType = isStealthMode ? .none : .readOnly

        let delegate = CopilotPanelCloseDelegate { [weak self] in
            self?.reportVisibility(false)
        }
        closeDelegate = delegate
        panel.delegate = delegate

        let rootView = CopilotHUDView(
            state: state,
            onForceSuggest: { [weak self] in self?.onForceSuggest?() },
            onToggleLock: { [weak self] in self?.onToggleLock?() },
            onToggleOpacity: { [weak self] in
                guard let self else { return }
                let next = self.state.panelOpacity > 0.85 ? 0.72 : 0.96
                self.setOpacity(next)
            },
            onPromoteRecent: { [weak self] id in self?.onPromoteRecentCard?(id) },
            onApplyPending: { [weak self] in self?.onApplyPendingUpdate?() },
            onHide: { [weak self] in self?.hide() }
        )
        panel.contentView = NSHostingView(rootView: rootView)
        self.panel = panel
        return panel
    }

    private static func defaultRightEdgeFrame() -> NSRect {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = 356
        let height: CGFloat = min(460, visible.height - 80)
        let x = visible.maxX - width - 16
        let y = visible.maxY - height - 24
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

@MainActor
private final class CopilotPanelCloseDelegate: NSObject, NSWindowDelegate {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

// MARK: - Ultra-Scannable 1.5-Second Glanceable SwiftUI HUD

struct CopilotHUDView: View {
    @ObservedObject var state: CopilotHUDState
    let onForceSuggest: () -> Void
    let onToggleLock: () -> Void
    let onToggleOpacity: () -> Void
    let onPromoteRecent: (UUID) -> Void
    let onApplyPending: () -> Void
    let onHide: () -> Void

    @CopilotViewState private var copiedHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topToolbar

            if let badge = state.snapshot.status.badgeText {
                statusPill(badge)
            }

            if state.snapshot.pendingUpdateCount > 0 {
                pendingUpdateBanner
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let card = state.snapshot.activeCard, card.hasVisibleContent {
                        activeCardView(card)
                    } else {
                        emptyStateView
                    }

                    if !state.snapshot.recentCards.isEmpty {
                        recentCardsSection
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 14)
        .padding(.top, 26) // leaves room for transparent traffic lights
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Toolbar

    private var topToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: state.snapshot.stealthMode ? "eye.slash.fill" : "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(state.snapshot.stealthMode ? .green : Color.accentColor)
                Text(state.snapshot.stealthMode ? "副驾驶 · 共享隐身" : "会议副驾驶")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if let copiedHint {
                Text(copiedHint)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
            }

            Button(action: onForceSuggest) {
                Label("立刻答", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help("跳过门控，立即针对最近 45 秒对话生成建议 (⌘⇧Space)")

            Button(action: onToggleLock) {
                Image(systemName: isLocked ? "lock.fill" : "lock.open")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isLocked ? .orange : .secondary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("锁定/解锁当前卡片防跳动 (⌘⇧L)")

            Button(action: onToggleOpacity) {
                Image(systemName: state.panelOpacity > 0.85 ? "circle.lefthalf.filled" : "circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("切换半透明/不透明")

            Button(action: onHide) {
                Image(systemName: "minus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("隐藏悬浮窗 (⌘⇧H)")
        }
    }

    private var isLocked: Bool {
        state.snapshot.isMicFrozen || state.snapshot.isManuallyLocked
    }

    private func statusPill(_ text: String) -> some View {
        let tint: Color = switch state.snapshot.status {
        case .lockedByMic, .lockedManually: .orange
        case .error: .red
        case .preparing, .streaming: .accentColor
        case .idle: .secondary
        }
        return HStack(spacing: 6) {
            if case .preparing = state.snapshot.status {
                ProgressView().controlSize(.mini)
            } else if case .streaming = state.snapshot.status {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: isLocked ? "lock.fill" : "exclamationmark.circle.fill")
                    .font(.caption2)
            }
            Text(text)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var pendingUpdateBanner: some View {
        Button(action: onApplyPending) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                Text("有新建议已就绪（当前卡片已锁定）· 点击切到最新")
                    .font(.caption2.weight(.medium))
                Spacer()
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Active 3-Block Card

    private func activeCardView(_ card: CopilotSuggestionCard) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            // Card Header
            HStack(alignment: .center, spacing: 6) {
                Text(card.intent.displayTitle)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(intentColor(card.intent))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(intentColor(card.intent).opacity(0.14), in: Capsule())

                Text(card.topic)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    copyToPasteboard(card.copyableMarkdown, label: "已复制卡片")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("复制整张建议卡片")
            }

            HStack(spacing: 6) {
                Text(card.speakerDisplay)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                ForEach(card.sourceBadges, id: \.self) { badge in
                    Text("[\(badge)]")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            // Block 1: Direct Answer
            if !card.directAnswer.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("直接回答要点")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    markdownInlineText(card.directAnswer)
                        .font(.system(size: 13.5, weight: .medium))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .onTapGesture {
                            copyToPasteboard(card.directAnswer, label: "已复制要点")
                        }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            // Block 2: Follow-Up Questions
            if !card.followUpQuestions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("建议追问")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(card.followUpQuestions, id: \.self) { question in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(.orange)
                            markdownInlineText(question)
                                .font(.system(size: 12.5))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            copyToPasteboard(question, label: "已复制追问")
                        }
                    }
                }
            }

            // Block 3: Reference Options & Pricing
            if !card.referenceOptions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("参考方案与报价")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(card.referenceOptions, id: \.self) { option in
                        HStack(alignment: .top, spacing: 6) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(Color.green.opacity(0.75))
                                .frame(width: 3)
                                .padding(.vertical, 2)
                            markdownInlineText(option)
                                .font(.system(size: 12))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            copyToPasteboard(option, label: "已复制方案")
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isLocked ? Color.orange.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    // MARK: - Empty State & Collapsible History

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("实时聆听中，等待提问或需求描述…")
                .font(.subheadline.weight(.medium))
            Text("对方提及具体问题、方案选型或报价时会自动出卡；开口回复时自动锁卡防跳动。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(2)
            HStack(spacing: 10) {
                shortcutChip("⌘⇧Space", "立刻答")
                shortcutChip("⌘⇧L", "锁卡")
                shortcutChip("⌘⇧H", "显隐")
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func shortcutChip(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.caption2.monospaced().weight(.semibold))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
    }

    private var recentCardsSection: some View {
        DisclosureGroup("历史建议（\(state.snapshot.recentCards.count)）", isExpanded: $state.showRecentCards) {
            VStack(spacing: 5) {
                ForEach(state.snapshot.recentCards) { card in
                    Button {
                        onPromoteRecent(card.id)
                    } label: {
                        HStack(spacing: 6) {
                            Text(card.intent.displayTitle)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(intentColor(card.intent))
                            Text(card.topic)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text(card.speakerDisplay)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }

    // MARK: - Helpers

    private func intentColor(_ intent: CopilotIntent) -> Color {
        switch intent {
        case .directQuestion: .blue
        case .requirementDump: .purple
        case .objectionRisk: .red
        case .decisionCommitment: .orange
        case .noise: .secondary
        }
    }

    private func markdownInlineText(_ value: String) -> Text {
        if let attributed = try? AttributedString(markdown: value) {
            return Text(attributed)
        }
        return Text(value)
    }

    private func copyToPasteboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedHint = label
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.4))
            if copiedHint == label { copiedHint = nil }
        }
    }
}
