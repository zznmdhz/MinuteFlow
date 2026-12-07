import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let coordinator = DependencyContainer.shared.recordingCoordinator
        coordinator.flushPendingEdits()
        guard coordinator.recorder.status.isActive else {
            coordinator.copilot.teardown()
            return .terminateNow
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        if coordinator.recorder.isRecording || coordinator.recorder.isPaused {
            alert.messageText = "录音仍在进行"
            alert.informativeText = "退出前需要停止并安全保存录音、逐字稿与纪要。"
            alert.addButton(withTitle: "停止、保存并退出")
            alert.addButton(withTitle: "继续录音")
        } else {
            alert.messageText = "正在完成录音工作"
            alert.informativeText = "MinuteFlow 正在完成当前收尾工作，等待完成可避免留下未完成状态。"
            alert.addButton(withTitle: "等待完成并退出")
            alert.addButton(withTitle: "取消退出")
        }

        guard alert.runModal() == .alertFirstButtonReturn else {
            return .terminateCancel
        }

        Task { @MainActor in
            await coordinator.finishActiveWorkForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        DependencyContainer.shared.recordingCoordinator.copilot.teardown()
    }
}
