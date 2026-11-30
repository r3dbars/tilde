import TildeCore
import Carbon.HIToolbox.Events
import Foundation
import Security

/// Output returned by an injectable Tier-2 Cloud Pause provider, pairing the
/// raw completion text with the scrubbed Transcripted memory snippets that
/// grounded the prompt so `FactualGroundingPolicy` allows facts drawn from
/// retrieved memories while still rejecting hallucinations.
public struct CloudPauseProviderResponse: Sendable, Equatable {
    /// Where an empty-cursor reply came from, for the privacy-safe
    /// `cloud-pause-funnel` diagnostic. Fixed vocabulary, never text.
    public enum Origin: String, Sendable, Equatable {
        /// A fresh cloud turn started by this request.
        case live = "live"
        /// A finished memory-only read-ahead reply (~0 ms).
        case readAheadHit = "hit"
        /// This request joined a read-ahead turn still in flight.
        case readAheadJoined = "joined"
    }

    public let text: String
    public let groundingSnippets: [String]
    public let origin: Origin
    /// What was sent and what came back, for the owner-only Reply Lab answer
    /// key. Memory-only; travels with a cached read-ahead reply.
    let turn: CloudPauseTurnTrace?
    public init(text: String, groundingSnippets: [String] = [], origin: Origin = .live) {
        self.init(text: text, groundingSnippets: groundingSnippets, origin: origin, turn: nil)
    }

    init(text: String, groundingSnippets: [String], origin: Origin, turn: CloudPauseTurnTrace?) {
        self.text = text
        self.groundingSnippets = groundingSnippets
        self.origin = origin
        self.turn = turn
    }

    func withOrigin(_ origin: Origin) -> CloudPauseProviderResponse {
        CloudPauseProviderResponse(text: text, groundingSnippets: groundingSnippets, origin: origin, turn: turn)
    }
}

/// The exact (already scrubbed) prompt a cloud turn sent, the backend that
/// answered, and its raw output before cleaning. Memory-only until Reply Lab
/// writes it; never logged.
struct CloudPauseTurnTrace: Sendable, Equatable {
    let model: String
    let prompt: String
    let rawOutput: String?
}

/// Task-local side channel so a live cloud turn that produced no reply
/// (declined or filtered) can still hand its prompt and raw output to Reply
/// Lab without changing the provider's `nil`-means-nothing contract or the
/// read-ahead cache. Read-ahead turns run outside the host's scope and never
/// write into a live request's sink.
final class CloudPauseAttemptSink: @unchecked Sendable {
    @TaskLocal static var current: CloudPauseAttemptSink?

    private let lock = NSLock()
    private var storedTurn: CloudPauseTurnTrace?

    var turn: CloudPauseTurnTrace? {
        lock.withLock { storedTurn }
    }

    func record(_ turn: CloudPauseTurnTrace) {
        lock.withLock { storedTurn = turn }
    }
}

/// Task-local, text-free progress channel for one streaming `@@` request.
/// The host announces `reading`; the coordinator announces `notes` once the
/// built prompt carries memory snippets and `drafting` right before the
/// cloud CLI call. Tokens only ever move forward, nothing is
/// written after `close()` (the host closes before the terminal line, and
/// the lock makes that wait for an in-flight progress write), and nothing
/// is written once the request is cancelled.
final class InstructedReplyProgressSink: @unchecked Sendable {
    @TaskLocal static var current: InstructedReplyProgressSink?

    private let lock = NSLock()
    private var last: InstructedReplyProgress?
    private var closed = false
    private var sent: [InstructedReplyProgress] = []
    private let write: @Sendable (InstructedReplyProgress) -> Void

    init(write: @escaping @Sendable (InstructedReplyProgress) -> Void) {
        self.write = write
    }

    /// Tokens written so far, in order (tests).
    var emitted: [InstructedReplyProgress] { lock.withLock { sent } }

    func emit(_ step: InstructedReplyProgress) {
        guard !Task.isCancelled else { return }
        lock.withLock {
            guard !closed, step.order > (last?.order ?? -1) else { return }
            last = step
            sent.append(step)
            write(step)
        }
    }

    func close() {
        lock.withLock { closed = true }
    }
}

/// Scrubbed, safety-gated payload handed to the injectable Tier-2 Cloud Pause
/// provider (empty-cursor reply starters, 500 ms silent-pause escalation, and
/// the writer's explicit `@@` instructed replies). Every text field has
/// already passed `SecretRules.scrub` before this struct is constructed (with
/// `.forPersistence`, or `.forPromptContext` when `richContext` records the
/// owner's `CloudPauseSendsRichContext` opt-in); excluded apps, sensitive
/// scenes (except for an explicit instructed reply), and prompt-injection
/// scenes are rejected fail-closed upstream. Personal History is strictly
/// on-device and never included in cloud payloads.
struct CloudPauseRequest: Equatable, Sendable {
    let kind: GhostBrainRequestKind
    let scrubbedContext: String
    let register: ContinuationRegister
    let scrubbedScene: ScreenScene.Scene?
    let appBundleIdentifier: String?
    public let fieldSessionIdentifier: String?
    /// In-memory SHA-256 digest of the raw window title before scrubbing so
    /// phone-number threads that scrub to identical redaction markers never
    /// collide in read-ahead caching. Never sent off-device or stored.
    let windowTitleDigest: String?
    /// `.instructedReply` only: the writer's scrubbed instruction after `@@`.
    let instruction: String?
    /// `.instructedReply` only: the scrubbed previous fresh `@@` reply a
    /// steering follow-up rewrites (same scrub config as `instruction`).
    let refineText: String?
    /// `.instructedReply` only: the instruction is an on-device transcript
    /// of the writer talking (the `@@` voice option).
    let instructionIsSpoken: Bool
    /// The owner's `CloudPauseSendsRichContext` opt-in, as it stood when this
    /// request was scrubbed. The prompt builder, output check, read-ahead
    /// cache, and Reply Lab all follow it so they agree with what was sent.
    let richContext: Bool
    /// `.instructedReply` only: this is the one automatic retry after the
    /// fact check rejected the first reply, so the prompt adds a fixed line
    /// asking for the writer's own names, numbers, and dates only.
    let retriesAfterUnsupportedFact: Bool

    init(
        kind: GhostBrainRequestKind,
        scrubbedContext: String,
        register: ContinuationRegister,
        scrubbedScene: ScreenScene.Scene? = nil,
        appBundleIdentifier: String? = nil,
        fieldSessionIdentifier: String? = nil,
        windowTitleDigest: String? = nil,
        instruction: String? = nil,
        refineText: String? = nil,
        instructionIsSpoken: Bool = false,
        richContext: Bool = false,
        retriesAfterUnsupportedFact: Bool = false
    ) {
        self.retriesAfterUnsupportedFact = retriesAfterUnsupportedFact
        self.refineText = refineText
        self.instructionIsSpoken = instructionIsSpoken
        self.kind = kind
        self.scrubbedContext = scrubbedContext
        self.register = register
        self.scrubbedScene = scrubbedScene
        self.appBundleIdentifier = appBundleIdentifier
        self.fieldSessionIdentifier = fieldSessionIdentifier
        self.windowTitleDigest = windowTitleDigest
        self.instruction = instruction
        self.richContext = richContext
    }

    /// The scrub configuration this request was built with.
    var scrubConfig: SecretRules.ScrubConfig {
        CloudPausePromptBuilder.scrubConfig(richContext: richContext)
    }

    /// The same request as the retry after a fact-check rejection.
    func retryingAfterUnsupportedFact() -> CloudPauseRequest {
        CloudPauseRequest(
            kind: kind,
            scrubbedContext: scrubbedContext,
            register: register,
            scrubbedScene: scrubbedScene,
            appBundleIdentifier: appBundleIdentifier,
            fieldSessionIdentifier: fieldSessionIdentifier,
            windowTitleDigest: windowTitleDigest,
            instruction: instruction,
            refineText: refineText,
            instructionIsSpoken: instructionIsSpoken,
            richContext: richContext,
            retriesAfterUnsupportedFact: true
        )
    }
}

/// Owner-only unix socket between Tilde and its input method. Completion
/// context remains memory-only; explicit Personal History batches are routed
/// to the app-owned encrypted store.
final class GhostBrainServerHost: @unchecked Sendable {
    static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(TildeProductProfile.current.supportDirectoryName)
            .appendingPathComponent("ghost.sock")
            .path
    }

    private let runtime: LlamaServerProcessHost
    private let tokenBiasCache: LlamaTokenBiasCache
    private let engine: LlamaCompletionEngine
    private let personalHistory: any PersonalHistoryIngesting
    /// Fired whenever a completion request reaches the socket — a bare
    /// timestamp pulse, never the request's content. Screen Memory's
    /// typing-pause trigger uses this as its "is a completion session
    /// active" signal; this file otherwise knows nothing about Screen
    /// Memory and never sees a `ScreenSnapshot`.
    private let onCompletionActivity: (@Sendable () -> Void)?
    /// Content-free field lifecycle pulses from the IME. The app turns
    /// these into Screen Memory capture triggers; no document text is
    /// carried by this callback.
    private let onScreenMemoryEvent: (@Sendable (ScreenMemoryInputEvent) -> Void)?
    /// Screen Memory plan Phase 2 PR 2b: resolves the current request's
    /// scene, already settings-gated by whoever constructs this host (see
    /// `AppDelegate`). `nil` — no provider, or the provider itself returning
    /// `nil` — means exactly today's (no-context) completion behavior; this
    /// file never inspects capture state itself.
    private let sceneProvider: (@Sendable (
        String?, String, String?, TypingTargetIdentity?
    ) async -> ScreenScene.Scene?)?
    /// Resolves the exact current field/window. Production fails closed when
    /// it cannot prove this identity; tests and proof hosts may omit it.
    private let targetProvider: (@Sendable (String?, String?) -> TypingTargetIdentity?)?
    /// 2026-08-16 owner directive: Screen Recording permission is required
    /// for Tilde to suggest at all, not merely to enrich suggestions with
    /// screen context. `nil` means "always allowed" (release-proof mode and
    /// tests that don't care about this gate); `AppDelegate` wires the real
    /// closure to `ScreenMemoryStatus.evaluate(...).allowsSuggestions` (Core,
    /// pure, tested — the same decision `StatusMenuHost`'s status line
    /// reads, so the menu and the actual suggestion behavior can never
    /// disagree), read fresh on every request so a permission revoked or a
    /// toggle flipped mid-session takes effect on the very next completion,
    /// and a permission granted mid-session resumes suggestions on the next
    /// completion too — no restart, no cached state to go stale.
    private let suggestionsGate: (@Sendable () -> Bool)?
    /// Fast (<1 µs) synchronous master-toggle pre-check so toggling Screen
    /// Memory off silences before inference even starts, while the slower
    /// (~10–22 ms) TCC `CGPreflightScreenCaptureAccess()` check in
    /// `suggestionsGate` overlaps concurrently with inference and still gates
    /// every partial and terminal write fail-closed.
    private let screenMemoryToggleGate: (@Sendable () -> Bool)?
    /// "Personal suggestions (experimental)" (`docs/plans/road-to-paid.md`
    /// Phase 3). Read fresh on every completion request, same shape and
    /// contract as `suggestionsGate`: `nil` means "always off" (release-
    /// proof mode and tests that don't care about this feature), so
    /// existing call sites are unaffected by this feature's addition.
    private let personalSuggestionsGate: (@Sendable () -> Bool)?
    /// The read-only lookup into `PersonalHistoryController`'s live trained
    /// model (see its `personalNextWordPrediction` doc comment). Takes the
    /// already-extracted tail words and the request's app bundle
    /// identifier — per-app exclusions are checked on the other end of this
    /// closure, inside the controller, using the exact same
    /// `personalHistoryExcludedApps` list capture already enforces (the
    /// covenant). `nil` means "no personal serving available" (release-
    /// proof mode and tests).
    private let personalNextWordProvider: (@Sendable ([String], String?) async -> PersonalNextWordPrediction?)?
    private let personalBiasTermsProvider: (@Sendable ([String], String?) -> [WeightedBiasTerm])?
    private let personalVoiceScaffoldProvider: (@Sendable (ContinuationRegister, String?) -> String?)?
    private let personalPhraseMatchProvider: (@Sendable (String, ContinuationRegister, String?) -> PersonalPhraseMatch?)?
    /// Injectable Tier-2 Cloud Pause provider and opt-in gate. Both default to
    /// `nil` so existing callers, tests, and default installs remain 100%
    /// local and zero-egress.
    private let cloudPauseProvider: (@Sendable (CloudPauseRequest) async -> CloudPauseProviderResponse?)?
    private let cloudPauseRejectionHandler: (@Sendable (CloudPauseRequest) async -> Void)?
    /// Owner-approved Reply Lab capture (local-only answer key): one record
    /// per served cloud reply, and the writer's outcome events for it. All
    /// `nil` by default, so tests and default installs persist nothing.
    private let replyLabGenerationProvider: (@Sendable () -> UInt64)?
    private let replyLabServedRecorder: (@Sendable (ReplyLabServedRecord, UInt64?) async -> Void)?
    private let replyLabOutcomeRecorder: (@Sendable (ReplyOutcomeEvent, UInt64?) async -> Void)?
    private let replyLabAttemptRecorder: (@Sendable (ReplyLabAttemptRecord, UInt64?) async -> Void)?
    private let replyLabMessageRecorder: (@Sendable (ReplyOutcomeEvent, ScreenScene.Scene?, UInt64?) async -> Void)?
    private let replyLabDisabledHandler: (@Sendable () -> Void)?
    private let replyLabGate: (@Sendable () -> Bool)?
    private let cloudPauseGate: (@Sendable () -> Bool)?
    /// Owner opt-in `CloudPauseSendsRichContext`: scrub cloud prompts with
    /// `.forPromptContext` (secrets still removed; emails, phone numbers, and
    /// local paths kept). `nil` means OFF, exactly today's scrubbing.
    private let cloudPauseRichContextGate: (@Sendable () -> Bool)?
    /// The `InstructedReplySoundsEnabled` setting. Stamped (ANDed with Cloud
    /// Pause) on every line as `instructedReplySounds`; `nil` means off.
    private let instructedReplySoundsGate: (@Sendable () -> Bool)?
    /// The `InstructedReplyVoiceEnabled` setting (the `@@` voice option).
    /// Stamped (ANDed with Cloud Pause) on every line as
    /// `instructedReplyVoice`, and re-checked while listening; `nil` means
    /// off, and nothing ever turns the microphone on.
    private let instructedReplyVoiceGate: (@Sendable () -> Bool)?
    /// Builds the transcriber for one listening session. Injectable so
    /// tests never touch a microphone.
    private let voiceTranscriberFactory: @Sendable () -> any VoiceInstructionTranscribing
    /// The one listening session allowed at a time.
    let voiceSessions = VoiceInstructionSessions()
    /// `@@` replies written ahead of the writer's send (memory only).
    let instructedReplySpeculations = InstructedReplySpeculations()
    /// Second takes still being written after their first take landed.
    let instructedReplyAlternates = InstructedReplyAlternates()
    /// Receives each validated text-free `@@` lifecycle event while Cloud
    /// Pause is on (the menu bar check and failure explainer). Never given
    /// any text and never persisted. `nil` drops events.
    private let instructedReplyEventHandler: (@Sendable (InstructedReplyEvent) -> Void)?
    /// Injectable excluded-app lookup for Tier-2 Cloud Pause gating. Defaults
    /// to live `TildeSettings().personalHistoryExcludedApps` when `nil`.
    private let excludedAppsProvider: (@Sendable () -> Set<String>)?
    /// Server-side Secure Event Input check enforced both before and after
    /// invoking `cloudPauseProvider`. Defaults to live `IsSecureEventInputEnabled()`.
    private let secureEventInputChecker: @Sendable () -> Bool
    private let diagnostics: DiagnosticsLog
    private let productProfile: TildeProductProfile
    /// The whole behaviour the app serves, stamped on every response line
    /// so the keyboard runs the same interaction policy and every outcome
    /// event names the configuration that produced it.
    private let configuration: TildeEffectiveConfiguration
    private let queue = DispatchQueue(label: "bar.r3d.tilde.ghost-brain-server")
    private var listenerFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var ownsSocket = false

    init(
        runtime: LlamaServerProcessHost,
        personalHistory: any PersonalHistoryIngesting,
        sceneProvider: (@Sendable (
            String?, String, String?, TypingTargetIdentity?
        ) async -> ScreenScene.Scene?)? = nil,
        targetProvider: (@Sendable (String?, String?) -> TypingTargetIdentity?)? = nil,
        onCompletionActivity: (@Sendable () -> Void)? = nil,
        onScreenMemoryEvent: (@Sendable (ScreenMemoryInputEvent) -> Void)? = nil,
        suggestionsGate: (@Sendable () -> Bool)? = nil,
        screenMemoryToggleGate: (@Sendable () -> Bool)? = nil,
        personalSuggestionsGate: (@Sendable () -> Bool)? = nil,
        personalNextWordProvider: (@Sendable ([String], String?) async -> PersonalNextWordPrediction?)? = nil,
        personalBiasTermsProvider: (@Sendable ([String], String?) -> [WeightedBiasTerm])? = nil,
        personalVoiceScaffoldProvider: (@Sendable (ContinuationRegister, String?) -> String?)? = nil,
        personalPhraseMatchProvider: (@Sendable (String, ContinuationRegister, String?) -> PersonalPhraseMatch?)? = nil,
        cloudPauseProvider: (@Sendable (CloudPauseRequest) async -> CloudPauseProviderResponse?)? = nil,
        cloudPauseRejectionHandler: (@Sendable (CloudPauseRequest) async -> Void)? = nil,
        replyLabGenerationProvider: (@Sendable () -> UInt64)? = nil,
        replyLabServedRecorder: (@Sendable (ReplyLabServedRecord, UInt64?) async -> Void)? = nil,
        replyLabOutcomeRecorder: (@Sendable (ReplyOutcomeEvent, UInt64?) async -> Void)? = nil,
        replyLabAttemptRecorder: (@Sendable (ReplyLabAttemptRecord, UInt64?) async -> Void)? = nil,
        replyLabMessageRecorder: (@Sendable (ReplyOutcomeEvent, ScreenScene.Scene?, UInt64?) async -> Void)? = nil,
        replyLabDisabledHandler: (@Sendable () -> Void)? = nil,
        replyLabGate: (@Sendable () -> Bool)? = nil,
        cloudPauseGate: (@Sendable () -> Bool)? = nil,
        cloudPauseRichContextGate: (@Sendable () -> Bool)? = nil,
        instructedReplySoundsGate: (@Sendable () -> Bool)? = nil,
        instructedReplyVoiceGate: (@Sendable () -> Bool)? = nil,
        voiceTranscriberFactory: (@Sendable () -> any VoiceInstructionTranscribing)? = nil,
        instructedReplyEventHandler: (@Sendable (InstructedReplyEvent) -> Void)? = nil,
        excludedAppsProvider: (@Sendable () -> Set<String>)? = nil,
        secureEventInputChecker: (@Sendable () -> Bool)? = nil,
        diagnostics: DiagnosticsLog = .shared,
        configuration: TildeEffectiveConfiguration? = nil,
        productProfile: TildeProductProfile = PreviewModelSelection.completionProfile(
            for: TildeProductProfile.current
        )
    ) {
        self.runtime = runtime
        self.productProfile = productProfile
        self.configuration = configuration ?? TildeEffectiveConfiguration.resolve(
            build: .current,
            completionProfile: productProfile,
            modelIdentifier: "unspecified"
        )
        let biasCache = LlamaTokenBiasCache(
            baseURL: runtime.baseURL,
            apiKey: runtime.apiKey
        )
        self.tokenBiasCache = biasCache
        self.engine = LlamaCompletionEngine(
            baseURL: runtime.baseURL,
            apiKey: runtime.apiKey,
            tokenBiasCache: biasCache,
            productProfile: productProfile
        )
        self.personalHistory = personalHistory
        self.sceneProvider = sceneProvider
        self.targetProvider = targetProvider
        self.onCompletionActivity = onCompletionActivity
        self.onScreenMemoryEvent = onScreenMemoryEvent
        self.suggestionsGate = suggestionsGate
        self.screenMemoryToggleGate = screenMemoryToggleGate
        self.personalSuggestionsGate = personalSuggestionsGate
        self.personalNextWordProvider = personalNextWordProvider
        self.personalBiasTermsProvider = personalBiasTermsProvider
        self.personalVoiceScaffoldProvider = personalVoiceScaffoldProvider
        self.personalPhraseMatchProvider = personalPhraseMatchProvider
        self.cloudPauseProvider = cloudPauseProvider
        self.cloudPauseRejectionHandler = cloudPauseRejectionHandler
        self.replyLabGenerationProvider = replyLabGenerationProvider
        self.replyLabServedRecorder = replyLabServedRecorder
        self.replyLabOutcomeRecorder = replyLabOutcomeRecorder
        self.replyLabAttemptRecorder = replyLabAttemptRecorder
        self.replyLabMessageRecorder = replyLabMessageRecorder
        self.replyLabDisabledHandler = replyLabDisabledHandler
        self.replyLabGate = replyLabGate
        self.cloudPauseGate = cloudPauseGate
        self.cloudPauseRichContextGate = cloudPauseRichContextGate
        self.instructedReplySoundsGate = instructedReplySoundsGate
        self.instructedReplyVoiceGate = instructedReplyVoiceGate
        self.voiceTranscriberFactory = voiceTranscriberFactory ?? { VoiceInstructionTranscriberFactory.make() }
        self.instructedReplyEventHandler = instructedReplyEventHandler
        self.excludedAppsProvider = excludedAppsProvider
        self.secureEventInputChecker = secureEventInputChecker ?? { IsSecureEventInputEnabled() }
        self.diagnostics = diagnostics
    }

    var isCloudPauseEnabled: Bool {
        (cloudPauseGate?() ?? false) && cloudPauseProvider != nil
    }

    var isReplyLabEnabled: Bool {
        replyLabGate?() ?? false
    }

    /// Read once per request so every scrub site in it agrees.
    var isCloudPauseRichContextEnabled: Bool {
        cloudPauseRichContextGate?() ?? false
    }

    /// `@@` sound effects: the setting AND Cloud Pause, read per line.
    var isInstructedReplySoundsEnabled: Bool {
        isCloudPauseEnabled && (instructedReplySoundsGate?() ?? false)
    }

    /// The `@@` voice option: the setting AND Cloud Pause, read per line.
    var isInstructedReplyVoiceEnabled: Bool {
        isCloudPauseEnabled && (instructedReplyVoiceGate?() ?? false)
    }

    /// One line stamped with the app's current Cloud Pause, Reply Lab, and
    /// `@@` sounds and voice state. Every stamping site goes through here.
    private func stampedAvailability(_ response: GhostBrainResponse) -> GhostBrainResponse {
        response.stamped(
            cloudPauseEnabled: isCloudPauseEnabled,
            replyLabEnabled: isReplyLabEnabled,
            instructedReplySounds: isInstructedReplySoundsEnabled,
            instructedReplyVoice: isInstructedReplyVoiceEnabled
        )
    }

    func clearTokenBiasCache() {
        Task { await tokenBiasCache.clear() }
    }

    func start() -> Bool {
        queue.sync { bindAndListen() }
    }

    func stop() {
        queue.sync {
            source?.cancel()
            source = nil
            if listenerFD >= 0 { close(listenerFD) }
            listenerFD = -1
            if ownsSocket { unlink(Self.socketPath) }
            ownsSocket = false
            if lockFD >= 0 {
                flock(lockFD, LOCK_UN)
                close(lockFD)
            }
            lockFD = -1
        }
    }

    private func bindAndListen() -> Bool {
        let directory = (Self.socketPath as NSString).deletingLastPathComponent
        guard Self.secureSocketDirectory(directory) else {
            DiagnosticsLog.shared.record("ghost-socket-unavailable", metadata: ["reason": "directory"])
            return false
        }
        let lockPath = directory + "/runtime.lock"
        let lockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        var lockInfo = stat()
        guard lockFD >= 0,
              fcntl(lockFD, F_SETFD, FD_CLOEXEC) == 0,
              fchmod(lockFD, S_IRUSR | S_IWUSR) == 0,
              fstat(lockFD, &lockInfo) == 0,
              lockInfo.st_mode & S_IFMT == S_IFREG,
              lockInfo.st_uid == getuid(),
              lockInfo.st_mode & 0o777 == 0o600,
              flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            if lockFD >= 0 { close(lockFD) }
            DiagnosticsLog.shared.record("ghost-socket-unavailable", metadata: ["reason": "already-running"])
            return false
        }
        self.lockFD = lockFD
        unlink(Self.socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            if fd >= 0 { close(fd) }
            releaseLock()
            return false
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathOK = Self.socketPath.withCString { path in
            withUnsafeMutableBytes(of: &address.sun_path) { bytes -> Bool in
                guard strlen(path) < bytes.count else { return false }
                bytes.baseAddress!.assumingMemoryBound(to: CChar.self)
                    .update(from: path, count: strlen(path) + 1)
                return true
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = pathOK && withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 }
        }
        guard bound, listen(fd, 8) == 0, chmod(Self.socketPath, 0o600) == 0,
              Self.isOwnerOnlySocket(Self.socketPath) else {
            close(fd)
            unlink(Self.socketPath)
            releaseLock()
            return false
        }
        listenerFD = fd
        ownsSocket = true
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.resume()
        self.source = source
        return true
    }

    private func releaseLock() {
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        lockFD = -1
    }

    private func acceptOne() {
        let connection = accept(listenerFD, nil, nil)
        guard connection >= 0 else { return }
        guard fcntl(connection, F_SETFD, FD_CLOEXEC) == 0 else {
            close(connection)
            return
        }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigpipe: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))

        // Clock starts here, not inside the task: the wait for a cooperative
        // pool slot is part of accept-to-parsed, and under load it is exactly
        // the tail this measurement exists to expose. Monotonic, so a clock
        // step cannot fabricate a 0ms sample for the percentiles.
        let acceptedAt = ProcessInfo.processInfo.systemUptime
        Task.detached(priority: .userInitiated) { [weak self] in
            var shouldCloseConnection = true
            defer { if shouldCloseConnection { close(connection) } }
            guard let self else { return }
            guard Self.authorizedPeer(connection) else {
                _ = Self.write(.unavailable, to: connection)
                return
            }
            guard case let .success(request) = Self.readRequest(
                connection,
                allowingPunctuation: self.configuration.interaction.requestsAfterPunctuation,
                allowingMidWord: self.configuration.interaction.requestsMidWordContinuation
            ) else {
                _ = Self.write(.invalidRequest, to: connection)
                return
            }
            // `authorizedPeer` resolves two full code-signing identities (the
            // peer's and our own) per accepted connection; that plus the wire
            // read is the most expensive fixed cost on the request path, and it
            // runs before `ghost-request-timing` starts counting. Its own event
            // rather than a second field on that one: a second timing field
            // would re-key the existing series and hand its whole-request
            // budget to this segment alone, leaving the sum unbudgeted.
            DiagnosticsLog.shared.record("ghost-handshake-timing", metadata: [
                "handshakeMilliseconds": String(Self.milliseconds(since: acceptedAt)),
            ])
            if case let .personalHistory(events) = request {
                let accepted = await self.personalHistory.ingest(events)
                _ = Self.write(accepted ? .recorded : .error, to: connection)
                return
            }
            if case let .replyOutcome(event) = request {
                shouldCloseConnection = false
                Task.detached(priority: .utility) { [weak self] in
                    defer { close(connection) }
                    guard let self else { return }
                    await self.recordReplyOutcome(event)
                    _ = Self.write(self.stampedAvailability(.recorded), to: connection)
                }
                return
            }
            if case let .screenMemory(event) = request {
                self.onScreenMemoryEvent?(event)
                _ = Self.write(self.stampedAvailability(.recorded), to: connection)
                return
            }
            if case let .instructedReplyEvent(event) = request {
                _ = Self.write(self.recordInstructedReplyEvent(event), to: connection)
                return
            }
            if case let .alternate(ticket) = request {
                // Waits for a second take still being written; text the
                // app produced for this keyboard only.
                let alternate = await self.instructedReplyAlternates.take(ticket)
                let line: GhostBrainResponse = alternate.map {
                    GhostBrainResponse.suggestion($0, register: .chat, source: .cloudPause, alternates: nil)
                } ?? .silence(reason: .noSuggestion, opportunityID: nil)
                _ = self.writeStamped(line, to: connection)
                return
            }
            if case let .voiceInstruction(command, app) = request {
                switch command.action {
                case .finish:
                    self.voiceSessions.finish(id: command.sessionID)
                    _ = self.writeStamped(.recorded, to: connection)
                case .listen:
                    // Listening outlives the 1 s socket timeouts set at
                    // accept; heartbeats keep the keyboard's side alive.
                    var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
                    setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
                    let terminal = await self.handleVoiceListen(command, app: app, connection: connection)
                    // Start the reply the keyboard is about to ask for before
                    // handing it the transcript: its request is served from
                    // this one instead of waiting on the round trip.
                    self.writeAheadSpokenReply(terminal, command: command, app: app)
                    _ = self.writeStamped(terminal, to: connection)
                }
                return
            }
            guard case let .completion(completionRequest) = request else { return }
            // "P99 at every section" (2026-08-18): request total, parse to
            // response write. `defer` — not a single emit call at the
            // bottom of the closure — so every early return below (runtime
            // not ready, suggestions gate silence, sensitive-scene silence,
            // plus the normal completed path) still reports its own
            // duration, the same way `defer { close(connection) }` above
            // already guarantees cleanup on every exit.
            let requestStartedAt = ProcessInfo.processInfo.systemUptime
            var preInferenceMilliseconds: Int?
            defer {
                var timing = [
                    "requestMilliseconds": String(Self.milliseconds(since: requestStartedAt)),
                ]
                if let preInferenceMilliseconds {
                    timing["preInferenceMilliseconds"] = String(preInferenceMilliseconds)
                }
                DiagnosticsLog.shared.record("ghost-request-timing", metadata: timing)
            }
            let opportunityID = completionRequest.opportunityID
            if completionRequest.effectiveKind != .standard {
                guard self.isCloudPauseEnabled else {
                    self.recordCloudPauseSkipped(kind: completionRequest.effectiveKind, reason: .off)
                    _ = self.writeStamped(
                        .silence(reason: .suggestionsPaused, opportunityID: opportunityID),
                        to: connection
                    )
                    return
                }
                if completionRequest.effectiveKind == .instructedReply, completionRequest.speculative == true {
                    // Written ahead of the writer's send; held in memory and
                    // served to the real request only if it matches exactly.
                    let started = self.startInstructedReplySpeculation(completionRequest)
                    _ = self.writeStamped(started ? .recorded : .silence(reason: .noSuggestion, opportunityID: opportunityID), to: connection)
                    return
                }
                self.onCompletionActivity?()
                // A streaming `@@` request gets text-free progress lines on
                // the same connection, written the way streamed partials
                // are: non-final, stamped, and never after the terminal line.
                let progressSink: InstructedReplyProgressSink? =
                    completionRequest.effectiveKind == .instructedReply
                        && completionRequest.supportsStreamingResponses
                    ? InstructedReplyProgressSink { [weak self] step in
                        _ = self?.writeStamped(.progress(step, opportunityID: opportunityID), to: connection)
                    }
                    : nil
                let cloudTask = Task {
                    completionRequest.effectiveKind == .instructedReply
                        ? await self.handleInstructedReply(completionRequest, progress: progressSink)
                        : await self.handleCloudPause(completionRequest)
                }
                let disconnect = DispatchSource.makeReadSource(
                    fileDescriptor: connection,
                    queue: .global(qos: .userInitiated)
                )
                disconnect.setEventHandler {
                    var byte: UInt8 = 0
                    let count = recv(connection, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                    if count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                        cloudTask.cancel()
                    }
                }
                disconnect.resume()
                let response = await cloudTask.value
                progressSink?.close()
                if !cloudTask.isCancelled {
                    if self.writeStamped(response, to: connection),
                       response.outcome == .suggestion,
                       let text = response.suggestion {
                        DiagnosticsLog.shared.record("suggestion-served", metadata: [
                            "app": completionRequest.app ?? "unknown",
                            "chars": String(text.count),
                            "source": TextFreeCandidateSource.cloudPause.rawValue,
                        ])
                    }
                }
                await withCheckedContinuation { continuation in
                    disconnect.setCancelHandler { continuation.resume() }
                    disconnect.cancel()
                }
                return
            }
            preInferenceMilliseconds = await self.handleStandardCompletion(
                completionRequest,
                connection: connection,
                requestStartedAt: requestStartedAt
            )
        }
    }

    /// Handles one Tier-1 `.standard` completion request on `connection` (owned
    /// and closed by the caller). `isReadyForCompletion` and `decide` default
    /// to the live `runtime` and `engine` and are injectable so host-level
    /// tests can drive streaming partials and client disconnect/cancel over a
    /// local socket pair without spawning `llama-server`.
    @discardableResult
    func handleStandardCompletion(
        _ completionRequest: GhostBrainRequest,
        connection: Int32,
        requestStartedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isReadyForCompletion: (@Sendable () async -> Bool)? = nil,
        decide: (@Sendable (
            _ textBeforeCursor: String,
            _ appBundleIdentifier: String?,
            _ scene: ScreenScene.Scene?,
            _ experimentArm: String?,
            _ personalBiasTerms: [WeightedBiasTerm],
            _ personalVoiceScaffold: String?,
            _ personalPhraseMatch: PersonalPhraseMatch?,
            _ onPartialSuggestion: @escaping @Sendable (CompletionSuggestion, Int) -> Void
        ) async throws -> LlamaCompletionEngine.Decision)? = nil
    ) async -> Int? {
        let opportunityID = completionRequest.opportunityID
        self.onCompletionActivity?()
        let replyLabGeneration = self.isReplyLabEnabled ? self.replyLabGenerationProvider?() : nil
        let isReady: Bool
        if let isReadyForCompletion {
            isReady = await isReadyForCompletion()
        } else {
            isReady = await self.runtime.isReadyForCompletion()
        }
        guard isReady else {
            _ = self.writeStamped(
                GhostBrainResponse.unavailable.stamped(
                    opportunityID: opportunityID, reason: .runtimeUnavailable, generated: false
                ),
                to: connection
            )
            return nil
        }
        // Check the instant UserDefaults master toggle synchronously first;
        // if off, silence immediately without touching the helper. Start
        // the slower (~10–22 ms) TCC `suggestionsGate` right after
        // readiness so it overlaps concurrently with target/scene/inference
        // while still gating every partial and terminal write fail-closed.
        guard self.screenMemoryToggleGate?() ?? true else {
            _ = self.writeStamped(.silence(reason: .suggestionsPaused, opportunityID: opportunityID), to: connection)
            return nil
        }
        let suggestionsGateTask: Task<Bool, Never>? = self.suggestionsGate.map { gate in
            Task.detached(priority: .userInitiated) { gate() }
        }

        let expectedTarget = self.targetProvider?(
            completionRequest.app,
            completionRequest.fieldSessionIdentifier
        )
        if self.targetProvider != nil, expectedTarget == nil {
            suggestionsGateTask?.cancel()
            _ = self.writeStamped(.silence(reason: .fieldTargetLost, opportunityID: opportunityID), to: connection)
            return nil
        }
        let targetIsCurrent: @Sendable () -> Bool = { [targetProvider = self.targetProvider] in
            guard let targetProvider else { return true }
            return targetProvider(
                completionRequest.app,
                completionRequest.fieldSessionIdentifier
            ) == expectedTarget
        }

        // Read-only and fast (an actor property read, not a capture) —
        // resolved before the completion Task starts so the request
        // that follows already carries whatever context exists.
        let scene = await self.sceneProvider?(
            completionRequest.app,
            completionRequest.context,
            completionRequest.fieldSessionIdentifier,
            expectedTarget
        )
        guard targetIsCurrent() else {
            suggestionsGateTask?.cancel()
            _ = self.writeStamped(.silence(reason: .fieldTargetLost, opportunityID: opportunityID), to: connection)
            return nil
        }

        if SensitiveScenePolicy.isSensitive(scene: scene) {
            suggestionsGateTask?.cancel()
            _ = self.writeStamped(.silence(reason: .sensitiveScene, opportunityID: opportunityID), to: connection)
            DiagnosticsLog.shared.record("suggestion-suppressed", metadata: ["reason": "sensitive-scene"])
            return nil
        }
        if let reason = SceneSuggestionPolicy.suppressionReason(
            scene: scene,
            textBeforeCursor: completionRequest.context,
            options: self.productProfile.sceneSuggestionOptions
        ) {
            suggestionsGateTask?.cancel()
            _ = self.writeStamped(
                .silence(reason: SuggestionDecisionReason(scene: reason), opportunityID: opportunityID),
                to: connection
            )
            DiagnosticsLog.shared.record(
                "suggestion-suppressed",
                metadata: ["reason": reason.rawValue]
            )
            return nil
        }

            // Read fresh, before either task starts, so the personal lookup
            // (if any) runs CONCURRENTLY with the llama call, not after it —
            // "never lengthen latency" (docs/plans/road-to-paid.md Phase 3).
            let personalSuggestionsEnabled = self.personalSuggestionsGate?() ?? false
            // The register the generator composes with: the same pure
            // function of the same scene and host the engine applies, sent
            // back on every response line so the outcome ledger records
            // what actually ran instead of re-deriving a register from the
            // host bundle (which calls a Screen-Memory chat reply in a
            // browser "prose").
            let register = ContinuationRegister.following(
                scene: scene,
                hostBundleIdentifier: completionRequest.app
            )
            // The provider resolves the race itself when it finishes, so every
            // waiter (the streaming gate, the terminal await) registers with
            // the race and can be released by its own deadline; nothing is
            // ever left blocked on the provider's task.
            let personalRace: PersonalLookupRace? = {
                guard personalSuggestionsEnabled, self.personalNextWordProvider != nil else {
                    return nil
                }
                let tailWords = Self.personalTailWords(fromContext: completionRequest.context)
                guard !tailWords.isEmpty else { return nil }
                return PersonalLookupRace()
            }()
            let personalPredictionTask: Task<Void, Never>? = personalRace.map { race in
                let tailWords = Self.personalTailWords(fromContext: completionRequest.context)
                let provider = self.personalNextWordProvider!
                return Task { race.resolve(await provider(tailWords, completionRequest.app)) }
            }
            // Stream stable complete-word prefixes to peers that asked for
            // them. A personal prediction may replace the base ghost's first
            // word, so when one is actually racing the sink holds the first
            // prefix for a bounded window rather than giving up streaming
            // for the whole request (see `PartialResponseSink`).
            let configuration = self.configuration
            let cloudPauseEnabled = self.isCloudPauseEnabled
            let replyLabEnabled = self.isReplyLabEnabled
            let instructedReplySounds = self.isInstructedReplySoundsEnabled
            let instructedReplyVoice = self.isInstructedReplyVoiceEnabled
            let midWordContext = RawContinuationPrompt.endsMidWord(completionRequest.context)
            let partials = PartialResponseSink(
                enabled: completionRequest.supportsStreamingResponses,
                holdingForPersonal: personalPredictionTask != nil,
                holdingForPermission: suggestionsGateTask != nil,
                register: register,
                midWordContext: midWordContext,
                opportunityID: opportunityID,
                holdDeadlineNanoseconds: Self.personalStreamHoldNanoseconds,
                targetIsCurrent: targetIsCurrent,
                write: { response in
                    Self.write(
                        response.stamped(
                            configuration: configuration,
                            cloudPauseEnabled: cloudPauseEnabled,
                            replyLabEnabled: replyLabEnabled,
                            instructedReplySounds: instructedReplySounds,
                            instructedReplyVoice: instructedReplyVoice
                        ),
                        to: connection
                    )
                }
            )
            let personalVoiceScaffold = self.personalVoiceScaffoldProvider?(register, completionRequest.app)
            let personalBiasTerms: [WeightedBiasTerm]
            if personalSuggestionsEnabled, !midWordContext, let biasProvider = self.personalBiasTermsProvider {
                let tailWords = Self.personalTailWords(fromContext: completionRequest.context)
                personalBiasTerms = biasProvider(tailWords, completionRequest.app)
            } else {
                personalBiasTerms = []
            }
            let personalPhraseMatch: PersonalPhraseMatch?
            if personalSuggestionsEnabled, !midWordContext, let phraseProvider = self.personalPhraseMatchProvider {
                personalPhraseMatch = phraseProvider(completionRequest.context, register, completionRequest.app)
            } else {
                personalPhraseMatch = nil
            }
            let preInferenceMilliseconds = Self.milliseconds(since: requestStartedAt)
            let completion = Task {
                let onPartial: @Sendable (CompletionSuggestion, Int) -> Void = {
                    partials.send($0, firstStableWordMilliseconds: $1)
                }
                if let decide {
                    return try await decide(
                        completionRequest.context,
                        completionRequest.app,
                        scene,
                        completionRequest.experimentArm,
                        personalBiasTerms,
                        personalVoiceScaffold,
                        personalPhraseMatch,
                        onPartial
                    )
                }
                return try await self.engine.decide(
                    textBeforeCursor: completionRequest.context,
                    appBundleIdentifier: completionRequest.app,
                    scene: scene,
                    experimentArm: completionRequest.experimentArm,
                    personalBiasTerms: personalBiasTerms,
                    personalVoiceScaffold: personalVoiceScaffold,
                    personalPhraseMatch: personalPhraseMatch,
                    onPartialSuggestion: onPartial
                )
            }
            partials.onWriteFailure = { completion.cancel() }
            let permissionObserver: Task<Void, Never>? = suggestionsGateTask.map { gateTask in
                Task { [weak partials] in
                    let allowed = await gateTask.value
                    partials?.resolvePermission(allowed)
                    if !allowed {
                        completion.cancel()
                        personalPredictionTask?.cancel()
                    }
                }
            }
            // The gate must learn the answer as soon as it exists rather than
            // after generation finishes; its waiter is released by the same
            // deadline the terminal await uses.
            // Its clock is the request's, not the 250 ms terminal deadline: a
            // late answer that still precedes a slow model's first partial
            // must reach the gate. The waiter leaves the race when this task
            // is cancelled at the end of the request.
            let personalObserver: Task<Void, Never>? = personalRace.map { race in
                Task { [weak partials] in
                    if case let .predicted(prediction) = await race.value(
                        deadlineNanoseconds: Self.personalObserverCeilingNanoseconds
                    ) {
                        partials?.resolvePersonal(prediction)
                    }
                }
            }
            let disconnect = DispatchSource.makeReadSource(
                fileDescriptor: connection,
                queue: .global(qos: .userInitiated)
            )
            disconnect.setEventHandler {
                var byte: UInt8 = 0
                let count = recv(connection, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                if count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    completion.cancel()
                    personalPredictionTask?.cancel()
                }
            }
            disconnect.resume()
            let result = await completion.result
            // No partial may be written from here on: the terminal line is
            // next, and a held prefix flushed after it would land inside or
            // behind the answer it is supposed to precede.
            partials.finish()
            let suggestionsAllowed = await (suggestionsGateTask?.value ?? true)
                && (self.screenMemoryToggleGate?() ?? true)
            permissionObserver?.cancel()
            guard suggestionsAllowed else {
                personalObserver?.cancel()
                personalPredictionTask?.cancel()
                _ = self.writeStamped(.silence(reason: .suggestionsPaused, opportunityID: opportunityID), to: connection)
                await withCheckedContinuation { continuation in
                    disconnect.setCancelHandler { continuation.resume() }
                    disconnect.cancel()
                }
                return preInferenceMilliseconds
            }
            let personalPrediction: PersonalNextWordPrediction?
            switch result {
            case .success:
                personalPrediction = await Self.awaitPersonalPrediction(personalRace)
            case .failure:
                // This result is about to become an error/timeout response
                // and the personal prediction would be discarded either
                // way — don't let a slow personal lookup hold up writing it.
                personalPredictionTask?.cancel()
                personalPrediction = nil
            }
            personalObserver?.cancel()
            // Whatever the terminal wait decided, the provider's work is over:
            // a lookup that missed its deadline must not queue behind the
            // next request's on the shared actor.
            personalPredictionTask?.cancel()
            if personalSuggestionsEnabled, completionRequest.supportsStreamingResponses {
                DiagnosticsLog.shared.record(
                    "personal-stream-hold",
                    metadata: partials.holdDiagnostics()
                )
            }
            guard !completion.isCancelled else {
                if let streamedText = partials.lastStreamedText {
                    self.recordLocalServed(
                        opportunityID: opportunityID,
                        app: completionRequest.app,
                        context: completionRequest.context,
                        scene: scene,
                        text: streamedText,
                        source: nil,
                        register: register,
                        generatorMilliseconds: nil,
                        firstStableWordMilliseconds: partials.streamedFirstStableWordMilliseconds,
                        requestMilliseconds: Self.milliseconds(since: requestStartedAt),
                        streamCancelled: true,
                        expectedGeneration: replyLabGeneration,
                        suggestionsAllowed: suggestionsAllowed
                    )
                }
                await withCheckedContinuation { continuation in
                    disconnect.setCancelHandler { continuation.resume() }
                    disconnect.cancel()
                }
                return preInferenceMilliseconds
            }
            guard targetIsCurrent() else {
                _ = self.writeStamped(.silence(reason: .fieldTargetLost, opportunityID: opportunityID), to: connection)
                await withCheckedContinuation { continuation in
                    disconnect.setCancelHandler { continuation.resume() }
                    disconnect.cancel()
                }
                return preInferenceMilliseconds
            }

            let response: GhostBrainResponse
            let servedMetadata: [String: String]?
            var source: PersonalSuggestionSource?
            var replyLabLocal: (text: String, generatorMilliseconds: Int?, firstStableWordMilliseconds: Int?)?
            switch result {
            case let .success(decision):
                let baseText = decision.suggestion.map {
                    Self.servedText($0.visibleText, midWord: midWordContext)
                } ?? ""
                var text = baseText
                if personalSuggestionsEnabled {
                    // `streamedPrefix` is the grow-only promise: a prefix
                    // already on screen is never replaced, so a personal
                    // answer that arrives after the stream opened loses to
                    // the base ghost the writer is reading.
                    let applied = PersonalSuggestionPolicy.finalSuggestion(
                        baseGhost: baseText,
                        personalPrediction: personalPrediction,
                        streamedPrefix: partials.didStream
                    )
                    text = applied.text
                    source = applied.source
                }
                // The receipt names the engine's reason when nothing is
                // served; a base candidate the personal layer emptied is
                // an empty output, not a policy verdict the engine reached.
                let reason: SuggestionDecisionReason = text.isEmpty
                    ? (decision.suggestion == nil ? decision.reason : .emptyOutput)
                    : .shown
                response = GhostBrainResponse.suggestion(
                    text,
                    register: register,
                    source: TextFreeCandidateSource(personal: source)
                ).stamped(
                    opportunityID: opportunityID,
                    reason: reason,
                    generated: decision.generated,
                    generatorMilliseconds: decision.generatorMilliseconds,
                    firstStableWordMilliseconds: decision.firstStableWordMilliseconds
                )
                servedMetadata = text.isEmpty ? nil : Self.servedMetadata(
                    app: completionRequest.app,
                    text: text,
                    source: source
                )
                if !text.isEmpty {
                    replyLabLocal = (text, decision.generatorMilliseconds, decision.firstStableWordMilliseconds)
                }
            case let .failure(error):
                self.runtime.reportCompletionFailure()
                let timedOut = (error as? URLError)?.code == .timedOut
                response = (timedOut ? GhostBrainResponse.timeout : .error).stamped(
                    opportunityID: opportunityID,
                    reason: timedOut ? .timeout : .protocolError,
                    generated: false
                )
                servedMetadata = nil
            }
            let wroteFinal = self.writeStamped(response, to: connection)
            if wroteFinal, let servedMetadata {
                DiagnosticsLog.shared.record("suggestion-served", metadata: servedMetadata)
                if let source {
                    PersonalSuggestionStats.record(source: source)
                }
                if let replyLabLocal {
                    self.recordLocalServed(
                        opportunityID: opportunityID,
                        app: completionRequest.app,
                        context: completionRequest.context,
                        scene: scene,
                        text: replyLabLocal.text,
                        source: source,
                        register: register,
                        generatorMilliseconds: replyLabLocal.generatorMilliseconds,
                        firstStableWordMilliseconds: replyLabLocal.firstStableWordMilliseconds,
                        requestMilliseconds: Self.milliseconds(since: requestStartedAt),
                        expectedGeneration: replyLabGeneration,
                        suggestionsAllowed: suggestionsAllowed
                    )
                }
            } else if !wroteFinal, let streamedText = partials.lastStreamedText {
                self.recordLocalServed(
                    opportunityID: opportunityID,
                    app: completionRequest.app,
                    context: completionRequest.context,
                    scene: scene,
                    text: streamedText,
                    source: nil,
                    register: register,
                    generatorMilliseconds: nil,
                    firstStableWordMilliseconds: partials.streamedFirstStableWordMilliseconds,
                    requestMilliseconds: Self.milliseconds(since: requestStartedAt),
                    streamCancelled: true,
                    expectedGeneration: replyLabGeneration,
                    suggestionsAllowed: suggestionsAllowed
                )
            }
            // Cancel and wait for the disconnect read source after writing the
            // terminal response, before `defer { close(connection) }` runs, so
            // cancellation overhead never delays delivery to the IME.
            await withCheckedContinuation { continuation in
                disconnect.setCancelHandler { continuation.resume() }
                disconnect.cancel()
            }
            return preInferenceMilliseconds
    }

    /// Fixed allowlisted skip reasons emitted on `cloud-pause-skipped`.
    /// Never includes prompt, scene, or completion text.
    private enum CloudPauseSkipReason: String {
        case off = "off"
        case paused = "paused"
        case excludedApp = "excluded-app"
        case secureInput = "secure-input"
        case targetMissing = "target-missing"
        case sceneMissing = "scene-missing"
        case sceneSensitive = "scene-sensitive"
        case sceneNotActionable = "scene-not-actionable"
        case sceneSuppressed = "scene-suppressed"
        case emptyContext = "empty-context"
        case providerEmpty = "provider-empty"
        case redactionLeak = "redaction-leak"
        case cleanedEmpty = "cleaned-empty"
        case sceneEcho = "scene-echo"
        case unsupportedFact = "unsupported-fact"
        case targetChanged = "target-changed"
        /// A steering follow-up whose previous reply scrubbed to nothing.
        case refineEmpty = "refine-empty"
    }

    /// Seconds an empty-cursor request may wait for the front-window target
    /// and the focus-triggered capture to land before giving up.
    static let emptyCursorFocusSettleSeconds: TimeInterval = 1.2
    static let emptyCursorFocusPollNanoseconds: UInt64 = 40_000_000

    final class CloudPauseFunnelTrace: @unchecked Sendable {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let replyLabGeneration: UInt64?
        var stage = "none"
        var origin = "none"
        var sceneWaitMilliseconds: Int?
        var app: String?
        // Reply Lab only (memory-only until written). `textAllowed` flips on
        // once the request passed every privacy, sensitivity, injection, and
        // suppression gate; before that an attempt is recorded text-free.
        var textAllowed = false
        var context: String?
        var scene: ScreenScene.Scene?
        var turn: CloudPauseTurnTrace?
        var generatorMilliseconds: Int?
        var richContext = false
        var instruction: String?

        init(replyLabGeneration: UInt64? = nil) {
            self.replyLabGeneration = replyLabGeneration
        }
    }

    private func recordCloudPauseFunnel(kind: GhostBrainRequestKind, trace: CloudPauseFunnelTrace) {
        var metadata = [
            "kind": kind.rawValue,
            "app": trace.app ?? "unknown",
            "stage": trace.stage,
            "origin": trace.origin,
            "totalMilliseconds": String(Self.milliseconds(since: trace.startedAt)),
        ]
        if let wait = trace.sceneWaitMilliseconds {
            metadata["sceneWaitMilliseconds"] = String(wait)
        }
        diagnostics.record("cloud-pause-funnel", metadata: metadata)
    }

    private func recordCloudPauseSkipped(
        kind: GhostBrainRequestKind,
        reason: CloudPauseSkipReason,
        trace: CloudPauseFunnelTrace
    ) {
        trace.stage = reason.rawValue
        recordCloudPauseSkipped(kind: kind, reason: reason)
    }

    private func recordCloudPauseSkipped(
        kind: GhostBrainRequestKind,
        reason: CloudPauseSkipReason
    ) {
        diagnostics.record(
            "cloud-pause-skipped",
            metadata: [
                "kind": kind.rawValue,
                "reason": reason.rawValue,
            ]
        )
    }

    /// Handles Tier-2 `.emptyCursor` and `.pauseEscalation` requests fail-closed:
    /// every privacy, permission, excluded-app, target-identity, scene-safety,
    /// secret-scrubbing, output-cleaning, echo, and grounding gate runs before a
    /// suggestion can ever be served. `internal` so unit tests can exercise the
    /// complete orchestrator deterministically without touching the live socket.
    func handleCloudPause(_ completionRequest: GhostBrainRequest) async -> GhostBrainResponse {
        let kind = completionRequest.effectiveKind
        let opportunityID = completionRequest.opportunityID
        guard kind == .emptyCursor || kind == .pauseEscalation else {
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        // One privacy-safe `cloud-pause-funnel` line per Tier-2 request: the
        // last gate reached, where the reply came from, and how long focus
        // settling and the whole request took. Fixed tokens and integers only.
        let trace = CloudPauseFunnelTrace(
            replyLabGeneration: isReplyLabEnabled ? replyLabGenerationProvider?() : nil
        )
        if let app = completionRequest.app, PersonalHistoryEvent.validBundleIdentifier(app) {
            trace.app = app
        }
        defer {
            recordCloudPauseFunnel(kind: kind, trace: trace)
            recordCloudPauseAttempt(kind: kind, opportunityID: opportunityID, trace: trace)
        }
        guard cloudPauseGate?() == true,
              let cloudPauseProvider else {
            recordCloudPauseSkipped(kind: kind, reason: .off, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard !secureEventInputChecker() else {
            recordCloudPauseSkipped(kind: kind, reason: .secureInput, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard screenMemoryToggleGate?() ?? true,
              suggestionsGate?() ?? true else {
            recordCloudPauseSkipped(kind: kind, reason: .paused, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        // Fail closed when app identity is absent/invalid or on the exclusion list
        // (shared with Personal History + DefaultExcludedApps password managers).
        guard let appBundle = completionRequest.app,
              PersonalHistoryEvent.validBundleIdentifier(appBundle) else {
            recordCloudPauseSkipped(kind: kind, reason: .targetMissing, trace: trace)
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        let configuredExcludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(appBundle, configuredExcludedApps: configuredExcludedApps) else {
            recordCloudPauseSkipped(kind: kind, reason: .excludedApp, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }

        // An empty-cursor request is sent ~30 ms after focus, before the
        // front-window identity and the focus-triggered capture have caught
        // up. Failing on that race silenced every click in the 2026-11-27
        // dogfood while the read-ahead started by the same capture finished
        // into a cache nobody asked again, so empty-cursor requests briefly
        // wait for focus to settle instead (bounded; the IME's Tier-2 socket
        // timeout covers this wait plus a full cloud turn).
        let focusSettleDeadline = ProcessInfo.processInfo.systemUptime
            + (kind == .emptyCursor ? Self.emptyCursorFocusSettleSeconds : 0)
        var resolvedTarget = targetProvider?(
            completionRequest.app,
            completionRequest.fieldSessionIdentifier
        )
        if let targetProvider, resolvedTarget == nil, kind == .emptyCursor {
            while resolvedTarget == nil,
                  ProcessInfo.processInfo.systemUptime < focusSettleDeadline,
                  !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.emptyCursorFocusPollNanoseconds)
                guard !Task.isCancelled else { break }
                resolvedTarget = targetProvider(
                    completionRequest.app,
                    completionRequest.fieldSessionIdentifier
                )
            }
        }
        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        let expectedTarget = resolvedTarget
        if targetProvider != nil, expectedTarget == nil {
            recordCloudPauseSkipped(kind: kind, reason: .targetMissing, trace: trace)
            return .silence(reason: .fieldTargetLost, opportunityID: opportunityID)
        }
        if let targetBundle = expectedTarget?.bundleIdentifier,
           DefaultExcludedApps.isExcluded(targetBundle, configuredExcludedApps: configuredExcludedApps) {
            recordCloudPauseSkipped(kind: kind, reason: .excludedApp, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        let targetIsCurrent: @Sendable () -> Bool = { [targetProvider = self.targetProvider] in
            guard let targetProvider else { return true }
            return targetProvider(
                completionRequest.app,
                completionRequest.fieldSessionIdentifier
            ) == expectedTarget
        }

        let trimmedContext = completionRequest.context.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .emptyCursor:
            guard trimmedContext.isEmpty else {
                recordCloudPauseSkipped(kind: kind, reason: .emptyContext, trace: trace)
                return .silence(reason: .emptyPrompt, opportunityID: opportunityID)
            }
        case .pauseEscalation:
            guard !trimmedContext.isEmpty else {
                recordCloudPauseSkipped(kind: kind, reason: .emptyContext, trace: trace)
                return .silence(reason: .emptyPrompt, opportunityID: opportunityID)
            }
        case .standard, .instructedReply:
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }

        var scene = await sceneProvider?(
            completionRequest.app,
            completionRequest.context,
            completionRequest.fieldSessionIdentifier,
            expectedTarget
        )
        if kind == .emptyCursor, scene == nil, let sceneProvider {
            let waitStartedAt = ProcessInfo.processInfo.systemUptime
            while scene == nil,
                  ProcessInfo.processInfo.systemUptime < focusSettleDeadline,
                  !Task.isCancelled,
                  targetIsCurrent() {
                try? await Task.sleep(nanoseconds: Self.emptyCursorFocusPollNanoseconds)
                guard !Task.isCancelled else { break }
                scene = await sceneProvider(
                    completionRequest.app,
                    completionRequest.context,
                    completionRequest.fieldSessionIdentifier,
                    expectedTarget
                )
            }
            trace.sceneWaitMilliseconds = Self.milliseconds(since: waitStartedAt)
        }
        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        guard targetIsCurrent() else {
            recordCloudPauseSkipped(kind: kind, reason: .targetChanged, trace: trace)
            return .silence(reason: .fieldTargetLost, opportunityID: opportunityID)
        }
        if SensitiveScenePolicy.isSensitive(scene: scene) {
            diagnostics.record("suggestion-suppressed", metadata: ["reason": "sensitive-scene"])
            recordCloudPauseSkipped(kind: kind, reason: .sceneSensitive, trace: trace)
            return .silence(reason: .sensitiveScene, opportunityID: opportunityID)
        }

        // Scrub every text surface with `SecretRules` (.forPersistence removes
        // structured secrets, emails, and phone numbers; the owner's
        // rich-context opt-in uses .forPromptContext, which still removes
        // structured secrets) BEFORE scene-policy checks and BEFORE crossing
        // into `cloudPauseProvider`. Personal History remains strictly
        // on-device and is never loaded or sent here.
        let richContext = isCloudPauseRichContextEnabled
        let scrubConfig = CloudPausePromptBuilder.scrubConfig(richContext: richContext)
        let scrubbedContext = SecretRules.scrub(
            completionRequest.context,
            config: scrubConfig
        ).clean
        let scrubbedScene = CloudPausePolicy.scrubScene(scene, config: scrubConfig)

        // `SceneSuggestionPolicy.suppressionReason` scans turns and reference
        // snippets; also screen `windowTitle` (raw and scrubbed) so a prompt
        // injection placed in a window title fails closed before calling cloud.
        let windowTitles = [scene?.windowTitle, scrubbedScene?.windowTitle]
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
               options: productProfile.sceneSuggestionOptions
           ) == .promptInjection {
            diagnostics.record(
                "suggestion-suppressed",
                metadata: ["reason": SceneSuggestionPolicy.SuppressionReason.promptInjection.rawValue]
            )
            recordCloudPauseSkipped(kind: kind, reason: .sceneSuppressed, trace: trace)
            return .silence(reason: .promptInjectionScene, opportunityID: opportunityID)
        }

        switch kind {
        case .emptyCursor:
            guard let scrubbedScene else {
                recordCloudPauseSkipped(kind: kind, reason: .sceneMissing, trace: trace)
                return .silence(reason: .noIncomingTurn, opportunityID: opportunityID)
            }
            if let reason = CloudPausePolicy.emptyCursorSuppressionReason(
                scene: scrubbedScene,
                options: productProfile.sceneSuggestionOptions
            ) {
                diagnostics.record(
                    "suggestion-suppressed",
                    metadata: ["reason": reason.rawValue]
                )
                recordCloudPauseSkipped(kind: kind, reason: .sceneSuppressed, trace: trace)
                return .silence(reason: SuggestionDecisionReason(scene: reason), opportunityID: opportunityID)
            }
            trace.textAllowed = true
            trace.context = scrubbedContext
            trace.scene = scrubbedScene
            guard CloudPausePolicy.isActionableEmptyCursorScene(scrubbedScene) else {
                recordCloudPauseSkipped(kind: kind, reason: .sceneNotActionable, trace: trace)
                return .silence(reason: .noIncomingTurn, opportunityID: opportunityID)
            }
        case .pauseEscalation:
            if let reason = SceneSuggestionPolicy.suppressionReason(
                scene: scene,
                textBeforeCursor: completionRequest.context,
                options: productProfile.sceneSuggestionOptions
            ) {
                diagnostics.record(
                    "suggestion-suppressed",
                    metadata: ["reason": reason.rawValue]
                )
                recordCloudPauseSkipped(kind: kind, reason: .sceneSuppressed, trace: trace)
                return .silence(reason: SuggestionDecisionReason(scene: reason), opportunityID: opportunityID)
            }
            trace.textAllowed = true
            trace.context = scrubbedContext
            trace.scene = scrubbedScene
        case .standard, .instructedReply:
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }

        let register = ContinuationRegister.following(
            scene: scene,
            hostBundleIdentifier: completionRequest.app
        )

        let rawTitleDigest = CloudPausePolicy.emptyCursorTitleDigest(
            appBundleIdentifier: appBundle,
            windowTitle: scene?.windowTitle
        )
        let cloudRequest = CloudPauseRequest(
            kind: kind,
            scrubbedContext: scrubbedContext,
            register: register,
            scrubbedScene: scrubbedScene,
            appBundleIdentifier: appBundle,
            fieldSessionIdentifier: completionRequest.fieldSessionIdentifier,
            windowTitleDigest: rawTitleDigest,
            richContext: richContext
        )
        trace.richContext = richContext

        // Re-check every safety/privacy gate immediately before dispatching to
        // `cloudPauseProvider`, since focus-settle waiting can span up to 1.2 s.
        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        guard cloudPauseGate?() == true else {
            recordCloudPauseSkipped(kind: kind, reason: .off, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard !secureEventInputChecker() else {
            recordCloudPauseSkipped(kind: kind, reason: .secureInput, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard screenMemoryToggleGate?() ?? true,
              suggestionsGate?() ?? true else {
            recordCloudPauseSkipped(kind: kind, reason: .paused, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        let currentExcludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(appBundle, configuredExcludedApps: currentExcludedApps),
              expectedTarget?.bundleIdentifier.map({
                  !DefaultExcludedApps.isExcluded($0, configuredExcludedApps: currentExcludedApps)
              }) ?? true else {
            recordCloudPauseSkipped(kind: kind, reason: .excludedApp, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard targetIsCurrent() else {
            recordCloudPauseSkipped(kind: kind, reason: .targetChanged, trace: trace)
            return .silence(reason: .fieldTargetLost, opportunityID: opportunityID)
        }

        let providerStartedAt = ProcessInfo.processInfo.systemUptime
        let attemptSink = CloudPauseAttemptSink()
        let providerResponse = await CloudPauseAttemptSink.$current.withValue(attemptSink) {
            await cloudPauseProvider(cloudRequest)
        }
        let generatorMilliseconds = Self.milliseconds(since: providerStartedAt)
        trace.turn = providerResponse?.turn ?? attemptSink.turn
        trace.generatorMilliseconds = generatorMilliseconds
        let rawCandidate = providerResponse?.text
        trace.origin = providerResponse?.origin.rawValue ?? "none"
        let groundingSnippets = Self.sanitizeGroundingSnippets(
            providerResponse?.groundingSnippets ?? [],
            config: scrubConfig
        )

        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return .silence(
                reason: .noSuggestion,
                opportunityID: opportunityID,
                register: register,
                generated: rawCandidate?.isEmpty == false,
                generatorMilliseconds: generatorMilliseconds
            )
        }
        guard !secureEventInputChecker() else {
            recordCloudPauseSkipped(kind: kind, reason: .secureInput, trace: trace)
            return .silence(
                reason: .suggestionsPaused,
                opportunityID: opportunityID,
                register: register,
                generated: rawCandidate?.isEmpty == false,
                generatorMilliseconds: generatorMilliseconds
            )
        }
        guard cloudPauseGate?() == true else {
            recordCloudPauseSkipped(kind: kind, reason: .off, trace: trace)
            return .silence(
                reason: .suggestionsPaused,
                opportunityID: opportunityID,
                register: register,
                generated: rawCandidate?.isEmpty == false,
                generatorMilliseconds: generatorMilliseconds
            )
        }
        guard screenMemoryToggleGate?() ?? true,
              suggestionsGate?() ?? true else {
            recordCloudPauseSkipped(kind: kind, reason: .paused, trace: trace)
            return .silence(
                reason: .suggestionsPaused,
                opportunityID: opportunityID,
                register: register,
                generated: rawCandidate?.isEmpty == false,
                generatorMilliseconds: generatorMilliseconds
            )
        }
        guard targetIsCurrent() else {
            recordCloudPauseSkipped(kind: kind, reason: .targetChanged, trace: trace)
            return .silence(
                reason: .fieldTargetLost,
                opportunityID: opportunityID,
                register: register,
                generated: rawCandidate?.isEmpty == false,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        guard let rawCandidate,
              !rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            recordCloudPauseSkipped(kind: kind, reason: .providerEmpty, trace: trace)
            return .silence(
                reason: .emptyOutput,
                opportunityID: opportunityID,
                register: register,
                generated: false,
                generatorMilliseconds: generatorMilliseconds
            )
        }
        // Never surface any redaction marker or placeholder token echoed back by
        // the cloud model (angle brackets, bracketed/parenthesized redacted tags,
        // or `redacted:` prefixes).
        guard !CloudPausePolicy.containsRedactionLeak(rawCandidate) else {
            await cloudPauseRejectionHandler?(cloudRequest)
            recordCloudPauseSkipped(kind: kind, reason: .redactionLeak, trace: trace)
            return .silence(
                reason: .unsafeCharacter,
                opportunityID: opportunityID,
                register: register,
                generated: true,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        let cleanResult: CompletionCleanResult
        switch kind {
        case .emptyCursor:
            cleanResult = CompletionOutputCleaner(
                maxVisibleWords: CloudPausePolicy.emptyCursorMaximumVisibleWords,
                maxVisibleCharacters: CloudPausePolicy.emptyCursorMaximumVisibleCharacters,
                maxSentences: CloudPausePolicy.emptyCursorMaximumSentences
            ).cleanWithReason(rawCandidate, after: nil)
        case .pauseEscalation:
            cleanResult = CompletionOutputCleaner(
                maxVisibleWords: productProfile.maximumVisibleWords
            ).cleanWithReason(rawCandidate, after: completionRequest.context)
        case .standard, .instructedReply:
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }

        let cleanedSuggestion: CompletionSuggestion
        switch cleanResult {
        case let .accepted(suggestion):
            cleanedSuggestion = suggestion
        case let .rejected(reason):
            await cloudPauseRejectionHandler?(cloudRequest)
            recordCloudPauseSkipped(kind: kind, reason: .cleanedEmpty, trace: trace)
            return .silence(
                reason: SuggestionDecisionReason(cleaner: reason),
                opportunityID: opportunityID,
                register: register,
                generated: true,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        if SceneEchoPolicy.isEcho(
            cleanedSuggestion.visibleText,
            scene: scene,
            profile: productProfile
        ) {
            await cloudPauseRejectionHandler?(cloudRequest)
            recordCloudPauseSkipped(kind: kind, reason: .sceneEcho, trace: trace)
            return .silence(
                reason: .sceneEcho,
                opportunityID: opportunityID,
                register: register,
                generated: true,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        // Keep `.numbersAndNames` grounding active for Tier-2 even if the local
        // profile disables grounding: cloud responses can hallucinate names or
        // numbers absent from the typed context, visible scene, and retrieved
        // scrubbed Transcripted snippets.
        let groundingMode: FactualGroundingPolicy.Mode = productProfile.decisionPolicy.factualGrounding == .off
            ? .numbersAndNames
            : productProfile.decisionPolicy.factualGrounding
        if FactualGroundingPolicy.containsUnsupportedFact(
            cleanedSuggestion.visibleText,
            typedContext: scrubbedContext,
            scene: scrubbedScene,
            additionalSources: groundingSnippets,
            mode: groundingMode
        ) {
            await cloudPauseRejectionHandler?(cloudRequest)
            recordCloudPauseSkipped(kind: kind, reason: .unsupportedFact, trace: trace)
            return .silence(
                reason: .unsupportedFact,
                opportunityID: opportunityID,
                register: register,
                generated: true,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        let served = Self.servedText(cleanedSuggestion.visibleText, midWord: false)
        guard !served.isEmpty else {
            await cloudPauseRejectionHandler?(cloudRequest)
            recordCloudPauseSkipped(kind: kind, reason: .cleanedEmpty, trace: trace)
            return .silence(
                reason: .emptyOutput,
                opportunityID: opportunityID,
                register: register,
                generated: true,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        trace.stage = "served"
        if isReplyLabEnabled,
           let replyLabServedRecorder,
           let replyID = opportunityID,
           UUID(uuidString: replyID) != nil {
            let expectedGeneration = trace.replyLabGeneration ?? replyLabGenerationProvider?()
            var record = ReplyLabServedRecord(
                replyID: replyID,
                app: appBundle,
                kind: kind,
                origin: providerResponse?.origin ?? .live,
                generatorMilliseconds: generatorMilliseconds,
                scene: scrubbedScene,
                context: scrubbedContext,
                reply: served
            )
            record.source = "cloud"
            record.model = providerResponse?.turn?.model
            record.prompt = providerResponse?.turn?.prompt
            record.rawOutput = providerResponse?.turn?.rawOutput
            record.register = register.rawValue
            record.requestMilliseconds = Self.milliseconds(since: trace.startedAt)
            record.sceneWaitMilliseconds = trace.sceneWaitMilliseconds
            record.richContext = richContext ? true : nil
            Task.detached(priority: .utility) {
                await replyLabServedRecorder(record, expectedGeneration)
            }
        }
        return GhostBrainResponse.suggestion(
            served,
            register: register,
            source: .cloudPause
        ).stamped(
            opportunityID: opportunityID,
            reason: .shown,
            generated: true,
            generatorMilliseconds: generatorMilliseconds
        )
    }

    // MARK: - Instructed replies (`@@ <instruction>` + Return)

    /// Output caps for an instructed reply: a whole message, not a ghost.
    static let instructedReplyMaximumVisibleWords = 150
    static let instructedReplyMaximumVisibleCharacters = 1_000
    static let instructedReplyMaximumSentences = 6

    /// The one text-free `instructed-reply` funnel line per request: the last
    /// gate reached, the app, and the whole request's duration.
    private func recordInstructedReplyFunnel(_ trace: CloudPauseFunnelTrace) {
        diagnostics.record("instructed-reply", metadata: [
            "stage": trace.stage,
            "app": trace.app ?? "unknown",
            "totalMilliseconds": String(Self.milliseconds(since: trace.startedAt)),
        ])
    }

    /// Writes one served instructed reply to Reply Lab under `replyID`
    /// (the request's, or for a used speculation, the real request's).
    private func recordInstructedReplyServed(
        replyID: String?,
        trace: CloudPauseFunnelTrace,
        appBundle: String,
        origin: CloudPauseProviderResponse.Origin,
        turn: CloudPauseTurnTrace?,
        generatorMilliseconds: Int,
        scene: ScreenScene.Scene?,
        context: String,
        served: String,
        register: ContinuationRegister,
        instruction: String,
        richContext: Bool
    ) {
        guard isReplyLabEnabled,
              let replyLabServedRecorder,
              let replyID,
              UUID(uuidString: replyID) != nil else { return }
        let expectedGeneration = trace.replyLabGeneration ?? replyLabGenerationProvider?()
        var record = ReplyLabServedRecord(
            replyID: replyID,
            app: appBundle,
            kind: .instructedReply,
            origin: origin,
            generatorMilliseconds: generatorMilliseconds,
            scene: scene,
            context: context,
            reply: served
        )
        record.source = "cloud"
        record.model = turn?.model
        record.prompt = turn?.prompt
        record.rawOutput = turn?.rawOutput
        record.register = register.rawValue
        record.requestMilliseconds = Self.milliseconds(since: trace.startedAt)
        record.instruction = instruction
        record.richContext = richContext ? true : nil
        Task.detached(priority: .utility) {
            await replyLabServedRecorder(record, expectedGeneration)
        }
    }

    /// Every privacy and identity gate an instructed reply re-checks before
    /// and after the cloud turn. `nil` means every gate passed.
    private func instructedReplyBlockedReason(
        appBundle: String,
        expectedTarget: TypingTargetIdentity?,
        targetIsCurrent: () -> Bool
    ) -> CloudPauseSkipReason? {
        guard cloudPauseGate?() == true, cloudPauseProvider != nil else { return .off }
        guard !secureEventInputChecker() else { return .secureInput }
        guard screenMemoryToggleGate?() ?? true, suggestionsGate?() ?? true else { return .paused }
        let excludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(appBundle, configuredExcludedApps: excludedApps),
              expectedTarget?.bundleIdentifier.map({
                  !DefaultExcludedApps.isExcluded($0, configuredExcludedApps: excludedApps)
              }) ?? true else {
            return .excludedApp
        }
        guard targetIsCurrent() else { return .targetChanged }
        return nil
    }

    private static func silenceReason(for skip: CloudPauseSkipReason) -> SuggestionDecisionReason {
        switch skip {
        case .targetChanged, .targetMissing: .fieldTargetLost
        case .off, .secureInput, .paused, .excludedApp: .suggestionsPaused
        default: .noSuggestion
        }
    }

    /// Handles one Tier-2 `.instructedReply`: the writer typed
    /// `@@ <instruction>` and pressed Return, explicitly asking the selected
    /// Cloud Pause backend to write the whole message. Shares
    /// `handleCloudPause`'s fail-closed gates (Cloud Pause toggle, Secure
    /// Input, paused suggestions, app identity and exclusions, target
    /// identity, prompt-injection scenes). Two differences, both because the
    /// writer asked: the scene is optional and need not be actionable, and a
    /// sensitive scene does not block — it is dropped from the prompt (and
    /// the attempt is never recorded to Reply Lab) instead. The instruction
    /// and the draft before `@@` are scrubbed with the same config as every
    /// other prompt surface and also count as grounding sources, and so does
    /// a steering follow-up's `refineText` (the previous fresh reply).
    ///
    /// A fresh request asks for two takes; each must pass every serving
    /// filter on its own, the first that does is the suggestion, and a
    /// second distinct one rides along in `alternates`. A steering request
    /// asks for one rewrite and never carries alternates.
    ///
    /// `progress` (streaming requests only) receives the text-free
    /// `reading` / `notes` / `drafting` tokens, each only when true and never
    /// after a gate has failed. `internal` for deterministic host-level tests.
    func handleInstructedReply(
        _ completionRequest: GhostBrainRequest,
        progress: InstructedReplyProgressSink? = nil,
        speculation: SpeculativeReplyLabWrites? = nil
    ) async -> GhostBrainResponse {
        let kind = GhostBrainRequestKind.instructedReply
        let opportunityID = completionRequest.opportunityID
        guard completionRequest.effectiveKind == kind,
              completionRequest.hasValidInstructionForKind,
              completionRequest.hasValidRefineTextForKind,
              let rawInstruction = completionRequest.instruction else {
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        // The real request: served from a matching speculation when one is
        // ready or still writing.
        if speculation == nil, let served = await serveFromSpeculation(completionRequest) {
            return served
        }
        let trace = CloudPauseFunnelTrace(
            replyLabGeneration: isReplyLabEnabled ? replyLabGenerationProvider?() : nil
        )
        if let app = completionRequest.app, PersonalHistoryEvent.validBundleIdentifier(app) {
            trace.app = app
        }
        // The speed scoreboard: every stage's duration, one line per request.
        let timing = InstructedReplyTimingTrace()
        let requestStartedAt = ProcessInfo.processInfo.systemUptime
        var providerEndedAt: TimeInterval?
        // A sensitive scene is never written to Reply Lab, even as an attempt.
        var recordsToReplyLab = true
        defer {
            var metadata = timing.metadata
            metadata["stage"] = trace.stage
            metadata["spoken"] = String(completionRequest.instructionIsSpoken == true)
            metadata["speculative"] = String(speculation != nil)
            metadata["totalMilliseconds"] = String(InstructedReplyTimingTrace.milliseconds(since: requestStartedAt))
            if let providerEndedAt {
                metadata["postMilliseconds"] = String(InstructedReplyTimingTrace.milliseconds(since: providerEndedAt))
            }
            diagnostics.record("instructed-reply-timing", metadata: metadata)
            recordInstructedReplyFunnel(trace)
            // A speculation that is never used was never seen: no attempt.
            if recordsToReplyLab, speculation == nil {
                recordCloudPauseAttempt(kind: kind, opportunityID: opportunityID, trace: trace)
            }
        }
        guard cloudPauseGate?() == true, let cloudPauseProvider else {
            recordCloudPauseSkipped(kind: kind, reason: .off, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard !secureEventInputChecker() else {
            recordCloudPauseSkipped(kind: kind, reason: .secureInput, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard screenMemoryToggleGate?() ?? true, suggestionsGate?() ?? true else {
            recordCloudPauseSkipped(kind: kind, reason: .paused, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        guard let appBundle = completionRequest.app,
              PersonalHistoryEvent.validBundleIdentifier(appBundle) else {
            recordCloudPauseSkipped(kind: kind, reason: .targetMissing, trace: trace)
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        let configuredExcludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(appBundle, configuredExcludedApps: configuredExcludedApps) else {
            recordCloudPauseSkipped(kind: kind, reason: .excludedApp, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        let expectedTarget = targetProvider?(
            completionRequest.app,
            completionRequest.fieldSessionIdentifier
        )
        if targetProvider != nil, expectedTarget == nil {
            recordCloudPauseSkipped(kind: kind, reason: .targetMissing, trace: trace)
            return .silence(reason: .fieldTargetLost, opportunityID: opportunityID)
        }
        if let targetBundle = expectedTarget?.bundleIdentifier,
           DefaultExcludedApps.isExcluded(targetBundle, configuredExcludedApps: configuredExcludedApps) {
            recordCloudPauseSkipped(kind: kind, reason: .excludedApp, trace: trace)
            return .silence(reason: .suggestionsPaused, opportunityID: opportunityID)
        }
        let targetIsCurrent: @Sendable () -> Bool = { [targetProvider = self.targetProvider] in
            guard let targetProvider else { return true }
            return targetProvider(
                completionRequest.app,
                completionRequest.fieldSessionIdentifier
            ) == expectedTarget
        }

        // The scene is optional: a new email with no conversation is fine.
        let sceneStartedAt = ProcessInfo.processInfo.systemUptime
        let resolvedScene = await sceneProvider?(
            completionRequest.app,
            completionRequest.context,
            completionRequest.fieldSessionIdentifier,
            expectedTarget
        )
        timing.set("sceneMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: sceneStartedAt))
        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        guard targetIsCurrent() else {
            recordCloudPauseSkipped(kind: kind, reason: .targetChanged, trace: trace)
            return .silence(reason: .fieldTargetLost, opportunityID: opportunityID)
        }
        // An explicit request is not blocked by a sensitive scene, but the
        // sensitive scene itself never leaves the device or reaches Reply Lab.
        let scene: ScreenScene.Scene?
        if SensitiveScenePolicy.isSensitive(scene: resolvedScene) {
            scene = nil
            recordsToReplyLab = false
        } else {
            scene = resolvedScene
        }

        let richContext = isCloudPauseRichContextEnabled
        let scrubConfig = CloudPausePromptBuilder.scrubConfig(richContext: richContext)
        let scrubbedContext = SecretRules.scrub(completionRequest.context, config: scrubConfig).clean
        let scrubbedInstruction = SecretRules.scrub(
            rawInstruction.trimmingCharacters(in: .whitespacesAndNewlines),
            config: scrubConfig
        ).clean
        // A steering follow-up's previous reply is scrubbed exactly like the
        // instruction. It already passed the output privacy check once, so
        // scrubbing it to nothing means something is wrong: fail closed
        // rather than silently turning "shorter" into a fresh request.
        let scrubbedRefineText: String? = completionRequest.refineText.map {
            SecretRules.scrub(
                $0.trimmingCharacters(in: .whitespacesAndNewlines),
                config: scrubConfig
            ).clean
        }
        if let scrubbedRefineText,
           scrubbedRefineText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            recordCloudPauseSkipped(kind: kind, reason: .refineEmpty, trace: trace)
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        let isRefine = scrubbedRefineText != nil
        let scrubbedScene = CloudPausePolicy.scrubScene(scene, config: scrubConfig)
        trace.richContext = richContext

        // Prompt injection in the visible conversation or window title still
        // fails closed: the writer asked for a message, not for the screen to
        // steer the model.
        let windowTitles = [scene?.windowTitle, scrubbedScene?.windowTitle]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let titleInjection = !windowTitles.isEmpty && SceneSuggestionPolicy.suppressionReason(
            scene: ScreenScene.Scene(mode: .referencing, conversationTurns: [], referenceSnippets: windowTitles),
            textBeforeCursor: nil,
            options: productProfile.sceneSuggestionOptions
        ) == .promptInjection
        let sceneInjection = [scene, scrubbedScene].contains { candidate in
            SceneSuggestionPolicy.suppressionReason(
                scene: candidate,
                textBeforeCursor: nil,
                options: productProfile.sceneSuggestionOptions
            ) == .promptInjection
        }
        if titleInjection || sceneInjection {
            diagnostics.record(
                "suggestion-suppressed",
                metadata: ["reason": SceneSuggestionPolicy.SuppressionReason.promptInjection.rawValue]
            )
            recordCloudPauseSkipped(kind: kind, reason: .sceneSuppressed, trace: trace)
            return .silence(reason: .promptInjectionScene, opportunityID: opportunityID)
        }
        trace.textAllowed = true
        trace.context = scrubbedContext
        trace.scene = scrubbedScene
        trace.instruction = scrubbedInstruction

        let register = ContinuationRegister.following(
            scene: scene,
            hostBundleIdentifier: completionRequest.app
        )
        let cloudRequest = CloudPauseRequest(
            kind: kind,
            scrubbedContext: scrubbedContext,
            register: register,
            scrubbedScene: scrubbedScene,
            appBundleIdentifier: appBundle,
            fieldSessionIdentifier: completionRequest.fieldSessionIdentifier,
            windowTitleDigest: nil,
            instruction: scrubbedInstruction,
            refineText: scrubbedRefineText,
            instructionIsSpoken: completionRequest.instructionIsSpoken == true,
            richContext: richContext
        )

        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return .silence(reason: .noSuggestion, opportunityID: opportunityID)
        }
        if let blocked = instructedReplyBlockedReason(
            appBundle: appBundle,
            expectedTarget: expectedTarget,
            targetIsCurrent: targetIsCurrent
        ) {
            recordCloudPauseSkipped(kind: kind, reason: blocked, trace: trace)
            return .silence(reason: Self.silenceReason(for: blocked), opportunityID: opportunityID)
        }

        // Every pre-provider gate has passed, so the resolved scene is the
        // one the prompt will carry: "reading" only when that prompt will
        // really hold a conversation (non-sensitive, at least one turn that
        // survives scrubbing).
        if CloudPausePromptBuilder.includesConversation(scene: scrubbedScene, richContext: richContext) {
            progress?.emit(.reading)
        }

        // Names, dates, and numbers must come from the instruction, the
        // draft, the previous reply being steered, the scene, or the
        // retrieved memories.
        let groundingMode: FactualGroundingPolicy.Mode = productProfile.decisionPolicy.factualGrounding == .off
            ? .numbersAndNames
            : productProfile.decisionPolicy.factualGrounding
        // The prompt shows the model the window title (often the other
        // person's name in a chat header), so a reply that uses it is
        // grounded; without it the fact check rejected those replies.
        func groundingSources(_ snippets: [String]) -> [String] {
            Self.sanitizeGroundingSnippets(snippets, config: scrubConfig) + [scrubbedInstruction]
                + (scrubbedRefineText.map { [$0] } ?? [])
                + (scrubbedScene?.windowTitle.map { [$0] } ?? [])
        }
        let draft = completionRequest.context

        /// One take through exactly the filters a single reply always
        /// passed, in the same order.
        func servedTake(_ rawTake: String, sources additionalGroundingSources: [String]) -> InstructedReplyTakeResult {
            guard !CloudPausePolicy.containsRedactionLeak(rawTake) else {
                return .rejected(.redactionLeak, .unsafeCharacter)
            }
            // One paragraph with wrappers, labels, reasoning, and
            // placeholders removed (the same cleaner the coordinator
            // applies): the message is inserted as real text, and a newline
            // inserted into a chat composer must never look like a send.
            guard let paragraph = CloudPausePromptBuilder.cleanInstructedReplyOutput(
                raw: rawTake,
                richContext: richContext
            ) else {
                return .rejected(.cleanedEmpty, .emptyOutput)
            }
            let cleanResult = CompletionOutputCleaner(
                maxVisibleWords: Self.instructedReplyMaximumVisibleWords,
                maxVisibleCharacters: Self.instructedReplyMaximumVisibleCharacters,
                maxSentences: Self.instructedReplyMaximumSentences,
                allowsLongForm: true
            ).cleanWithReason(
                paragraph,
                after: draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft
            )
            let cleanedSuggestion: CompletionSuggestion
            switch cleanResult {
            case let .accepted(suggestion):
                cleanedSuggestion = suggestion
            case let .rejected(reason):
                return .rejected(.cleanedEmpty, SuggestionDecisionReason(cleaner: reason))
            }
            let served = cleanedSuggestion.visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !served.isEmpty else {
                return .rejected(.cleanedEmpty, .emptyOutput)
            }
            if SceneEchoPolicy.isEcho(served, scene: scene, profile: productProfile) {
                return .rejected(.sceneEcho, .sceneEcho)
            }
            if FactualGroundingPolicy.containsUnsupportedFact(
                served,
                typedContext: scrubbedContext,
                scene: scrubbedScene,
                additionalSources: additionalGroundingSources,
                wordSources: [scrubbedInstruction],
                mode: groundingMode
            ) {
                return .rejected(.unsupportedFact, .unsupportedFact)
            }
            return .served(served)
        }

        let providerStartedAt = ProcessInfo.processInfo.systemUptime
        timing.set("prepMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: requestStartedAt))
        let attemptSink = CloudPauseAttemptSink()
        // A fresh request may land with its first take while the second is
        // still being written (never a refine: it asks for one take).
        let takeOneSink = isRefine ? nil : InstructedReplyTakeOneSink()
        let providerTask = Task {
            await InstructedReplyTakeOneSink.$current.withValue(takeOneSink) {
                await InstructedReplyTimingTrace.$current.withValue(timing) {
                    await InstructedReplyProgressSink.$current.withValue(progress) {
                        await CloudPauseAttemptSink.$current.withValue(attemptSink) {
                            await cloudPauseProvider(cloudRequest)
                        }
                    }
                }
            }
        }

        /// The first take passed every serving filter (with the memories the
        /// prompt used) before the second finished: answer with it now and
        /// promise the second by ticket. The second goes through the same
        /// filters when it arrives; Reply Lab is written then, with the
        /// whole turn. `nil` means wait for the whole reply as before (a
        /// rejected first take can still be rescued by the second).
        func landTakeOne(_ early: InstructedReplyTakeOneSink.TakeOne) -> GhostBrainResponse? {
            guard !Task.isCancelled,
                  instructedReplyBlockedReason(
                      appBundle: appBundle,
                      expectedTarget: expectedTarget,
                      targetIsCurrent: targetIsCurrent
                  ) == nil,
                  case let .served(first) = servedTake(early.raw, sources: groundingSources(early.groundingSnippets)) else {
                return nil
            }
            let takeOneMilliseconds = Self.milliseconds(since: providerStartedAt)
            timing.set("takeOneMilliseconds", milliseconds: takeOneMilliseconds)
            trace.stage = "served"
            trace.generatorMilliseconds = takeOneMilliseconds
            trace.origin = CloudPauseProviderResponse.Origin.live.rawValue
            let writesReplyLab = recordsToReplyLab
            let earlySnippets = early.groundingSnippets
            let second = Task { [weak self] () -> String? in
                let full = await providerTask.value
                guard let self else { return nil }
                trace.turn = full?.turn ?? attemptSink.turn
                if writesReplyLab {
                    let write: @Sendable (String?) -> Void = { [weak self] replyID in
                        self?.recordInstructedReplyServed(
                            replyID: replyID,
                            trace: trace,
                            appBundle: appBundle,
                            origin: full?.origin ?? .live,
                            turn: full?.turn,
                            generatorMilliseconds: takeOneMilliseconds,
                            scene: scrubbedScene,
                            context: scrubbedContext,
                            served: first,
                            register: register,
                            instruction: scrubbedInstruction,
                            richContext: richContext
                        )
                    }
                    if let speculation {
                        speculation.add(write)
                    } else {
                        write(opportunityID)
                    }
                }
                guard let raw = full?.text else { return nil }
                let sources = groundingSources(full?.groundingSnippets ?? earlySnippets)
                for take in CloudPausePromptBuilder.splitInstructedReplyTakes(raw).dropFirst() {
                    if case let .served(text) = servedTake(take, sources: sources), !Self.isSameTake(text, first) {
                        return text
                    }
                }
                return nil
            }
            let ticket = UUID().uuidString
            instructedReplyAlternates.store(ticket, task: second)
            return GhostBrainResponse.suggestion(first, register: register, source: .cloudPause, alternates: nil)
                .withAlternateTicket(ticket)
                .stamped(
                    opportunityID: opportunityID,
                    reason: .shown,
                    generated: true,
                    generatorMilliseconds: takeOneMilliseconds
                )
        }

        if let takeOneSink,
           let early = await withTaskCancellationHandler(
               operation: { await takeOneSink.firstTake(orEndOf: providerTask) },
               onCancel: { providerTask.cancel() }
           ),
           let landed = landTakeOne(early) {
            return landed
        }
        var providerResponse = await withTaskCancellationHandler(
            operation: { await providerTask.value },
            onCancel: { providerTask.cancel() }
        )
        var generatorMilliseconds = Self.milliseconds(since: providerStartedAt)
        providerEndedAt = ProcessInfo.processInfo.systemUptime
        timing.set("providerMilliseconds", milliseconds: generatorMilliseconds)
        trace.turn = providerResponse?.turn ?? attemptSink.turn
        trace.generatorMilliseconds = generatorMilliseconds
        trace.origin = providerResponse?.origin.rawValue ?? "none"
        let rawCandidate = providerResponse?.text
        let silence: (SuggestionDecisionReason, Bool) -> GhostBrainResponse = { reason, generated in
            .silence(
                reason: reason,
                opportunityID: opportunityID,
                register: register,
                generated: generated,
                generatorMilliseconds: generatorMilliseconds
            )
        }

        guard !Task.isCancelled else {
            trace.stage = "cancelled"
            return silence(.noSuggestion, rawCandidate?.isEmpty == false)
        }
        if let blocked = instructedReplyBlockedReason(
            appBundle: appBundle,
            expectedTarget: expectedTarget,
            targetIsCurrent: targetIsCurrent
        ) {
            recordCloudPauseSkipped(kind: kind, reason: blocked, trace: trace)
            return silence(Self.silenceReason(for: blocked), rawCandidate?.isEmpty == false)
        }
        guard let rawCandidate,
              !rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            recordCloudPauseSkipped(kind: kind, reason: .providerEmpty, trace: trace)
            return silence(.emptyOutput, false)
        }

        /// The one message served from a raw output, through every filter.
        /// Should a model still write several versions, the first that
        /// passes is used.
        func evaluate(
            _ raw: String,
            snippets: [String]
        ) -> (served: String?, rejection: (skip: CloudPauseSkipReason, reason: SuggestionDecisionReason)?) {
            let sources = groundingSources(snippets)
            let splitTakes = CloudPausePromptBuilder.splitInstructedReplyTakes(raw)
            var firstRejection: (skip: CloudPauseSkipReason, reason: SuggestionDecisionReason)?
            for rawTake in splitTakes.isEmpty ? [raw] : splitTakes {
                switch servedTake(rawTake, sources: sources) {
                case let .served(text):
                    return (text, nil)
                case let .rejected(skip, reason):
                    if firstRejection == nil { firstRejection = (skip, reason) }
                }
            }
            return (nil, firstRejection)
        }

        var evaluation = evaluate(rawCandidate, snippets: providerResponse?.groundingSnippets ?? [])
        if evaluation.served == nil {
            // One version only, so no second take can stand in for a
            // rejected one: ask once more before giving up. Asking the
            // same way tends to get the same reply, so after a fact-check
            // rejection the retry says what to hold to.
            timing.set("retries", count: 1)
            let retryRequest = evaluation.rejection?.skip == .unsupportedFact
                ? cloudRequest.retryingAfterUnsupportedFact()
                : cloudRequest
            let retry = await InstructedReplyTimingTrace.$current.withValue(timing) {
                await CloudPauseAttemptSink.$current.withValue(attemptSink) {
                    await cloudPauseProvider(retryRequest)
                }
            }
            guard !Task.isCancelled else {
                trace.stage = "cancelled"
                return silence(.noSuggestion, true)
            }
            if let blocked = instructedReplyBlockedReason(
                appBundle: appBundle,
                expectedTarget: expectedTarget,
                targetIsCurrent: targetIsCurrent
            ) {
                recordCloudPauseSkipped(kind: kind, reason: blocked, trace: trace)
                return silence(Self.silenceReason(for: blocked), true)
            }
            if let raw = retry?.text, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                providerResponse = retry
                generatorMilliseconds = Self.milliseconds(since: providerStartedAt)
                providerEndedAt = ProcessInfo.processInfo.systemUptime
                timing.set("providerMilliseconds", milliseconds: generatorMilliseconds)
                trace.turn = retry?.turn ?? attemptSink.turn
                trace.generatorMilliseconds = generatorMilliseconds
                evaluation = evaluate(raw, snippets: retry?.groundingSnippets ?? [])
            }
        }
        guard let served = evaluation.served else {
            let rejection = evaluation.rejection ?? (.cleanedEmpty, .emptyOutput)
            recordCloudPauseSkipped(kind: kind, reason: rejection.skip, trace: trace)
            return silence(rejection.reason, true)
        }
        let servedResponse = providerResponse
        let servedMilliseconds = generatorMilliseconds

        trace.stage = "served"
        let writeReplyLab: @Sendable (String?) -> Void = { [weak self] replyID in
            guard let self else { return }
            self.recordInstructedReplyServed(
                replyID: replyID,
                trace: trace,
                appBundle: appBundle,
                origin: servedResponse?.origin ?? .live,
                turn: servedResponse?.turn,
                generatorMilliseconds: servedMilliseconds,
                scene: scrubbedScene,
                context: scrubbedContext,
                served: served,
                register: register,
                instruction: scrubbedInstruction,
                richContext: richContext
            )
        }
        if recordsToReplyLab {
            if let speculation {
                // Written under the real reply's ID, and only if it is used.
                speculation.add(writeReplyLab)
            } else {
                writeReplyLab(opportunityID)
            }
        }
        return GhostBrainResponse.suggestion(
            served,
            register: register,
            source: .cloudPause,
            alternates: nil
        ).stamped(
            opportunityID: opportunityID,
            reason: .shown,
            generated: true,
            generatorMilliseconds: servedMilliseconds
        )
    }

    private enum InstructedReplyTakeResult {
        case served(String)
        case rejected(CloudPauseSkipReason, SuggestionDecisionReason)
    }

    /// Two takes are the same message when they match ignoring surrounding
    /// whitespace and case.
    static func isSameTake(_ lhs: String, _ rhs: String) -> Bool {
        let fold: (String) -> String = {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive], locale: nil)
        }
        return fold(lhs) == fold(rhs)
    }

    static let maximumGroundingSnippetCount = 8
    static let maximumGroundingSnippetCharacters = 1_024

    /// Scrubs, deduplicates, and bounds provider-returned grounding snippets
    /// before they may enter `FactualGroundingPolicy`. Any snippet that is
    /// empty or fails a post-truncation re-scrub verification is dropped
    /// fail-closed so unscrubbed PII in a provider snippet can never ground a
    /// leaked email, phone number, or structured secret.
    static func sanitizeGroundingSnippets(
        _ rawSnippets: [String],
        config: SecretRules.ScrubConfig = .forPersistence
    ) -> [String] {
        var sanitized: [String] = []
        sanitized.reserveCapacity(min(rawSnippets.count, maximumGroundingSnippetCount))
        var seenRaw = Set<String>()
        var seenClean = Set<String>()

        for raw in rawSnippets {
            guard sanitized.count < maximumGroundingSnippetCount else { break }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenRaw.insert(trimmed).inserted else { continue }

            let scrubbed = SecretRules.scrub(trimmed, config: config).clean
            let bounded = scrubbed.count > maximumGroundingSnippetCharacters
                ? String(scrubbed.prefix(maximumGroundingSnippetCharacters))
                : scrubbed

            // Fail closed if post-cap verification still flags any secret or
            // leaves nothing usable.
            let verified = SecretRules.scrub(bounded, config: config)
            guard verified.findings.isEmpty else { continue }
            let clean = verified.clean.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seenClean.insert(clean).inserted else { continue }
            sanitized.append(clean)
        }
        return sanitized
    }

    /// The personal model must only ever see finished words. Mid-word
    /// requests (cursor inside a word, no trailing whitespace) now do reach
    /// here — `acceptsCompletionContext` lets them through whenever the
    /// served interaction policy turns mid-word continuation on — and this
    /// guard is what keeps personal serving word-boundary only regardless:
    /// a partial word fed to the model as a finished tail word could
    /// resolve to a confident prediction that gets glued onto the very word
    /// still being typed (e.g. "tomo" + "tomorrow" → "tomotomorrow"). The
    /// base model has a prompt shape for a partial word
    /// (`RawContinuationPrompt.partialWordToComplete`); the personal
    /// next-word path has none, so it declines. `internal`, not `private`,
    /// so it is directly testable.
    static func personalTailWords(fromContext context: String) -> [String] {
        guard RawContinuationPrompt.endsAtWordBoundary(context) else { return [] }
        return PersonalSuggestionPolicy.tailWords(fromContext: context)
    }

    /// The most a ready base ghost may be held up by a still-running
    /// personal-history lookup. `PersonalHistoryController` is a single
    /// actor shared with ingest/training work, so it can be busy; this
    /// keeps that from ever lengthening a request past a short, fixed
    /// budget — past the deadline the base ghost serves alone (`.base`
    /// source), exactly as if personal suggestions had produced nothing.
    private static let personalPredictionDeadlineNanoseconds: UInt64 = 250_000_000

    /// The most the FIRST streamed prefix may be held while the personal
    /// lookup races (`PartialResponseSink`). Deliberately far shorter than
    /// the 250ms terminal deadline above: that budget protects a finished
    /// answer nobody is looking at yet, this one delays a ghost the writer
    /// would otherwise already be reading. The lookup it waits on is one
    /// read of an in-memory table behind a shared actor — sub-millisecond
    /// unless that actor is busy with ingest or training — so tens of
    /// milliseconds covers the ordinary case, and anything slower simply
    /// streams and lets the terminal line honour the base ghost.
    ///
    /// Not an `InteractionPolicy`/`DecisionPolicy` knob: it is inert unless
    /// the owner-visible "Personal suggestions (experimental)" toggle is on,
    /// so putting it in the configuration digest would re-key all three
    /// shipped digests for a number no default configuration can reach.
    static let personalStreamHoldNanoseconds: UInt64 = 60_000_000

    /// The streaming observer's ceiling: generous, because it is bounded by
    /// the request's own lifetime (the observer is cancelled when the
    /// terminal line is written) and exists only so an abandoned race can
    /// never hold a waiter forever.
    static let personalObserverCeilingNanoseconds: UInt64 = 30_000_000_000

    /// One arm of the 250ms race actually decided the request; the other
    /// resolving too (or not at all) is irrelevant to the outcome. A plain
    /// `PersonalNextWordPrediction??` cannot tell "the model resolved with
    /// nothing" apart from "the deadline fired first" — both read as `nil`
    /// — so the race itself has to report which branch won, not just the
    /// value it produced.
    enum PersonalLookupRaceResult {
        case predicted(PersonalNextWordPrediction?)
        case timedOut
    }

    /// `now`/`diagnostics` are injectable for testability, same pattern as
    /// `ScreenCaptureService`'s clock/diagnostics closures — production call
    /// sites take the defaults (`Date.init`, `DiagnosticsLog.shared.record`)
    /// unchanged. Internal, not private, so `waitedMilliseconds`/`outcome`
    /// can be proven directly without a live socket.
    static func awaitPersonalPrediction(
        _ race: PersonalLookupRace?,
        now: @Sendable () -> Date = Date.init,
        diagnostics: @Sendable (String, [String: String]) -> Void = { event, metadata in
            DiagnosticsLog.shared.record(event, metadata: metadata)
        }
    ) async -> PersonalNextWordPrediction? {
        guard let race else {
            // No provider, the gate was off, or the context had no tail
            // words — no race ever ran, so `waitedMilliseconds` is exactly
            // 0, not "however long the caller happened to take to get here".
            diagnostics("personal-lookup-timing", ["waitedMilliseconds": "0", "outcome": "disabled"])
            return nil
        }
        let waitStartedAt = now()
        let raceResult = await race.value(deadlineNanoseconds: personalPredictionDeadlineNanoseconds)
        let waitedMilliseconds = milliseconds(from: waitStartedAt, to: now())
        let prediction: PersonalNextWordPrediction?
        let outcome: String
        switch raceResult {
        case let .predicted(value):
            prediction = value
            outcome = "resolved"
        case .timedOut:
            prediction = nil
            outcome = "timeout"
        }
        diagnostics("personal-lookup-timing", [
            "waitedMilliseconds": String(waitedMilliseconds),
            "outcome": outcome,
        ])
        return prediction
    }

    /// What goes on the wire for a cleaned suggestion. At a word or
    /// punctuation boundary the leading whitespace is stripped and the
    /// keyboard restores the separator it needs; inside a word a leading
    /// space is the answer's meaning — "start a new word" rather than
    /// "finish this one" — and stripping it glued the ghost onto the
    /// writer's last letter ("thebest"). `internal` for tests.
    static func servedText(_ visibleText: String, midWord: Bool) -> String {
        midWord ? visibleText : String(visibleText.drop(while: \Character.isWhitespace))
    }

    /// The personal lookup as a race every interested party can join and
    /// leave on its own clock. The provider resolves it once when it
    /// finishes; each waiter registers a continuation and a deadline, and
    /// is resumed by whichever comes first — the answer, or its own
    /// deadline. A waiter that times out is removed, so a slow provider
    /// leaves nothing suspended behind it. `internal` for tests.
    final class PersonalLookupRace: @unchecked Sendable {
        private let lock = NSLock()
        private var result: PersonalLookupRaceResult?
        private var waiters: [UUID: CheckedContinuation<PersonalLookupRaceResult, Never>] = [:]

        init() {}

        /// The provider's one answer. Later calls are ignored.
        func resolve(_ prediction: PersonalNextWordPrediction?) {
            let released: [CheckedContinuation<PersonalLookupRaceResult, Never>] = lock.withLock {
                guard result == nil else { return [] }
                result = .predicted(prediction)
                defer { waiters.removeAll() }
                return Array(waiters.values)
            }
            for waiter in released { waiter.resume(returning: .predicted(prediction)) }
        }

        /// Resumes with the answer, or `.timedOut` at the deadline or when
        /// the waiting task is cancelled — either way the waiter is removed.
        func value(deadlineNanoseconds: UInt64) async -> PersonalLookupRaceResult {
            let ticket = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: PersonalLookupRaceResult? = lock.withLock {
                        if let result { return result }
                        waiters[ticket] = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                        return
                    }
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: deadlineNanoseconds)
                        self?.timeOut(ticket)
                    }
                }
            } onCancel: {
                timeOut(ticket)
            }
        }

        private func timeOut(_ ticket: UUID) {
            let waiter: CheckedContinuation<PersonalLookupRaceResult, Never>? = lock.withLock {
                waiters.removeValue(forKey: ticket)
            }
            waiter?.resume(returning: .timedOut)
        }
    }

    /// Whole milliseconds between two instants, floored at zero — same
    /// rounding/floor behavior as `ScreenCaptureService.milliseconds`,
    /// duplicated here rather than shared because the two types have no
    /// common module to host it in without a bigger refactor than this
    /// change warrants. Internal, not private, so the rounding is directly
    /// testable.
    static func milliseconds(from start: Date, to end: Date) -> Int {
        max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
    }

    /// Monotonic counterpart, for spans timed with `systemUptime`.
    static func milliseconds(since start: TimeInterval) -> Int {
        max(0, Int(((ProcessInfo.processInfo.systemUptime - start) * 1_000).rounded()))
    }

    /// Adds `source` only when the "Personal suggestions (experimental)"
    /// toggle was actually consulted this request — toggle-off behavior
    /// stays byte-identical to before this feature existed, no `source`
    /// key appears at all.
    private static func servedMetadata(
        app: String?,
        text: String,
        source: PersonalSuggestionSource?
    ) -> [String: String] {
        var metadata = [
            "app": app ?? "unknown",
            "chars": String(text.count),
        ]
        if let source { metadata["source"] = source.rawValue }
        return metadata
    }

    enum ValidatedRequest: Equatable {
        case completion(GhostBrainRequest)
        case personalHistory([PersonalHistoryEvent])
        case screenMemory(ScreenMemoryInputEvent)
        case replyOutcome(ReplyOutcomeEvent)
        case instructedReplyEvent(InstructedReplyEvent)
        case voiceInstruction(VoiceInstructionCommand, app: String?)
        /// The second take of a landed `@@` reply, by ticket.
        case alternate(String)
    }

    /// Why the `@@` voice option may not listen right now, or `nil`.
    /// Checked before the microphone turns on and on every listening tick.
    func voiceInstructionBlockedReason(app: String?) -> VoiceInstructionPolicy.StopReason? {
        guard isInstructedReplyVoiceEnabled else { return .off }
        guard !secureEventInputChecker() else { return .blocked }
        guard let app, PersonalHistoryEvent.validBundleIdentifier(app) else { return .blocked }
        let excludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(app, configuredExcludedApps: excludedApps) else { return .blocked }
        return nil
    }

    /// One `@@` listening session on `connection` (owned and closed by the
    /// caller): live lines are written here, the terminal line is returned.
    /// `internal` so tests can drive it over a socket pair.
    func handleVoiceListen(
        _ command: VoiceInstructionCommand,
        app: String?,
        connection: Int32,
        pollNanoseconds: UInt64 = VoiceInstructionListener.pollNanoseconds
    ) async -> GhostBrainResponse {
        let diagnostics = self.diagnostics
        var onSettledRead: (@Sendable (String) -> Void)?
        if command.replyDraft != nil {
            onSettledRead = { [weak self] text in
                self?.writeAheadSpokenReplyWhileHolding(text, command: command, app: app)
            }
        }
        return await VoiceInstructionListener.run(
            sessionID: command.sessionID,
            sessions: voiceSessions,
            makeTranscriber: voiceTranscriberFactory,
            blockedReason: { [weak self] in
                // `nil` means listening is allowed; only a host that is gone
                // reads as off.
                guard let self else { return .off }
                return self.voiceInstructionBlockedReason(app: app)
            },
            write: { [weak self] line in
                self?.writeStamped(line, to: connection) ?? false
            },
            isDisconnected: {
                var byte: UInt8 = 0
                let count = recv(connection, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
                return count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
            },
            record: { [weak self] stage in
                // Fixed tokens and booleans only: never audio, never a transcript.
                var metadata = ["stage": stage]
                if stage.hasSuffix("-off") {
                    metadata["cloudPause"] = String(self?.isCloudPauseEnabled ?? false)
                    metadata["voiceSetting"] = String(self?.instructedReplyVoiceGate?() ?? false)
                }
                diagnostics.record("voice-instruction", metadata: metadata)
            },
            recordTiming: { metadata in
                diagnostics.record("voice-timing", metadata: metadata)
            },
            onSettledRead: onSettledRead,
            pollNanoseconds: pollNanoseconds
        )
    }

    /// Parses one newline-stripped wire request line into its validated
    /// request variant. `internal` for wire-strictness unit tests.
    static func parseWireRequest(
        _ data: Data,
        allowingPunctuation: Bool = true,
        allowingMidWord: Bool = true
    ) -> ValidatedRequest? {
        guard case let .success(request) = parseRequest(
            data,
            allowingPunctuation: allowingPunctuation,
            allowingMidWord: allowingMidWord
        ) else {
            return nil
        }
        return request
    }

    /// Parses and routes a reply-outcome wire payload to
    /// `replyLabOutcomeRecorder`. `internal` so tests can verify the exact
    /// parse + routing path without binding the owner's live socket.
    func handleReplyOutcomeWireData(_ data: Data) async -> GhostBrainResponse {
        guard case let .success(.replyOutcome(event)) = Self.parseRequest(
            data,
            allowingPunctuation: configuration.interaction.requestsAfterPunctuation,
            allowingMidWord: configuration.interaction.requestsMidWordContinuation
        ) else {
            return .invalidRequest
        }
        await recordReplyOutcome(event)
        return stampedAvailability(.recorded)
    }

    /// Parses and routes an `@@` lifecycle wire payload exactly as the socket
    /// does. `internal` so tests can verify parse, gating, and routing
    /// without binding the owner's live socket.
    func handleInstructedReplyEventWireData(_ data: Data) -> GhostBrainResponse {
        guard case let .success(.instructedReplyEvent(event)) = Self.parseRequest(
            data,
            allowingPunctuation: configuration.interaction.requestsAfterPunctuation,
            allowingMidWord: configuration.interaction.requestsMidWordContinuation
        ) else {
            return .invalidRequest
        }
        return recordInstructedReplyEvent(event)
    }

    /// Hands a validated, text-free `@@` lifecycle event to the menu bar
    /// while Cloud Pause is on and drops it otherwise. Writes nothing to
    /// disk; the only diagnostic is fixed tokens. Always answers `.recorded`.
    func recordInstructedReplyEvent(_ event: InstructedReplyEvent) -> GhostBrainResponse {
        if event.kind == .meter {
            // The drawn voice meter's per-app scoreboard: which apps got
            // the dots, which fell back to the text meter, and what the
            // keyboard measured there. A bundle identifier, fixed tokens,
            // and whole numbers only; never shown in the menu bar.
            if isCloudPauseEnabled, let meter = event.meter {
                var metadata = [
                    "app": meter.app,
                    "outcome": meter.outcome.rawValue,
                    "chromium": String(meter.chromium),
                    "lines": String(meter.lines),
                    "drawnLines": String(meter.drawnLines),
                ]
                if let lead = meter.lead { metadata["lead"] = String(lead) }
                if let figureWidth = meter.figureWidth { metadata["figureWidth"] = String(figureWidth) }
                if let lineHeight = meter.lineHeight { metadata["lineHeight"] = String(lineHeight) }
                diagnostics.record("voice-meter", metadata: metadata)
            }
            return stampedAvailability(.recorded)
        }
        if isCloudPauseEnabled, event.kind == .landed,
           let firstVisible = event.firstVisibleMilliseconds, let landed = event.landedMilliseconds {
            // The `@@` speed scoreboard: what the writer waited, by stage.
            // Numbers and one boolean only (script/latency_report.py).
            var metadata = [
                "firstVisibleMilliseconds": String(firstVisible),
                "landedMilliseconds": String(landed),
                "spoken": String(event.spoken ?? false),
            ]
            if let voice = event.voiceMilliseconds {
                metadata["voiceMilliseconds"] = String(voice)
            }
            diagnostics.record("instructed-reply-latency", metadata: metadata)
            return stampedAvailability(.recorded)
        }
        if isCloudPauseEnabled {
            var metadata = ["kind": event.kind.rawValue]
            if let reason = event.reason { metadata["reason"] = reason.rawValue }
            diagnostics.record("instructed-reply-event", metadata: metadata)
            instructedReplyEventHandler?(event)
        }
        return stampedAvailability(.recorded)
    }

    /// True when `text` contains only decimal digits and whitespace (e.g. a
    /// one-time code), which must never be recorded as a `.message`.
    static func isDigitsAndWhitespaceOnly(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return trimmed.unicodeScalars.allSatisfy {
            CharacterSet.decimalDigits.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    private static func normalizedMessageText(_ text: String) -> String {
        text
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// The `.message` scene is read 150–600 ms after Return, so the just-sent
    /// message can already appear as the newest `.selfSpeaker` turn. Drop that
    /// trailing turn only on an exact normalized match, or when one normalized
    /// string is a prefix or suffix of the other AND the shorter is at least
    /// 12 characters and at least 60% of the longer's length.
    static func strippingEchoedSentTurn(
        from scene: ScreenScene.Scene?,
        sentText: String
    ) -> ScreenScene.Scene? {
        guard let scene,
              let last = scene.conversationTurns.last,
              last.speaker == .selfSpeaker else {
            return scene
        }
        let normalizedLast = normalizedMessageText(last.text)
        let normalizedSent = normalizedMessageText(sentText)
        guard !normalizedLast.isEmpty, !normalizedSent.isEmpty else { return scene }
        let shorterCount = min(normalizedLast.count, normalizedSent.count)
        let longerCount = max(normalizedLast.count, normalizedSent.count)
        let isSubstantialPartialMatch = shorterCount >= 12
            && shorterCount * 5 >= longerCount * 3
            && (
                normalizedSent.hasPrefix(normalizedLast)
                    || normalizedSent.hasSuffix(normalizedLast)
                    || normalizedLast.hasPrefix(normalizedSent)
                    || normalizedLast.hasSuffix(normalizedSent)
            )
        guard normalizedLast == normalizedSent || isSubstantialPartialMatch else { return scene }
        return ScreenScene.Scene(
            mode: scene.mode,
            conversationTurns: Array(scene.conversationTurns.dropLast()),
            referenceSnippets: scene.referenceSnippets,
            windowTitle: scene.windowTitle
        )
    }

    /// Routes one keyboard outcome to Reply Lab. `.message` events (a sent
    /// message, with or without help) are recorded only when Screen Memory and
    /// suggestions are active and for chat/email apps or `.replying` scenes,
    /// never for digits-only codes, excluded apps, Secure Input, or sensitive
    /// scenes. Digits-only `.sent` texts are also dropped fail-closed.
    func recordReplyOutcome(_ event: ReplyOutcomeEvent) async {
        guard isReplyLabEnabled else {
            replyLabDisabledHandler?()
            return
        }
        let expectedGeneration = replyLabGenerationProvider?()
        guard event.kind == .message else {
            if event.kind == .sent,
               let sentText = event.sentText,
               Self.isDigitsAndWhitespaceOnly(sentText) {
                return
            }
            await replyLabOutcomeRecorder?(event, expectedGeneration)
            return
        }
        guard let replyLabMessageRecorder,
              let app = event.app,
              let sentText = event.sentText,
              screenMemoryToggleGate?() ?? true,
              suggestionsGate?() ?? true,
              !secureEventInputChecker(),
              !Self.isDigitsAndWhitespaceOnly(sentText) else { return }
        let configuredExcludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(app, configuredExcludedApps: configuredExcludedApps) else { return }
        let scene: ScreenScene.Scene?
        if let sceneProvider {
            let resolvedScene = await sceneProvider(app, "", event.fieldSessionIdentifier, nil)
            if event.fieldSessionIdentifier != nil, resolvedScene == nil {
                return
            }
            scene = resolvedScene
        } else {
            scene = nil
        }
        let register = ContinuationRegister.from(bundleIdentifier: app)
        guard register == .chat || register == .email || scene?.mode == .replying else { return }
        guard !SensitiveScenePolicy.isSensitive(scene: scene) else { return }
        let scrubbedScene = CloudPausePolicy.scrubScene(scene, config: .forPersistence)
        let scrubbedSentText = SecretRules.scrub(sentText, config: .forPersistence).clean
        let cleanedScene = Self.strippingEchoedSentTurn(from: scrubbedScene, sentText: scrubbedSentText)
        await replyLabMessageRecorder(event, cleanedScene, expectedGeneration)
    }

    /// Records one Tier-1 suggestion that reached the keyboard. Same gates as
    /// every other Reply Lab line; scrubbing runs on the detached utility task
    /// so the request task does no extra work. `internal` for host-level tests.
    func recordLocalServed(
        opportunityID: String?,
        app: String?,
        context: String,
        scene: ScreenScene.Scene?,
        text: String,
        source: PersonalSuggestionSource?,
        register: ContinuationRegister,
        generatorMilliseconds: Int?,
        firstStableWordMilliseconds: Int?,
        requestMilliseconds: Int,
        streamCancelled: Bool? = nil,
        expectedGeneration: UInt64? = nil,
        suggestionsAllowed: Bool? = nil
    ) {
        guard isReplyLabEnabled,
              let replyLabServedRecorder,
              let replyID = opportunityID, UUID(uuidString: replyID) != nil,
              let app, PersonalHistoryEvent.validBundleIdentifier(app),
              suggestionsAllowed != false,
              screenMemoryToggleGate?() ?? true,
              !secureEventInputChecker(),
              !SensitiveScenePolicy.isSensitive(scene: scene) else { return }
        let configuredExcludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(app, configuredExcludedApps: configuredExcludedApps) else { return }
        let generation = expectedGeneration ?? replyLabGenerationProvider?()
        let sourceLabel = source.map { $0 == .base ? "local" : $0.rawValue } ?? "local"
        let model = configuration.generator.modelIdentifier
        let digest = configuration.digestSHA256
        let registerRaw = register.rawValue
        let screenMemoryToggleGate = self.screenMemoryToggleGate
        let suggestionsGate = suggestionsAllowed == nil ? self.suggestionsGate : nil
        Task.detached(priority: .utility) {
            guard screenMemoryToggleGate?() ?? true,
                  suggestionsGate?() ?? true else { return }
            var record = ReplyLabServedRecord(
                replyID: replyID,
                app: app,
                kind: .standard,
                origin: .live,
                generatorMilliseconds: generatorMilliseconds ?? 0,
                scene: CloudPausePolicy.scrubScene(scene, config: .forPersistence),
                context: SecretRules.scrub(context, config: .forPersistence).clean,
                reply: SecretRules.scrub(text, config: .forPersistence).clean
            )
            record.source = sourceLabel
            record.model = model
            record.configurationDigest = digest
            record.register = registerRaw
            record.requestMilliseconds = requestMilliseconds
            record.firstStableWordMilliseconds = firstStableWordMilliseconds
            record.streamCancelled = streamCancelled
            await replyLabServedRecorder(record, generation)
        }
    }

    /// Allowlist of non-served Tier-2 stages that may be recorded to Reply
    /// Lab. Privacy, sensitivity, and suppression stages (`scene-sensitive`,
    /// `scene-suppressed`, `secure-input`, `excluded-app`, `off`, `paused`,
    /// `cancelled`, `served`, `none`, `empty-context`, `target-missing`) are
    /// never recorded.
    private static let replyLabRecordableAttemptStages: Set<String> = [
        "provider-empty",
        "cleaned-empty",
        "scene-echo",
        "unsupported-fact",
        "redaction-leak",
        "scene-not-actionable",
        "scene-missing",
        "target-changed",
    ]

    /// Records one Tier-2 attempt that showed nothing, with text only when it
    /// got past every privacy and scene gate. `target-changed` is recorded
    /// only after `trace.textAllowed` flips on (past sensitivity/suppression).
    private func recordCloudPauseAttempt(
        kind: GhostBrainRequestKind,
        opportunityID: String?,
        trace: CloudPauseFunnelTrace
    ) {
        guard isReplyLabEnabled,
              let replyLabAttemptRecorder,
              let app = trace.app,
              Self.replyLabRecordableAttemptStages.contains(trace.stage),
              trace.stage != CloudPauseSkipReason.targetChanged.rawValue || trace.textAllowed,
              !secureEventInputChecker() else { return }
        let configuredExcludedApps = excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
        guard !DefaultExcludedApps.isExcluded(app, configuredExcludedApps: configuredExcludedApps) else { return }
        let attemptID = opportunityID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil } ?? UUID().uuidString
        let expectedGeneration = trace.replyLabGeneration ?? replyLabGenerationProvider?()
        var record = ReplyLabAttemptRecord(
            attemptID: attemptID,
            app: app,
            kind: kind,
            stage: trace.stage,
            origin: trace.origin,
            requestMilliseconds: Self.milliseconds(since: trace.startedAt)
        )
        record.sceneWaitMilliseconds = trace.sceneWaitMilliseconds
        record.generatorMilliseconds = trace.generatorMilliseconds
        record.richContext = trace.richContext ? true : nil
        if trace.textAllowed {
            record.context = trace.context
            record.scene = trace.scene
            record.instruction = trace.instruction
            record.model = trace.turn?.model
            record.prompt = trace.turn?.prompt
            record.rawOutput = trace.turn?.rawOutput
        }
        Task.detached(priority: .utility) {
            await replyLabAttemptRecorder(record, expectedGeneration)
        }
    }

    /// Where a completion request is allowed to have left the caret.
    ///
    /// A word boundary always, request punctuation when the served
    /// interaction policy allows it, and — only when that policy turns
    /// mid-word continuation on — a context that ends inside a word the
    /// writer has already typed at least
    /// `RawContinuationPrompt.minimumMidWordPartialLetters` letters of. The
    /// wire is the boundary where the two processes could disagree, so the
    /// check is made against the same served policy the keyboard adopted,
    /// not against this build's own bundle. `internal` for tests: the socket
    /// itself is not unit-testable, this predicate is.
    static func acceptsCompletionContext(
        _ context: String,
        kind: GhostBrainRequestKind = .standard,
        allowingPunctuation: Bool,
        allowingMidWord: Bool
    ) -> Bool {
        switch kind {
        case .standard:
            return RawContinuationPrompt.requestBoundary(
                in: context,
                allowingPunctuation: allowingPunctuation,
                allowingMidWord: allowingMidWord
            ) != nil
        case .emptyCursor:
            return context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .pauseEscalation:
            return RawContinuationPrompt.endsAtRequestBoundary(
                context,
                allowingPunctuation: allowingPunctuation
            )
        case .instructedReply:
            // The draft typed before `@@` may be empty or end anywhere; the
            // instruction itself is validated separately.
            return true
        }
    }

    /// Decodes and validates one newline-stripped wire request line. `internal`
    /// so tests can prove exact wire acceptance/rejection for `.standard`,
    /// `.emptyCursor`, `.pauseEscalation`, and non-completion payloads without
    /// binding the owner's live socket path.
    static func decodeValidatedCompletionRequest(
        _ data: Data,
        allowingPunctuation: Bool,
        allowingMidWord: Bool
    ) -> GhostBrainRequest? {
        guard case let .success(.completion(request)) = parseRequest(
            data,
            allowingPunctuation: allowingPunctuation,
            allowingMidWord: allowingMidWord
        ) else {
            return nil
        }
        return request
    }

    private static func parseRequest(
        _ data: Data,
        allowingPunctuation: Bool,
        allowingMidWord: Bool
    ) -> Result<ValidatedRequest, Error> {
        guard let request = try? JSONDecoder().decode(GhostBrainRequest.self, from: data),
              request.v == GhostBrainRequest.version else {
            return .failure(WireError.invalid)
        }
        if let events = request.personalHistoryEvents {
            guard request.context.isEmpty, request.app == nil,
                  request.screenMemoryEvent == nil,
                  request.replyOutcomeEvent == nil,
                  request.fieldSessionIdentifier == nil,
                  request.experimentArm == nil,
                  request.opportunityID == nil,
                  request.streamResponses == nil,
                  request.requestKind == nil,
                  request.instruction == nil,
                  request.refineText == nil,
                  request.instructedReplyEvent == nil,
                  request.voiceInstruction == nil,
                  request.instructionIsSpoken == nil,
                  request.speculative == nil,
                  request.alternateTicket == nil,
                  PersonalHistoryEvent.validBatch(events) else {
                return .failure(WireError.invalid)
            }
            return .success(.personalHistory(events))
        }
        if let event = request.replyOutcomeEvent {
            guard request.context.isEmpty, request.app == nil,
                  request.personalHistoryEvents == nil,
                  request.screenMemoryEvent == nil,
                  request.fieldSessionIdentifier == nil,
                  request.experimentArm == nil,
                  request.opportunityID == nil,
                  request.streamResponses == nil,
                  request.requestKind == nil,
                  request.instruction == nil,
                  request.refineText == nil,
                  request.instructedReplyEvent == nil,
                  request.voiceInstruction == nil,
                  request.instructionIsSpoken == nil,
                  request.speculative == nil,
                  request.alternateTicket == nil,
                  event.isValid else {
                return .failure(WireError.invalid)
            }
            return .success(.replyOutcome(event))
        }
        if let event = request.instructedReplyEvent {
            guard request.context.isEmpty, request.app == nil,
                  request.personalHistoryEvents == nil,
                  request.screenMemoryEvent == nil,
                  request.replyOutcomeEvent == nil,
                  request.fieldSessionIdentifier == nil,
                  request.experimentArm == nil,
                  request.opportunityID == nil,
                  request.streamResponses == nil,
                  request.requestKind == nil,
                  request.instruction == nil,
                  request.refineText == nil,
                  request.voiceInstruction == nil,
                  request.instructionIsSpoken == nil,
                  request.speculative == nil,
                  request.alternateTicket == nil,
                  event.isValid else {
                return .failure(WireError.invalid)
            }
            return .success(.instructedReplyEvent(event))
        }
        if let ticket = request.alternateTicket {
            guard UUID(uuidString: ticket) != nil,
                  request.context.isEmpty, request.app == nil,
                  request.personalHistoryEvents == nil,
                  request.screenMemoryEvent == nil,
                  request.replyOutcomeEvent == nil,
                  request.fieldSessionIdentifier == nil,
                  request.experimentArm == nil,
                  request.opportunityID == nil,
                  request.streamResponses == nil,
                  request.requestKind == nil,
                  request.instruction == nil,
                  request.refineText == nil,
                  request.instructedReplyEvent == nil,
                  request.instructionIsSpoken == nil,
                  request.speculative == nil,
                  request.voiceInstruction == nil else {
                return .failure(WireError.invalid)
            }
            return .success(.alternate(ticket))
        }
        if let command = request.voiceInstruction {
            let isListen = command.action == .listen
            guard request.context.isEmpty,
                  isListen ? (request.app.map(PersonalHistoryEvent.validBundleIdentifier) ?? false) : request.app == nil,
                  request.personalHistoryEvents == nil,
                  request.screenMemoryEvent == nil,
                  request.replyOutcomeEvent == nil,
                  request.fieldSessionIdentifier == nil,
                  request.experimentArm == nil,
                  request.opportunityID == nil,
                  request.streamResponses == (isListen ? true : nil),
                  request.requestKind == nil,
                  request.instruction == nil,
                  request.refineText == nil,
                  request.instructedReplyEvent == nil,
                  request.instructionIsSpoken == nil,
                  request.speculative == nil,
                  request.alternateTicket == nil,
                  command.isValid else {
                return .failure(WireError.invalid)
            }
            return .success(.voiceInstruction(command, app: request.app))
        }
        if let event = request.screenMemoryEvent {
            guard request.context.isEmpty, request.app == nil,
                  request.personalHistoryEvents == nil,
                  request.replyOutcomeEvent == nil,
                  request.fieldSessionIdentifier == nil,
                  request.experimentArm == nil,
                  request.opportunityID == nil,
                  request.streamResponses == nil,
                  request.requestKind == nil,
                  request.instruction == nil,
                  request.refineText == nil,
                  request.instructedReplyEvent == nil,
                  request.voiceInstruction == nil,
                  request.instructionIsSpoken == nil,
                  request.speculative == nil,
                  request.alternateTicket == nil,
                  UUID(uuidString: event.sessionIdentifier) != nil else {
                return .failure(WireError.invalid)
            }
            return .success(.screenMemory(event))
        }
        guard request.replyOutcomeEvent == nil else { return .failure(WireError.invalid) }
        let effectiveKind = request.effectiveKind
        let maximumContext = GhostBrainRequest.maximumContextCharacters
        let contextLengthValid = effectiveKind == .emptyCursor || effectiveKind == .instructedReply
            ? request.context.count <= maximumContext
            : (!request.context.isEmpty && request.context.count <= maximumContext)
        guard contextLengthValid,
              // `instruction` exactly with `.instructedReply`, bounded and
              // non-blank; every older kind must omit it.
              request.hasValidInstructionForKind,
              // `refineText` only with `.instructedReply`, bounded and
              // non-blank.
              request.hasValidRefineTextForKind,
              request.screenMemoryEvent == nil,
              request.instructedReplyEvent == nil,
              request.voiceInstruction == nil,
              request.alternateTicket == nil,
              Self.acceptsCompletionContext(
                  request.context,
                  kind: effectiveKind,
                  allowingPunctuation: allowingPunctuation,
                  allowingMidWord: allowingMidWord
              ),
              request.fieldSessionIdentifier.map({ UUID(uuidString: $0) != nil }) ?? true,
              // An unknown arm identifier is a malformed request, not a
              // silent fallback: the harness must never guess a cap.
              request.experimentArm.map(H01BlockRandomization.isValidArmIdentifier) ?? true,
              (request.app?.count ?? 0) <= 512 else {
            return .failure(WireError.invalid)
        }
        return .success(.completion(request))
    }

    private static func readRequest(
        _ fd: Int32,
        allowingPunctuation: Bool,
        allowingMidWord: Bool
    ) -> Result<ValidatedRequest, Error> {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while data.count < GhostBrainRequest.maximumWireBytes {
            let count = Darwin.read(
                fd,
                &buffer,
                min(buffer.count, GhostBrainRequest.maximumWireBytes - data.count)
            )
            guard count > 0 else { return .failure(WireError.invalid) }
            data.append(contentsOf: buffer[0..<count])
            guard let newline = data.firstIndex(of: 0x0A) else { continue }
            data = data.prefix(upTo: newline)
            return parseRequest(
                data,
                allowingPunctuation: allowingPunctuation,
                allowingMidWord: allowingMidWord
            )
        }
        return .failure(WireError.invalid)
    }

    private enum WireError: Error { case invalid }

    /// Serializes partial writes from the engine's stream loop. A failed
    /// write means the input method is gone or wedged; the sink then cancels
    /// inference instead of letting the helper run for nobody.
    ///
    /// It is also the streaming gate for "Personal suggestions
    /// (experimental)". A personal answer may replace the base ghost's first
    /// word, and the keyboard grows a visible ghost rather than rewriting it
    /// — which is why this sink used to be constructed disabled outright
    /// whenever the toggle was on, silently costing every request its
    /// word-by-word ghost. Instead the sink now holds the FIRST stable
    /// prefix, and only that one, for a short bounded window while the
    /// personal lookup races:
    ///
    /// - a replacement that wins inside the window closes the stream and the
    ///   request answers with one final line (nothing was shown, so nothing
    ///   is rewritten);
    /// - a base or agreed answer, or an expired window, releases the held
    ///   prefix and streaming continues exactly as it does with the toggle
    ///   off;
    /// - once anything has been written the terminal line honours the base
    ///   ghost (`PersonalSuggestionPolicy.finalSuggestion`), so a late
    ///   personal answer can never rewrite what the writer is reading.
    ///
    /// Internal, not private, so the state machine is provable without a
    /// live socket: `write` is injected, and `expireHold` is the window
    /// firing.
    final class PartialResponseSink: @unchecked Sendable {
        /// One event per request, fixed vocabulary, no candidate text.
        enum HoldOutcome: String, CaseIterable {
            /// Streamed with nothing ever held — no personal lookup ran, or it
            /// answered before the first prefix. (The diagnostic is recorded
            /// only for streaming peers, so there is no "unstreamed" case.)
            case notHeld = "not-held"
            /// A prefix was held and the personal answer released it in time.
            case streamed
            /// A prefix was held until the window expired, then released.
            case expired
            /// A personal replacement won while holding; final-only.
            case finalOnly = "final-only"
            /// The request ended while the prefix was still held: the writer
            /// got no streamed ghost because the personal lookup never
            /// answered in time. The one outcome that costs the writer.
            case heldUntilEnd = "held-until-end"
        }

        private enum GateState { case streaming, holding, closed }
        private enum PermissionState { case pending, allowed, denied }

        private let enabled: Bool
        private let register: ContinuationRegister
        private let midWordContext: Bool
        private let opportunityID: String?
        private var firstStableWordMilliseconds: Int?
        private let holdDeadlineNanoseconds: UInt64
        private let targetIsCurrent: @Sendable () -> Bool
        private let write: @Sendable (GhostBrainResponse) -> Bool
        private let lock = NSLock()
        private var state: GateState
        private var permission: PermissionState
        private var pendingPermissionText: String?
        private var lastTargetCheckAt: TimeInterval = -.greatestFiniteMagnitude
        private var failed = false
        private var failureHandler: (() -> Void)?
        private var heldPartial: String?
        private var holdStartedAt: Date?
        private var heldMilliseconds = 0
        private var wroteAnything = false
        private var lastWrittenLength = 0
        private var lastWrittenText: String?
        private var personalLookup: PersonalLookupState
        private var outcome: HoldOutcome
        private var expiryTimer: Task<Void, Never>?

        init(
            enabled: Bool,
            holdingForPersonal: Bool,
            holdingForPermission: Bool = false,
            register: ContinuationRegister,
            midWordContext: Bool = false,
            opportunityID: String? = nil,
            holdDeadlineNanoseconds: UInt64,
            targetIsCurrent: @escaping @Sendable () -> Bool,
            write: @escaping @Sendable (GhostBrainResponse) -> Bool
        ) {
            self.enabled = enabled
            self.register = register
            self.midWordContext = midWordContext
            self.opportunityID = opportunityID
            self.holdDeadlineNanoseconds = holdDeadlineNanoseconds
            self.targetIsCurrent = targetIsCurrent
            self.write = write
            let holding = enabled && holdingForPersonal
            state = holding ? .holding : .streaming
            permission = holdingForPermission ? .pending : .allowed
            personalLookup = holding ? .pending : .resolved(nil)
            outcome = .notHeld
        }

        /// Resolves the concurrent Screen Recording permission check. If a
        /// partial already arrived while permission was still in flight, it
        /// re-verifies the live target before flushing on `true`, or closes
        /// the sink fail-closed on `false`.
        func resolvePermission(_ allowed: Bool) {
            let queuedToFlush: String? = lock.withLock {
                guard permission == .pending else { return nil }
                permission = allowed ? .allowed : .denied
                if !allowed {
                    stopHoldClockLocked()
                    state = .closed
                    heldPartial = nil
                    pendingPermissionText = nil
                    return nil
                }
                guard state == .streaming, let queued = pendingPermissionText else { return nil }
                pendingPermissionText = nil
                return queued
            }
            guard let queuedToFlush else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard targetIsCurrent() else {
                lock.withLock {
                    guard !failed else { return }
                    failed = true
                    failureHandler?()
                }
                return
            }
            lock.lock()
            defer { lock.unlock() }
            lastTargetCheckAt = now
            guard !failed, state == .streaming, permission == .allowed,
                  queuedToFlush.count > lastWrittenLength else { return }
            writeLocked(queuedToFlush)
        }

        var onWriteFailure: (() -> Void)? {
            get { lock.withLock { failureHandler } }
            set { lock.withLock { failureHandler = newValue } }
        }

        /// Whether any prefix reached the keyboard. The terminal line must
        /// honour the base ghost whenever this is true.
        var didStream: Bool { lock.withLock { wroteAnything } }

        /// The last partial text actually written to the keyboard, if any.
        var lastStreamedText: String? { lock.withLock { lastWrittenText } }

        /// The first-stable-word latency observed on the stream, if any.
        var streamedFirstStableWordMilliseconds: Int? { lock.withLock { firstStableWordMilliseconds } }

        private static let partialTargetFreshnessSeconds: TimeInterval = 0.050

        func send(_ partial: CompletionSuggestion, firstStableWordMilliseconds: Int? = nil) {
            guard enabled else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let needsTargetCheck = lock.withLock { () -> Bool in
                if self.firstStableWordMilliseconds == nil { self.firstStableWordMilliseconds = firstStableWordMilliseconds }
                return now - lastTargetCheckAt >= Self.partialTargetFreshnessSeconds
            }
            if needsTargetCheck {
                guard targetIsCurrent() else {
                    lock.withLock {
                        guard !failed else { return }
                        failed = true
                        failureHandler?()
                    }
                    return
                }
                lock.withLock { lastTargetCheckAt = now }
            }
            let text = GhostBrainServerHost.servedText(partial.visibleText, midWord: midWordContext)
            guard !text.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            guard !failed, state != .closed, permission != .denied else { return }
            if state == .holding {
                heldPartial = text
                applyDecisionLocked()
                return
            }
            if permission == .pending {
                pendingPermissionText = text
                return
            }
            writeLocked(text)
        }

        /// The personal lookup answered. Called at most once per request,
        /// from the observer that shares the lookup task with
        /// `awaitPersonalPrediction`.
        func resolvePersonal(_ prediction: PersonalNextWordPrediction?) {
            lock.lock()
            defer { lock.unlock() }
            personalLookup = .resolved(prediction)
            guard state == .holding else { return }
            applyDecisionLocked()
        }

        /// The bounded hold window elapsed: release the prefix and stream.
        /// A personal answer that lands after this can no longer replace it.
        func expireHold() {
            lock.lock()
            defer { lock.unlock() }
            guard state == .holding else { return }
            releaseLocked(outcome: .expired)
        }

        /// No further partials may be written for this request. Taken before
        /// the terminal line is written so a held prefix can never be
        /// flushed into the middle of it.
        func finish() {
            let timer: Task<Void, Never>? = lock.withLock {
                if state == .holding {
                    stopHoldClockLocked()
                    if heldPartial != nil { outcome = .heldUntilEnd }
                }
                state = .closed
                heldPartial = nil
                let timer = expiryTimer
                expiryTimer = nil
                return timer
            }
            timer?.cancel()
        }

        /// The request's one hold event. Fixed words and a duration only.
        func holdDiagnostics() -> [String: String] {
            lock.withLock {
                ["outcome": outcome.rawValue, "heldMilliseconds": String(heldMilliseconds)]
            }
        }

        private func applyDecisionLocked() {
            switch PersonalSuggestionPolicy.streamDecision(
                basePrefix: heldPartial,
                personalLookup: personalLookup
            ) {
            case .hold:
                startHoldClockLocked()
            case .stream:
                releaseLocked(outcome: holdStartedAt == nil ? .notHeld : .streamed)
            case .finalOnly:
                stopHoldClockLocked()
                state = .closed
                heldPartial = nil
                outcome = .finalOnly
            }
        }

        private func releaseLocked(outcome released: HoldOutcome) {
            stopHoldClockLocked()
            state = .streaming
            outcome = released
            if let heldPartial {
                self.heldPartial = nil
                if permission == .allowed {
                    writeLocked(heldPartial)
                } else if permission == .pending {
                    pendingPermissionText = heldPartial
                }
            }
        }

        /// Only a prefix that actually exists starts the clock — a personal
        /// lookup still running while the generator has produced nothing has
        /// delayed no ghost, and must not be reported as if it had.
        private func startHoldClockLocked() {
            guard heldPartial != nil, holdStartedAt == nil, expiryTimer == nil else { return }
            holdStartedAt = Date()
            expiryTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: self?.holdDeadlineNanoseconds ?? 0)
                guard !Task.isCancelled else { return }
                self?.expireHold()
            }
        }

        private func stopHoldClockLocked() {
            if let holdStartedAt {
                heldMilliseconds = GhostBrainServerHost.milliseconds(from: holdStartedAt, to: Date())
                self.holdStartedAt = nil
            }
            expiryTimer?.cancel()
            expiryTimer = nil
        }

        private func writeLocked(_ text: String) {
            guard !failed else { return }
            if write(GhostBrainResponse.partial(
                text,
                register: register,
                opportunityID: opportunityID,
                firstStableWordMilliseconds: firstStableWordMilliseconds
            )) {
                wroteAnything = true
                lastWrittenLength = max(lastWrittenLength, text.count)
                lastWrittenText = text
            } else {
                failed = true
                DiagnosticsLog.shared.record("ghost-partial-write-failed", metadata: [:])
                failureHandler?()
            }
        }
    }

    /// Every completion-path line carries the configuration stamp and current
    /// Tier-2 Cloud Pause and Reply Lab availability.
    private func writeStamped(_ response: GhostBrainResponse, to fd: Int32) -> Bool {
        Self.write(Self.boundedLine(stampedLine(response)), to: fd)
    }

    /// `response` stamped exactly as `writeStamped` sends it. `internal` for
    /// tests.
    func stampedLine(_ response: GhostBrainResponse) -> GhostBrainResponse {
        response.stamped(
            configuration: configuration,
            cloudPauseEnabled: isCloudPauseEnabled,
            replyLabEnabled: isReplyLabEnabled,
            instructedReplySounds: isInstructedReplySoundsEnabled,
            instructedReplyVoice: isInstructedReplyVoiceEnabled
        )
    }

    /// Drops an alternate take rather than send a line longer than the
    /// input method reads (`GhostBrainResponse.maximumLineBytes`, newline
    /// included); the primary suggestion is never touched.
    static func boundedLine(_ response: GhostBrainResponse) -> GhostBrainResponse {
        guard response.alternates != nil,
              let data = try? JSONEncoder().encode(response),
              data.count + 1 > GhostBrainResponse.maximumLineBytes else {
            return response
        }
        return response.withAlternates(nil)
    }

    private static func write(_ response: GhostBrainResponse, to fd: Int32) -> Bool {
        guard var data = try? JSONEncoder().encode(response) else { return false }
        data.append(0x0A)
        var offset = 0
        return data.withUnsafeBytes { bytes in
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else {
                    if errno == EINTR { continue }
                    return false
                }
                offset += count
            }
            return true
        }
    }

    private static func authorizedPeer(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return false }
#if DEBUG
        if Bundle.main.bundleIdentifier != TildeProductProfile.current.appBundleIdentifier {
            return ProcessInfo.processInfo.environment["TILDE_ALLOW_UNSIGNED_LOCAL_PEER"] == "1"
        }
#else
        guard Bundle.main.bundleIdentifier == TildeProductProfile.current.appBundleIdentifier else { return false }
#endif
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return false }
        guard let peer = cachedIdentity(pid: pid),
              peer.identifier == TildeProductProfile.current.inputMethodBundleIdentifier,
              let own = cachedIdentity(pid: getpid()) else { return false }
#if DEBUG
        if let ownTeam = own.team, let peerTeam = peer.team {
            return ownTeam == peerTeam
        }
        return own.team == nil
            && peer.team == nil
            && ProcessInfo.processInfo.environment["TILDE_ALLOW_UNSIGNED_LOCAL_PEER"] == "1"
#else
        guard let ownTeam = own.team, let peerTeam = peer.team else { return false }
        return ownTeam == peerTeam
#endif
    }

    /// `authorizedPeer` resolved two Security-framework identities (the
    /// keyboard's and our own) per accepted connection — the cost the
    /// `ghost-handshake-timing` budget exists to watch. A live process
    /// instance cannot change its code, so each answer is remembered per
    /// (pid, kernel start time); see `ProcessPeerIdentityCache`. When the
    /// start time cannot be read the identity is resolved uncached, as before.
    private static let identityCache = ProcessPeerIdentityCache<CodeSigningIdentity>()

    private static func cachedIdentity(pid: pid_t) -> CodeSigningIdentity? {
        identityCache.identity(for: processKey(pid: pid)) { identity(pid: pid) }
    }

    private static func processKey(pid: pid_t) -> ProcessIdentityKey? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessIdentityKey(
            pid: pid,
            startedAtSeconds: Int64(info.pbi_start_tvsec),
            startedAtMicroseconds: Int64(info.pbi_start_tvusec)
        )
    }

    private static func identity(pid: pid_t) -> CodeSigningIdentity? {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(
            nil,
            [kSecGuestAttributePid: pid] as CFDictionary,
            [],
            &code
        ) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
              let values = information as? [CFString: Any],
              let identifier = values[kSecCodeInfoIdentifier] as? String else { return nil }
        return CodeSigningIdentity(
            identifier: identifier,
            team: values[kSecCodeInfoTeamIdentifier] as? String
        )
    }

    private static func secureSocketDirectory(_ path: String) -> Bool {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            return false
        }
        var info = stat()
        guard lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(),
              chmod(path, 0o700) == 0,
              lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700 else { return false }
        return true
    }

    private static func isOwnerOnlySocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
            && info.st_mode & S_IFMT == S_IFSOCK
            && info.st_uid == getuid()
            && info.st_mode & 0o777 == 0o600
    }

}

// MARK: - Speculative @@ replies

extension GhostBrainServerHost {
    /// Whether a settled read while the writer still holds Space may start
    /// writing the reply ahead (the terminal transcript always may). Off
    /// means only letting go starts it.
    static let writesAheadWhileHolding = true

    /// The exact `@@` request the keyboard sends once `line` (a terminal
    /// transcript) reaches it, for a listen that asked to be written ahead:
    /// same draft fitting, instruction bounding, field, and flags, so the
    /// real request matches it. `nil` for anything but a transcript.
    static func spokenReplyRequest(
        for line: GhostBrainResponse,
        command: VoiceInstructionCommand,
        app: String?
    ) -> GhostBrainRequest? {
        guard line.final, line.outcome == .suggestion,
              let app, let draft = command.replyDraft,
              let transcript = line.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !transcript.isEmpty else { return nil }
        let instruction = VoiceInstructionPolicy.boundedTranscript(transcript)
        let opportunityID = UUID().uuidString
        let fitted = GhostBrainRequest.fittedInstructedReplyDraft(
            draft,
            instruction: instruction,
            app: app,
            fieldSessionIdentifier: command.fieldSessionIdentifier,
            opportunityID: opportunityID,
            streamResponses: true,
            instructionIsSpoken: true
        )
        return GhostBrainRequest(
            context: fitted,
            app: app,
            fieldSessionIdentifier: command.fieldSessionIdentifier,
            opportunityID: opportunityID,
            requestKind: .instructedReply,
            instruction: instruction,
            streamResponses: true,
            instructionIsSpoken: true,
            speculative: true
        )
    }

    /// The terminal line of a listen: a transcript starts its reply now
    /// (a no-op if a settled read already started this exact one); anything
    /// else cancels what this listen wrote ahead.
    func writeAheadSpokenReply(_ line: GhostBrainResponse, command: VoiceInstructionCommand, app: String?) {
        guard command.replyDraft != nil else { return }
        guard let request = Self.spokenReplyRequest(for: line, command: command, app: app) else {
            instructedReplySpeculations.clear()
            return
        }
        _ = startInstructedReplySpeculation(request)
    }

    /// A settled read while the writer still holds Space: start writing
    /// the reply for those words, leaving one start for the terminal
    /// transcript in case the writer keeps talking.
    func writeAheadSpokenReplyWhileHolding(_ text: String, command: VoiceInstructionCommand, app: String?) {
        guard Self.writesAheadWhileHolding,
              instructedReplySpeculations.startsBeforeTake < InstructedReplySpeculations.maximumStartsPerReply - 1,
              voiceInstructionBlockedReason(app: app) == nil,
              let request = Self.spokenReplyRequest(
                  for: .voiceTranscript(text, elapsedMilliseconds: 0),
                  command: command,
                  app: app
              ) else { return }
        _ = startInstructedReplySpeculation(request)
    }

    /// Starts writing a `@@` reply ahead of the writer's send, through the
    /// exact same pipeline (gates, scrubbing, prompt, filters) as the real
    /// request; its Reply Lab writes wait for the real reply's ID. Returns
    /// whether it started.
    func startInstructedReplySpeculation(_ request: GhostBrainRequest) -> Bool {
        guard isCloudPauseEnabled,
              request.hasValidInstructionForKind,
              request.hasValidRefineTextForKind,
              !secureEventInputChecker(),
              let key = InstructedReplySpeculations.key(for: request) else { return false }
        if instructedReplySpeculations.isWriting(key) { return true }
        guard instructedReplySpeculations.canStart else {
            diagnostics.record("instructed-reply-speculation", metadata: ["outcome": "capped"])
            return false
        }
        let replyLab = SpeculativeReplyLabWrites()
        let task = Task { [weak self] () -> GhostBrainResponse in
            guard let self else { return .silence(reason: .noSuggestion, opportunityID: request.opportunityID) }
            return await self.handleInstructedReply(request, speculation: replyLab)
        }
        instructedReplySpeculations.replace(with: .init(
            key: key,
            startedAt: ProcessInfo.processInfo.systemUptime,
            task: task,
            replyLab: replyLab
        ))
        diagnostics.record("instructed-reply-speculation", metadata: [
            "outcome": "started",
            "spoken": String(request.instructionIsSpoken == true),
        ])
        return true
    }

    /// The real request's reply from a matching speculation (waiting for it
    /// if it is still writing), after re-checking the gates that can change
    /// in between. `nil` means write it fresh.
    func serveFromSpeculation(_ request: GhostBrainRequest) async -> GhostBrainResponse? {
        guard let key = InstructedReplySpeculations.key(for: request) else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard let entry = instructedReplySpeculations.take(key: key, now: now) else {
            diagnostics.record("instructed-reply-speculation", metadata: [
                "outcome": "miss",
                "spoken": String(request.instructionIsSpoken == true),
            ])
            return nil
        }
        let response = await entry.task.value
        let waited = InstructedReplyTimingTrace.milliseconds(since: now)
        let age = InstructedReplyTimingTrace.milliseconds(since: entry.startedAt)
        // Only a finished reply is reused; a cancelled, declined, or failed
        // speculation is written fresh.
        guard response.final, response.outcome == .suggestion, response.suggestion?.isEmpty == false,
              isCloudPauseEnabled,
              !secureEventInputChecker(),
              let app = request.app,
              !DefaultExcludedApps.isExcluded(
                  app,
                  configuredExcludedApps: excludedAppsProvider?() ?? TildeSettings().personalHistoryExcludedApps
              ) else {
            diagnostics.record("instructed-reply-speculation", metadata: [
                "outcome": "unusable",
                "spoken": String(request.instructionIsSpoken == true),
                "waitedMilliseconds": String(waited),
            ])
            return nil
        }
        entry.replyLab.flush(replyID: request.opportunityID)
        diagnostics.record("instructed-reply-speculation", metadata: [
            "outcome": "hit",
            "spoken": String(request.instructionIsSpoken == true),
            "waitedMilliseconds": String(waited),
            "ageMilliseconds": String(age),
        ])
        return response.withOpportunityID(request.opportunityID)
    }
}
