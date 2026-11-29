import Foundation
import Testing
@testable import TildeApp

@Suite("Tilde settings")
struct TildeSettingsTests {
    private func makeSettings() -> (TildeSettings, UserDefaults) {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        return (TildeSettings(keyboard: keyboard), keyboard)
    }

    @Test("Fresh keyboard settings enable suggestions")
    func absentKeysUseProductDefaults() {
        let (settings, _) = makeSettings()
        #expect(settings.suggestionsEnabled)
        #expect(settings.pausedUntil == nil)
        #expect(!settings.personalHistoryEnabled)
        #expect(settings.personalHistoryExcludedApps.isEmpty)
        // 2026-08-16 owner directive: Screen Memory is a first-class,
        // required-permission feature, not an opt-in — a fresh install with
        // no persisted key must read ON, same as every other product
        // default in this file (`suggestionsEnabled` above).
        #expect(settings.screenMemoryEnabled)
        // 2026-08-23: incremental (region) OCR is OFF by default — with
        // fast OCR a full read is cheap, and the region merge leaked stale
        // lines from a previous conversation.
        #expect(!settings.incrementalOCREnabled)
    }

    @Test("Launch at login defaults on and preserves an explicit choice")
    func launchAtLoginPreference() {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let appName = "tilde.tests.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        let settings = TildeSettings(keyboard: keyboard, app: app)

        #expect(settings.launchAtLoginEnabled)
        settings.launchAtLoginEnabled = false
        #expect(!settings.launchAtLoginEnabled)
        #expect(app.object(forKey: "LaunchAtLoginEnabled") as? Bool == false)
    }

    @Test("Setup progress stays in the app defaults domain")
    func setupProgress() {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let appName = "tilde.tests.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        let settings = TildeSettings(keyboard: keyboard, app: app)

        #expect(settings.setupVersion == 0)
        #expect(!settings.screenRecordingRequested)
        settings.setupVersion = TildeSettings.currentSetupVersion
        settings.screenRecordingRequested = true

        #expect(app.integer(forKey: "SetupVersion") == TildeSettings.currentSetupVersion)
        #expect(app.bool(forKey: "ScreenRecordingRequested"))
        #expect(keyboard.object(forKey: "SetupVersion") == nil)
    }

    @Test("Raw OCR evaluation defaults off and stays in the app domain")
    func localOCREvaluationPreference() {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let appName = "tilde.tests.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        let settings = TildeSettings(keyboard: keyboard, app: app)

        #expect(!settings.localOCREvaluationEnabled)
        settings.localOCREvaluationEnabled = true
        #expect(settings.localOCREvaluationEnabled)
        #expect(app.object(forKey: "LocalOCREvaluationEnabled") as? Bool == true)
        #expect(keyboard.object(forKey: "LocalOCREvaluationEnabled") == nil)
    }

    @Test("Cloud Pause Thinker strictly defaults off and persists in the app domain")
    func cloudPauseThinkerPreference() {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let appName = "tilde.tests.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        let settings = TildeSettings(keyboard: keyboard, app: app)

        #expect(!settings.cloudPauseThinkerEnabled)
        #expect(app.object(forKey: "CloudPauseThinkerEnabled") == nil)

        settings.cloudPauseThinkerEnabled = true
        #expect(settings.cloudPauseThinkerEnabled)
        #expect(app.object(forKey: "CloudPauseThinkerEnabled") as? Bool == true)
        #expect(keyboard.object(forKey: "CloudPauseThinkerEnabled") == nil)

        settings.cloudPauseThinkerEnabled = false
        #expect(!settings.cloudPauseThinkerEnabled)
        #expect(app.object(forKey: "CloudPauseThinkerEnabled") as? Bool == false)
    }

    @Test("Cloud Pause backend defaults to Gemini 4 Hydrogen and persists in the app domain")
    func cloudPauseBackendPreference() {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let appName = "tilde.tests.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        let settings = TildeSettings(keyboard: keyboard, app: app)

        #expect(CloudPauseBackendChoice.allCases == [
            .antigravityHydrogen, .antigravityNeon, .antigravityFlash, .antigravitySonnet, .codexSol,
        ])
        #expect(CloudPauseBackendChoice(rawValue: "antigravity-flash") == .antigravityFlash)
        #expect(CloudPauseBackendChoice(rawValue: "antigravity-sonnet") == .antigravitySonnet)
        #expect(settings.cloudPauseBackend == .antigravityHydrogen)
        #expect(app.object(forKey: "CloudPauseBackend") == nil)
        #expect(!settings.cloudPauseThinkerEnabled)

        settings.cloudPauseBackend = .antigravityNeon
        #expect(settings.cloudPauseBackend == .antigravityNeon)
        #expect(app.string(forKey: "CloudPauseBackend") == "antigravity-neon")
        #expect(keyboard.object(forKey: "CloudPauseBackend") == nil)

        settings.cloudPauseBackend = .codexSol
        #expect(settings.cloudPauseBackend == .codexSol)
        #expect(app.string(forKey: "CloudPauseBackend") == "codex-sol")

        // Unknown persisted raw value safely falls back to Gemini 4 Hydrogen.
        app.set("unknown-backend", forKey: "CloudPauseBackend")
        #expect(settings.cloudPauseBackend == .antigravityHydrogen)

        #expect(CloudPauseBackendChoice.antigravityNeon.displayName == "Gemini 4 Neon (Google · Writer)")
        #expect(CloudPauseBackendChoice.antigravityHydrogen.displayName == "Gemini 4 Hydrogen (Google · Fast)")
        #expect(!CloudPauseBackendChoice.antigravityHydrogen.displayName.contains("~1.1s"))
        #expect(CloudPauseBackendChoice.codexSol.displayName == "GPT-6.2 Sol (OpenAI Codex)")
        #expect(CloudPauseBackendChoice.antigravityFlash.displayName == "Gemini 3.8 Flash (Google · Quick)")
        #expect(CloudPauseBackendChoice.antigravitySonnet.displayName == "Claude Sonnet 5.5 (via Antigravity · Fastest)")
    }

    @Test("Each CloudPauseBackendChoice maps to its confirmed Antigravity model id (or nil for Codex)")
    func cloudPauseBackendModelMapping() {
        let expected: [CloudPauseBackendChoice: String?] = [
            .antigravityHydrogen: "gemini-4-hydrogen",
            .antigravityNeon: "gemini-4-neon",
            .antigravityFlash: "gemini-3.8-flash",
            .antigravitySonnet: "claude-sonnet-5-5",
            .codexSol: nil,
        ]
        #expect(Set(expected.keys) == Set(CloudPauseBackendChoice.allCases))
        for choice in CloudPauseBackendChoice.allCases {
            #expect(AppDelegate.antigravityModelIdentifier(for: choice) == expected[choice]!)
        }
    }

    @Test("Incremental OCR's toggle lands in the keyboard domain, off by default, explicitly settable either way")
    func incrementalOCRToggle() {
        let (settings, keyboard) = makeSettings()
        #expect(!settings.incrementalOCREnabled)
        settings.incrementalOCREnabled = true
        #expect(settings.incrementalOCREnabled)
        #expect(keyboard.object(forKey: "IncrementalOCREnabled") as? Bool == true)
        settings.incrementalOCREnabled = false
        #expect(!settings.incrementalOCREnabled)
    }

    @Test("An existing install that explicitly turned incremental OCR off keeps that choice")
    func incrementalOCRExplicitOffPersists() {
        let (settings, keyboard) = makeSettings()
        keyboard.set(false, forKey: "IncrementalOCREnabled")
        #expect(!settings.incrementalOCREnabled)
    }

    @Test("Screen Memory's toggle lands in the keyboard domain, on by default, explicitly settable either way")
    func screenMemoryToggle() {
        let (settings, keyboard) = makeSettings()
        #expect(settings.screenMemoryEnabled)
        settings.screenMemoryEnabled = false
        #expect(!settings.screenMemoryEnabled)
        #expect(keyboard.object(forKey: "ScreenMemoryEnabled") as? Bool == false)
        settings.screenMemoryEnabled = true
        #expect(settings.screenMemoryEnabled)
    }

    @Test("An existing install that explicitly turned Screen Memory off keeps that choice — the changed default only affects fresh installs with no persisted key")
    func screenMemoryExplicitOffPersists() {
        let (settings, keyboard) = makeSettings()
        keyboard.set(false, forKey: "ScreenMemoryEnabled")
        #expect(!settings.screenMemoryEnabled)
    }

    @Test("Screen Memory shares its exclusion list with Personal History, per the covenant")
    func screenMemorySharesPersonalHistoryExclusions() {
        let (settings, _) = makeSettings()
        settings.personalHistoryExcludedApps = ["com.1password.1password"]
        // There is deliberately no separate `screenMemoryExcludedApps` —
        // Screen Memory reads the same set.
        #expect(settings.personalHistoryExcludedApps == ["com.1password.1password"])
    }

    @Test("Personal History controls stay in the keyboard domain")
    func personalHistorySettings() {
        let (settings, keyboard) = makeSettings()
        settings.personalHistoryEnabled = true
        settings.personalHistoryExcludedApps = ["com.example.Editor", "bad value"]
        settings.personalNextWordExperimentIdentifier = "experiment-id"

        #expect(settings.personalHistoryEnabled)
        #expect(settings.personalHistoryExcludedApps == ["com.example.Editor"])
        #expect(keyboard.object(forKey: "PersonalHistoryEnabled") as? Bool == true)
        #expect(keyboard.stringArray(forKey: "PersonalHistoryExcludedApps") == ["com.example.Editor"])
        #expect(settings.personalNextWordExperimentIdentifier == "experiment-id")
    }

    @Test("Keyboard settings stay in the keyboard defaults domain")
    func keyboardSettingsLandInKeyboardDomain() {
        let (settings, keyboard) = makeSettings()
        settings.suggestionsEnabled = false

        #expect(keyboard.object(forKey: "GhostSuggestionsEnabled") as? Bool == false)
    }

    @Test("Pause expires and resume clears it")
    func pauseLifecycle() {
        let (settings, keyboard) = makeSettings()
        settings.pause(for: 3600)
        #expect(settings.pausedUntil != nil)
        settings.resume()
        #expect(settings.pausedUntil == nil)

        keyboard.set(
            Date().addingTimeInterval(-60).timeIntervalSince1970,
            forKey: "GhostPausedUntil"
        )
        #expect(settings.pausedUntil == nil)
    }

    @Test("Settings describes the external Gemma 4 E2B model and formats progress")
    func modelPresentation() {
        #expect(TildeModelPresentation.name == "Gemma 4 E2B")
        #expect(TildeModelPresentation.approximateSize == "about 3.43 GB")
        #expect(TildeModelPresentation.description.contains("Gemma 4 E2B"))

        let progress = TildeModelDownloadProgress(
            receivedBytes: 640_000_000,
            totalBytes: 3_430_000_000
        )
        #expect(progress.fraction != nil)
        #expect(progress.fraction! > 0.18)
        #expect(progress.fraction! < 0.19)
        #expect(progress.detail.contains("of"))
    }
}

extension TildeSettingsTests {
    @Test("Rich-context cloud scrubbing is strictly OFF by default and lives in the app defaults domain")
    func cloudPauseSendsRichContextDefaultsOff() {
        let keyboardName = "tilde.tests.keyboard.\(UUID().uuidString)"
        let appName = "tilde.tests.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardName)!
        let app = UserDefaults(suiteName: appName)!
        keyboard.removePersistentDomain(forName: keyboardName)
        app.removePersistentDomain(forName: appName)
        defer {
            keyboard.removePersistentDomain(forName: keyboardName)
            app.removePersistentDomain(forName: appName)
        }
        let settings = TildeSettings(keyboard: keyboard, app: app)

        #expect(!settings.cloudPauseSendsRichContext)
        #expect(app.object(forKey: "CloudPauseSendsRichContext") == nil)
        settings.cloudPauseSendsRichContext = true
        #expect(settings.cloudPauseSendsRichContext)
        #expect(app.object(forKey: "CloudPauseSendsRichContext") as? Bool == true)
        #expect(keyboard.object(forKey: "CloudPauseSendsRichContext") == nil)
        settings.cloudPauseSendsRichContext = false
        #expect(!settings.cloudPauseSendsRichContext)
    }
}
