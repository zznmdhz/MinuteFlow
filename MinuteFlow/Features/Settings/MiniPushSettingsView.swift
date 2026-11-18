import SwiftUI

// Select the existing property-wrapper type, not the newer same-name SDK macro.
private typealias MiniPushViewState<Value> = SwiftUI.State<Value>

struct MiniPushSettingsView: View {
    @ObservedObject var service: MiniPushService
    @MiniPushViewState private var draft = MiniPushDestination()
    @MiniPushViewState private var confirmsDestination = false


    private var hasUnsavedChanges: Bool { draft != service.configuration.destination }

    var body: some View {
        Form {
            Section("同步到 Mini") {
                Text(service.statusText)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                LabeledContent("本机队列", value: "待发送 \(service.pendingCount) · 已送达 \(service.deliveredCount) · 隔离 \(service.parkedCount)")
                if let success = service.lastSuccessAt {
                    LabeledContent("此目标最近校验成功", value: success.formatted(date: .abbreviated, time: .standard))
                } else { Text("此目标尚无校验成功记录").font(.caption) }
                Text("只同步原始 Markdown 字节到 <UUID>/transcript.md，不发送音频、逐字稿 JSON 或纪要。应用关闭时不发送；开启后定期重试。历史会议不自动补传。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("目标（必须先与 mini Hermes 核实）") {
                TextField("主机", text: $draft.host)
                TextField("SSH 用户", text: $draft.user)
                TextField("远端绝对目录", text: $draft.root)
                TextField("目标卷 UUID", text: $draft.expectedVolumeUUID)
                Text("仅接受已存在的 Transcripts 目录、正确的外置卷 UUID、免交互 SSH 和已信任主机。卷未挂载或不符时不发送。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("保存目标并暂停同步") { service.saveDestination(draft) }
                    .disabled(service.isSending || !hasUnsavedChanges)
                if hasUnsavedChanges {
                    Text("目标尚未保存；保存会撤销启用确认，旧目标的队列不会迁移。")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section("显式确认后才能启用") {
                Text("旧格式、未绑定及其他目标的队列保持隔离，不会重新绑定到新目标。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("确认目标并启用自动同步") { confirmsDestination = true }
                        .disabled(service.isSending || hasUnsavedChanges || !draft.isValid)
                    Button("暂停同步") { service.disable() }
                        .disabled(!service.configuration.enabled)
                    Button("重试已确认目标") { Task { await service.retryNow() } }
                        .disabled(service.isSending || !service.configuration.enabled)
                }
                Text("暂停不能撤回已开始的单次发送。相同 SHA-256 可安全重试；不同来源或前一版本不符时报告冲突，不覆盖原件。不传播删除。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { draft = service.configuration.destination }
        .confirmationDialog("已与 mini Hermes 核实目标和目标卷？", isPresented: $confirmsDestination) {
            Button("确认并启用") { service.approveAndEnable(bindUnassigned: false) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将向 \(draft.user)@\(draft.host):\(draft.root) 同步 Markdown。旧队列不迁移；仅在远端路径及卷 UUID 已核实后确认。")
        }
    }
}
