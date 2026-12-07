import Foundation
import Observation

/// `@Observable` bridge wrapping `CopilotEngine` + stealth `CopilotHUDPanelController` (`sharingType = .none`).
@MainActor
@Observable
final class CopilotStore {
    private(set) var snapshot: CopilotSnapshot = CopilotSnapshot()
    private(set) var isHUDVisible = false
    private(set) var isEnabled = true
    private(set) var isStealthMode = true

    @ObservationIgnored private let engine: CopilotEngine
    @ObservationIgnored private let hudController: CopilotHUDPanelController
    @ObservationIgnored private var isConfigured = false

    init(
        engine: CopilotEngine = CopilotEngine(),
        hudController: CopilotHUDPanelController = CopilotHUDPanelController(stealthMode: true)
    ) {
        self.engine = engine
        self.hudController = hudController

        hudController.onForceSuggest = { [weak self] in
            Task { await self?.forceSuggestNow() }
        }
        hudController.onToggleLock = { [weak self] in
            Task { await self?.toggleManualLock() }
        }
        hudController.onPromoteRecentCard = { [weak self] id in
            Task { await self?.engine.promoteRecentCard(id: id) }
        }
        hudController.onApplyPendingUpdate = { [weak self] in
            Task { await self?.engine.applyPendingUpdateNow() }
        }
        hudController.onVisibilityChanged = { [weak self] visible in
            self?.isHUDVisible = visible
        }

        Task { [weak self] in
            guard let self else { return }
            await self.engine.setSnapshotHandler { [weak self] newSnapshot in
                guard let self else { return }
                self.snapshot = newSnapshot
                self.hudController.update(snapshot: newSnapshot)
            }
        }
    }

    func applySettings(_ settings: ModelSettingsStore) async {
        isEnabled = settings.copilotEnabled
        isStealthMode = settings.copilotStealthMode
        hudController.setStealthMode(settings.copilotStealthMode)

        guard settings.copilotIsConfigured, let endpoint = settings.effectiveCopilotEndpoint else {
            isConfigured = false
            return
        }

        let dbURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "MinuteFlow/copilot-kb.sqlite")
        let config = CopilotConfiguration(
            endpoint: endpoint,
            apiKey: settings.effectiveCopilotAPIKey,
            model: settings.effectiveCopilotModel,
            autoFreezeOnMic: settings.copilotAutoFreezeOnMic,
            stealthMode: settings.copilotStealthMode,
            briefMarkdownPaths: settings.copilotBriefPaths,
            knowledgeDatabaseURL: dbURL,
            enableMiMoDisableThinking: true
        )
        await engine.configure(config)
        isConfigured = true
    }

    func startSession(meetingTitle: String, settings: ModelSettingsStore) async {
        await applySettings(settings)
        guard isEnabled, isConfigured else { return }
        await engine.startSession(meetingTitle: meetingTitle)
        hudController.installHotkeysIfNeeded()
        hudController.show()
        isHUDVisible = true
    }

    func stopSession() async {
        await engine.stopSession()
    }

    nonisolated func ingest(_ event: CopilotInputEvent) {
        Task { [weak self] in
            guard let self else { return }
            let active = await MainActor.run { self.isEnabled && self.isConfigured }
            guard active else { return }
            await self.engine.ingest(event)
        }
    }

    func forceSuggestNow() async {
        guard isEnabled, isConfigured else { return }
        if !isHUDVisible {
            showHUD()
        }
        await engine.forceSuggestNow()
    }

    func toggleManualLock() async {
        await engine.toggleManualLock()
    }

    func showHUD() {
        hudController.installHotkeysIfNeeded()
        hudController.show()
    }

    func hideHUD() {
        hudController.hide()
    }

    func toggleHUD() {
        hudController.installHotkeysIfNeeded()
        hudController.toggleVisibility()
    }

    func teardown() {
        hudController.teardown()
    }
}
