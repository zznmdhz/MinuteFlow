import Foundation

@MainActor
final class DependencyContainer {
    static let shared = DependencyContainer()

    let recordingCoordinator: RecordingCoordinator
    let modelSettings: ModelSettingsStore
    let aiDiagnostics: AIConnectionDiagnostics
    let recordingDiagnostics: RecordingDiagnosticsService
    let miniPush: MiniPushService

    private init() {
        let settings = ModelSettingsStore()
        let push = MiniPushService()
        miniPush = push
        let permissionManager = PermissionManager()
        modelSettings = settings
        aiDiagnostics = AIConnectionDiagnostics()
        recordingDiagnostics = RecordingDiagnosticsService(permissionManager: permissionManager)
        recordingCoordinator = RecordingCoordinator(
            systemAudioService: SystemAudioCaptureService(),
            microphoneService: MicrophoneCaptureService(),
            repository: LocalMeetingRepository(),
            permissionManager: permissionManager,
            modelSettings: settings,
            miniPush: push
        )
        push.start()
    }
}
