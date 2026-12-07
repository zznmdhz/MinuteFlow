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

        let recorder = RecorderStore(
            systemAudioService: AdaptiveSystemAudioCaptureService(
                preferProcessTap: true,
                archiveProfile: .compactSpeechMono
            ),
            microphoneService: MicrophoneCaptureService(archiveProfile: .compactSpeechMono),
            permissionManager: permissionManager
        )
        let sqliteStore = try? SQLiteMeetingStore()
        recordingCoordinator = RecordingCoordinator(
            recorder: recorder,
            sqliteStore: sqliteStore,
            repository: LocalMeetingRepository(),
            modelSettings: settings,
            miniPush: push
        )
        push.start()
    }
}
