import AppKit
import SwiftUI

struct MenuBarContent: View {
    let coordinator: RecordingCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let recorder = coordinator.recorder
        let copilot = coordinator.copilot
        let library = coordinator.library

        if recorder.status.isActive {
            Text("\(recorder.status.title) · \(DurationFormatter.string(from: recorder.elapsedTime))")
        } else {
            Text("MinuteFlow · \(recorder.status.title)")
        }

        Divider()

        if recorder.canStart {
            Button("开始新录音") {
                Task { await coordinator.startRecording() }
            }
        }

        if recorder.isRecording {
            Button("暂停录音") { coordinator.pauseRecording() }
        } else if recorder.isPaused {
            Button("继续录音") { coordinator.resumeRecording() }
        }

        if recorder.isRecording || recorder.isPaused {
            Button("停止并保存") {
                Task { await coordinator.stopRecording() }
            }
        }

        Divider()

        Button(copilot.isHUDVisible ? "隐藏实时建议浮窗 (⌘⇧H)" : "显示实时建议浮窗 (⌘⇧H)") {
            copilot.toggleHUD()
        }

        if copilot.isEnabled {
            Button("立即生成回复建议 (⌘⇧Space)") {
                Task { await copilot.forceSuggestNow() }
            }
        }

        Divider()

        Button("打开主窗口") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }

        if let session = library.currentSession {
            Button("显示录音文件") { library.openSessionFolder(session) }
        }

        SettingsLink { Text("设置…") }
        Divider()
        Button("退出 MinuteFlow") {
            copilot.teardown()
            NSApplication.shared.terminate(nil)
        }
    }
}
