import SwiftUI

@main
struct MinuteFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let coordinator = DependencyContainer.shared.recordingCoordinator

    var body: some Scene {
        WindowGroup("MinuteFlow", id: "main") {
            MainView(coordinator: coordinator)
                .frame(minWidth: 820, minHeight: 580)
        }
        .defaultSize(width: 1_000, height: 680)
        .commands {
            CommandGroup(after: .newItem) {
                Button("开始新录音") {
                    Task { await coordinator.startRecording() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!coordinator.recorder.canStart)

                Button(coordinator.recorder.isPaused ? "继续录音" : "暂停录音") {
                    coordinator.recorder.isPaused
                        ? coordinator.resumeRecording()
                        : coordinator.pauseRecording()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!coordinator.recorder.isRecording && !coordinator.recorder.isPaused)

                Button("停止并保存") {
                    Task { await coordinator.stopRecording() }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!coordinator.recorder.isRecording && !coordinator.recorder.isPaused)

                Divider()

                Button(coordinator.copilot.isHUDVisible ? "隐藏实时建议浮窗" : "显示实时建议浮窗") {
                    coordinator.copilot.toggleHUD()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Button("立即生成回复建议") {
                    Task { await coordinator.copilot.forceSuggestNow() }
                }
                .keyboardShortcut(.space, modifiers: [.command, .shift])
                .disabled(!coordinator.copilot.isEnabled)

                Button(coordinator.copilot.snapshot.isManuallyLocked ? "解锁建议卡片" : "锁定当前建议卡片") {
                    Task { await coordinator.copilot.toggleManualLock() }
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(!coordinator.copilot.isEnabled)
            }
        }

        MenuBarExtra {
            MenuBarContent(coordinator: coordinator)
        } label: {
            MenuBarStatusIcon(recorder: coordinator.recorder)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(coordinator: coordinator)
        }
    }
}

private struct MenuBarStatusIcon: View {
    let recorder: RecorderStore

    var body: some View {
        Image(systemName: recorder.status.isActive ? "record.circle.fill" : "waveform.circle")
            .symbolRenderingMode(.palette)
            .foregroundStyle(recorder.status.isActive ? .red : .primary, .primary)
    }
}
