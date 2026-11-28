import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

/// The Settings model behind the Screen Memory covenant's mandatory master
/// toggle. There is no `AppDelegate` here — every use of it in the model is
/// optional-chained — and the settings store is a throwaway suite, so these
/// tests can never touch the owner's own daily driver.
@MainActor
@Suite("Tilde settings view model")
struct TildeSettingsViewModelTests {
    private func makeModel() -> (TildeSettingsViewModel, TildeSettings, UserDefaults) {
        let name = "tilde.tests.settings-view-model.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = TildeSettings(keyboard: defaults)
        let model = TildeSettingsViewModel(
            appDelegate: nil,
            personalHistory: PersonalHistoryController(
                store: EmptyPersonalHistoryStore(),
                settings: settings
            ),
            settings: settings,
            deleteLocalOutcomeStores: {}
        )
        return (model, settings, defaults)
    }

    @Test("Screen Memory starts on and the toggle can actually turn it off")
    func masterToggleTurnsScreenMemoryOff() {
        let (model, settings, defaults) = makeModel()

        // The covenant's default for a fresh install: on, with no key
        // written yet.
        #expect(model.screenMemoryEnabled)
        #expect(defaults.object(forKey: "ScreenMemoryEnabled") == nil)

        model.setScreenMemoryEnabled(false)

        // The published value, the shared settings store, and the key the
        // capture service reads all agree.
        #expect(!model.screenMemoryEnabled)
        #expect(!settings.screenMemoryEnabled)
        #expect(defaults.object(forKey: "ScreenMemoryEnabled") as? Bool == false)
    }

    @Test("An explicit off survives a rebuilt model, and turning it back on writes through")
    func explicitChoicePersists() {
        let name = "tilde.tests.settings-view-model.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = TildeSettings(keyboard: defaults)
        func makeModel() -> TildeSettingsViewModel {
            TildeSettingsViewModel(
                appDelegate: nil,
                personalHistory: PersonalHistoryController(
                    store: EmptyPersonalHistoryStore(),
                    settings: settings
                ),
                settings: settings,
                deleteLocalOutcomeStores: {}
            )
        }

        makeModel().setScreenMemoryEnabled(false)
        // A later launch reads the user's explicit choice, not the default.
        let reopened = makeModel()
        #expect(!reopened.screenMemoryEnabled)

        reopened.setScreenMemoryEnabled(true)
        #expect(reopened.screenMemoryEnabled)
        #expect(settings.screenMemoryEnabled)
        #expect(makeModel().screenMemoryEnabled)
    }

    @Test("Screen Memory off is reported as needing attention, like a missing permission")
    func offCountsAsScreenAccessAttention() {
        let (model, _, _) = makeModel()
        model.setScreenMemoryEnabled(false)
        #expect(model.screenAccessNeedsAttention)
    }

    /// The honest-copy rule: with Screen Memory off Tilde answers every
    /// completion request with silence (`ScreenMemoryStatus.disabled`), so
    /// the caption must not soften that into "fewer suggestions".
    @Test("Toggle copy says Tilde cannot see the reply context and stops suggesting")
    func copyStatesTheRealConsequence() {
        let (model, _, _) = makeModel()

        let onCopy = model.screenMemoryExplanation
        #expect(onCopy.contains("replying to"))
        #expect(onCopy.contains("stops suggesting"))
        #expect(onCopy.contains("this Mac"))

        model.setScreenMemoryEnabled(false)
        let offCopy = model.screenMemoryExplanation
        #expect(offCopy != onCopy)
        #expect(offCopy.contains("cannot see what you are replying to"))
        #expect(offCopy.contains("not suggesting anything"))
        #expect(
            !ScreenMemoryStatus.evaluate(enabled: false, permissionGranted: true)
                .allowsSuggestions
        )
    }

    @Test("Both accept keys are written down for the user")
    func acceptKeyCopyNamesBothKeys() {
        #expect(TildeAcceptKeys.wordShortcut == "Tab")
        #expect(TildeAcceptKeys.wholeSuggestionShortcut == "~")
        #expect(TildeAcceptKeys.summary.contains("Tab accepts the next word"))
        #expect(TildeAcceptKeys.summary.contains("accepts the whole suggestion"))
        #expect(TildeAcceptKeys.wholeSuggestionKeyDescription.contains("above Tab"))
        #expect(TildeAcceptKeys.readySummary.contains(TildeAcceptKeys.summary))
    }

    @Test("Cloud Pause Thinker starts off, persists, notifies hooks, and uses honest copy")
    func cloudPauseThinkerToggleLifecycle() {
        let keyboardName = "tilde.tests.settings-vm-kb.\(UUID().uuidString)"
        let appName = "tilde.tests.settings-vm-app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        let settings = TildeSettings(keyboard: keyboard, app: app)

        var observedCallbacks: [Bool] = []
        var observedNotifications: [Bool] = []
        var observedBackends: [CloudPauseBackendChoice] = []
        var observedBackendNotifications: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .tildeCloudPauseThinkerEnabledDidChange,
            object: nil,
            queue: nil
        ) { notification in
            if let enabled = notification.userInfo?["enabled"] as? Bool {
                observedNotifications.append(enabled)
            }
        }
        let backendObserver = NotificationCenter.default.addObserver(
            forName: .tildeCloudPauseBackendDidChange,
            object: nil,
            queue: nil
        ) { notification in
            if let backend = notification.userInfo?["backend"] as? String {
                observedBackendNotifications.append(backend)
            }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            NotificationCenter.default.removeObserver(backendObserver)
        }

        let model = TildeSettingsViewModel(
            appDelegate: nil,
            personalHistory: PersonalHistoryController(
                store: EmptyPersonalHistoryStore(),
                settings: settings
            ),
            settings: settings,
            onCloudPauseThinkerEnabledChanged: { observedCallbacks.append($0) },
            onCloudPauseBackendChanged: { observedBackends.append($0) }
        )

        #expect(!model.cloudPauseThinkerEnabled)
        #expect(model.cloudPauseBackend == .antigravityHydrogen)
        #expect(model.privacySummaryText.contains("stay on this Mac"))
        #expect(model.cloudPauseThinkerExplanation.contains("100% local"))
        #expect(model.cloudPauseThinkerExplanation.contains("Antigravity"))
        #expect(model.cloudPauseThinkerExplanation.contains("Codex"))
        #expect(model.cloudPauseThinkerExplanation.contains("Transcripted"))
        #expect(model.cloudPauseThinkerExplanation.contains("500 ms"))
        #expect(model.cloudPauseThinkerExplanation.contains("background reply preparation"))
        #expect(model.cloudPauseThinkerExplanation.contains("unanswered incoming message"))
        #expect(model.cloudPauseThinkerExplanation.contains("Secure Input"))

        model.setCloudPauseThinkerEnabled(true)
        #expect(model.cloudPauseThinkerEnabled)
        #expect(settings.cloudPauseThinkerEnabled)
        #expect(model.privacySummaryText.contains("Cloud Pause Thinker"))
        #expect(model.privacySummaryText.contains("Gemini 4 Hydrogen"))
        #expect(model.privacySummaryText.contains("background reply preparation"))
        #expect(model.privacySummaryText.contains("unanswered incoming message"))
        #expect(observedCallbacks == [true])
        #expect(observedNotifications == [true])

        model.setCloudPauseBackend(.antigravityNeon)
        #expect(model.cloudPauseBackend == .antigravityNeon)
        #expect(settings.cloudPauseBackend == .antigravityNeon)
        #expect(model.privacySummaryText.contains("Gemini 4 Neon"))
        #expect(observedBackends == [.antigravityNeon])
        #expect(observedBackendNotifications == ["antigravity-neon"])

        model.setCloudPauseBackend(.codexSol)
        #expect(model.cloudPauseBackend == .codexSol)
        #expect(settings.cloudPauseBackend == .codexSol)
        #expect(model.privacySummaryText.contains("GPT-6.2 Sol"))
        #expect(observedBackends == [.antigravityNeon, .codexSol])
        #expect(observedBackendNotifications == ["antigravity-neon", "codex-sol"])

        let reopened = TildeSettingsViewModel(
            appDelegate: nil,
            personalHistory: PersonalHistoryController(
                store: EmptyPersonalHistoryStore(),
                settings: settings
            ),
            settings: settings
        )
        #expect(reopened.cloudPauseThinkerEnabled)
        #expect(reopened.cloudPauseBackend == .codexSol)

        model.setCloudPauseThinkerEnabled(false)
        #expect(!model.cloudPauseThinkerEnabled)
        #expect(!settings.cloudPauseThinkerEnabled)
        #expect(observedCallbacks == [true, false])
        #expect(observedNotifications == [true, false])
    }
}

/// The smallest store that satisfies the protocol: the view model only ever
/// asks it for a size, and nothing in these tests writes history.
private actor EmptyPersonalHistoryStore: PersonalHistoryStore {
    nonisolated let location = URL(fileURLWithPath: "/dev/null")

    @discardableResult
    func append(
        _ events: [PersonalHistoryEvent],
        checkpoint: PersonalNextWordStoredCheckpoint?
    ) async throws -> Int64 { 0 }

    func loadReplay(maximumBytes: Int64) async throws -> PersonalHistoryReplay {
        PersonalHistoryReplay(records: [], checkpoint: nil)
    }

    func saveTrainedModel(_ model: PersonalNextWordStoredModel) async throws {}

    func deleteAll() async throws {}

    func summary() async throws -> PersonalHistorySummary {
        PersonalHistorySummary(location: location, approximateBytes: 0)
    }
}
