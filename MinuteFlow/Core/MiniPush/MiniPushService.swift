import Combine
import Foundation

@MainActor
protocol MeetingMinutesEnqueuing: AnyObject {
    func summarySaved(id: UUID, title: String, date: Date, markdown: String)
    func meetingTextSaved(id: UUID, title: String, date: Date, files: [String: Data], transcriptionComplete: Bool)
}

extension MeetingMinutesEnqueuing {
    // Existing adapters/mocks remain source compatible. The real service overrides this.
    func meetingTextSaved(id: UUID, title: String, date: Date, files: [String: Data], transcriptionComplete: Bool) {
        if let minutes = files["minutes.md"] {
            summarySaved(id: id, title: title, date: date, markdown: String(decoding: minutes, as: UTF8.self))
        }
    }
}

@MainActor
final class MiniPushService: ObservableObject, MeetingMinutesEnqueuing {
    @Published private(set) var configuration = MiniPushConfiguration()
    @Published private(set) var statusText = "未启用 · 尚未确认远端目录"
    @Published private(set) var pendingCount = 0
    @Published private(set) var deliveredCount = 0
    @Published private(set) var parkedCount = 0
    @Published private(set) var isSending = false
    @Published private(set) var lastSuccessAt: Date?
    private(set) var retryPasses = 0
    private let outbox: MiniPushOutbox?
    private let transport: any MiniPushTransport
    private let retryInterval: TimeInterval
    private var worker: Task<Void, Never>?
    private var localError: String?

    init(fileURL: URL? = nil, transport: any MiniPushTransport = SSHMiniPushTransport(), retryInterval: TimeInterval = 60) {
        self.transport = transport
        self.retryInterval = retryInterval
        let url = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinuteFlow/MiniPush/outbox.json")
        do { outbox = try MiniPushOutbox(fileURL: url) }
        catch {
            outbox = nil
            localError = "推送队列读取失败；未发送任何内容。请保留 outbox.json 并修复后重启。"
        }
        refresh()
    }

    deinit { worker?.cancel() }

    func start() {
        guard worker == nil else { return }
        let delay = retryInterval
        worker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.retryNow()
                do { try await Task.sleep(for: .seconds(delay)) } catch { break }
            }
        }
    }

    func stop() { worker?.cancel(); worker = nil }

    func summarySaved(id: UUID, title: String, date: Date, markdown: String) {
        // Manual minutes are local only.
    }

    func meetingTextSaved(id: UUID, title: String, date: Date, files: [String: Data], transcriptionComplete: Bool) {
        guard let outbox else { refresh(); return }
        guard outbox.configuration.destination.acceptsMeetingBundle else {
            if outbox.configuration.approved {
                localError = "正式纪要未入队：当前不是已核实的 Meetings 目标；本地原件保留。"
            }
            refresh()
            return
        }
        do {
            try outbox.enqueueText(id: id, title: title, date: date, files: files, transcriptionComplete: transcriptionComplete)
            localError = nil
        } catch {
            localError = (error as? MiniPushError)?.localizedDescription
                ?? "文字同步队列保存失败；本地原件保留，请修复后重试保存。"
        }
        refresh()
        Task { @MainActor [weak self] in await self?.retryNow() }
    }

    func saveDestination(_ destination: MiniPushDestination) {
        guard let outbox else { return }
        do { try outbox.saveDestination(destination); localError = nil }
        catch { localError = (error as? MiniPushError)?.localizedDescription ?? "推送设置保存失败。" }
        refresh()
    }

    func approveAndEnable(bindUnassigned: Bool) {
        guard let outbox else { return }
        do { try outbox.approveAndEnable(bindUnassigned: bindUnassigned); localError = nil }
        catch { localError = (error as? MiniPushError)?.localizedDescription ?? "推送设置保存失败。" }
        refresh()
        Task { @MainActor [weak self] in await self?.retryNow() }
    }

    func disable() {
        do { try outbox?.disable() }
        catch { localError = "暂停推送设置保存失败。" }
        refresh()
    }

    func retryNow() async {
        guard let outbox, !isSending else { return }
        retryPasses += 1
        isSending = true
        refresh()
        await outbox.drain(using: transport)
        isSending = false
        refresh()
    }

    private func refresh() {
        guard let outbox else { statusText = localError ?? "推送不可用"; return }
        configuration = outbox.configuration
        let pending = outbox.jobs.filter { $0.deliveredAt == nil }
        pendingCount = pending.count
        deliveredCount = outbox.jobs.count - pending.count
        lastSuccessAt = outbox.jobs.filter { $0.destination == configuration.destination }.compactMap(\.deliveredAt).max()
        parkedCount = pending.filter { !$0.canDeliver(to: configuration.destination) }.count
        if let error = localError ?? outbox.storageError { statusText = error }
        else if !configuration.destination.isValid { statusText = "目标无效或已停用：未发送任何内容；请保存并重新确认 S500 目标，旧目标任务保持原绑定。" }
        else if !configuration.destination.acceptsMeetingBundle { statusText = "Transcripts 仅重试旧逐字稿队列；正式纪要需要已核实的 Meetings 目标。" }
        else if !configuration.enabled { statusText = "已暂停 · 待发送 \(pendingCount) 个修订；不会发送，需确认目标并启用" }
        else if isSending { statusText = "正在检查已确认目标的待发送修订…" }
        else if let error = pending.last(where: { $0.destination == configuration.destination })?.lastError { statusText = error }
        else { statusText = "已启用 · 待发送 \(pendingCount) · 已校验送达 \(deliveredCount) · 其他目标/未绑定 \(parkedCount)" }
    }
}
