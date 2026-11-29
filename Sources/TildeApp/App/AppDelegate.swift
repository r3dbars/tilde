import AppKit
import Carbon.HIToolbox.Events
import TildeCore
import CoreGraphics
import ServiceManagement

enum TildeLaunchMode: Equatable {
    case production
    case releaseProof

    init?(arguments: [String]) {
        switch Array(arguments.dropFirst()) {
        case []: self = .production
        case ["--release-proof"]: self = .releaseProof
        default: return nil
        }
    }

    var allowsDailyDriverMutation: Bool { self == .production }

    var llamaServerPort: Int {
        switch self {
        case .production: TildeProductProfile.current.llamaServerPort
        case .releaseProof: 17_873
        }
    }
}

enum TildeInvocation: Equatable {
    case application(TildeLaunchMode)
    case personalBrainStatusJSON
    case replayEvalJSON(limit: Int)
    case redactionEvalJSON(corpusPath: String)

    init?(arguments: [String]) {
        let rest = Array(arguments.dropFirst())
        if rest.isEmpty { self = .application(.production); return }
        if rest == ["--release-proof"] { self = .application(.releaseProof); return }
        if rest == ["--personal-brain-status-json"] { self = .personalBrainStatusJSON; return }
        if rest == ["--replay-eval-json"] {
            self = .replayEvalJSON(limit: PersonalReplayEval.defaultLimit)
            return
        }
        if rest.count == 3, rest[0] == "--replay-eval-json", rest[1] == "--limit",
           let limit = Int(rest[2]), limit > 0 {
            self = .replayEvalJSON(limit: limit)
            return
        }
        if rest.count == 2, rest[0] == "--redaction-eval-json" {
            self = .redactionEvalJSON(corpusPath: rest[1])
            return
        }
        return nil
    }
}

/// Tilde's brain-caretaker. The product is the InlineGhostIME input
/// method; this app exists to run its engines and utilities:
///   - GhostBrainServerHost: the unix socket the keyboard talks to
///   - LlamaServerProcessHost + LlamaCompletionEngine: the Gemma engine
///   - GhostKeyboardInstallerHost: installs/updates the keyboard itself
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let launchMode: TildeLaunchMode
    private let activeProductionModel: TildeModelChoice?
    private let activePreviewModel: PreviewModelChoice?
    private let completionProductProfile: TildeProductProfile
    let effectiveConfiguration: TildeEffectiveConfiguration
    private let modelManager: ModelManager
    private let llamaServerHost: LlamaServerProcessHost
    /// Keeps the frontmost app's register scaffold — and focused window's
    /// classified scene block — warm in the helper's prompt cache so the first
    /// suggestion after launch, a helper restart, or a thread switch pays only
    /// for the field text.
    private lazy var scaffoldPrewarmer = ScaffoldPrewarmer(
        baseURL: llamaServerHost.baseURL,
        apiKey: llamaServerHost.apiKey,
        verifyHelperReady: { [llamaServerHost] in await llamaServerHost.isReadyForCompletion() },
        scenePrewarmGate: Self.suggestionsGate,
        customScaffoldProvider: Self.personalVoiceScaffoldProvider(for: personalHistoryController)
    )
    private lazy var personalHistoryController = PersonalHistoryController()
    private lazy var statusMenuHost = StatusMenuHost(
        appDelegate: self,
        personalHistory: personalHistoryController
    )
    private let ghostKeyboardInstallerHost = GhostKeyboardInstallerHost()
    private var keyboardInstallResult: GhostKeyboardInstallerHost.KeyboardInstallResult?
    private var setupWindow: TildeSetupWindowController?
    private var setupLaunchTimer: Timer?
    private var modelPreparationTask: Task<Void, Never>?

    // Screen Memory: normal capture state remains memory-only. Development
    // builds may persist an explicitly enabled, bounded raw OCR evaluation
    // corpus through LocalOCREvaluationStore. On by default per the
    // 2026-08-16 owner directive making Screen Memory a first-class,
    // required-permission feature rather than an opt-in. `enabled` reads
    // TildeSettings live on every trigger, so flipping the menu toggle off
    // takes effect on the very next trigger with nothing to keep in sync.
    // `excludedApps` is the SAME list Personal History uses, per the
    // covenant's "shared with Personal History" requirement.
    private lazy var screenCaptureService = ScreenCaptureService(
        enabled: { TildeSettings().screenMemoryEnabled },
        excludedApps: { TildeSettings().personalHistoryExcludedApps }
    )
    private var frontmostAppObserver: NSObjectProtocol?
    /// The most recent app that was frontmost and is not Tilde itself, kept
    /// so the menu can offer "Ignore <App>" for what the user was actually
    /// writing in. Clicking the status item activates Tilde, so by the time
    /// the menu opens `NSWorkspace.frontmostApplication` is Tilde and this
    /// is the only honest answer. Identity only — bundle identifier and the
    /// app's own display name. Window titles are never read or stored.
    private var lastForegroundApplication: ForegroundApplication?
    // Backstop for `frontmostAppObserver`: NSWorkspace only tells us when a
    // DIFFERENT app becomes frontmost, never when the focused window changes
    // within the SAME app (e.g. Cmd+`, clicking a different document window,
    // a new tab-window). This timer polls the true frontmost window's
    // identity — no new permission needed, `CGWindowListCopyWindowInfo`'s
    // layer/pid/window-number fields are unrestricted — and fires the same
    // window-changed trigger on any change, cross- or same-app alike.
    private var windowIdentityPollTimer: Timer?
    private var lastFrontWindowIdentity: FrontWindowIdentity?

    private var hasInitializedCloudPauseCoordinator = false
    /// Strictly lazy Tier-2 Cloud Pause coordinator. Never instantiated while
    /// `CloudPauseThinkerEnabled == false` (the default) or in release-proof mode.
    /// Uses `manageSubprocess: false` so Tilde.app never spawns an unsigned
    /// embedding binary outside the signed bundle (opportunistically uses an
    /// existing loopback embedding server if present, otherwise <5 ms BM25).
    private lazy var cloudPauseCoordinator: CloudPauseCoordinator = {
        hasInitializedCloudPauseCoordinator = true
        return CloudPauseCoordinator(
            isEnabled: Self.cloudPauseGate,
            screenMemoryEnabled: Self.screenMemoryToggleGate,
            backendProvider: Self.cloudPauseBackend,
            memoryStore: LocalTranscriptedMemoryStore(
                embeddingClient: LocalLlamaEmbeddingClient(
                    configuration: LocalLlamaEmbeddingConfiguration(
                        enabled: true,
                        manageSubprocess: false
                    )
                )
            ),
            clientFactory: { choice in
                Self.makeCloudPauseClient(for: choice)
            },
            voiceScaffoldProvider: Self.cloudPauseVoiceScaffoldProvider(for: personalHistoryController)
        )
    }()

    /// Owner-approved opt-in only: the writer's own past messages as style
    /// examples for Cloud Pause prompts. Returns nothing unless
    /// `CloudPauseSendsPersonalVoice`, Cloud Pause Thinker, and Personal
    /// History are all on.
    nonisolated static func makeCloudPauseVoiceScaffoldProvider(
        settingsProvider: @escaping @Sendable () -> TildeSettings = { TildeSettings() },
        scaffold: @escaping @Sendable (ContinuationRegister, String?) -> String?
    ) -> @Sendable (ContinuationRegister, String?) -> String? {
        { register, appBundleIdentifier in
            let settings = settingsProvider()
            guard settings.cloudPauseSendsPersonalVoice,
                  settings.cloudPauseThinkerEnabled,
                  settings.personalHistoryEnabled else { return nil }
            return scaffold(register, appBundleIdentifier)
        }
    }

    private nonisolated static func cloudPauseVoiceScaffoldProvider(
        for controller: PersonalHistoryController
    ) -> @Sendable (ContinuationRegister, String?) -> String? {
        makeCloudPauseVoiceScaffoldProvider(
            scaffold: personalVoiceScaffoldProvider(for: controller)
        )
    }

    nonisolated static func isReplyLabCaptureEnabled(settings: TildeSettings = TildeSettings()) -> Bool {
        ReplyLabStore.isCaptureAllowed(settings: settings)
    }

    // Phrase continuations go to the llama/Gemma engine. Mid-word completion
    // belongs only to the keyboard's system spell-checker path.
    private lazy var ghostBrainServerHost = GhostBrainServerHost(
        runtime: llamaServerHost,
        personalHistory: personalHistoryController,
        sceneProvider: Self.sceneProvider(for: screenCaptureService),
        targetProvider: Self.suggestionTargetProvider,
        // A bare activity pulse only — see GhostBrainServerHost's doc comment.
        onCompletionActivity: Self.completionActivityHandler(
            for: screenCaptureService,
            prewarmer: scaffoldPrewarmer
        ),
        onScreenMemoryEvent: Self.screenMemoryEventHandler(
            for: screenCaptureService,
            prewarmer: scaffoldPrewarmer,
            includesWindowTitle: completionProductProfile.includesWindowTitleInScene,
            readAheadHandler: launchMode == .production
                ? Self.cloudPauseReadAheadHandler(
                    for: self,
                    sceneSuggestionOptions: completionProductProfile.sceneSuggestionOptions
                )
                : nil
        ),
        suggestionsGate: Self.suggestionsGate,
        screenMemoryToggleGate: Self.screenMemoryToggleGate,
        personalSuggestionsGate: Self.personalSuggestionsGate,
        personalNextWordProvider: Self.personalNextWordProvider(for: personalHistoryController),
        personalBiasTermsProvider: Self.personalBiasTermsProvider(for: personalHistoryController),
        personalVoiceScaffoldProvider: Self.personalVoiceScaffoldProvider(for: personalHistoryController),
        personalPhraseMatchProvider: Self.personalPhraseMatchProvider(for: personalHistoryController),
        cloudPauseProvider: launchMode == .production
            ? Self.cloudPauseProvider(for: self)
            : nil,
        cloudPauseRejectionHandler: launchMode == .production
            ? Self.cloudPauseRejectionHandler(for: self)
            : nil,
        replyLabGenerationProvider: launchMode == .production
            ? Self.replyLabGenerationProvider
            : nil,
        replyLabServedRecorder: launchMode == .production
            ? Self.replyLabServedRecorder
            : nil,
        replyLabOutcomeRecorder: launchMode == .production
            ? Self.replyLabOutcomeRecorder
            : nil,
        replyLabAttemptRecorder: launchMode == .production
            ? Self.replyLabAttemptRecorder
            : nil,
        replyLabMessageRecorder: launchMode == .production
            ? Self.replyLabMessageRecorder
            : nil,
        replyLabDisabledHandler: launchMode == .production
            ? Self.replyLabDisabledHandler
            : nil,
        replyLabGate: launchMode == .production
            ? Self.replyLabGate
            : nil,
        cloudPauseGate: launchMode == .production
            ? Self.cloudPauseGate
            : nil,
        cloudPauseRichContextGate: launchMode == .production
            ? Self.cloudPauseRichContextGate
            : nil,
        instructedReplySoundsGate: launchMode == .production
            ? Self.instructedReplySoundsGate
            : nil,
        instructedReplyVoiceGate: launchMode == .production
            ? Self.instructedReplyVoiceGate
            : nil,
        instructedReplyEventHandler: launchMode == .production
            ? Self.instructedReplyEventHandler(for: self)
            : nil,
        excludedAppsProvider: { TildeSettings().personalHistoryExcludedApps },
        configuration: effectiveConfiguration,
        productProfile: completionProductProfile
    )

    @Sendable private nonisolated static func replyLabGenerationProvider() -> UInt64 {
        ReplyLabStore.shared.currentGeneration
    }

    @Sendable private nonisolated static func replyLabServedRecorder(
        _ record: ReplyLabServedRecord,
        expectedGeneration: UInt64?
    ) async {
        await ReplyLabStore.shared.recordServed(
            record,
            expectedGeneration: expectedGeneration
        )
    }

    @Sendable private nonisolated static func replyLabOutcomeRecorder(
        _ event: ReplyOutcomeEvent,
        expectedGeneration: UInt64?
    ) async {
        await ReplyLabStore.shared.recordOutcome(
            event,
            expectedGeneration: expectedGeneration
        )
    }

    @Sendable private nonisolated static func replyLabAttemptRecorder(
        _ record: ReplyLabAttemptRecord,
        expectedGeneration: UInt64?
    ) async {
        await ReplyLabStore.shared.recordAttempt(
            record,
            expectedGeneration: expectedGeneration
        )
    }

    @Sendable private nonisolated static func replyLabMessageRecorder(
        _ event: ReplyOutcomeEvent,
        scene: ScreenScene.Scene?,
        expectedGeneration: UInt64?
    ) async {
        await ReplyLabStore.shared.recordMessage(
            event,
            scene: scene,
            expectedGeneration: expectedGeneration
        )
    }

    @Sendable private nonisolated static func replyLabDisabledHandler() {
        ReplyLabStore.clearPendingOutcomes()
    }

    private nonisolated static func replyLabGate() -> Bool {
        Self.isReplyLabCaptureEnabled()
    }

    private nonisolated static func cloudPauseGate() -> Bool {
        TildeSettings().cloudPauseThinkerEnabled
    }

    /// Owner opt-in `CloudPauseSendsRichContext`, effective only while Cloud
    /// Pause Thinker is on.
    @Sendable private nonisolated static func cloudPauseRichContextGate() -> Bool {
        let settings = TildeSettings()
        return settings.cloudPauseThinkerEnabled && settings.cloudPauseSendsRichContext
    }

    /// The `InstructedReplySoundsEnabled` setting (default on); the host ANDs
    /// it with Cloud Pause before stamping it.
    @Sendable private nonisolated static func instructedReplySoundsGate() -> Bool {
        TildeSettings().instructedReplySoundsEnabled
    }

    /// The `InstructedReplyVoiceEnabled` setting (default off); the host ANDs
    /// it with Cloud Pause before stamping it or turning the microphone on.
    @Sendable private nonisolated static func instructedReplyVoiceGate() -> Bool {
        TildeSettings().instructedReplyVoiceEnabled
    }

    /// Text-free `@@` outcomes go to the menu bar (check / red dot /
    /// explainer) on the main actor. Nothing is persisted.
    private nonisolated static func instructedReplyEventHandler(
        for appDelegate: AppDelegate
    ) -> @Sendable (InstructedReplyEvent) -> Void {
        { [weak appDelegate] event in
            Task { @MainActor [weak appDelegate] in
                appDelegate?.statusMenuHost.recordInstructedReplyEvent(event)
            }
        }
    }

    private nonisolated static func cloudPauseBackend() -> CloudPauseBackendChoice {
        TildeSettings().cloudPauseBackend
    }

    /// Maps each Antigravity backend choice to its confirmed ACP model id, or
    /// `nil` for non-Antigravity backends (Codex).
    nonisolated static func antigravityModelIdentifier(
        for choice: CloudPauseBackendChoice
    ) -> String? {
        switch choice {
        case .antigravityHydrogen:
            return AntigravityCloudPauseClient.hydrogenModel
        case .antigravityNeon:
            return AntigravityCloudPauseClient.defaultModel
        case .antigravityFlash:
            return AntigravityCloudPauseClient.flashModel
        case .antigravitySonnet:
            return AntigravityCloudPauseClient.sonnetModel
        case .codexSol:
            return nil
        }
    }

    private nonisolated static func makeCloudPauseClient(
        for choice: CloudPauseBackendChoice
    ) -> any CloudPauseCompletionServing {
        let clientEnabled: @Sendable () -> Bool = {
            Self.cloudPauseGate() && Self.cloudPauseBackend() == choice
        }
        if let modelId = Self.antigravityModelIdentifier(for: choice) {
            return AntigravityCloudPauseClient(
                modelId: modelId,
                isEnabledProvider: clientEnabled
            )
        }
        return CodexCloudPauseClient(
            isEnabledProvider: clientEnabled
        )
    }

    private nonisolated static func cloudPauseProvider(
        for appDelegate: AppDelegate
    ) -> @Sendable (CloudPauseRequest) async -> CloudPauseProviderResponse? {
        { [weak appDelegate] request in
            guard Self.cloudPauseGate() else { return nil }
            guard let coordinator = await MainActor.run(body: { [weak appDelegate] in
                appDelegate?.cloudPauseCoordinator
            }) else { return nil }
            return await coordinator.complete(request)
        }
    }

    private nonisolated static func cloudPauseRejectionHandler(
        for appDelegate: AppDelegate
    ) -> @Sendable (CloudPauseRequest) async -> Void {
        { [weak appDelegate] request in
            guard let coordinator = await MainActor.run(body: { [weak appDelegate] () -> CloudPauseCoordinator? in
                guard let appDelegate, appDelegate.hasInitializedCloudPauseCoordinator else {
                    return nil
                }
                return appDelegate.cloudPauseCoordinator
            }) else { return }
            await coordinator.evictReadAhead(for: request)
        }
    }

    /// Strict fail-closed empty-cursor read-ahead prefetch hook fired from
    /// `prewarmFreshSceneIfAvailable` ONLY in `.production` mode. When Cloud
    /// Pause Thinker is ON and all privacy/actionability gates pass, this
    /// dispatches to `cloudPauseCoordinator.prefetchEmptyCursorIfNeeded(_:)`.
    /// Never instantiates `cloudPauseCoordinator` and performs zero work while
    /// `CloudPauseThinkerEnabled == false` (the default), in `.releaseProof`
    /// mode, when Screen Memory or Screen Recording permission is unavailable,
    /// during Secure Event Input, on excluded apps, or on sensitive,
    /// prompt-injection, suppressed, or non-actionable scenes.
    private nonisolated static func cloudPauseReadAheadHandler(
        for appDelegate: AppDelegate,
        sceneSuggestionOptions: SceneSuggestionPolicy.Options
    ) -> @Sendable (ScreenScene.Scene?, String?) -> Void {
        { [weak appDelegate] scene, bundleIdentifier in
            guard Self.cloudPauseGate(),
                  Self.screenMemoryToggleGate(),
                  Self.suggestionsGate(),
                  !IsSecureEventInputEnabled(),
                  let scene,
                  let bundleIdentifier,
                  PersonalHistoryEvent.validBundleIdentifier(bundleIdentifier) else {
                return
            }
            let configuredExcludedApps = TildeSettings().personalHistoryExcludedApps
            guard !DefaultExcludedApps.isExcluded(
                bundleIdentifier,
                configuredExcludedApps: configuredExcludedApps
            ) else {
                return
            }
            guard !SensitiveScenePolicy.isSensitive(scene: scene) else {
                return
            }
            // Same scrub mode as the live request path, so a read-ahead reply
            // and the prompt it came from match what a live turn would send.
            let richContext = Self.cloudPauseRichContextGate()
            guard let scrubbedScene = CloudPausePolicy.scrubScene(
                scene,
                config: CloudPausePromptBuilder.scrubConfig(richContext: richContext)
            ) else {
                return
            }
            let windowTitles = [scene.windowTitle, scrubbedScene.windowTitle]
                .compactMap { $0 }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !windowTitles.isEmpty,
               SceneSuggestionPolicy.suppressionReason(
                   scene: ScreenScene.Scene(
                       mode: .referencing,
                       conversationTurns: [],
                       referenceSnippets: windowTitles
                   ),
                   textBeforeCursor: nil,
                   options: sceneSuggestionOptions
               ) == .promptInjection {
                return
            }
            guard CloudPausePolicy.isActionableEmptyCursorScene(scrubbedScene),
                  CloudPausePolicy.emptyCursorSuppressionReason(
                      scene: scrubbedScene,
                      options: sceneSuggestionOptions
                  ) == nil else {
                return
            }

            let register = ContinuationRegister.following(
                scene: scene,
                hostBundleIdentifier: bundleIdentifier
            )
            let rawTitleDigest = CloudPausePolicy.emptyCursorTitleDigest(
                appBundleIdentifier: bundleIdentifier,
                windowTitle: scene.windowTitle
            )
            let request = CloudPauseRequest(
                kind: .emptyCursor,
                scrubbedContext: "",
                register: register,
                scrubbedScene: scrubbedScene,
                appBundleIdentifier: bundleIdentifier,
                fieldSessionIdentifier: nil,
                windowTitleDigest: rawTitleDigest,
                richContext: richContext
            )
            Task(priority: .utility) { [weak appDelegate] in
                guard Self.cloudPauseGate(),
                      Self.screenMemoryToggleGate(),
                      Self.suggestionsGate(),
                      !IsSecureEventInputEnabled() else {
                    return
                }
                guard let coordinator = await MainActor.run(body: { [weak appDelegate] in
                    appDelegate?.cloudPauseCoordinator
                }) else {
                    return
                }
                guard Self.cloudPauseGate(),
                      Self.screenMemoryToggleGate(),
                      Self.suggestionsGate(),
                      !IsSecureEventInputEnabled() else {
                    return
                }
                await coordinator.prefetchEmptyCursorIfNeeded(request)
            }
        }
    }

    /// Personalization has one product-level choice. When local Personal
    /// History is enabled, safe personal suggestions may be served; when it
    /// is disabled, neither learning nor personal serving runs.
    private nonisolated static func personalSuggestionsGate() -> Bool {
        let settings = TildeSettings()
        return settings.personalHistoryEnabled
    }

    /// `nonisolated` for the same reason `sceneProvider`/
    /// `completionActivityHandler` are: the closure captures and calls an
    /// actor-isolated method (`PersonalHistoryController.
    /// personalNextWordPrediction`) from inside a `@MainActor` lazy-var
    /// initializer. Per-app exclusions are enforced on the other side of
    /// this closure, inside the controller — see its doc comment.
    private nonisolated static func personalNextWordProvider(
        for controller: PersonalHistoryController
    ) -> @Sendable ([String], String?) async -> PersonalNextWordPrediction? {
        { tailWords, appBundleIdentifier in
            await controller.personalNextWordPrediction(
                afterTailWords: tailWords,
                appBundleIdentifier: appBundleIdentifier
            )
        }
    }

    private nonisolated static func personalBiasTermsProvider(
        for controller: PersonalHistoryController
    ) -> @Sendable ([String], String?) -> [WeightedBiasTerm] {
        { tailWords, appBundleIdentifier in
            controller.personalBiasTerms(
                afterTailWords: tailWords,
                appBundleIdentifier: appBundleIdentifier
            )
        }
    }

    private nonisolated static func personalVoiceScaffoldProvider(
        for controller: PersonalHistoryController
    ) -> @Sendable (ContinuationRegister, String?) -> String? {
        { register, appBundleIdentifier in
            controller.personalVoiceScaffold(
                for: register,
                appBundleIdentifier: appBundleIdentifier
            )
        }
    }

    private nonisolated static func personalPhraseMatchProvider(
        for controller: PersonalHistoryController
    ) -> @Sendable (String, ContinuationRegister, String?) -> PersonalPhraseMatch? {
        { textBeforeCursor, register, appBundleIdentifier in
            controller.personalPhraseMatch(
                textBeforeCursor: textBeforeCursor,
                register: register,
                appBundleIdentifier: appBundleIdentifier
            )
        }
    }

    /// 2026-08-16 owner directive: Screen Recording permission is now
    /// required for Tilde to suggest at all — see `GhostBrainServerHost`'s
    /// `suggestionsGate` doc comment for why this returns `.silence`
    /// upstream rather than anything more drastic. `ScreenMemoryStatus`
    /// (Core, pure, tested) is the single source of truth this and
    /// `StatusMenuHost`'s status line both defer to, so the two can never
    /// disagree. Read fresh on every completion request (never cached), so
    /// this is deliberately a plain function, not a stored property
    /// capturing a snapshot at init time.
    private nonisolated static func screenMemoryToggleGate() -> Bool {
        TildeSettings().screenMemoryEnabled
    }

    private nonisolated static func suggestionsGate() -> Bool {
        ScreenMemoryStatus.evaluate(
            enabled: TildeSettings().screenMemoryEnabled,
            permissionGranted: ScreenRecordingPermission.isGranted()
        ).allowsSuggestions
    }

    /// `nonisolated` so the closure it returns has no ambiguous isolation of
    /// its own to infer — without this, a closure literal written inline
    /// inside a `@MainActor` class's lazy-var initializer that captures and
    /// calls an actor-isolated method fails to compile ("default argument
    /// cannot be both main actor-isolated and actor-isolated"), since the
    /// compiler cannot tell whether the closure belongs to `AppDelegate`'s
    /// MainActor or to `ScreenCaptureService`'s own actor.
    private nonisolated static func completionActivityHandler(
        for service: ScreenCaptureService,
        prewarmer: ScaffoldPrewarmer
    ) -> @Sendable () -> Void {
        {
            prewarmer.noteCompletionActivity()
            Task { await service.noteCompletionActivity() }
        }
    }

    private nonisolated static func screenMemoryEventHandler(
        for service: ScreenCaptureService,
        prewarmer: ScaffoldPrewarmer,
        includesWindowTitle: Bool,
        readAheadHandler: (@Sendable (ScreenScene.Scene?, String?) -> Void)?
    ) -> @Sendable (ScreenMemoryInputEvent) -> Void {
        { event in
            Task {
                switch event.kind {
                case .textFieldFocused:
                    let target = Self.currentTypingTarget(sessionIdentifier: event.sessionIdentifier)
                    let outcome = await service.noteTextFieldFocused(
                        sessionIdentifier: event.sessionIdentifier,
                        target: target
                    )
                    if case .captured = outcome {
                        await Self.prewarmFreshSceneIfAvailable(
                            service: service,
                            prewarmer: prewarmer,
                            bundleIdentifier: target?.bundleIdentifier,
                            fieldSessionIdentifier: event.sessionIdentifier,
                            expectedTarget: target,
                            includesWindowTitle: includesWindowTitle,
                            readAheadHandler: readAheadHandler
                        )
                    }
                case .typingPaused:
                    let target = Self.currentTypingTarget(sessionIdentifier: event.sessionIdentifier)
                    // Refresh only when the pinned scene ages out; never fire a
                    // competing prewarm mid-sentence on the single `-np 1` slot.
                    _ = await service.noteTypingPaused(
                        sessionIdentifier: event.sessionIdentifier,
                        target: target
                    )
                case .textFieldBlurred:
                    await service.noteTextFieldBlurred(sessionIdentifier: event.sessionIdentifier)
                case .contentReset:
                    let target = Self.currentTypingTarget(sessionIdentifier: event.sessionIdentifier)
                    let outcome = await service.noteContentReset(
                        sessionIdentifier: event.sessionIdentifier,
                        target: target
                    )
                    if case .captured = outcome {
                        await Self.prewarmFreshSceneIfAvailable(
                            service: service,
                            prewarmer: prewarmer,
                            bundleIdentifier: target?.bundleIdentifier,
                            fieldSessionIdentifier: event.sessionIdentifier,
                            expectedTarget: target,
                            includesWindowTitle: includesWindowTitle,
                            readAheadHandler: readAheadHandler,
                            allowCloudReadAhead: false
                        )
                    }
                }
            }
        }
    }

    private nonisolated static func prewarmFreshSceneIfAvailable(
        service: ScreenCaptureService,
        prewarmer: ScaffoldPrewarmer,
        bundleIdentifier: String?,
        fieldSessionIdentifier: String?,
        expectedTarget: TypingTargetIdentity?,
        includesWindowTitle: Bool,
        readAheadHandler: (@Sendable (ScreenScene.Scene?, String?) -> Void)? = nil,
        allowCloudReadAhead: Bool = true
    ) async {
        guard TildeSettings().screenMemoryEnabled else { return }
        let scene = await service.freshScene(
            frontmostBundleID: bundleIdentifier,
            fieldText: "",
            fieldSessionIdentifier: fieldSessionIdentifier,
            expectedTarget: expectedTarget
        )
        prewarmer.noteScene(
            scene,
            bundleIdentifier: bundleIdentifier,
            includesWindowTitle: includesWindowTitle
        )
        if allowCloudReadAhead {
            readAheadHandler?(scene, bundleIdentifier)
        }
    }

    /// Screen Memory plan Phase 2 PR 2b: the SAME settings gate
    /// `screenCaptureService`'s own `enabled` closure uses (see its doc
    /// comment) — a request must never surface screen context capture
    /// itself would refuse to have started. `GhostBrainServerHost` and
    /// `LlamaCompletionEngine` know nothing about `TildeSettings`; this is
    /// the one place that decision is made for the whole live-suggestion
    /// path. When the toggle is off, or Screen Recording permission was
    /// never granted (so `screenCaptureService` never produced a snapshot in
    /// the first place), `freshScene` naturally returns `nil` and the prompt
    /// falls back to plain autocomplete — degraded, not dead.
    private nonisolated static func sceneProvider(
        for service: ScreenCaptureService
    ) -> @Sendable (
        String?, String, String?, TypingTargetIdentity?
    ) async -> ScreenScene.Scene? {
        { appBundleIdentifier, fieldText, fieldSessionIdentifier, expectedTarget in
            guard TildeSettings().screenMemoryEnabled else { return nil }
            return await service.freshScene(
                frontmostBundleID: appBundleIdentifier,
                fieldText: fieldText,
                fieldSessionIdentifier: fieldSessionIdentifier,
                expectedTarget: expectedTarget
            )
        }
    }

    private nonisolated static func suggestionTargetProvider(
        _ appBundleIdentifier: String?,
        _ fieldSessionIdentifier: String?
    ) -> TypingTargetIdentity? {
        guard let fieldSessionIdentifier,
              let target = currentTypingTarget(sessionIdentifier: fieldSessionIdentifier),
              appBundleIdentifier == nil || target.bundleIdentifier == appBundleIdentifier else {
            return nil
        }
        return target
    }

    init(launchMode: TildeLaunchMode = .production) {
        self.launchMode = launchMode
        let profile = TildeProductProfile.current
        let activeProductionModel = profile == .production
            ? (launchMode == .releaseProof
                ? TildeModelSelection.releaseProofChoice(environment: ProcessInfo.processInfo.environment)
                : TildeModelSelection.choice(for: profile))
            : nil
        let activePreviewModel = PreviewModelSelection.choice(for: profile)
        self.activeProductionModel = activeProductionModel
        self.activePreviewModel = activePreviewModel
        let completionProductProfile = TildeModelSelection.completionProfile(
            for: profile,
            productionChoice: activeProductionModel
        )
        self.completionProductProfile = completionProductProfile
        let descriptor = TildeModelSelection.descriptor(
            for: profile,
            productionChoice: activeProductionModel
        )
        // One configuration for both processes: the build's interaction
        // policy, the model choice's generator and decision policies.
        self.effectiveConfiguration = TildeEffectiveConfiguration.resolve(
            build: profile,
            completionProfile: completionProductProfile,
            modelIdentifier: descriptor.identifier
        )
        let modelManager = ModelManager(descriptor: descriptor)
        self.modelManager = modelManager
        let loraProvider: (@Sendable () -> String?)? = launchMode == .production
            ? { @Sendable in modelManager.verifiedLocalLoRAPath() }
            : nil
        self.llamaServerHost = LlamaServerProcessHost(
            port: launchMode.llamaServerPort,
            apiKey: launchMode == .production ? LlamaServerProcessHost.generateAPIKey() : nil,
            modelFileProvider: { modelManager.verifiedInstalledModelFile() },
            loraPathProvider: loraProvider
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if launchMode == .production, TildeInstallationLocation.requiresMove() {
            presentInstallLocationRepair()
            return
        }

        if launchMode == .production {
            // The process-held runtime lock makes this the only socket/model owner.
            guard ghostBrainServerHost.start() else {
                DiagnosticsLog.shared.record("duplicate-instance-exit", metadata: [:])
                NSApp.terminate(nil)
                return
            }
        }

        // Menu-bar agents get auto-terminated unless they say otherwise; the
        // keyboard is only as smart as this process is alive.
        ProcessInfo.processInfo.disableAutomaticTermination("Tilde serves the keyboard")

        if launchMode == .production {
            statusMenuHost.start()
            startObservingFrontmostAppForScreenMemory()
            let prewarmer = scaffoldPrewarmer
            let brainHost = ghostBrainServerHost
            personalHistoryController.setCachesInvalidatedHandler {
                prewarmer.clearAllTargets()
                brainHost.clearTokenBiasCache()
            }
            personalHistoryController.setVoiceScaffoldUpdatedHandler {
                Task { @MainActor in
                    prewarmer.noteFrontmostApp(bundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
                }
            }
            prewarmer.noteFrontmostApp(bundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            llamaServerHost.setReadinessObserver { ready in
                if ready {
                    prewarmer.noteHelperReady()
                } else {
                    prewarmer.noteHelperUnavailable()
                    brainHost.clearTokenBiasCache()
                }
            }
            if llamaServerHost.snapshot == .ready { prewarmer.noteHelperReady() }
            // Exact screen text: the Accessibility reader beats OCR on both
            // precision and latency and is tried first, but nothing ever asked
            // for the permission, so every install ran OCR. Ask once; the
            // menu line can ask again. Reading only, under the Screen Memory
            // covenant; there is no insertion path.
            if TildeSettings().screenMemoryEnabled,
               !AccessibilityPermission.isGranted(),
               !TildeSettings().accessibilityRequested {
                requestAccessibilityAccess()
            }
            if TildeSettings().cloudPauseThinkerEnabled {
                let coordinator = self.cloudPauseCoordinator
                Task { await coordinator.startIfEnabled() }
            }
        } else if launchMode == .releaseProof
            && ProcessInfo.processInfo.environment["TILDE_SCREEN_MEMORY_DEV"] == "1"
        {
            // Screen Memory's power probe (script/capture_power_probe.sh,
            // Phase 1b) needs an isolated instance that actually fires
            // window-change captures. Production mode cannot be that
            // instance: launching a second production Tilde alongside the
            // owner's real daily driver hits the duplicate-instance guard
            // above and self-terminates before this line — by design, so a
            // probe run never touches the real app's socket. Release-proof
            // mode is already the isolated dev/proof lane (dedicated port,
            // no socket takeover attempt), so wiring the SAME window-change
            // observer production uses — gated behind an env var the probe
            // alone sets — lets the probe exercise the real trigger path. A
            // normal (non-probe) release-proof launch, which the release
            // network-egress gate depends on staying input-method-free, is
            // untouched: this env var is never set there.
            //
            // This checks the environment directly rather than through
            // TildeSettings: PR #357 (2026-08-16) deleted TildeSettings'
            // persisted `ScreenMemoryDevMode` / `TILDE_SCREEN_MEMORY_DEV`
            // gate entirely, since Screen Memory's capture engine itself is
            // now on-by-default in production and needs no dev flag to
            // enable it. The probe's need is narrower and unrelated to that
            // product gate — an ephemeral, session-only opt-in for wiring
            // observation into an otherwise-headless release-proof lane —
            // so it reads the environment variable directly instead of
            // resurrecting a persisted UserDefaults flag.
            startObservingFrontmostAppForScreenMemory()
            // The probe (script/capture_power_probe.sh) expects THIS launch
            // to trigger the system Screen Recording consent dialog on a
            // fresh, never-answered bundle. Production only asks via the
            // Settings toggle's confirmation flow
            // (StatusMenuHost.toggleScreenMemory), which this headless dev
            // lane never runs — without asking here, a fresh bundle could
            // sit at permission=false forever with nothing to prompt it.
            // request() is a no-op once the user has already answered for
            // this exact code signature, so this is safe to call every run.
            if !ScreenRecordingPermission.isGranted() {
                ScreenRecordingPermission.request()
            }
        }
        startModelPreparation()
        if launchMode == .releaseProof,
           let stimulusOut = ProcessInfo.processInfo.environment[ScreenMemoryProofStimulus.environmentKey],
           !stimulusOut.isEmpty {
            // The release gate's packaged capture/redaction stimulus: runs
            // in THIS observed process so the egress lane's socket window
            // covers Screen Memory's code paths. Synthetic data only.
            let port = launchMode.llamaServerPort
            Task.detached {
                await ScreenMemoryProofStimulus.run(port: port, outputPath: stimulusOut)
            }
        }
        if launchMode.allowsDailyDriverMutation {
            // The preview is deliberately a manual test channel. It must not
            // silently become a second login item beside the daily driver.
            if TildeProductProfile.current == .production {
                registerAsLoginItemIfNeeded()
            }
            keyboardInstallResult = ghostKeyboardInstallerHost.installOrUpdateIfNeeded()
            // Any production launch means the brain is wanted again: lift the
            // keyboard watchdog's stay-quiet flag from a deliberate quit.
            UserDefaults(suiteName: TildeSettings.keyboardSuiteName)?
                .removeObject(forKey: "GhostBrainQuietQuit")
        }
        DiagnosticsLog.shared.record(
            launchMode == .production ? "launch" : "release-proof-launch",
            metadata: ["model": modelManager.descriptor.identifier]
        )
        if launchMode == .production { finishLaunchSetup() }
    }

    private func presentInstallLocationRepair() {
        let alert = NSAlert()
        alert.messageText = "Move Tilde to Applications"
        alert.informativeText = "Tilde needs to live in Applications so it can start with your Mac. Drag Tilde into Applications, then open it there."
        alert.addButton(withTitle: "Open Applications Folder")
        alert.runModal()
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
        NSApp.terminate(nil)
    }

    /// One of the three required Screen Recording permission checkpoints
    /// (2026-08-16 owner directive; the other two are launch and the menu's
    /// own `toggleScreenMemory`/`menuWillOpen`): macOS has no push
    /// notification for a Screen Recording TCC decision, so re-checking
    /// when Tilde becomes the frontmost app is the practical proxy — the
    /// common path back from granting access in System Settings is
    /// switching back to Tilde (or, for this `LSUIElement` menu-bar app,
    /// simply clicking its status item, which activates it before the menu
    /// opens). This only refreshes the already-built menu's status text; it
    /// never polls in a loop and never re-requests the system prompt on its
    /// own, so a user who denied access is not re-nagged just for switching
    /// apps. The setup window owns every user-facing permission action.
    func applicationDidBecomeActive(_ notification: Notification) {
        guard launchMode == .production else { return }
        statusMenuHost.refresh()
        setupWindow?.refresh()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        guard launchMode == .production else { return false }
        statusMenuHost.showTilde()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Deaths must leave a trace: an unexplained brainless morning
        // (2026-08-04) had no shutdown line to tell crash from quit. Flush,
        // or the exit races the log queue and the line never lands.
        DiagnosticsLog.shared.record("shutdown", metadata: [:])
        DiagnosticsLog.shared.flush()
        LocalOCREvaluationStore.shared.flush()
        if launchMode == .production { ghostBrainServerHost.stop() }
        if hasInitializedCloudPauseCoordinator {
            cloudPauseCoordinator.stopSynchronously()
        }
        llamaServerHost.stop()
        if let frontmostAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(frontmostAppObserver)
        }
        windowIdentityPollTimer?.invalidate()
        setupLaunchTimer?.invalidate()
        modelPreparationTask?.cancel()
    }

    /// The window-change trigger: macOS already tells every app when a
    /// different app becomes frontmost, so Screen Memory needs no IME/socket
    /// changes to observe it — `NSWorkspace` gives it directly. This alone
    /// misses same-app window changes (see `windowIdentityPollTimer`'s doc
    /// comment), so a lightweight poll backs it up.
    private func startObservingFrontmostAppForScreenMemory() {
        let prewarmer = scaffoldPrewarmer
        let includesWindowTitle = completionProductProfile.includesWindowTitleInScene
        let readAheadHandler: (@Sendable (ScreenScene.Scene?, String?) -> Void)? = launchMode == .production
            ? Self.cloudPauseReadAheadHandler(
                for: self,
                sceneSuggestionOptions: completionProductProfile.sceneSuggestionOptions
            )
            : nil
        lastForegroundApplication = Self.foregroundApplication(
            from: NSWorkspace.shared.frontmostApplication
        ) ?? lastForegroundApplication
        frontmostAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self, screenCaptureService] notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            prewarmer.noteFrontmostApp(bundleIdentifier: activated?.bundleIdentifier)
            // `ForegroundApplication` is a plain Sendable value, so the
            // identity is extracted here and only the value crosses to the
            // main actor — `NSRunningApplication` itself never does.
            if let foreground = Self.foregroundApplication(from: activated) {
                Task { @MainActor [weak self] in
                    self?.lastForegroundApplication = foreground
                }
            }
            Task {
                let target = Self.currentTypingTarget(sessionIdentifier: "")
                let outcome = await screenCaptureService.noteWindowChanged(target: target)
                if case .captured = outcome {
                    await Self.prewarmFreshSceneIfAvailable(
                        service: screenCaptureService,
                        prewarmer: prewarmer,
                        bundleIdentifier: activated?.bundleIdentifier,
                        fieldSessionIdentifier: nil,
                        expectedTarget: nil,
                        includesWindowTitle: includesWindowTitle,
                        readAheadHandler: readAheadHandler
                    )
                }
            }
        }
        lastFrontWindowIdentity = Self.currentFrontWindowIdentity()
        windowIdentityPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollFrontWindowIdentityForScreenMemory() }
        }
    }

    /// Fires the window-changed trigger whenever the true frontmost window
    /// (by process + `CGWindowID`) differs from the last poll — this catches
    /// a same-app window switch that `NSWorkspace` cannot see. The service's
    /// central cadence gate coalesces overlapping triggers before capture.
    private func pollFrontWindowIdentityForScreenMemory() {
        let identity = Self.currentFrontWindowIdentity()
        guard identity != lastFrontWindowIdentity else { return }
        lastFrontWindowIdentity = identity
        let prewarmer = scaffoldPrewarmer
        let includesWindowTitle = completionProductProfile.includesWindowTitleInScene
        let readAheadHandler: (@Sendable (ScreenScene.Scene?, String?) -> Void)? = launchMode == .production
            ? Self.cloudPauseReadAheadHandler(
                for: self,
                sceneSuggestionOptions: completionProductProfile.sceneSuggestionOptions
            )
            : nil
        Task { [screenCaptureService] in
            let outcome = await screenCaptureService.noteWindowChanged(
                target: identity.map { Self.typingTarget(from: $0, sessionIdentifier: "") }
            )
            if case .captured = outcome {
                await Self.prewarmFreshSceneIfAvailable(
                    service: screenCaptureService,
                    prewarmer: prewarmer,
                    bundleIdentifier: identity?.bundleIdentifier,
                    fieldSessionIdentifier: nil,
                    expectedTarget: nil,
                    includesWindowTitle: includesWindowTitle,
                    readAheadHandler: readAheadHandler
                )
            }
        }
    }

    /// The frontmost non-Tilde app the menu may offer to ignore, or `nil`
    /// when nothing else has been frontmost since launch.
    func foregroundApplication() -> ForegroundApplication? { lastForegroundApplication }

    /// Tilde's own processes are never offered as something to ignore, and
    /// an app without a usable bundle identifier is not offered either — the
    /// exclusion list is keyed by bundle identifier, so an app that has none
    /// could not be excluded even if the menu pretended otherwise. Only the
    /// identifier and the app's own display name are read; the window title
    /// is deliberately never touched.
    private nonisolated static func foregroundApplication(
        from application: NSRunningApplication?
    ) -> ForegroundApplication? {
        guard let application,
              let bundleIdentifier = application.bundleIdentifier,
              PersonalHistoryEvent.validBundleIdentifier(bundleIdentifier),
              bundleIdentifier != Bundle.main.bundleIdentifier,
              bundleIdentifier != TildeProductProfile.current.inputMethodBundleIdentifier
        else { return nil }
        return ForegroundApplication(
            bundleIdentifier: bundleIdentifier,
            name: application.localizedName ?? ""
        )
    }

    /// The one writer of the Screen Memory master toggle. Turning it off
    /// must stop capture AND leave nothing behind: the service's `enabled` closure
    /// already refuses the next capture and `freshScene`, and this drops the
    /// snapshots, baselines, and typing target it is still holding so no
    /// completion can be answered from a scene captured while it was on.
    /// The menu is refreshed either way — the status line and icon both
    /// depend on this flag.
    func clearPersonalRuntimeCaches() {
        scaffoldPrewarmer.clearAllTargets()
        ghostBrainServerHost.clearTokenBiasCache()
    }

    func setCloudPauseThinkerEnabled(_ enabled: Bool) {
        guard launchMode == .production else { return }
        if enabled {
            let coordinator = self.cloudPauseCoordinator
            Task { await coordinator.handleEnabledChanged(true) }
        } else if hasInitializedCloudPauseCoordinator {
            let coordinator = self.cloudPauseCoordinator
            Task { await coordinator.handleEnabledChanged(false) }
        }
    }

    func setCloudPauseBackend(_ backend: CloudPauseBackendChoice) {
        guard launchMode == .production else { return }
        if TildeSettings().cloudPauseThinkerEnabled || hasInitializedCloudPauseCoordinator {
            let coordinator = self.cloudPauseCoordinator
            Task { await coordinator.handleBackendChanged(backend) }
        }
    }

    func deleteCloudPauseMemoryIndex() async {
        _ = await ReplyLabStore.shared.deleteAll()
        if hasInitializedCloudPauseCoordinator {
            await cloudPauseCoordinator.deleteAllMemoryIndex()
        } else {
            let store = LocalTranscriptedMemoryStore(embeddingClient: nil)
            await store.deleteIndex()
        }
    }

    func setScreenMemoryEnabled(_ enabled: Bool) {
        let settings = TildeSettings()
        guard settings.screenMemoryEnabled != enabled else { return }
        settings.screenMemoryEnabled = enabled
        screenMemoryEnabledDidChange(enabled)
    }

    private func screenMemoryEnabledDidChange(_ enabled: Bool) {
        if !enabled {
            scaffoldPrewarmer.clearScene()
            ghostBrainServerHost.clearTokenBiasCache()
            if hasInitializedCloudPauseCoordinator {
                let coordinator = self.cloudPauseCoordinator
                Task { await coordinator.clearReadAheadCache() }
            }
            Task { [screenCaptureService] in
                await screenCaptureService.forgetCapturedScreenState()
            }
        }
        DiagnosticsLog.shared.record(
            "screen-memory-toggled",
            // "status" and both values are in the redactor's allowlist; a
            // key it does not know prints as a redacted length instead.
            metadata: ["status": enabled ? "enabled" : "disabled"]
        )
        statusMenuHost.refresh()
    }

    struct FrontWindowIdentity: Equatable, Sendable {
        let ownerProcessIdentifier: pid_t
        let windowNumber: CGWindowID
        let bundleIdentifier: String?
    }

    /// Caches `pid -> bundleIdentifier` per live process instance (pid + kernel
    /// start time). `NSRunningApplication(processIdentifier:)` hits LaunchServices
    /// and can spike >30 ms on the completion hot path, whereas a live process's
    /// bundle identifier is immutable for its lifetime.
    private nonisolated static let processBundleCache = ProcessPeerIdentityCache<String>(
        timeToLive: 600,
        capacity: 32
    )

    private nonisolated static func cachedBundleIdentifier(for pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let key: ProcessIdentityKey?
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            key = ProcessIdentityKey(
                pid: pid,
                startedAtSeconds: Int64(info.pbi_start_tvsec),
                startedAtMicroseconds: Int64(info.pbi_start_tvusec)
            )
        } else {
            key = nil
        }
        return processBundleCache.identity(for: key) {
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    }

    /// The true frontmost on-screen window, system-wide, identified by owning
    /// process + window number — `CGWindowListCopyWindowInfo` documents its
    /// result as front-to-back ordered, so the first normal-layer (`0`)
    /// window found is frontmost. Walks the CoreFoundation array directly to
    /// avoid bridging every window dictionary into Swift (~0.25 ms vs ~0.51 ms).
    private nonisolated static func currentFrontWindowIdentity() -> FrontWindowIdentity? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) else { return nil }
        let count = CFArrayGetCount(list)
        let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
        let pidKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let numberKey = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
        for index in 0..<count {
            guard let rawEntry = CFArrayGetValueAtIndex(list, index) else { continue }
            let dict = Unmanaged<CFDictionary>.fromOpaque(rawEntry).takeUnretainedValue()
            guard let rawLayer = CFDictionaryGetValue(dict, layerKey) else { continue }
            let layerNumber = Unmanaged<CFNumber>.fromOpaque(rawLayer).takeUnretainedValue()
            var layer: Int32 = -1
            guard CFNumberGetValue(layerNumber, .sInt32Type, &layer), layer == 0 else { continue }
            guard let rawPID = CFDictionaryGetValue(dict, pidKey),
                  let rawNumber = CFDictionaryGetValue(dict, numberKey) else { continue }
            var pid: pid_t = 0
            var rawWindowNumber: Int64 = 0
            guard CFNumberGetValue(Unmanaged<CFNumber>.fromOpaque(rawPID).takeUnretainedValue(), .sInt32Type, &pid),
                  CFNumberGetValue(Unmanaged<CFNumber>.fromOpaque(rawNumber).takeUnretainedValue(), .sInt64Type, &rawWindowNumber),
                  let windowNumber = CGWindowID(exactly: rawWindowNumber)
            else { continue }
            return FrontWindowIdentity(
                ownerProcessIdentifier: pid,
                windowNumber: windowNumber,
                bundleIdentifier: cachedBundleIdentifier(for: pid)
            )
        }
        return nil
    }

    private nonisolated static func currentTypingTarget(
        sessionIdentifier: String
    ) -> TypingTargetIdentity? {
        currentFrontWindowIdentity().map {
            typingTarget(from: $0, sessionIdentifier: sessionIdentifier)
        }
    }

    private nonisolated static func typingTarget(
        from identity: FrontWindowIdentity,
        sessionIdentifier: String
    ) -> TypingTargetIdentity {
        TypingTargetIdentity(
            bundleIdentifier: identity.bundleIdentifier,
            processIdentifier: identity.ownerProcessIdentifier,
            windowIdentifier: identity.windowNumber,
            fieldSessionIdentifier: sessionIdentifier,
            generation: 0
        )
    }

    /// One line for the status menu: which engine is answering. Honest by
    /// rule — the app may fail, but never silently. The personal/generic
    /// distinction surfaces the worst silent failure (identity loss).
    func engineStatusLine() -> String {
        let modelName = activeModelShortName
        switch modelManager.state {
        case .checking, .missing:
            return "Model: \(modelName) (checking…)"
        case let .downloading(receivedBytes, totalBytes):
            let percent = totalBytes > 0 ? Int((Double(receivedBytes) / Double(totalBytes)) * 100) : 0
            return "Model: \(modelName) (downloading \(min(100, max(0, percent)))%)"
        case .verifying:
            return "Model: \(modelName) (checking download…)"
        case let .failed(failure):
            return "⚠️ Model: \(Self.modelFailureMenuDescription(failure))"
        case .ready:
            break
        }
        guard FileManager.default.fileExists(atPath: GhostBrainServerHost.socketPath) else {
            return "⚠️ Brain socket missing — quit and reopen"
        }
        return llamaServerHost.snapshot.menuLine(modelName: modelName)
    }

    func applicationState(now: Date = Date()) -> TildeApplicationState {
        let settings = TildeSettings()
        return TildeApplicationState.resolve(
            suggestionsEnabled: settings.suggestionsEnabled,
            pausedUntil: settings.pausedUntil,
            keyboardAvailable: ghostKeyboardInstallerHost.inputSourceStatus() != .missing,
            screenMemoryEnabled: settings.screenMemoryEnabled,
            screenRecordingGranted: ScreenRecordingPermission.isGranted(),
            model: modelManager.state,
            runtime: llamaServerHost.snapshot,
            socketAvailable: FileManager.default.fileExists(atPath: GhostBrainServerHost.socketPath),
            now: now
        )
    }

    func setupState() -> TildeSetupState {
        return TildeSetupState.resolve(
            keyboardInstallResult: keyboardInstallResult,
            inputSourceStatus: ghostKeyboardInstallerHost.inputSourceStatus(),
            screenRecordingGranted: ScreenRecordingPermission.isGranted(),
            runtime: llamaServerHost.snapshot,
            socketAvailable: FileManager.default.fileExists(atPath: GhostBrainServerHost.socketPath),
            model: modelManager.state,
            requireInitialInputSourceSelection: TildeSettings().setupVersion < TildeSettings.currentSetupVersion,
            selectedModelBytes: modelManager.descriptor.expectedBytes
        )
    }

    func setupRequired() -> Bool {
        let settings = TildeSettings()
        return settings.setupVersion < TildeSettings.currentSetupVersion
            || ghostKeyboardInstallerHost.inputSourceStatus() == .missing
            || !ScreenRecordingPermission.isGranted()
            || !modelManager.state.isReady
            || runtimeRequiresSetup
    }

    func showSetup() {
        if setupWindow == nil { setupWindow = TildeSetupWindowController(appDelegate: self) }
        setupWindow?.show()
    }

    func completeSetup() {
        guard case .ready = setupState() else { return }
        let settings = TildeSettings()
        settings.setupVersion = TildeSettings.currentSetupVersion
        statusMenuHost.refresh()
        setupWindow?.close()
        statusMenuHost.showTilde()
    }

    func openKeyboardSettings() { ghostKeyboardInstallerHost.openKeyboardSettings() }

    @discardableResult
    func selectInputSourceIfAvailable() -> Bool {
        ghostKeyboardInstallerHost.selectInputSourceIfAvailable()
    }

    func inputSourceIsSelected() -> Bool {
        ghostKeyboardInstallerHost.inputSourceStatus() == .selected
    }

    func requestScreenRecordingAccess() {
        let settings = TildeSettings()
        settings.screenRecordingRequested = true
        ScreenRecordingPermission.request()
    }

    func openScreenRecordingSettings() {
        NSWorkspace.shared.open(ScreenRecordingPermission.systemSettingsURL)
    }

    /// Shows the system Accessibility prompt (which also lists Tilde in the
    /// Accessibility pane) and records that it was asked. Count-only
    /// diagnostic: whether access is held, never what was read.
    func requestAccessibilityAccess() {
        let settings = TildeSettings()
        settings.accessibilityRequested = true
        let granted = AccessibilityPermission.request()
        DiagnosticsLog.shared.record(
            "accessibility-permission",
            metadata: ["outcome": granted ? "granted" : "requested"]
        )
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(AccessibilityPermission.systemSettingsURL)
    }

    func retrySetup() {
        switch setupState() {
        case .recoverableError(.keyboard), .needsKeyboard, .installingKeyboard:
            keyboardInstallResult = ghostKeyboardInstallerHost.installOrUpdateIfNeeded()
        case .recoverableError(.model), .downloadingModel, .verifyingModel:
            startModelPreparation()
        case .recoverableError(.runtime), .startingRuntime:
            llamaServerHost.start()
        case .needsInputSourceSelection:
            _ = selectInputSourceIfAvailable()
        case .needsScreenRecording, .ready:
            break
        }
        setupWindow?.refresh()
    }

    func modelState() -> ModelState { modelManager.state }

    func modelDescription() -> String {
        if let activeProductionModel {
            return "\(activeProductionModel.displayName) · \(activeProductionModel.approximateSize)"
        }
        guard let activePreviewModel else { return "Gemma 4 E2B · 3.43 GB" }
        return "\(activePreviewModel.displayName) · \(activePreviewModel.approximateSize)"
    }

    private var activeModelShortName: String {
        activeProductionModel?.shortName ?? activePreviewModel?.shortName ?? "Gemma E2B"
    }

    func selectedProductionModel() -> TildeModelChoice? { activeProductionModel }

    func selectProductionModel(_ choice: TildeModelChoice) {
        guard TildeProductProfile.current == .production,
              launchMode == .production,
              choice != activeProductionModel else { return }
        TildeModelSelection.persist(choice)
        DiagnosticsLog.shared.record("model-selected", metadata: ["model": choice.rawValue])
        _ = relaunchAfterCurrentProcessExits(failureEvent: "model-relaunch-failed")
    }

    func selectedPreviewModel() -> PreviewModelChoice? { activePreviewModel }

    func selectPreviewModel(_ choice: PreviewModelChoice) {
        guard TildeProductProfile.current == .modelPreview,
              choice != activePreviewModel else { return }
        PreviewModelSelection.persist(choice)
        DiagnosticsLog.shared.record(
            "preview-model-selected",
            metadata: ["model": choice.rawValue]
        )
        _ = relaunchAfterCurrentProcessExits(failureEvent: "preview-model-relaunch-failed")
    }

    func deleteModel() {
        modelPreparationTask?.cancel()
        llamaServerHost.stop()
        modelPreparationTask = Task { [weak self, modelManager] in
            await modelManager.deleteModelAndWait()
            guard let self, !Task.isCancelled else { return }
            TildeSettings().setupVersion = 0
            self.statusMenuHost.refresh()
            self.showSetup()
            self.startModelPreparation()
        }
    }

    @discardableResult
    func relaunchAfterScreenRecordingGrant() -> Bool {
        relaunchAfterCurrentProcessExits(failureEvent: "setup-relaunch-failed")
    }

    @discardableResult
    private func relaunchAfterCurrentProcessExits(failureEvent: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open -n -F -- \"$1\"",
            "tilde-relaunch",
            Bundle.main.bundlePath,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            NSApp.terminate(nil)
            return true
        } catch {
            DiagnosticsLog.shared.record(failureEvent, metadata: [:])
            return false
        }
    }

    private func finishLaunchSetup() {
        let settings = TildeSettings()
        guard settings.setupVersion < TildeSettings.currentSetupVersion || !modelManager.state.isReady else {
            setupLaunchTimer?.invalidate()
            setupLaunchTimer = nil
            return
        }
        let hasKeyboard = ghostKeyboardInstallerHost.inputSourceStatus() != .missing
        let hasPermission = ScreenRecordingPermission.isGranted()
        guard hasKeyboard, hasPermission, !settings.screenRecordingRequested else {
            setupLaunchTimer?.invalidate()
            setupLaunchTimer = nil
            showSetup()
            return
        }

        switch setupState() {
        case .ready:
            settings.setupVersion = TildeSettings.currentSetupVersion
            setupLaunchTimer?.invalidate()
            setupLaunchTimer = nil
            statusMenuHost.refresh()
        case .installingKeyboard, .downloadingModel, .verifyingModel, .startingRuntime:
            guard setupLaunchTimer == nil else { return }
            setupLaunchTimer = Timer.scheduledTimer(
                withTimeInterval: 0.5,
                repeats: true
            ) { [weak self] _ in
                Task { @MainActor in self?.finishLaunchSetup() }
            }
        case .needsKeyboard, .needsScreenRecording, .needsInputSourceSelection, .recoverableError:
            setupLaunchTimer?.invalidate()
            setupLaunchTimer = nil
            showSetup()
        }
    }

    private var runtimeRequiresSetup: Bool {
        switch llamaServerHost.snapshot {
        case .failed:
            return true
        case .ready:
            return !FileManager.default.fileExists(atPath: GhostBrainServerHost.socketPath)
        case .starting, .retrying:
            return false
        }
    }

    private func startModelPreparation() {
        modelManager.prepare()
        modelPreparationTask?.cancel()
        modelPreparationTask = Task { [weak self, modelManager] in
            await modelManager.waitUntilSettled()
            guard let self, !Task.isCancelled else { return }
            if modelManager.state.isReady { self.llamaServerHost.start() }
            self.statusMenuHost.refresh()
            self.setupWindow?.refresh()
            if self.launchMode == .production { self.finishLaunchSetup() }
        }
    }

    private static func modelFailureMenuDescription(_ failure: ModelFailure) -> String {
        switch failure {
        case .offline: "offline — try again"
        case .insufficientDiskSpace: "not enough disk space"
        case .serverRejectedRequest: "download unavailable"
        case .checksumMismatch: "download failed verification"
        case .invalidModel: "download is invalid"
        case .installationFailed: "couldn't install"
        }
    }

    /// The keyboard is only as smart as this app is alive: register as a login
    /// item once. The user keeps control in System Settings › Login Items.
    /// Status is logged every launch and failures are logged, never swallowed —
    /// a silently-failed registration is how mornings start brainless.
    private func registerAsLoginItemIfNeeded() {
        guard TildeSettings().launchAtLoginEnabled else {
            if SMAppService.mainApp.status != .notRegistered {
                do {
                    try SMAppService.mainApp.unregister()
                } catch {
                    DiagnosticsLog.shared.record(
                        "login-item-unregister-failed",
                        metadata: ["reason": error.localizedDescription]
                    )
                }
            }
            return
        }
        let service = SMAppService.mainApp
        if service.status == .notRegistered {
            do {
                try service.register()
            } catch {
                DiagnosticsLog.shared.record(
                    "login-item-register-failed",
                    metadata: ["reason": error.localizedDescription]
                )
            }
        }
        DiagnosticsLog.shared.record(
            "login-item-status",
            metadata: ["status": Self.describe(service.status)]
        )
    }

    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown"
        }
    }
}
