import TildeCore
import Foundation

enum CloudPauseBackendChoice: String, CaseIterable, Identifiable, Sendable {
    case antigravityHydrogen = "antigravity-hydrogen"
    case antigravityNeon = "antigravity-neon"
    /// Gemini 3.8 Flash through the same isolated Antigravity ACP client.
    case antigravityFlash = "antigravity-flash"
    /// Claude Sonnet 5.5 through the same isolated Antigravity ACP client
    /// (measured 2026-11-27: ~0.7 s first word, ~1.6 s full reply on a
    /// synthetic empty-cursor prompt vs ~2.9 s / ~3.2 s for Hydrogen).
    case antigravitySonnet = "antigravity-sonnet"
    case codexSol = "codex-sol"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .antigravityHydrogen: "Gemini 4 Hydrogen (Google · Fast)"
        case .antigravityNeon: "Gemini 4 Neon (Google · Writer)"
        case .antigravityFlash: "Gemini 3.8 Flash (Google · Quick)"
        case .antigravitySonnet: "Claude Sonnet 5.5 (via Antigravity · Fastest)"
        case .codexSol: "GPT-6.2 Sol (OpenAI Codex)"
        }
    }

    /// The model alone, for one-line menu text where `displayName`'s own
    /// parenthetical would nest inside another.
    var shortName: String {
        switch self {
        case .antigravityHydrogen: "Gemini 4 Hydrogen"
        case .antigravityNeon: "Gemini 4 Neon"
        case .antigravityFlash: "Gemini 3.8 Flash"
        case .antigravitySonnet: "Claude Sonnet 5.5"
        case .codexSol: "GPT-6.2 Sol"
        }
    }
}

/// Every menu setting, the process that owns it, and its default.
///
/// The keyboard is a separate process, so its settings must be written to the
/// InlineGhost settings shared with the keyboard process.
struct TildeSettings {
    enum AppKey: String {
        case launchAtLogin = "LaunchAtLoginEnabled"
        case setupVersion = "SetupVersion"
        case screenRecordingRequested = "ScreenRecordingRequested"
        case accessibilityRequested = "AccessibilityRequested"
        case localOCREvaluation = "LocalOCREvaluationEnabled"
        case cloudPauseThinkerEnabled = "CloudPauseThinkerEnabled"
        case cloudPauseBackend = "CloudPauseBackend"
        case replyLabCaptureEnabled = "ReplyLabCaptureEnabled"
        case cloudPauseSendsPersonalVoice = "CloudPauseSendsPersonalVoice"
        case cloudPauseSendsRichContext = "CloudPauseSendsRichContext"
        case instructedReplySoundsEnabled = "InstructedReplySoundsEnabled"
        case instructedReplyVoiceEnabled = "InstructedReplyVoiceEnabled"
    }

    static let currentSetupVersion = 2

    enum KeyboardKey: String {
        case suggestions = "GhostSuggestionsEnabled"
        case pausedUntil = "GhostPausedUntil"
        case personalHistory = "PersonalHistoryEnabled"
        case personalHistoryExcludedApps = "PersonalHistoryExcludedApps"
        case personalHistoryIdentifier = "PersonalHistoryIdentifier"
        case personalHistoryConsentIdentifier = "PersonalHistoryConsentIdentifier"
        case personalNextWordExperimentIdentifier = "PersonalNextWordExperimentIdentifier"
        case screenMemoryEnabled = "ScreenMemoryEnabled"
        case incrementalOCREnabled = "IncrementalOCREnabled"
        case h01BlockRandomization = "H01BlockRandomizationEnabled"
    }

    static let keyboardSuiteName = PersonalHistorySettingsContract.keyboardSuiteName

    private let keyboard: UserDefaults
    private let app: UserDefaults

    init(
        keyboard: UserDefaults? = UserDefaults(suiteName: TildeSettings.keyboardSuiteName),
        app: UserDefaults = .standard
    ) {
        self.keyboard = keyboard ?? .standard
        self.app = app
    }

    var launchAtLoginEnabled: Bool {
        get { app.object(forKey: AppKey.launchAtLogin.rawValue) as? Bool ?? true }
        nonmutating set { app.set(newValue, forKey: AppKey.launchAtLogin.rawValue) }
    }

    var setupVersion: Int {
        get { app.integer(forKey: AppKey.setupVersion.rawValue) }
        nonmutating set { app.set(newValue, forKey: AppKey.setupVersion.rawValue) }
    }

    var screenRecordingRequested: Bool {
        get { app.bool(forKey: AppKey.screenRecordingRequested.rawValue) }
        nonmutating set { app.set(newValue, forKey: AppKey.screenRecordingRequested.rawValue) }
    }

    /// Whether the one-time Accessibility (exact screen text) prompt has
    /// been shown. The menu can always ask again; launch asks once.
    var accessibilityRequested: Bool {
        get { app.bool(forKey: AppKey.accessibilityRequested.rawValue) }
        nonmutating set { app.set(newValue, forKey: AppKey.accessibilityRequested.rawValue) }
    }

    /// Development-only paired OCR corpus. Unlike product flags, this is
    /// deliberately off when absent because enabling it persists raw visible
    /// text and runs an additional full-frame OCR reference pass.
    var localOCREvaluationEnabled: Bool {
        get { app.bool(forKey: AppKey.localOCREvaluation.rawValue) }
        nonmutating set { app.set(newValue, forKey: AppKey.localOCREvaluation.rawValue) }
    }

    /// Opt-in Cloud Pause Thinker (selected local Antigravity ACP or Codex CLI
    /// subscription + local Transcripted embeddings on empty actionable replies
    /// and 500 ms silent pauses). Strictly OFF by default so fresh installs
    /// remain 100% local with zero external network egress.
    var cloudPauseThinkerEnabled: Bool {
        get { app.object(forKey: AppKey.cloudPauseThinkerEnabled.rawValue) as? Bool ?? false }
        nonmutating set { app.set(newValue, forKey: AppKey.cloudPauseThinkerEnabled.rawValue) }
    }

    /// Owner-approved Reply Lab answer key: when on, every served reply
    /// (cloud or local), every cloud attempt that showed nothing, what the
    /// writer did with each, and every message the writer sent are saved,
    /// scrubbed, to one local owner-only file (`ReplyLabStore`). Independent
    /// of Cloud Pause Thinker. Strictly OFF by default.
    var replyLabCaptureEnabled: Bool {
        get { app.object(forKey: AppKey.replyLabCaptureEnabled.rawValue) as? Bool ?? false }
        nonmutating set { app.set(newValue, forKey: AppKey.replyLabCaptureEnabled.rawValue) }
    }

    /// Owner-approved opt-in: include the writer's own past messages
    /// (Personal History voice examples, scrubbed) in Cloud Pause prompts.
    /// Strictly OFF by default; has no effect unless Cloud Pause Thinker and
    /// Personal History are both on.
    var cloudPauseSendsPersonalVoice: Bool {
        get { app.object(forKey: AppKey.cloudPauseSendsPersonalVoice.rawValue) as? Bool ?? false }
        nonmutating set { app.set(newValue, forKey: AppKey.cloudPauseSendsPersonalVoice.rawValue) }
    }

    /// Owner-approved opt-in: scrub every Cloud Pause prompt surface with
    /// `SecretRules.ScrubConfig.forPromptContext` instead of `.forPersistence`
    /// and stop stripping local file paths. Structured secrets (card numbers,
    /// IBANs, SSNs, API-key shapes, JWTs, and PEM keys) are still removed;
    /// emails, phone numbers, names, window titles, and local paths may be
    /// sent. Strictly OFF by default; has no effect unless Cloud Pause Thinker
    /// is on.
    var cloudPauseSendsRichContext: Bool {
        get { app.object(forKey: AppKey.cloudPauseSendsRichContext.rawValue) as? Bool ?? false }
        nonmutating set { app.set(newValue, forKey: AppKey.cloudPauseSendsRichContext.rawValue) }
    }

    /// Owner-requested sound effects for the `@@` instructed-reply workflow
    /// (played by the keyboard). ON by default, but stamped to the keyboard
    /// as on only while Cloud Pause Thinker is also on. Ghost-suggestion
    /// accept sounds remain banned; this covers only `@@`.
    var instructedReplySoundsEnabled: Bool {
        get { app.object(forKey: AppKey.instructedReplySoundsEnabled.rawValue) as? Bool ?? true }
        nonmutating set { app.set(newValue, forKey: AppKey.instructedReplySoundsEnabled.rawValue) }
    }

    /// The `@@` voice option ("Talk to @@"): a bare `@@` + Return listens
    /// through the microphone and an on-device transcript becomes the
    /// instruction. Strictly OFF by default, and effective only while Cloud
    /// Pause Thinker is on. Audio never leaves the Mac and is never saved.
    var instructedReplyVoiceEnabled: Bool {
        get { app.object(forKey: AppKey.instructedReplyVoiceEnabled.rawValue) as? Bool ?? false }
        nonmutating set { app.set(newValue, forKey: AppKey.instructedReplyVoiceEnabled.rawValue) }
    }

    /// Selected Tier-2 Cloud Pause Thinker backend when opt-in Cloud Pause
    /// Thinker is enabled. Defaults to Google Gemini 4 Hydrogen via local
    /// Antigravity ACP. Has zero effect while `cloudPauseThinkerEnabled == false`.
    var cloudPauseBackend: CloudPauseBackendChoice {
        get {
            guard let raw = app.string(forKey: AppKey.cloudPauseBackend.rawValue),
                  let choice = CloudPauseBackendChoice(rawValue: raw) else {
                return .antigravityHydrogen
            }
            return choice
        }
        nonmutating set {
            app.set(newValue.rawValue, forKey: AppKey.cloudPauseBackend.rawValue)
        }
    }

    var suggestionsEnabled: Bool {
        get { flag(.suggestions) }
        nonmutating set { keyboard.set(newValue, forKey: KeyboardKey.suggestions.rawValue) }
    }

    var personalHistoryEnabled: Bool {
        get { keyboard.bool(forKey: KeyboardKey.personalHistory.rawValue) }
        nonmutating set { keyboard.set(newValue, forKey: KeyboardKey.personalHistory.rawValue) }
    }

    var personalHistoryExcludedApps: Set<String> {
        get {
            Set(PersonalHistoryCapturePolicy.normalizedExcludedApps(
                keyboard.stringArray(forKey: KeyboardKey.personalHistoryExcludedApps.rawValue) ?? []
            ))
        }
        nonmutating set {
            keyboard.set(
                PersonalHistoryCapturePolicy.normalizedExcludedApps(newValue),
                forKey: KeyboardKey.personalHistoryExcludedApps.rawValue
            )
        }
    }

    var personalHistoryIdentifier: String? {
        get {
            guard let value = keyboard.string(forKey: KeyboardKey.personalHistoryIdentifier.rawValue),
                  PersonalHistoryEvent.validIdentifier(value) else { return nil }
            return value
        }
        nonmutating set {
            keyboard.set(newValue, forKey: KeyboardKey.personalHistoryIdentifier.rawValue)
        }
    }

    var personalHistoryConsentIdentifier: String? {
        get {
            guard let value = keyboard.string(
                forKey: KeyboardKey.personalHistoryConsentIdentifier.rawValue
            ), PersonalHistoryEvent.validIdentifier(value) else { return nil }
            return value
        }
        nonmutating set {
            keyboard.set(newValue, forKey: KeyboardKey.personalHistoryConsentIdentifier.rawValue)
        }
    }

    var personalNextWordExperimentIdentifier: String? {
        get {
            guard let value = keyboard.string(
                forKey: KeyboardKey.personalNextWordExperimentIdentifier.rawValue
            ), PersonalHistoryEvent.validIdentifier(value) else { return nil }
            return value
        }
        nonmutating set {
            keyboard.set(newValue, forKey: KeyboardKey.personalNextWordExperimentIdentifier.rawValue)
        }
    }

    /// The covenant's master toggle. On by default (2026-08-16 owner
    /// directive: Screen Memory is a first-class, required-permission
    /// feature, not an exotic opt-in) — like every other flag in this file,
    /// a fresh install with no persisted key reads `flag()`'s default of
    /// `true`. An existing install that explicitly turned this off keeps
    /// that choice: this changes the DEFAULT for installs that never set the
    /// key, not a forced flip of anyone's saved preference. Exclusions are
    /// deliberately NOT a separate key: the covenant requires them shared
    /// with Personal History, so callers read `personalHistoryExcludedApps`
    /// for both features.
    var screenMemoryEnabled: Bool {
        get { flag(.screenMemoryEnabled) }
        nonmutating set { keyboard.set(newValue, forKey: KeyboardKey.screenMemoryEnabled.rawValue) }
    }

    /// Experiment arm for "OCR only the changed screen region" (2026-08-19):
    /// ON by default, same `flag()`/`screenMemoryEnabled`-style default-true
    /// semantics — a fresh install with no persisted key reads the default,
    /// an existing install's explicit choice persists. Setting this `false`
    /// restores today's always-full-OCR behavior exactly: `ScreenCaptureService`
    /// skips the luminance-grid sampling and `CaptureChangeDetector` entirely
    /// when this reads false, rather than merely ignoring their output, so
    /// disabling the experiment costs nothing extra either. `ocrScope` on
    /// `screen-capture-completed` is this experiment's measurement
    /// instrument regardless of which arm is live.
    /// Off by default since 2026-08-23: with `.fast` OCR a full window read
    /// costs ~10-30ms, and the region merge kept stale lines from a
    /// previous conversation alive (a chat about a calendar leaked
    /// "calendar link" into a reply about a lease). An explicit choice
    /// still persists either way.
    var incrementalOCREnabled: Bool {
        get { keyboard.object(forKey: KeyboardKey.incrementalOCREnabled.rawValue) as? Bool ?? false }
        nonmutating set { keyboard.set(newValue, forKey: KeyboardKey.incrementalOCREnabled.rawValue) }
    }

    /// H01 (three visible words vs eight) block-randomization harness.
    /// Owner-visible in the Model Preview menu only, and OFF unless the owner
    /// turns it on: H01 is a Stage 1 experiment and Stage 0 has not closed.
    /// While it is off, the input method sends no arm and the completion
    /// stack keeps the profile's own visible-word cap.
    var h01BlockRandomizationEnabled: Bool {
        get { H01BlockRandomization.isEnabled(keyboard) }
        nonmutating set { H01BlockRandomization.setEnabled(newValue, in: keyboard) }
    }

    var pausedUntil: Date? {
        let stamp = keyboard.double(forKey: KeyboardKey.pausedUntil.rawValue)
        guard stamp > 0 else { return nil }
        let date = Date(timeIntervalSince1970: stamp)
        return date > Date() ? date : nil
    }

    func pause(for interval: TimeInterval, now: Date = Date()) {
        keyboard.set(
            now.addingTimeInterval(interval).timeIntervalSince1970,
            forKey: KeyboardKey.pausedUntil.rawValue
        )
    }

    func resume() {
        keyboard.set(0, forKey: KeyboardKey.pausedUntil.rawValue)
    }

    private func flag(_ key: KeyboardKey) -> Bool {
        keyboard.object(forKey: key.rawValue) as? Bool ?? true
    }
}
