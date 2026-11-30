import TildeCore
import Cocoa
import InputMethodKit
import OSLog

/// A deliberately small IMKit keyboard: marked-text display, type-through,
/// dictionary suffixes, and phrase requests to Tilde's app-owned model.
@objc(GhostInputController)
final class GhostInputController: IMKInputController {
    private static let unset = NSRange(location: NSNotFound, length: NSNotFound)
    private static let contextLimit = 3_000
    private static let trailingContextLimit = 80
    private static let slowKeyThreshold: TimeInterval = 0.050
    /// Chained accept: once the ghost is fully consumed by Tab or the whole-
    /// accept key, ask for the next continuation right away. See
    /// `TildeProductProfile.chainsCompletionAfterAccept`.
    /// Interaction behaviour comes from the app's served configuration, not
    /// this bundle: the same request in the same app must never chain,
    /// reveal, or start on punctuation differently in two processes.
    private static var chainsAfterAccept: Bool { ServedConfiguration.interaction.chainsCompletionAfterAccept }
    /// The schedule revision of the request a consumed accept chained, while
    /// it is still actively in flight. Cleared on every exit of the matching
    /// revision so an ordinary Tab after completion/bail is never held.
    private var pendingChainedRevision: Int?
    private static let slowKeyLogger = Logger(
        subsystem: TildeProductProfile.current.inputMethodBundleIdentifier,
        category: "typing-performance"
    )
    private static let roundTripLogger = Logger(
        subsystem: TildeProductProfile.current.inputMethodBundleIdentifier,
        category: "suggestion-latency"
    )
    /// Chained-accept outcomes, reason codes only, never text.
    private static let chainLogger = Logger(
        subsystem: TildeProductProfile.current.inputMethodBundleIdentifier,
        category: "chained-accept"
    )
    /// Electron/Chromium hosts update the caret and document length
    /// asynchronously after `insertText`. A chained request that reads the
    /// field immediately after an accept sees the pre-insert caret, judges
    /// the just-inserted ghost as trailing text, and bails at the growing-
    /// edge check. Keystroke requests never hit this because the next key
    /// arrives after the host has caught up.
    private static let chainedCalmSettleNanoseconds: UInt64 = 90_000_000
    private static var calmRevealDelays: SuggestionRevealDelayPolicy.CalmDelays { ServedConfiguration.interaction.calmRevealDelays }
    private static var requestsAfterPunctuation: Bool { ServedConfiguration.interaction.requestsAfterPunctuation }
    /// Whether the model is asked to finish the word being typed, not just to
    /// open the next one. Served by the app, like every other interaction
    /// behaviour.
    private static var requestsMidWordContinuation: Bool {
        ServedConfiguration.interaction.requestsMidWordContinuation
    }
    /// How long a request from `boundary` waits before it leaves. Word and
    /// punctuation boundaries never wait; only the mid-word path, which a
    /// keystroke can retrigger ten times a second, is held back — by the
    /// served policy's throttle, so the number is part of the digest.
    /// Once the writer's stride is known the mid-word wait also outlasts
    /// their upper stride, so a fast burst never spends a request per letter.
    static func requestThrottleNanoseconds(
        for boundary: TextFreeCursorBoundary?,
        policy: InteractionPolicy,
        cadence: TypingCadenceTracker = TypingCadenceTracker()
    ) -> UInt64 {
        guard boundary == .midWord else { return 0 }
        let milliseconds = policy.flowReveal.midWordThrottleMilliseconds(
            baseMilliseconds: policy.midWordRequestThrottleMilliseconds,
            cadence: cadence
        )
        return UInt64(max(0, milliseconds)) * 1_000_000
    }

    /// The writer's rolling keystroke cadence. Shared by every input session
    /// because typing speed belongs to the person, not the field. Times
    /// only; main thread only, like every other touch of keyboard state.
    private static var cadence = TypingCadenceTracker()
    private static var flowReveal: FlowRevealPolicy { ServedConfiguration.interaction.flowReveal }
    /// H04 cooldown for this input session.
    private var refractory = FlowRefractoryState()
    /// Uptime the visible ghost became a fresh presentation.
    private var ghostShownAtUptime: TimeInterval?

    struct SlowKeyTiming {
        let totalMilliseconds: Int
        let queuedMilliseconds: Int
        let handlerMilliseconds: Int
    }

    static func slowKeyTiming(
        eventTimestamp: TimeInterval,
        handlerStartedAt: TimeInterval,
        handlerFinishedAt: TimeInterval
    ) -> SlowKeyTiming? {
        let total = max(0, handlerFinishedAt - eventTimestamp)
        guard total >= slowKeyThreshold else { return nil }
        return SlowKeyTiming(
            totalMilliseconds: Int((total * 1_000).rounded()),
            queuedMilliseconds: Int((max(0, handlerStartedAt - eventTimestamp) * 1_000).rounded()),
            handlerMilliseconds: Int((max(0, handlerFinishedAt - handlerStartedAt) * 1_000).rounded())
        )
    }

    static func shouldAcceptWholeSuggestion(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        let shortcutModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .function]
        return keyCode == 50 && modifiers.intersection(shortcutModifiers).isEmpty
    }

    /// Whether a key-down should feed `TypingCadenceTracker`. Auto-repeat and
    /// active accept-all (`~`/`` ` `` while a ghost is visible) are excluded so
    /// key repeat and read-and-accept pauses never distort the writer's stride.
    static func shouldRecordCadence(
        isRepeat: Bool,
        typedGrapheme: String?,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isGhostVisible: Bool
    ) -> Bool {
        guard !isRepeat else { return false }
        if isGhostVisible, shouldAcceptWholeSuggestion(keyCode: keyCode, modifiers: modifiers) {
            return false
        }
        return typedGrapheme != nil || keyCode == 51 || keyCode == 117
    }

    /// Whether `typedGrapheme` places the caret at a word or punctuation
    /// boundary whose following keystroke measures an inter-word stride.
    static func startsCadenceBoundary(typedGrapheme: String?) -> Bool {
        guard let last = typedGrapheme?.last else { return false }
        return last.isWhitespace || RawContinuationPrompt.requestPunctuation.contains(last)
    }

    static func trailingContextRange(
        selection: NSRange,
        markedRange: NSRange,
        documentLength: Int
    ) -> NSRange? {
        guard selection.location != NSNotFound,
              selection.length == 0,
              documentLength > selection.location else {
            return nil
        }

        // While a ghost is visible, some clients include Tilde's own marked
        // text in their document length. Skip that range so the acceptance
        // safety check examines only the writer's real trailing content.
        let start: Int
        if markedRange.location == selection.location,
           markedRange.length <= documentLength - selection.location {
            start = NSMaxRange(markedRange)
        } else {
            start = selection.location
        }
        guard documentLength > start else { return nil }
        return NSRange(
            location: start,
            length: min(trailingContextLimit, documentLength - start)
        )
    }

    struct FallbackOwner: Equatable {
        let bundle: String
        let caret: Int
    }

    struct InsertionObservation {
        let bundle: String
        let selection: NSRange

        var owner: FallbackOwner? {
            guard selection.location != NSNotFound, selection.length == 0 else { return nil }
            return FallbackOwner(bundle: bundle, caret: selection.location)
        }
    }

    /// IMKit creates one controller for each input session.
    private let suggestionSessionIdentifier = UUID().uuidString
    /// H01 block-randomization arm for this typing session, resolved once so
    /// visible length cannot change mid-sentence, and `nil` for every build
    /// except a Model Preview whose owner turned the harness on.
    private var h01ArmResolved = false
    private var h01SessionArmValue: H01Arm?
    /// Personal History needs a stricter notion of continuity than IMKit's
    /// unstable client identifiers. Rotate this on known edit/session
    /// boundaries so replay does not join across deletion or navigation.
    private var historySegmentIdentifier = UUID().uuidString
    /// Segment currently held back from Personal History flushing while a
    /// boundary `@@` command prefix is pending with Cloud Pause on, paired
    /// with the trailing `@@…` suffix to discard if the segment ends mid-command.
    private var heldHistorySegment: (id: String, commandSuffix: String)?
    /// Current-line prefix captured once from live context on the first typed
    /// character of a new history segment when Cloud Pause is active, so
    /// resuming inside an existing `@@` command (after Backspace, a click, or
    /// arrow keys) stays held without per-keystroke context reads.
    private var historySegmentLinePrefix = ""
    /// Current-line characters typed in the active history segment (bounded to
    /// `contextLimit`).
    private var historySegmentTyped = ""
    /// True once the active `historySegmentIdentifier` has performed its
    /// one-time live-context check for an in-progress `@@` command.
    private var historySegmentCheckedLiveContext = false
    private var state = InlineSuggestionState()
    private var typedFallback = ""
    private var fallbackOwner: FallbackOwner?
    private var historyOwner: FallbackOwner?
    private var scheduleRevision = 0
    private var lastScheduledContextTail = ""
    /// Main-thread-owned box for an in-flight or completed speculative chained
    /// continuation. Holds streaming partials so a fast Tab-chain that settles
    /// before final completion can display word 1 immediately instead of
    /// waiting for the full multi-word response.
    private final class SpeculativeChainState: @unchecked Sendable {
        let key: SpeculativeChainKey
        var task: Task<GhostBrainResponse, Never>?
        var completedResponse: GhostBrainResponse?
        var latestPartial: GhostBrainResponse?
        var onPartial: (@MainActor (GhostBrainResponse) -> Void)?
        var onComplete: (@MainActor (GhostBrainResponse) -> Void)?

        var isInFlight: Bool {
            task != nil && completedResponse == nil
        }

        init(key: SpeculativeChainKey) {
            self.key = key
        }
    }

    private var scheduleTask: Task<Void, Never>?
    private var pendingScheduleRevision: Int?
    private var revealTask: Task<Void, Never>?
    private var modelTask: Task<Void, Never>?
    private var speculativeChain: SpeculativeChainState?
    /// Pending delay timer before launching a Tier-2 Cloud Pause request
    /// (120 ms empty-cursor focus debounce or 500 ms silent-pause escalation
    /// timer). Cancelled immediately on any keystroke.
    private var cloudPauseTimerTask: Task<Void, Never>?
    /// In-flight Tier-2 Cloud Pause socket request (`emptyCursor` or
    /// `pauseEscalation`). Survives printable typing for speculative prefix
    /// slicing once any pause reveal floor has elapsed; cancelled immediately
    /// on Escape, Backspace, navigation, accept, blur, Secure Event Input,
    /// when Tier-1 shows a ghost, or if the writer resumes typing before a
    /// `.pauseEscalation` completes the 500 ms pause floor.
    private var inFlightCloudPauseTask: Task<Void, Never>?
    private var activeCloudPauseKind: GhostBrainRequestKind?
    private var activePauseRevealNotBefore: ContinuousClock.Instant?
    private var cloudPauseRevision = 0
    /// Focus timestamp preserved while the newly focused field remains empty
    /// and untouched so a `cloudPauseEnabled: false -> true` update from the
    /// initial `.textFieldFocused` handshake can still schedule the first
    /// focus prefetch right after IME launch.
    private var emptyCursorFocusUntouchedSince: Date?
    private var bufferedReveal: (text: String, ticket: InlineSuggestionTicket, provenance: GhostProvenance, isChainedFinal: Bool)?
    /// The app's receipt for the ghost most recently handed to the reducer,
    /// read back by `recordOutcomeShown` when the `.shown` effect fires.
    private var presentedProvenance: (ticket: InlineSuggestionTicket, provenance: GhostProvenance)?
    private struct ActiveCloudReply: Equatable {
        let replyID: String
        let bundleIdentifier: String
        let fieldGeneration: Int
        let shownAt: Date
    }

    private struct PendingReplyLabSend {
        let generation: Int
        /// The cloud reply this send answers, when one was shown in this
        /// field within the outcome window; `nil` for any other message.
        var replyID: String?
        let bundleIdentifier: String
        let snapshot: String
        var linkedReplyIDs: [String]
        let messageStartedAt: Date?
    }

    /// The Tier-1 local suggestion currently on screen (or last shown), for
    /// Reply Lab v2. `replyID` is the opportunity UUID the request carried.
    private struct ActiveLocalReply: Equatable {
        let replyID: String
        let shownAt: Date
    }

    private var activeLocalReply: ActiveLocalReply?
    /// Replies (cloud or local) accepted while writing the current message,
    /// linked to its `.message` event; reset on every field boundary.
    private var messageAcceptedReplyIDs: [String] = []
    private var messageStartedAt: Date?

    /// The cloud reply currently on screen (or last shown in this field), for
    /// the owner-approved Reply Lab answer key. `replyID` is the random
    /// `opportunityID` minted for that Tier-2 request; the app joins every
    /// outcome to its served record by it and drops all of them unless Reply
    /// Lab capture is on.
    private var activeCloudReply: ActiveCloudReply?
    /// Pre-Return snapshot waiting for a post-Return field clear before
    /// reporting `.sent` to Reply Lab, so newlines in Notes/Mail never record
    /// unsent drafts.
    private var pendingReplyLabSend: PendingReplyLabSend?
    private var replyLabSendGeneration = 0
    /// Monotonic field-boundary counter for Reply Lab attribution. Advances
    /// only on real field boundaries (`activateServer`, `deactivateServer`,
    /// `commitComposition`, real same-app field switches, content-reset
    /// detection, Secure Input stop, and any observed bundle change) — never
    /// on local Backspace, navigation, or shortcut edits within the same field.
    private var replyLabFieldGeneration = 0
    private var lastObservedBundleIdentifier: String?
    /// Test seam: when non-nil, captures Reply Lab outcome events synchronously
    /// instead of sending them over the Unix socket.
    var onReplyLabOutcomeForTesting: ((ReplyOutcomeEvent) -> Void)?
    /// The eligible opportunity the keyboard has asked the app about and
    /// not yet shown or closed. Every path that ends it says why, once.
    private var openOpportunity: (ticket: InlineSuggestionTicket, id: UUID)?
    private var screenMemoryTypingTask: Task<Void, Never>?
    private var calmRevealByBundle = [String: Bool]()

    /// Ghost lifecycle outcomes: fixed reason tokens, durations, and counts
    /// only, never typed or suggested text.
    private static let lifecycleLogger = Logger(
        subsystem: TildeProductProfile.current.inputMethodBundleIdentifier,
        category: "ghost-lifecycle"
    )
    /// The field states the visible ghost's type-through chain expects, so a
    /// host that is still applying the previous `insertText` is not mistaken
    /// for a mismatch.
    private var typeThroughChain = TypeThroughFieldChain()
    /// The request the visible ghost came from and what the writer has typed
    /// through since, so later frames of that same stream can still grow it.
    private var visibleOrigin: (ticket: InlineSuggestionTicket, consumed: String)?
    /// The schedule revision of the model request still streaming, if any.
    private var inFlightModelRevision: Int?
    /// The presentation now on screen, for the text-free `ghost-closed` line.
    private var openGhostLog: (shownAtUptime: TimeInterval, typedThroughCharacters: Int, source: String)?
    /// Why the next `apply` that removes the ghost removes it.
    private var pendingCloseReason: GhostCloseReason?
    /// Scoped global mouse-down monitor for Chromium/Electron hosts, which
    /// may not route clicks through the input context. Installed only while
    /// a ghost is visible.
    private var clickMonitor: Any?
    var onGhostClosedForTesting: ((GhostCloseReason) -> Void)?
    /// Test seam: overrides `client()` (including returning `nil`) when the
    /// controller is instantiated without an IMKit server in unit tests.
    /// Always `nil` in production.
    enum TestClientOverride {
        case client(IMKTextInput?)
    }
    var clientOverrideForTesting: TestClientOverride?
    /// Test seam: intercepts local `GhostBrainClient.complete` calls in unit
    /// tests. Always `nil` in production.
    typealias LocalCompletionHandler = @Sendable (
        _ context: String,
        _ app: String?,
        _ fieldSessionIdentifier: String?,
        _ experimentArm: String?,
        _ opportunityID: String?,
        _ onPartial: (@Sendable (GhostBrainResponse) -> Void)?
    ) async -> GhostBrainResponse
    var localCompletionForTesting: LocalCompletionHandler?
    /// What one `@@` request asked the app for, as the test seam sees it.
    struct InstructedReplyTestRequest: Sendable {
        let draft: String
        let instruction: String
        let refineText: String?
        let app: String
        let replyID: String
        let streamResponses: Bool
        var instructionIsSpoken = false
    }
    /// Test seam: answers the `@@` voice option's listen request instead of
    /// the socket. `onPartial` takes the app's live listening lines.
    typealias VoiceListenHandler = @Sendable (
        _ sessionID: String,
        _ app: String,
        _ onPartial: @escaping @Sendable (GhostBrainResponse) -> Void
    ) async -> GhostBrainResponse
    var voiceListenForTesting: VoiceListenHandler?
    /// Test seam: the screens the drawn voice meter may appear on.
    var voiceMeterScreensForTesting: [NSRect]?
    /// Test seam: observes the voice option's finish request.
    var onVoiceFinishForTesting: ((String) -> Void)?
    /// Test seam: whether Space is physically down, instead of asking the
    /// window server.
    var spaceKeyIsDownForTesting: (() -> Bool)?
    /// Test seam: waits out the tap-or-hold delay after Space.
    var voiceHoldSleepForTesting: (@Sendable (UInt64) async -> Void)?
    /// Test seam: the clock that times the held Space's repeats.
    var voiceUptimeForTesting: (() -> TimeInterval)?
    /// Whether a landed reply is followed by the fading check. Always on in
    /// production; tests about other behavior turn it off so the field
    /// holds only the reply.
    var showsInstructedReplyLandedCheck = true
    /// Test seam: answers a late take-2 fetch instead of the socket.
    var instructedReplyAlternateForTesting: (@Sendable (String) async -> String?)?
    /// Test seam: observes speculative `@@` requests instead of the socket.
    var onInstructedReplySpeculationForTesting: ((InstructedReplyTestRequest) -> Void)?
    /// Test seam: waits out the typing pause before a typed speculation.
    var speculationSleepForTesting: (@Sendable (UInt64) async -> Void)?
    /// Tests: the release timer's wait. Without it the timer runs only
    /// on the real clock (never alongside `voiceUptimeForTesting`).
    var voiceReleaseSleepForTesting: (@Sendable (UInt64) async -> Void)?
    /// The draft and field the last listen asked the app to write ahead.
    var voiceListenRequestForTesting: (replyDraft: String?, fieldSessionIdentifier: String?)?
    /// Test seam: answers `@@` instructed-reply requests instead of the
    /// socket. `onPartial` takes the app's non-final lines (progress tokens)
    /// exactly as the socket client forwards them. Always `nil` in production.
    typealias InstructedReplyCompletionHandler = @Sendable (
        _ request: InstructedReplyTestRequest,
        _ onPartial: @escaping @Sendable (GhostBrainResponse) -> Void
    ) async -> GhostBrainResponse
    var instructedReplyCompletionForTesting: InstructedReplyCompletionHandler?
    /// Test seam: replaces the frame-to-frame delays inside one `@@`
    /// animation (armed brackets, runway pulse, typewriter arrival, flip
    /// label dim, and the calm-host hint delay). Loom ticks, timeouts, and
    /// settle checks keep using `sleepNanosecondsForTesting`. Always `nil`
    /// in production.
    var feelSleepNanosecondsForTesting: (@Sendable (UInt64) async throws -> Void)?
    /// Test seam: records each `@@` sound cue that passed every gate instead
    /// of playing it. Always `nil` in production.
    var onFeelCueForTesting: ((FeelSoundCue) -> Void)?
    /// Test seam: records each `@@` haptic instead of performing it. Always
    /// `nil` in production.
    var onFeelHapticForTesting: (() -> Void)?
    /// Test seam: captures text-free `@@` menu bar events instead of sending
    /// them over the socket. Always `nil` in production.
    var onInstructedReplyEventForTesting: ((InstructedReplyEvent) -> Void)?
    /// Test seam: observes each writing phase the loom adopts from a real
    /// progress line. Always `nil` in production.
    var onInstructedReplyPhaseForTesting: ((WritingPhase) -> Void)?
    /// Test seam: overrides `IsSecureEventInputEnabled()` in unit tests.
    /// Always `nil` in production.
    var secureEventInputOverrideForTesting: (() -> Bool)?
    /// Test seam: observes text-free instructed-reply stage tokens (such as
    /// `"writing"`, `"inserted"`, `"restored"`, `"declined-note"`,
    /// `"unreachable-note"`, `"lost"`, `"discarded"`, `"replacement-ignored"`,
    /// `"offset-mismatch"`). Always `nil` in production.
    var onInstructedReplyStageForTesting: ((String) -> Void)?
    /// Test seam: invoked after each instructed-reply spinner tick settles.
    /// Always `nil` in production.
    var onInstructedReplySpinnerTickForTesting: (() -> Void)?
    /// Test seam: invoked on the main actor after a speculative chain
    /// completion callback has finished running. Always `nil` in production.
    var onSpeculativeChainCompletedForTesting: (() -> Void)?
    /// Test seam: invoked on the main actor when a buffered reveal timer
    /// finishes presenting. Always `nil` in production.
    var onRevealTaskCompletedForTesting: (() -> Void)?
    /// Test seam: replaces `Task.sleep(nanoseconds:)` in reveal, spinner,
    /// timeout, and async post-insert verification timers so tests can drive
    /// time deterministically. Always `nil` in production.
    var sleepNanosecondsForTesting: (@Sendable (UInt64) async throws -> Void)?
    /// Test seam: overrides `Date()` for deterministic latch expiry tests.
    /// Always `nil` in production.
    var nowForTesting: (() -> Date)?
    /// Test seam: personal history capture instance used by this controller.
    /// Defaults to `.shared`.
    var personalHistoryCapture: PersonalHistoryCapture = .shared
    /// Test seam: invoked after an instructed-reply declined ghost note is
    /// cleared (by timeout, key, click, or blur). Always `nil` in production.
    var onInstructedReplyDeclinedNoteClearedForTesting: (() -> Void)?
    /// Test seam: invoked after a deferred calm-host spinner/note cleanup
    /// settles. Always `nil` in production.
    var onInstructedReplyCalmCleanupCompletedForTesting: (() -> Void)?
    /// How long an `@@` request may run before the spinner is removed.
    var instructedReplyTimeoutSeconds: TimeInterval = GhostInputController.defaultInstructedReplyTimeoutSeconds
    /// Overrides every waiting-animation step (warp launch and loom ticks)
    /// with one interval; `nil` (production) uses each frame's own delay.
    var instructedReplySpinnerIntervalNanoseconds: UInt64?
    /// How long the A/B flip label stays after a reply with two takes.
    var instructedReplyFlipLabelNanoseconds: UInt64 = GhostInputController.defaultInstructedReplyFlipLabelNanoseconds
    /// How long the brief ghost note stays visible when an `@@` request
    /// returns empty or declined.
    var instructedReplyDeclinedNoteNanoseconds: UInt64 = GhostInputController.defaultInstructedReplyDeclinedNoteNanoseconds
    /// The one `@@` instructed reply this controller is writing, if any.
    private var instructedReplyJob: InstructedReplyJob?
    /// The `@@` voice option listening after a bare `@@`, if any.
    private var voiceListening: VoiceListening? {
        didSet {
            // The drawn meter never outlives the listening it belongs to.
            if voiceListening == nil, let ended = oldValue {
                voiceMeterPresenter?.hide(owner: ended.id)
                reportVoiceMeter(ended)
            }
        }
    }
    /// Test seam: stands in for the drawn voice meter's window.
    var voiceMeterPresenterForTesting: VoiceMeterPresenting?
    /// The drawn voice meter. Unit tests (which always override the client)
    /// get none unless they supply one, so they keep the text meter.
    private var voiceMeterPresenter: VoiceMeterPresenting? {
        voiceMeterPresenterForTesting ?? (clientOverrideForTesting == nil ? VoiceMeterOverlay.shared : nil)
    }
    /// A Space pressed after a bare `@@` with Talk to `@@` on, waiting to
    /// learn whether it is a tap (a space) or a hold (listen).
    private var voiceHoldPending: VoiceHoldPending?
    /// Speculative `@@`: the pending typing-pause timer, the last
    /// instruction sent ahead, and how many were sent for the current
    /// command (at most `maximumSpeculationsPerCommand`).
    /// Set when Space in an empty box typed the `@@` for the writer: one
    /// Backspace on the still-empty command takes all of it back.
    private var summonedCommand: (bundle: String, fieldGeneration: Int)?
    private var speculationTimer: Task<Void, Never>?
    private var lastSpeculationKey: String?
    private var speculationCount: (command: String, count: Int)?
    /// Deferred post-insert verification state for async (`usesCalmReveal`)
    /// hosts, probed synchronously at the top of `handle()` if a key arrives
    /// inside the 100 ms window so Reply Lab attribution never lags Return.
    private struct PendingInstructedReplyVerification {
        let job: InstructedReplyJob
        let text: String
        let bundle: String
        let alternate: String?
        let showsFlipLabel: Bool
        var expectedFieldGeneration: Int
        let task: Task<Void, Never>
        var provisionallyAttributed: Bool = false
    }
    private var pendingInstructedReplyVerification: PendingInstructedReplyVerification?
    /// Deferred post-clear cleanup for async (`usesCalmReveal`) hosts when
    /// `markedRange()` reported `NSNotFound` (either because the host honestly
    /// committed the spinner/note into real text, or because it misreported
    /// `markedRange()` while the text was still marked). Waits the same ~100 ms
    /// settle delay as post-insert verification so `setMarkedText("")` has
    /// settled before inspecting `attributedSubstring`.
    private final class PendingInstructedReplyCalmCleanup {
        enum Kind {
            case spinner(
                bundle: String,
                commandRange: NSRange,
                commandText: String,
                startLocation: Int,
                frame: String,
                restoreReason: InstructedReplyRestoreReason?
            )
            case failureNote(
                job: InstructedReplyJob,
                noteKind: InstructedReplyFailureNoteKind,
                suppressed: Bool
            )
            /// A brief note, armed hint, or flip label marked after
            /// `commandText`; only a brief note reports its clear to tests.
            case note(
                bundle: String,
                commandRange: NSRange,
                commandText: String,
                startLocation: Int,
                text: String,
                signalsNoteCleared: Bool
            )
        }

        let id: UUID
        var kind: Kind
        var task: Task<Void, Never>?

        init(id: UUID = UUID(), kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }
    private var pendingCalmArtifactCleanup: PendingInstructedReplyCalmCleanup?
    /// Brief ghost note shown after the command when an `@@` request returns
    /// empty/declined; never inserted as real text and cleared on any key,
    /// click, blur, or timeout.
    private struct InstructedReplyDeclinedNote {
        let id: UUID
        let bundleIdentifier: String
        let commandRange: NSRange
        let commandText: String
        let startLocation: Int
        let text: String
        var dismissTask: Task<Void, Never>?
    }
    private var instructedReplyDeclinedNote: InstructedReplyDeclinedNote?
    /// The armed hint or live runway marked after the caret while the writer
    /// types an `@@` command. Never part of the document: every key takes it
    /// down first, and no accept path can commit it.
    private var instructedReplyHint: InstructedReplyHint?
    /// The last verified `@@` reply in this field, for the A/B flip, a
    /// steering follow-up, and the menu bar's sent check. Memory-only.
    private var freshInstructedReply: FreshInstructedReply?
    /// The `1/2 ⇅` label marked right after a fresh reply with two takes.
    private var instructedReplyFlipLabel: InstructedReplyFlipLabel?
    /// A calm-host flip waiting for the host to apply `insertText`.
    private var pendingInstructedReplyFlip: PendingInstructedReplyFlip?
    /// A plain Return over a field holding a fresh `@@` reply, waiting to see
    /// the field clear before the menu bar shows its sent check.
    private var pendingInstructedReplySend: PendingInstructedReplySend?
    private var instructedReplySendGeneration = 0
    /// One-shot signature so an `offset-mismatch` swallows only the first
    /// Return for that unchanged field state rather than every Return forever.
    /// Note: on hosts with mismatched document coordinates, an immediate second
    /// Return on the same unchanged state passes through to the host (sending
    /// the literal `@@` command) rather than locking out Return indefinitely.
    private struct OffsetMismatchSignature: Equatable {
        let bundleIdentifier: String
        let caretLocation: Int
        let commandText: String
    }
    private var lastSwallowedOffsetMismatch: OffsetMismatchSignature?
    /// Short latch armed when an instructed reply aborts under Secure Input:
    /// swallows the next plain Return/keypad Enter while Secure Input stays on,
    /// cleared by any other key or after `secureInputReturnLatchSeconds`.
    private var secureInputReturnLatchUntil: Date?

    private func currentTime() -> Date {
        nowForTesting?() ?? Date()
    }

    private func isSecureEventInputEnabled() -> Bool {
        secureEventInputOverrideForTesting?() ?? IsSecureEventInputEnabled()
    }

    /// AppKit `NSTextView` hosts where `insertText` replaces the marked range,
    /// so type-through can re-mark the remainder without a blank frame
    /// between. Not yet confirmed by a live IMKit check; Messages (Catalyst)
    /// and Mail compose (WebKit) are deliberately excluded until they are.
    /// Every other host keeps the hide-first sequence while still reusing
    /// `cachedGhostStyle`.
    static let inlineTypeThroughBundleIdentifiers: Set<String> = [
        "com.apple.Notes",
        "com.apple.TextEdit",
    ]

    private func activeClient() -> IMKTextInput? {
        if case let .client(overrideClient) = clientOverrideForTesting {
            return overrideClient
        }
        return client()
    }

    /// Resolves the active host bundle identifier, preferring cached owner
    /// state over a cross-process `client.bundleIdentifier()` call.
    private func activeBundleIdentifier(for client: IMKTextInput) -> String {
        if let bundle = fallbackOwner?.bundle, !bundle.isEmpty { return bundle }
        if let bundle = lastObservedBundleIdentifier, !bundle.isEmpty { return bundle }
        return client.bundleIdentifier() ?? ""
    }

    deinit {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        scheduleTask?.cancel()
        revealTask?.cancel()
        modelTask?.cancel()
        speculativeChain?.task?.cancel()
        instructedReplyJob?.cancelTasks()
        voiceListening?.task?.cancel()
        voiceHoldPending?.task?.cancel()
        speculationTimer?.cancel()
        pendingInstructedReplyVerification?.task.cancel()
        pendingCalmArtifactCleanup?.task?.cancel()
        instructedReplyDeclinedNote?.dismissTask?.cancel()
        instructedReplyHint?.task?.cancel()
        instructedReplyFlipLabel?.cancelTasks()
        pendingInstructedReplyFlip?.task.cancel()
        if let held = heldHistorySegment {
            personalHistoryCapture.discardCommandSuffix(held.commandSuffix, sessionIdentifier: held.id)
        }
    }

    private static let mouseDownTypes: Set<NSEvent.EventType> = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    /// Mouse downs reach the input method before the host acts on them, so
    /// an unaccepted ghost can be cleared before the host finalizes marked
    /// text into real text.
    override func recognizedEvents(_ sender: Any!) -> Int {
        Self.recognizedEventMask
    }

    static var recognizedEventMask: Int {
        // Key ups only matter for Talk to `@@`: letting go of a held Space
        // sends what was said. Every other key up goes to the host untouched.
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        return Int(truncatingIfNeeded: mask.rawValue)
    }

    override func mouseDown(
        onCharacterIndex index: Int,
        coordinate point: NSPoint,
        withModifier flags: Int,
        continueTracking keepTracking: UnsafeMutablePointer<ObjCBool>!,
        client sender: Any!
    ) -> Bool {
        keepTracking?.pointee = false
        handleMouseDown(client: (sender as? IMKTextInput) ?? activeClient())
        return false
    }

    /// True when clearing marked text could delete an active selection: the
    /// host reports no marked range AND has a non-empty selection.
    private func shouldSkipHostMarkedClear(_ client: IMKTextInput, markedRange: NSRange) -> Bool {
        guard markedRange.location == NSNotFound else { return false }
        let selection = client.selectedRange()
        return selection.location != NSNotFound && selection.length > 0
    }

    /// A click moves the caret, so the ghost (and any reply about to appear)
    /// no longer belongs where it was. Clearing is not a rejection: no
    /// refractory, no Reply Lab `.dismissed`, and a pending Reply Lab send is
    /// left alone. With nothing visible or buffered this does nothing (aside
    /// from resetting the type-through chain), so a focus click never cancels
    /// an empty-cursor prefetch. Idempotent.
    func handleMouseDown(client: IMKTextInput?) {
        // The host is about to place the caret and may finalize marked text:
        // the writer's command goes back first, never the spinner or note.
        cancelVoiceListening(client, reason: .click)
        restoreInstructedReply(client, reason: .click)
        suppressPendingCalmFailureNote()
        clearInstructedReplyDeclinedNote(client)
        suspendInstructedReplyHint(client)
        clearInstructedReplyFlipLabel(client)
        // A click can land in another field; a later key there must never
        // confirm an `@@` send from this one.
        cancelPendingInstructedReplySend()
        lastSwallowedOffsetMismatch = nil
        if heldHistorySegment != nil || historyOwner != nil {
            breakHistorySegment()
        }
        typeThroughChain.reset()
        speculativeChain?.onComplete = nil
        guard state.isVisible || bufferedReveal != nil else {
            removeClickMonitor()
            return
        }
        if let client {
            let marked = client.markedRange()
            if state.isVisible, marked.location == NSNotFound {
                Self.lifecycleLogger.notice("ghost-host-committed trigger=click")
            }
            if state.isVisible, shouldSkipHostMarkedClear(client, markedRange: marked) {
                clearGhostWithoutHost(reason: .click)
            } else {
                dismiss(client, reason: .click)
            }
        } else {
            clearGhostWithoutHost(reason: .click)
        }
        bufferedReveal = nil
        cancelCloudPauseWork(cancelInFlight: true)
        GhostOutcomeLedger.closeOpenGhost()
        breakHistorySegment()
        resetFallback()
        removeClickMonitor()
    }

    func handleMonitoredMouseDown() {
        handleMouseDown(client: activeClient())
    }

    /// Drops ghost state without touching the host: used when there is no
    /// client to talk to, or when clearing marked text could delete an active
    /// host selection.
    private func clearGhostWithoutHost(reason: GhostCloseReason) {
        emptyCursorFocusUntouchedSince = nil
        cancelPendingWork()
        _ = state.reduce(.dismiss)
        cachedGhostStyle = nil
        typeThroughChain.reset()
        visibleOrigin = nil
        logGhostClosed(reason)
        pendingCloseReason = nil
        removeClickMonitor()
    }

    /// Composition ended by the host. Always clears marked text (even if the
    /// host misreports `markedRange() == NSNotFound`), except when there is
    /// both no marked range and a non-empty selection that clearing could
    /// delete.
    private func endComposition(_ client: IMKTextInput?, reason: GhostCloseReason) {
        guard let client else {
            clearGhostWithoutHost(reason: reason)
            return
        }
        if state.isVisible {
            let marked = client.markedRange()
            if marked.location == NSNotFound {
                Self.lifecycleLogger.notice("ghost-host-committed trigger=\(reason.rawValue, privacy: .public)")
                if shouldSkipHostMarkedClear(client, markedRange: marked) {
                    clearGhostWithoutHost(reason: reason)
                    return
                }
            }
        }
        dismiss(client, reason: reason)
    }

    private func syncClickMonitor(_ client: IMKTextInput) {
        guard hasMarkedTextOwner else {
            removeClickMonitor()
            return
        }
        installClickMonitorIfNeeded(bundle: activeBundleIdentifier(for: client))
    }

    /// Whether any marked text this keyboard owns may be on screen: a ghost,
    /// an `@@` spinner or reveal, a brief note, the armed hint, or the flip
    /// label.
    private var hasMarkedTextOwner: Bool {
        state.isVisible
            || instructedReplyJob != nil
            || voiceListening != nil
            || instructedReplyDeclinedNote != nil
            || instructedReplyHint != nil
            || instructedReplyFlipLabel != nil
    }

    private func removeClickMonitorIfIdle() {
        if !hasMarkedTextOwner { removeClickMonitor() }
    }

    /// Also used while an `@@` spinner is marked, so a click in a host that
    /// does not route clicks through the input context still restores the
    /// writer's command before the host can finalize the spinner.
    private func installClickMonitorIfNeeded(bundle: String) {
        guard clickMonitor == nil else { return }
        guard usesCalmReveal(for: bundle) else { return }
        // Mouse global monitors need no Accessibility permission.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMonitoredMouseDown()
            }
        }
    }

    private func removeClickMonitor() {
        guard let clickMonitor else { return }
        NSEvent.removeMonitor(clickMonitor)
        self.clickMonitor = nil
    }

    private func logGhostClosed(_ reason: GhostCloseReason) {
        guard let open = openGhostLog else { return }
        openGhostLog = nil
        let visibleMilliseconds = max(
            0,
            Int(((ProcessInfo.processInfo.systemUptime - open.shownAtUptime) * 1_000).rounded())
        )
        Self.lifecycleLogger.notice(
            "ghost-closed reason=\(reason.rawValue, privacy: .public) visibleMilliseconds=\(visibleMilliseconds, privacy: .public) typedThroughCharacters=\(open.typedThroughCharacters, privacy: .public) source=\(open.source, privacy: .public)"
        )
        onGhostClosedForTesting?(reason)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        if let event, Self.mouseDownTypes.contains(event.type) {
            // The host still places the caret.
            handleMouseDown(client: (sender as? IMKTextInput) ?? activeClient())
            return false
        }
        if let event, event.type == .keyUp {
            return handleKeyUp(event, client: sender as? IMKTextInput)
        }
        guard let event, event.type == .keyDown, let client = sender as? IMKTextInput else {
            return false
        }
        // A key pressed while a Space after `@@` is still deciding between
        // tap and hold settles it as a tap (fast typists roll into the
        // next key before letting go); the held Space's own repeats are
        // swallowed.
        if voiceHoldPending != nil {
            if event.keyCode == 49 {
                // macOS repeats a held key: the first repeat means "hold".
                if event.isARepeat {
                    confirmVoiceHold(client: client, byRepeat: true)
                }
                return true
            }
            resolveVoiceHoldAsSpace(client)
        }
        let isCommitKey = event.keyCode == 36 || event.keyCode == 76 // Return, keypad Enter
        let commitModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isPlainReturn = isCommitKey && commitModifiers
            .intersection([.shift, .option, .command, .control, .function])
            .isEmpty
        if !isPlainReturn {
            lastSwallowedOffsetMismatch = nil
        }

        // The `@@` armed hint / runway is never part of the document: it comes
        // down before this keyboard or the host acts on any key, and a typed
        // key that keeps a valid command puts it back after the key lands.
        let suspendedHint = suspendInstructedReplyHint(client)

        // Any key clears a brief `@@` declined ghost note before the host acts
        // on the key (never inserted as real text). Escape swallows the key.
        suppressPendingCalmFailureNote()
        if instructedReplyDeclinedNote != nil {
            clearInstructedReplyDeclinedNote(client)
            if event.keyCode == 53, !isSecureEventInputEnabled() {
                return true
            }
        }

        // While an `@@` reply is being written: under Secure Input remove the
        // spinner and swallow a plain Return/keypad Enter (so the host never
        // sends the literal `@@` command); otherwise Escape removes the
        // spinner, Return keeps writing, and any other key removes the spinner
        // first, then runs normally. After a Secure Input abort, a short latch
        // also swallows the next plain Return/keypad Enter under Secure Input
        // until any other key or 10 s.
        var swallowSecureInputReturn = false
        // While the voice option listens after a bare `@@`: Return sends what
        // was heard, Escape cancels (the `@@` stays), and any other key
        // cancels first, then runs normally. Under Secure Input listening
        // stops at once and a plain Return is swallowed.
        if voiceListening != nil {
            if isSecureEventInputEnabled() {
                cancelVoiceListening(client, reason: .secureInput)
                if isPlainReturn {
                    swallowSecureInputReturn = true
                }
            } else {
                switch event.keyCode {
                case 53:
                    cancelVoiceListening(client, reason: .escape)
                    playFeelCue(.cancel)
                    return true
                case 36, 76:
                    finishVoiceListening(client)
                    return true
                case 49 where voiceListening?.mode == .hold:
                    // The held Space repeating: still held.
                    if event.isARepeat {
                        voiceListening?.lastSpaceRepeatUptime = voiceUptime()
                        scheduleVoiceReleaseCheck()
                    }
                    return true
                default:
                    cancelVoiceListening(client, reason: .typed)
                }
            }
        }
        if let job = instructedReplyJob {
            if isSecureEventInputEnabled() {
                restoreInstructedReply(client, reason: .secureInput)
                secureInputReturnLatchUntil = nil
                if isPlainReturn {
                    swallowSecureInputReturn = true
                }
            } else if job.reveal != nil {
                // The reply is typing itself out after the untouched command.
                // Return lands the reply now and is never sent. Every other
                // key behaves exactly as it does during the spinner: Escape
                // keeps the command and drops the reply, and any other key
                // removes only the marked reveal, then runs normally — so a
                // Backspace or a typed letter can never edit a reply the
                // writer did not let land.
                switch event.keyCode {
                case 53:
                    restoreInstructedReply(client, reason: .escape)
                    playFeelCue(.cancel)
                    return true
                case 36, 76:
                    if usesCalmReveal(for: job.bundleIdentifier) {
                        // Chromium/Electron ignore `replacementRange` on an
                        // insert made while they are still handling the key
                        // down, so land the reply just after it returns.
                        job.revealTask?.cancel()
                        let jobID = job.id
                        Task { @MainActor [weak self] in
                            self?.finishInstructedReplyRevealNow(jobID: jobID, showsFlipLabel: true)
                        }
                    } else {
                        finishInstructedReplyRevealNow(jobID: job.id, showsFlipLabel: true, client: client)
                    }
                    return true
                default:
                    restoreInstructedReply(client, reason: .typed)
                }
            } else {
                switch event.keyCode {
                case 53:
                    restoreInstructedReply(client, reason: .escape)
                    playFeelCue(.cancel)
                    return true
                case 36, 76:
                    return true
                default:
                    restoreInstructedReply(client, reason: .typed)
                }
            }
        } else if let latchUntil = secureInputReturnLatchUntil {
            secureInputReturnLatchUntil = nil
            if isSecureEventInputEnabled(), isPlainReturn, currentTime() < latchUntil {
                swallowSecureInputReturn = true
            }
        }
        let handlerStartedAt = ProcessInfo.processInfo.systemUptime
        defer {
            if let timing = Self.slowKeyTiming(
                eventTimestamp: event.timestamp,
                handlerStartedAt: handlerStartedAt,
                handlerFinishedAt: ProcessInfo.processInfo.systemUptime
            ) {
                Self.slowKeyLogger.notice(
                    "slow-key totalMilliseconds=\(timing.totalMilliseconds, privacy: .public) queuedMilliseconds=\(timing.queuedMilliseconds, privacy: .public) handlerMilliseconds=\(timing.handlerMilliseconds, privacy: .public)"
                )
            }
        }
        let secureInput = isSecureEventInputEnabled()
        if secureInput {
            lastSwallowedOffsetMismatch = nil
            cancelPendingInstructedReplyVerification()
            handleReplyLabSecureInputStop()
            screenMemoryTypingTask?.cancel()
            screenMemoryTypingTask = nil
            notifyScreenMemory(.textFieldBlurred)
            personalHistoryCapture.sensitiveInputBegan()
            GhostOutcomeLedger.markPrivacyExcluded()
            Self.cadence.breakRun()
            breakHistorySegment()
            clearInstructedReplyFlipLabel(client)
            forgetFreshInstructedReply()
            cancelPendingInstructedReplySend()
            dismiss(client, reason: .focusLost)
            resetFallback()
            return swallowSecureInputReturn
        }

        // Probe any pending async (`usesCalmReveal`) post-insert verification
        // before handling this key so an immediate Return after the host
        // settles attributes Reply Lab outcomes to the inserted reply, while an
        // unsettled read stays inconclusive and attributes provisionally.
        flushPendingInstructedReplyVerificationIfNeeded(client: client)

        // ⌥Tab flips a fresh two-take `@@` reply to its other take. Checked
        // before the flip label comes down and before the generic modifier
        // branch below, which would otherwise hand the chord to the host.
        let chordModifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.shift, .option, .command, .control, .function])
        // Talk to `@@`: Space right after a bare `@@` waits a moment. Let go
        // quickly and it is a space; keep holding and Tilde listens until
        // it is let go.
        if event.keyCode == 49, chordModifiers.isEmpty, let hint = suspendedHint {
            if event.isARepeat {
                // Space repeating over an empty command is a held Space,
                // even when a slow host delivered the repeat after the
                // tap wait had already typed the space.
                if beginVoiceHoldFromRepeat(hint, client: client) {
                    return true
                }
            } else if beginVoiceHoldIfArmed(hint, client: client) {
                return true
            }
        }
        // Space in an empty box summons `@@`: Tilde types the `@@` itself;
        // a tap arms the command, a hold talks.
        if event.keyCode == 49, chordModifiers.isEmpty, !event.isARepeat, suspendedHint == nil,
           summonInstructedReplyInEmptyField(client) {
            return true
        }
        // ⌥Tab flips a fresh reply's takes; while the `1/2 ⇅` label is up,
        // plain ↑/↓ flip too (arrow keys always carry `.function`). Without
        // the label, arrows stay the host's caret keys.
        let isArrowFlip = (event.keyCode == 126 || event.keyCode == 125)
            && chordModifiers.subtracting(.function).isEmpty
            && (instructedReplyFlipLabel != nil || pendingInstructedReplyFlip != nil)
        let isFlipChord = (event.keyCode == 48 && chordModifiers == [.option]) || isArrowFlip
        if isFlipChord, pendingInstructedReplyFlip != nil {
            // The last flip is still settling on a calm host.
            return true
        }
        flushPendingInstructedReplyFlipIfNeeded(client: client)
        if isFlipChord, handleInstructedReplyFlip(client) {
            return true
        }
        // Any other key takes the flip label down first; it is never part
        // of the document.
        let hadFlipLabel = instructedReplyFlipLabel != nil
        clearInstructedReplyFlipLabel(client)
        // Escape that only took down the armed hint or flip label is spent,
        // exactly like Escape over a ghost.
        let dismissedInstructedReplyOverlay = hadFlipLabel || suspendedHint?.frameText.isEmpty == false

        // Any key reads the field before the host applies it: exactly the
        // post-commit state a pending Return is waiting to see.
        if GhostOutcomeLedger.hasPendingCommit || pendingReplyLabSend != nil {
            if GhostOutcomeLedger.hasPendingCommit {
                let postCommitContext = contextBeforeCaret(client)
                GhostOutcomeLedger.resolvePendingCommit(
                    postCommitWindow: postCommitContext,
                    final: true
                )
            }
            if pendingReplyLabSend != nil {
                if ServedConfiguration.replyLabEnabled {
                    resolvePendingReplyLabSend(
                        client: client,
                        postCommitContext: readableReplyLabContextBeforeCaret(client),
                        final: true
                    )
                } else {
                    cancelPendingReplyLabSend()
                }
            }
        }
        if pendingInstructedReplySend != nil {
            resolvePendingInstructedReplySend(client: client, final: true, generation: nil)
        }
        if isCommitKey {
            // Only a plain Return sends in chat composers; modified Returns
            // insert a newline or run a host shortcut.
            // `@@ <instruction>` + plain Return asks Cloud Pause to write the
            // message instead of sending; anything else is today's Return.
            // Reuse any 3,000-char read done for `@@` detection so an ordinary
            // Return never pays for the same IPC read twice.
            var prefetchedCommitSnapshot: (bundle: String, text: String?)?
            if isPlainReturn {
                switch beginInstructedReplyIfRequested(client) {
                case .started, .swallowed:
                    return true
                case .notRequested(let snapshot):
                    prefetchedCommitSnapshot = snapshot
                }
            }
            noteCommitKey(client, sends: isPlainReturn, prefetchedSnapshot: prefetchedCommitSnapshot)
        }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command)
            || modifiers.contains(.control)
            || modifiers.contains(.function)
            || modifiers.contains(.option) {
            Self.cadence.breakRun()
            breakHistorySegment()
            dismiss(client, reason: .navKey)
            resetFallback()
            return false
        }

        let typedGrapheme = printableGrapheme(from: event)
        let keyUptime = ProcessInfo.processInfo.systemUptime
        let idleBeforeMilliseconds = Self.cadence.idleMilliseconds(atUptime: keyUptime)
        // Auto-repeat is the keyboard's rhythm, not the writer's, and an
        // active accept-all (`~`/backtick) is a read-and-accept pause, not a
        // typing stride.
        if Self.shouldRecordCadence(
            isRepeat: event.isARepeat,
            typedGrapheme: typedGrapheme,
            keyCode: event.keyCode,
            modifiers: modifiers,
            isGhostVisible: state.isVisible
        ) {
            Self.cadence.noteKeystroke(
                atUptime: keyUptime,
                startsBoundary: Self.startsCadenceBoundary(typedGrapheme: typedGrapheme)
            )
        }
        let defaults = UserDefaults.standard
        let suggestionsEnabled = defaults.object(forKey: "GhostSuggestionsEnabled") as? Bool ?? true
        let paused = defaults.double(forKey: "GhostPausedUntil") > Date().timeIntervalSince1970
        guard suggestionsEnabled, !paused else {
            dismiss(client)
            if heldHistorySegment != nil {
                breakHistorySegment()
            }
            resetFallback()
            if let typedGrapheme {
                capturePersonalHistory(
                    typedGrapheme,
                    source: .typed,
                    client: client,
                    secureInput: secureInput,
                    observation: nil
                )
            } else {
                breakHistorySegment()
            }
            return false
        }
        let previousFallbackOwner = fallbackOwner
        let (insertionObservation, ownerChanged) = synchronizeFallbackDetectingOwnerChange(with: client)
        noteObservedBundle(insertionObservation.bundle)
        emptyCursorFocusUntouchedSince = nil
        // A Chromium/Electron caret read that trails the `@@` command Tilde is
        // drawing a hint after is that host's lag, not a switch to another
        // field: keep the field (and the hint) instead of tearing them down.
        let isInstructedReplyHintCaretLag: Bool = {
            guard ownerChanged,
                  let hint = suspendedHint,
                  hint.isCalmHost,
                  hint.bundleIdentifier == insertionObservation.bundle,
                  hint.fieldGeneration == replyLabFieldGeneration,
                  let caret = insertionObservation.owner?.caret else { return false }
            return Self.caretMatchesOverlay(
                reported: caret,
                expected: hint.caretLocation,
                lowerBound: hint.commandLocation + (Self.instructedReplyMarker(ofCommand: hint.commandText) as NSString).length,
                overlayLength: hint.frameText.utf16.count,
                calm: true
            )
        }()
        if ownerChanged, !isInstructedReplyHintCaretLag {
            if Self.isRealFallbackOwnerSwitch(
                previous: previousFallbackOwner,
                current: insertionObservation.owner
            ) {
                let isSettlingInstructedReplyInsert: Bool
                if let pending = pendingInstructedReplyVerification {
                    isSettlingInstructedReplyInsert = Self.isInstructedReplyInsertSettleCaretLag(
                        previous: previousFallbackOwner,
                        current: insertionObservation.owner,
                        pendingBundle: pending.bundle,
                        spinnerStartLocation: pending.job.spinnerStartLocation,
                        expectedSettledCaret: pending.job.commandRange.location + pending.text.utf16.count
                    )
                } else {
                    isSettlingInstructedReplyInsert = false
                }
                if !isSettlingInstructedReplyInsert {
                    bumpReplyLabFieldGeneration()
                    cancelPendingInstructedReplyVerification()
                }
            }
            cancelCloudPauseWork(cancelInFlight: true)
            notifyScreenMemory(.textFieldFocused)
        }
        if typedGrapheme != nil {
            scheduleScreenMemoryTypingPause()
        }

        switch event.keyCode {
        case 48: // Plain Tab accepts one word. Shift-Tab remains the host app's key.
            guard !modifiers.contains(.shift) else {
                breakHistorySegment()
                dismiss(client, reason: .navKey)
                if ownerChanged {
                    scheduleEmptyCursorPrefetch()
                }
                return false
            }
            if !state.isVisible, awaitingChainedGhost() {
                return true
            }
            let accepted = acceptSuggestion(client, observation: insertionObservation)
            if accepted {
                Self.cadence.breakRun()
                refractory.noteGhostClosed(.accepted, policy: Self.flowReveal)
            } else {
                breakHistorySegment()
                if ownerChanged {
                    scheduleEmptyCursorPrefetch()
                }
            }
            return accepted

        case 50: // The physical backtick/tilde key accepts the whole visible suggestion.
            guard Self.shouldAcceptWholeSuggestion(
                keyCode: event.keyCode,
                modifiers: modifiers
            ) else { break }
            let accepted = acceptAllSuggestion(client, observation: insertionObservation)
            if accepted {
                Self.cadence.breakRun()
                refractory.noteGhostClosed(.accepted, policy: Self.flowReveal)
            } else {
                breakHistorySegment()
            }
            return accepted

        case 53: // Escape dismisses only when something is visible.
            let wasVisible = state.isVisible
            let dismissedReply = wasVisible ? visibleReplyLabReply : nil
            dismiss(client, reason: .escape)
            if let dismissedReply {
                reportCloudReplyOutcome(.dismissed, replyID: dismissedReply.replyID, shownAt: dismissedReply.shownAt)
            }
            if wasVisible {
                GhostOutcomeLedger.noteDismissed()
                refractory.noteGhostClosed(.dismissed, policy: Self.flowReveal)
            } else {
                breakHistorySegment()
            }
            return wasVisible || dismissedInstructedReplyOverlay

        case 51: // The host owns deletion; wait for the next typed character.
            if removeSummonedCommand(client) {
                return true
            }
            breakHistorySegment()
            dismiss(client, reason: .delete)
            resetFallback()
            return false

        default:
            break
        }

        if let grapheme = typedGrapheme {
            let match = matchingVisibleState(for: client)
            let firstCharacterMatches = state.visibleText.first.map {
                TypeThroughMatch.matches(typed: grapheme, ghost: $0)
            } ?? false
            let willTypeThrough = match != nil && firstCharacterMatches
            // A key that keeps (or starts) a valid `@@` command brings the
            // armed hint / runway back after it lands, and asks for no ghost.
            let hintPlan = willTypeThrough ? nil : planInstructedReplyHint(
                typed: grapheme,
                previous: suspendedHint,
                observation: insertionObservation,
                client: client,
                secureInput: secureInput
            )
            // A ghost waiting out its reveal gate that this key agrees with is
            // promoted instead of thrown away.
            let promotion = state.isVisible ? nil : promotableBufferedReveal(typed: grapheme, client: client)
            let followsGhost = willTypeThrough || promotion != nil
            let preKey: (context: String, selectionLocation: Int)? = match.map {
                ($0.context, $0.ticket.selectionLocation)
            } ?? promotion.map {
                ($0.context, $0.ticket.selectionLocation)
            } ?? (speculativeChain != nil ? liveContextAndCaret(client) : nil)
            let postKey: (context: String, selectionLocation: Int)? = preKey.map {
                (
                    InlineSuggestionTicket.advancedContext(
                        $0.context,
                        appending: grapheme,
                        selectionLocation: $0.selectionLocation,
                        utf16Limit: Self.contextLimit
                    ),
                    $0.selectionLocation < 0 ? $0.selectionLocation : $0.selectionLocation + grapheme.utf16.count
                )
            }
            let chainReachable = postKey.map {
                speculativeChainReach(context: $0.context, selectionLocation: $0.selectionLocation) != nil
            } ?? false
            let shouldCancelCloudPause = Self.shouldCancelInFlightCloudPauseOnTyping(
                kind: activeCloudPauseKind,
                revealNotBefore: activePauseRevealNotBefore,
                now: ContinuousClock.now
            )
            // Typing through keeps the stream that produced the ghost alive so
            // words 2..N still arrive. Never preserve an in-flight speculative
            // prefetch alongside a kept-alive model task.
            let preserveChain = (willTypeThrough || chainReachable)
                && !(followsGhost && inFlightModelRevision != nil && speculativeChain?.isInFlight == true)
            cancelPendingWork(
                preservingSpeculativeChain: preserveChain,
                preservingInFlightCloudPause: !shouldCancelCloudPause,
                preservingModelTask: followsGhost
            )
            if let promotion {
                promoteBufferedReveal(promotion, client: client)
            }
            let current = match?.ticket ?? promotion?.ticket
            let advanced = preKey.flatMap { preKey in
                current.map {
                    $0.advancing(
                        with: grapheme,
                        boundedContext: preKey.context,
                        utf16Limit: Self.contextLimit
                    )
                }
            }
            refractory.noteKeystroke(
                endsSentence: FlowRefractoryState.endsSentence(grapheme),
                idleBeforeMilliseconds: idleBeforeMilliseconds,
                policy: Self.flowReveal
            )
            let wasVisible = state.isVisible
            let replyWasVisible = wasVisible ? visibleReplyLabReply : nil
            if messageStartedAt == nil, ServedConfiguration.replyLabEnabled { messageStartedAt = Date() }
            let effects = state.reduce(.type(grapheme, current: current, advanced: advanced))
            let closeReason: GhostCloseReason? = wasVisible && !state.isVisible
                ? GhostCloseReason.afterTypedKey(
                    fieldMatched: current != nil,
                    firstCharacterMatched: followsGhost
                )
                : nil
            // Only a real rejection is typed past. A field that drifted
            // (host lag that never settled, autocorrect) or a ghost the
            // writer typed to its end says nothing against the suggestion.
            // Noted before `apply`, so the request this key schedules already
            // sees the cooldown.
            if let closeReason, closeReason.countsAsTypedPast {
                if let reply = replyWasVisible {
                    reportCloudReplyOutcome(.typedPast, replyID: reply.replyID, shownAt: reply.shownAt)
                }
                let shownAt = ghostShownAtUptime ?? keyUptime
                refractory.noteGhostClosed(
                    .typedPast(visibleMilliseconds: Int(((keyUptime - shownAt) * 1_000).rounded())),
                    policy: Self.flowReveal
                )
            }
            if followsGhost, wasVisible {
                openGhostLog?.typedThroughCharacters += 1
                if state.isVisible, let advanced, let postKey {
                    typeThroughChain.append(.init(ticket: advanced, context: postKey.context))
                    visibleOrigin?.consumed += grapheme
                }
            }
            if !state.isVisible {
                visibleOrigin = nil
            }
            pendingCloseReason = closeReason
            let priorChain = typeThroughChain
            let scheduleEffect = InlineSuggestionState.Effect.schedule(afterTyping: grapheme)
            apply(effects.filter { $0 != scheduleEffect }, to: client)
            GhostOutcomeLedger.noteTyped()
            GhostOutcomeLedger.closeIfGhostGone(stillVisible: state.isVisible)
            // Calm hosts show no runway, but the command still owns the
            // caret there: no ghost (or Cloud Pause fallback) may continue
            // the half-typed instruction.
            let typingCommandWithoutHint = hintPlan == nil
                && ServedConfiguration.cloudPauseEnabled
                && usesCalmReveal(for: insertionObservation.bundle)
                && Self.pendingInstructedReplyCommandSuffix(typedFallback + grapheme) != nil
            if hintPlan != nil || typingCommandWithoutHint {
                // The command owns the caret: no ghost request while it is typed.
            } else if effects.contains(scheduleEffect) {
                scheduleAfterTyping(
                    grapheme,
                    client: client,
                    preKeyContext: preKey?.context,
                    postKey: postKey,
                    exhaustedTicket: closeReason == .exhausted ? advanced : nil,
                    priorChain: priorChain
                )
            } else if followsGhost, state.isVisible, let postKey {
                prefetchContinuationIfRemainderShort(
                    bundleIdentifier: insertionObservation.bundle,
                    context: postKey.context,
                    selectionLocation: postKey.selectionLocation
                )
            }
            appendFallback(grapheme, for: client)
            capturePersonalHistory(
                grapheme,
                source: .typed,
                client: client,
                secureInput: secureInput,
                observation: insertionObservation
            )
            if let hintPlan {
                // Marked right after the typed key on every host: on calm
                // hosts the composition must already exist when Return
                // arrives, or the page sees Return first.
                showInstructedReplyHint(
                    hintPlan,
                    frames: instructedReplyHintFrames(for: hintPlan),
                    client: client,
                    delaysOnCalmHost: false
                )
            }
            return true
        }

        dismiss(client, reason: .navKey)
        if isCommitKey, !isPlainReturn, commitModifiers == .shift {
            // Shift-Return inserts a newline rather than triggering `@@`,
            // turning the line into ordinary text that may flush normally.
            releaseHistorySegmentHold()
        }
        breakHistorySegment()
        resetFallback()
        if ownerChanged, !isCommitKey {
            scheduleEmptyCursorPrefetch()
        }
        return false
    }

    /// Client-driven composition endings must never commit an unaccepted ghost.
    override func commitComposition(_ sender: Any!) {
        let liveClient = (sender as? IMKTextInput) ?? activeClient()
        cancelVoiceListening(liveClient, reason: .commitComposition)
        restoreInstructedReply(liveClient, reason: .commitComposition)
        suppressPendingCalmFailureNote()
        clearInstructedReplyDeclinedNote(liveClient)
        suspendInstructedReplyHint(liveClient)
        clearInstructedReplyFlipLabel(liveClient)
        cancelPendingInstructedReplyVerification()
        secureInputReturnLatchUntil = nil
        lastSwallowedOffsetMismatch = nil
        bumpReplyLabFieldGeneration()
        emptyCursorFocusUntouchedSince = nil
        cancelCloudPauseWork(cancelInFlight: true)
        endComposition(liveClient, reason: .commitComposition)
        GhostOutcomeLedger.closeOpenGhost()
        breakHistorySegment()
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        secureInputReturnLatchUntil = nil
        lastSwallowedOffsetMismatch = nil
        cancelPendingInstructedReplyVerification()
        // Deactivation normally restored any `@@` command already; a host that
        // re-activates without one gets the command back in the same app,
        // and nothing is ever written into a different app.
        dropVoiceHold()
        if let listening = voiceListening {
            let liveClient = (sender as? IMKTextInput) ?? activeClient()
            cancelVoiceListening(
                liveClient?.bundleIdentifier() == listening.bundleIdentifier ? liveClient : nil,
                reason: .focusLost
            )
        }
        if let job = instructedReplyJob {
            let liveClient = (sender as? IMKTextInput) ?? activeClient()
            if let liveClient, liveClient.bundleIdentifier() == job.bundleIdentifier {
                restoreInstructedReply(liveClient, reason: .focusLost)
            } else {
                discardInstructedReply()
            }
        }
        suppressPendingCalmFailureNote()
        if let note = instructedReplyDeclinedNote {
            let liveClient = (sender as? IMKTextInput) ?? activeClient()
            if let liveClient, liveClient.bundleIdentifier() == note.bundleIdentifier {
                clearInstructedReplyDeclinedNote(liveClient)
            } else {
                discardInstructedReplyDeclinedNote()
            }
        }
        // The armed hint and flip label come down the same way; their own
        // clears touch only the app they were marked in.
        if instructedReplyHint != nil || instructedReplyFlipLabel != nil {
            let liveClient = (sender as? IMKTextInput) ?? activeClient()
            suspendInstructedReplyHint(liveClient)
            clearInstructedReplyFlipLabel(liveClient)
        }
        forgetFreshInstructedReply()
        breakHistorySegment()
        bumpReplyLabFieldGeneration()
        Self.cadence.breakRun()
        emptyCursorFocusUntouchedSince = nil
        cancelCloudPauseWork(cancelInFlight: true)
        resetFallback()
        GhostOutcomeLedger.configure { [weak self] in
            guard let self, let liveClient = self.activeClient() else { return nil }
            if IsSecureEventInputEnabled() { return nil }
            return self.contextBeforeCaret(liveClient)
        }
        guard !IsSecureEventInputEnabled() else {
            handleReplyLabSecureInputStop()
            return
        }
        let liveClient = (sender as? IMKTextInput) ?? activeClient()
        seedFallbackOwnerOnFocus(client: liveClient)
        if let liveBundle = fallbackOwner?.bundle ?? liveClient?.bundleIdentifier(), !liveBundle.isEmpty {
            noteObservedBundle(liveBundle)
        }
        prewarmFeelSoundsIfNeeded()
        let focusedAt = Date()
        emptyCursorFocusUntouchedSince = focusedAt
        notifyScreenMemory(.textFieldFocused)
        scheduleEmptyCursorPrefetch(focusedAt: focusedAt)
    }

    override func deactivateServer(_ sender: Any!) {
        handleDeactivateServer(client: (sender as? IMKTextInput) ?? activeClient())
        super.deactivateServer(sender)
    }

    func handleDeactivateServer(client: IMKTextInput?) {
        cancelVoiceListening(client, reason: .focusLost)
        restoreInstructedReply(client, reason: .focusLost)
        suppressPendingCalmFailureNote()
        clearInstructedReplyDeclinedNote(client)
        suspendInstructedReplyHint(client)
        clearInstructedReplyFlipLabel(client)
        forgetFreshInstructedReply()
        cancelPendingInstructedReplySend()
        cancelPendingInstructedReplyVerification()
        secureInputReturnLatchUntil = nil
        lastSwallowedOffsetMismatch = nil
        replyLabFieldGeneration &+= 1
        clearActiveCloudReply()
        cancelPendingReplyLabSend()
        resetReplyLabMessage()
        lastObservedBundleIdentifier = nil
        screenMemoryTypingTask?.cancel()
        screenMemoryTypingTask = nil
        emptyCursorFocusUntouchedSince = nil
        cancelCloudPauseWork(cancelInFlight: true)
        notifyScreenMemory(.textFieldBlurred)
        GhostStats.flush(force: true)
        discardHeldHistoryCommandSuffix()
        personalHistoryCapture.flush()
        GhostOutcomeLedger.closeSegment()
        endComposition(client, reason: .focusLost)
        removeClickMonitor()
        breakHistorySegment()
        resetFallback()
    }

    /// Pure clear-detection decision for Reply Lab `.sent` confirmation after a
    /// plain Return. Returns `true` only when both `snapshot` and
    /// `postCommitContext` are readable (non-`nil`) and the post-Return field
    /// is empty or was replaced by much shorter unrelated text (neither starts
    /// with the other). A newline appended, additional text, an unreadable
    /// (`nil`) read, or a shrink from an edit that keeps a prefix of the
    /// snapshot returns `false`.
    static func didFieldClearAfterCommit(
        snapshot: String?,
        postCommitContext: String?
    ) -> Bool {
        guard let snapshot, let postCommitContext else { return false }
        let trimmedSnapshot = snapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSnapshot.isEmpty else { return false }
        let trimmedAfter = postCommitContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAfter.isEmpty { return true }
        if trimmedAfter.hasPrefix(trimmedSnapshot) { return false }
        if trimmedSnapshot.hasPrefix(trimmedAfter) { return false }
        return trimmedAfter.count * 2 < trimmedSnapshot.count
    }

    enum PendingReplyLabSendResolution: Equatable {
        case send
        case wait
        case drop
    }

    /// Evaluates one post-Return re-read for Reply Lab `.sent`. A `nil`
    /// `postCommitContext` means the field could not be read yet: `.wait` on
    /// intermediate checks and `.drop` on the final check.
    static func evaluatePendingReplyLabSend(
        snapshot: String?,
        postCommitContext: String?,
        final: Bool
    ) -> PendingReplyLabSendResolution {
        guard let snapshot,
              !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .drop
        }
        guard let postCommitContext else {
            return final ? .drop : .wait
        }
        if didFieldClearAfterCommit(snapshot: snapshot, postCommitContext: postCommitContext) {
            return .send
        }
        return final ? .drop : .wait
    }

    /// Strict text-before-caret reader for Reply Lab snapshots and post-Return
    /// clear checks. Never falls back to `typedFallback`; returns `nil` when
    /// Secure Input is active, there is no caret, a non-empty selection is
    /// active, `attributedSubstring` returns `nil`, or caret location > 0
    /// yields empty text.
    static func readableReplyLabContext(
        isSecureInput: Bool,
        selection: NSRange,
        readSubstring: (NSRange) -> String?
    ) -> String? {
        guard !isSecureInput,
              selection.location != NSNotFound,
              selection.location >= 0,
              selection.length == 0 else {
            return nil
        }
        if selection.location == 0 {
            return ""
        }
        let start = RawContinuationPrompt.stableWindowStart(
            end: selection.location,
            limit: Self.contextLimit
        )
        let range = NSRange(location: start, length: selection.location - start)
        guard let text = readSubstring(range), !text.isEmpty else {
            return nil
        }
        return text
    }

    private func readableReplyLabContextBeforeCaret(_ client: IMKTextInput) -> String? {
        guard !IsSecureEventInputEnabled() else { return nil }
        return Self.readableReplyLabContext(
            isSecureInput: false,
            selection: client.selectedRange(),
            readSubstring: { range in
                client.attributedSubstring(from: range)?.string
            }
        )
    }

    /// True iff both `previous` and `current` fallback owners are non-`nil`
    /// and differ — indicating a real same-client field switch rather than a
    /// local `resetFallback()` from Backspace, navigation, or a shortcut.
    static func isRealFallbackOwnerSwitch(
        previous: FallbackOwner?,
        current: FallbackOwner?
    ) -> Bool {
        guard let previous, let current else { return false }
        return previous != current
    }

    /// True iff a same-app fallback owner change during a pending async
    /// instructed-reply post-insert verification reflects a lagging caret
    /// snapshot in the same field rather than a real switch to another field.
    static func isInstructedReplyInsertSettleCaretLag(
        previous: FallbackOwner?,
        current: FallbackOwner?,
        pendingBundle: String,
        spinnerStartLocation: Int,
        expectedSettledCaret: Int
    ) -> Bool {
        guard let previous, let current,
              previous.bundle == pendingBundle,
              current.bundle == pendingBundle else {
            return false
        }
        if current.caret == spinnerStartLocation || current.caret == expectedSettledCaret {
            return true
        }
        if previous.caret > spinnerStartLocation,
           current.caret > spinnerStartLocation,
           current.caret < previous.caret {
            return true
        }
        if previous.caret > expectedSettledCaret,
           current.caret > expectedSettledCaret,
           current.caret < previous.caret {
            return true
        }
        return false
    }

    /// True iff the live field still matches the tracked bundle and field
    /// generation of the active cloud reply, preventing a Return after a real
    /// field boundary or bundle change from attributing to an old reply while
    /// surviving normal in-field edits (Backspace, arrows, shortcuts).
    static func matchesActiveCloudReplyField(
        replyBundle: String,
        replyFieldGeneration: Int,
        currentBundle: String,
        currentFieldGeneration: Int
    ) -> Bool {
        guard !replyBundle.isEmpty else { return false }
        return currentBundle == replyBundle && currentFieldGeneration == replyFieldGeneration
    }

    /// Return in a chat composer sends and clears the field. Hold the field
    /// as it stands now, before the host handles the key, and read it again
    /// shortly after (or at the next key): a cleared field closes the segment
    /// on the pre-send text instead of scoring the sent span as deleted, and
    /// confirms a Reply Lab `.sent` outcome only when the field actually clears.
    private func noteCommitKey(
        _ client: IMKTextInput,
        sends: Bool = true,
        prefetchedSnapshot: (bundle: String, text: String?)? = nil
    ) {
        var scheduledReplyLabGeneration: Int?
        if ServedConfiguration.replyLabEnabled {
            if sends {
                if isSecureEventInputEnabled() {
                    handleReplyLabSecureInputStop()
                } else {
                    let currentBundle = prefetchedSnapshot?.bundle ?? (client.bundleIdentifier() ?? "")
                    noteObservedBundle(currentBundle)
                    var cloudReplyID: String?
                    if let reply = activeCloudReply {
                        if !Self.matchesActiveCloudReplyField(
                            replyBundle: reply.bundleIdentifier,
                            replyFieldGeneration: reply.fieldGeneration,
                            currentBundle: currentBundle,
                            currentFieldGeneration: replyLabFieldGeneration
                        ) {
                            clearActiveCloudReply()
                        } else if Date().timeIntervalSince(reply.shownAt) < Self.cloudReplyOutcomeWindowSeconds {
                            cloudReplyID = reply.replyID
                        }
                    }
                    // Every plain-Return send is a `.message` candidate (Reply
                    // Lab v2), confirmed only once the field clears.
                    if !currentBundle.isEmpty,
                       !Self.isOutcomeExcluded(bundleIdentifier: currentBundle) {
                        let snapshot = prefetchedSnapshot != nil
                            ? prefetchedSnapshot?.text
                            : readableReplyLabContextBeforeCaret(client)
                        if let snapshot,
                           !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            replyLabSendGeneration &+= 1
                            let generation = replyLabSendGeneration
                            pendingReplyLabSend = PendingReplyLabSend(
                                generation: generation,
                                replyID: cloudReplyID,
                                bundleIdentifier: currentBundle,
                                snapshot: snapshot,
                                linkedReplyIDs: messageAcceptedReplyIDs,
                                messageStartedAt: messageStartedAt
                            )
                            scheduledReplyLabGeneration = generation
                        }
                    }
                }
            }
        } else {
            clearActiveCloudReply()
            cancelPendingReplyLabSend()
            resetReplyLabMessage()
        }
        let scheduledInstructedSendGeneration = sends
            ? armPendingInstructedReplySend(client, prefetchedSnapshot: prefetchedSnapshot)
            : nil
        refractory.reset()
        let ledgerGeneration = GhostOutcomeLedger.noteCommitKey(readWindow: { [self] in
            let bundle = prefetchedSnapshot?.bundle ?? (client.bundleIdentifier() ?? "")
            guard !Self.isOutcomeExcluded(bundleIdentifier: bundle) else { return nil }
            if let text = prefetchedSnapshot?.text {
                return text
            }
            return contextBeforeCaret(client)
        })
        guard ledgerGeneration != nil
            || scheduledReplyLabGeneration != nil
            || scheduledInstructedSendGeneration != nil else { return }
        if let scheduledInstructedSendGeneration, pendingInstructedReplySend?.isCalmHost == true {
            for delay in Self.instructedReplyCalmSendCheckDelaysMilliseconds {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                    self?.resolvePendingInstructedReplySend(
                        client: nil,
                        final: true,
                        generation: scheduledInstructedSendGeneration
                    )
                }
            }
        }
        let delays = CommitClearRule.checkDelaysMilliseconds
        for (index, delay) in delays.enumerated() {
            let final = index == delays.count - 1
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                if let ledgerGeneration {
                    GhostOutcomeLedger.resolvePendingCommitFromLiveField(final: final, generation: ledgerGeneration)
                }
                if let scheduledReplyLabGeneration {
                    self?.resolvePendingReplyLabSendFromLiveField(
                        final: final,
                        generation: scheduledReplyLabGeneration
                    )
                }
                if let scheduledInstructedSendGeneration {
                    self?.resolvePendingInstructedReplySend(
                        client: nil,
                        final: final,
                        generation: scheduledInstructedSendGeneration
                    )
                }
            }
        }
    }

    private func resolvePendingReplyLabSendFromLiveField(final: Bool, generation: Int) {
        guard let pending = pendingReplyLabSend, pending.generation == generation else { return }
        guard ServedConfiguration.replyLabEnabled else {
            cancelPendingReplyLabSend()
            return
        }
        guard !IsSecureEventInputEnabled() else {
            handleReplyLabSecureInputStop()
            return
        }
        guard let liveClient = activeClient() else {
            if final {
                cancelPendingReplyLabSend()
            }
            return
        }
        resolvePendingReplyLabSend(
            client: liveClient,
            postCommitContext: readableReplyLabContextBeforeCaret(liveClient),
            final: final
        )
    }

    private func resolvePendingReplyLabSend(
        client: IMKTextInput,
        postCommitContext: String?,
        final: Bool
    ) {
        guard let pending = pendingReplyLabSend else { return }
        guard ServedConfiguration.replyLabEnabled else {
            cancelPendingReplyLabSend()
            return
        }
        guard !IsSecureEventInputEnabled() else {
            handleReplyLabSecureInputStop()
            return
        }
        let liveBundle = client.bundleIdentifier() ?? ""
        noteObservedBundle(liveBundle)
        guard pendingReplyLabSend?.generation == pending.generation else { return }
        guard liveBundle == pending.bundleIdentifier,
              !Self.isOutcomeExcluded(bundleIdentifier: liveBundle) else {
            cancelPendingReplyLabSend()
            return
        }
        switch Self.evaluatePendingReplyLabSend(
            snapshot: pending.snapshot,
            postCommitContext: postCommitContext,
            final: final
        ) {
        case .send:
            cancelPendingReplyLabSend()
            if let replyID = pending.replyID {
                let shownAt = activeCloudReply?.replyID == replyID ? activeCloudReply?.shownAt : nil
                if activeCloudReply?.replyID == replyID {
                    activeCloudReply = nil
                }
                reportCloudReplyOutcome(.sent, replyID: replyID, sentText: pending.snapshot, shownAt: shownAt)
            }
            reportCloudReplyOutcome(
                .message,
                replyID: UUID().uuidString,
                sentText: pending.snapshot,
                shownAt: pending.messageStartedAt,
                app: pending.bundleIdentifier,
                linkedReplyIDs: pending.linkedReplyIDs,
                fieldSessionIdentifier: suggestionSessionIdentifier
            )
            resetReplyLabMessage()
        case .wait:
            break
        case .drop:
            cancelPendingReplyLabSend()
        }
    }

    private func clearActiveCloudReply() {
        activeCloudReply = nil
    }

    private func cancelPendingReplyLabSend() {
        pendingReplyLabSend = nil
        replyLabSendGeneration &+= 1
    }

    private func bumpReplyLabFieldGeneration() {
        replyLabFieldGeneration &+= 1
        clearActiveCloudReply()
        resetReplyLabMessage()
    }

    private func handleReplyLabSecureInputStop() {
        replyLabFieldGeneration &+= 1
        clearActiveCloudReply()
        cancelPendingReplyLabSend()
        resetReplyLabMessage()
        lastObservedBundleIdentifier = nil
    }

    private func noteObservedBundle(_ bundle: String) {
        guard !bundle.isEmpty else { return }
        let changedFromLast = lastObservedBundleIdentifier.map { $0 != bundle } ?? false
        let changedFromReply = activeCloudReply.map { $0.bundleIdentifier != bundle } ?? false
        let changedFromPending = pendingReplyLabSend.map { $0.bundleIdentifier != bundle } ?? false
        if changedFromLast || changedFromReply || changedFromPending {
            replyLabFieldGeneration &+= 1
            clearActiveCloudReply()
            cancelPendingReplyLabSend()
            resetReplyLabMessage()
        }
        lastObservedBundleIdentifier = bundle
    }

    private func scheduleScreenMemoryTypingPause() {
        screenMemoryTypingTask?.cancel()
        let delay = UInt64(CaptureTriggerPolicy.typingPauseThresholdSeconds * 1_000_000_000)
        screenMemoryTypingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.notifyScreenMemory(.typingPaused)
        }
    }

    private func notifyScreenMemory(_ kind: ScreenMemoryInputEvent.Kind) {
        let event = ScreenMemoryInputEvent(
            kind: kind,
            sessionIdentifier: suggestionSessionIdentifier
        )
        Task { [weak self] in
            let response = await GhostBrainClient.notifyScreenMemory(event)
            await MainActor.run {
                let wasEnabled = ServedConfiguration.cloudPauseEnabled
                ServedConfiguration.adopt(response)
                if !wasEnabled,
                   ServedConfiguration.cloudPauseEnabled,
                   kind == .textFieldFocused {
                    self?.scheduleEmptyCursorPrefetchIfStillUntouchedAfterFocus()
                }
            }
        }
    }

    // MARK: - Input and effects

    private func printableGrapheme(from event: NSEvent) -> String? {
        guard let characters = event.characters, characters.count == 1 else { return nil }
        guard characters.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            return nil
        }
        return characters
    }

    /// IMKit exposes no field semantics. Fail closed when the host protects a
    /// field with macOS secure event input.
    private func stopForSecureInput(_ client: IMKTextInput) -> Bool {
        guard isSecureEventInputEnabled() else { return false }
        handleReplyLabSecureInputStop()
        emptyCursorFocusUntouchedSince = nil
        personalHistoryCapture.sensitiveInputBegan()
        GhostOutcomeLedger.markPrivacyExcluded()
        breakHistorySegment()
        dismiss(client, reason: .focusLost)
        resetFallback()
        return true
    }

    /// One read per typing session. While the harness is off this stays
    /// `nil`, no schedule is created, and nothing downstream changes.
    private func h01SessionArm() -> H01Arm? {
        if h01ArmResolved { return h01SessionArmValue }
        h01ArmResolved = true
        h01SessionArmValue = H01BlockRandomization.arm(
            profile: .current,
            defaults: UserDefaults.standard
        )
        return h01SessionArmValue
    }

    private func recordOutcomeShown(_ client: IMKTextInput) {
        let field = fieldSnapshot(client)
        guard !Self.isOutcomeExcluded(bundleIdentifier: field.bundleIdentifier) else {
            activeLocalReply = nil
            return
        }
        let context = contextBeforeCaret(client, selection: field.selection)
        // The receipt travels with the presentation that produced this
        // `.shown`; a mismatch can only mean a ghost the reducer showed
        // without passing through `present`, which does not exist today,
        // so the fallback is labelled legacy rather than guessed at.
        let provenance = presentedProvenance.flatMap { presented in
            presented.ticket == state.visibleTicket ? presented.provenance : nil
        } ?? GhostProvenance(
            register: ContinuationRegister.from(bundleIdentifier: field.bundleIdentifier),
            source: .unknownLegacy
        )
        let answered = openOpportunity.flatMap { open in
            open.ticket == state.visibleTicket ? open : nil
        }
        if answered != nil { openOpportunity = nil }
        noteReplyLabLocalShown(
            answeredID: answered?.id,
            echoedOpportunityID: provenance.receipt?.opportunityID,
            source: provenance.source
        )
        GhostOutcomeLedger.noteShown(
            opportunityID: answered?.id,
            sessionIdentifier: suggestionSessionIdentifier,
            register: provenance.register,
            source: provenance.source,
            candidateCharacters: state.visibleText.count,
            candidateWordCount: state.visibleText.split(whereSeparator: \Character.isWhitespace).count,
            precedingCharacter: context.last,
            excluded: false,
            variant: h01SessionArm()?.eventVariant ?? "champion",
            receipt: provenance.receipt,
            typingSpeed: Self.cadence.speedBucket
        )
    }

    /// Starts tracking a Tier-1 local suggestion for Reply Lab only when the
    /// presented response echoed back the answered opportunity UUID (excluding
    /// speculative/chained prefetches without an opportunity ID, dictionary
    /// guesses, and cloud replies). Cloud replies are tracked by
    /// `finalizeCloudReplyPresentation` instead.
    func noteReplyLabLocalShown(
        answeredID: UUID?,
        echoedOpportunityID: String?,
        source: TextFreeCandidateSource
    ) {
        guard ServedConfiguration.replyLabEnabled,
              source != .cloudPause,
              let answeredID,
              let echoedOpportunityID,
              echoedOpportunityID == answeredID.uuidString else {
            activeLocalReply = nil
            return
        }
        activeLocalReply = ActiveLocalReply(replyID: echoedOpportunityID, shownAt: Date())
        reportCloudReplyOutcome(.shown, replyID: echoedOpportunityID)
    }

    /// Whether a model request may go out from `context`, and the boundary
    /// the flight recorder will file it under — `nil` when the caret is not
    /// an eligible opportunity at all.
    ///
    /// Word and (when served) punctuation boundaries are the long-standing
    /// case. Mid-word is the new one: with `allowsMidWordContinuation` on, a
    /// caret inside a word the writer has typed at least
    /// `RawContinuationPrompt.minimumMidWordPartialLetters` letters of is
    /// also a request, and the opportunity it opens is recorded with boundary
    /// `mid-word` — `openOpportunity` below hands the ledger the same
    /// preceding character this reads, so the two cannot drift.
    static func opportunityBoundary(
        context: String,
        allowsPunctuation: Bool,
        allowsMidWordContinuation: Bool
    ) -> TextFreeCursorBoundary? {
        RawContinuationPrompt.requestBoundary(
            in: context,
            allowingPunctuation: allowsPunctuation,
            allowingMidWord: allowsMidWordContinuation
        )
    }

    /// An eligible opportunity: the caret sits where a request may start and
    /// a model request is about to go out. Opens exactly one pending record.
    private func openOpportunity(
        ticket: InlineSuggestionTicket,
        context: String,
        field: FieldSnapshot
    ) -> UUID? {
        endOpenOpportunity(.supersededByTyping, deadlineMissed: true)
        guard !Self.isOutcomeExcluded(bundleIdentifier: field.bundleIdentifier) else { return nil }
        let id = UUID()
        openOpportunity = (ticket, id)
        GhostOutcomeLedger.noteOpportunityOpened(
            id: id,
            sessionIdentifier: suggestionSessionIdentifier,
            hostRegister: ContinuationRegister.from(bundleIdentifier: field.bundleIdentifier),
            precedingCharacter: context.last,
            excluded: false,
            variant: h01SessionArm()?.eventVariant ?? "champion",
            typingSpeed: Self.cadence.speedBucket
        )
        return id
    }

    /// Ends the open opportunity without a ghost. With `ticket`, only the
    /// opportunity for that request is ended; a stale caller is a no-op.
    /// Main thread only, like every other touch of controller state.
    private func endOpenOpportunity(
        _ reason: SuggestionDecisionReason,
        ticket: InlineSuggestionTicket? = nil,
        receipt: GhostDecisionReceipt? = nil,
        deadlineMissed: Bool = false
    ) {
        guard let open = openOpportunity, ticket == nil || open.ticket == ticket else { return }
        openOpportunity = nil
        GhostOutcomeLedger.noteOpportunityEnded(
            id: open.id,
            reason: reason,
            receipt: receipt,
            deadlineMissed: deadlineMissed
        )
    }

    static func isOutcomeExcluded(
        bundleIdentifier: String,
        secureInput: Bool = IsSecureEventInputEnabled()
    ) -> Bool {
        if secureInput { return true }
        let configured = Set(
            UserDefaults.standard.stringArray(
                forKey: PersonalHistorySettingsContract.excludedAppsKey
            ) ?? []
        )
        return DefaultExcludedApps.isExcluded(
            bundleIdentifier,
            configuredExcludedApps: configured
        )
    }

    private func appendFallback(_ text: String, for client: IMKTextInput) {
        guard let owner = fallbackOwner else {
            resetFallback()
            return
        }
        // Same quantized window `contextBeforeCaret` reads from the host, so
        // a fallback-only field keeps type-through valid past the limit.
        typedFallback = InlineSuggestionTicket.advancedContext(
            typedFallback,
            appending: text,
            selectionLocation: owner.caret,
            utf16Limit: Self.contextLimit
        )
        fallbackOwner = FallbackOwner(
            bundle: owner.bundle,
            caret: owner.caret + text.utf16.count
        )
    }

    func seedFallbackOwnerOnFocus(client: IMKTextInput?) {
        resetFallback()
        guard let client else { return }
        fallbackOwner = fallbackOwner(for: client)
    }

    private func isSettlingInTypeThroughChain(
        client: IMKTextInput,
        observation: InsertionObservation
    ) -> Bool {
        guard state.isVisible,
              observation.owner != nil,
              usesCalmReveal(for: observation.bundle) else { return false }
        let context = contextBeforeCaret(client, selection: observation.selection)
        let field = FieldSnapshot(
            selection: observation.selection,
            bundleIdentifier: observation.bundle
        )
        return typeThroughChain.containsFieldState(
            matching: ticket(context: context, field: field)
        )
    }

    func synchronizeFallbackDetectingOwnerChange(
        with client: IMKTextInput
    ) -> (observation: InsertionObservation, ownerChanged: Bool) {
        let previousOwner = fallbackOwner
        let observation = InsertionObservation(
            bundle: client.bundleIdentifier() ?? "",
            selection: client.selectedRange()
        )
        if previousOwner != observation.owner,
           isSettlingInTypeThroughChain(client: client, observation: observation) {
            // A lagging Chromium/Electron host still reports an earlier
            // caret from the active type-through chain: keep the expected
            // fallback owner and skip owner-change teardown.
            return (observation, false)
        }
        if let current = observation.owner {
            if fallbackOwner != current {
                typedFallback = ""
                fallbackOwner = current
            }
        } else {
            resetFallback()
        }
        return (observation, previousOwner != observation.owner)
    }

    private func resetFallback() {
        typedFallback = ""
        fallbackOwner = nil
    }

    private func fallbackOwner(for client: IMKTextInput) -> FallbackOwner? {
        let selection = client.selectedRange()
        guard selection.location != NSNotFound, selection.length == 0 else { return nil }
        return FallbackOwner(
            bundle: client.bundleIdentifier() ?? "",
            caret: selection.location
        )
    }

    /// Resolved once per visible suggestion chain because querying the host's
    /// text attributes is synchronous cross-process work.
    private var cachedGhostStyle: [NSAttributedString.Key: Any]?

    private func apply(_ effects: [InlineSuggestionState.Effect], to client: IMKTextInput) {
        for effect in effects {
            switch effect {
            case .hide:
                suppressPendingCalmFailureNote()
                discardInstructedReplyDeclinedNote()
                discardInstructedReplyOverlays()
                cachedGhostStyle = nil
                client.setMarkedText(
                    "",
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: Self.unset
                )
            case let .insert(text):
                client.insertText(text, replacementRange: Self.unset)
            case let .typeThrough(text, remainder):
                // Verified Apple NSTextView hosts replace the marked range
                // with `insertText` and re-mark the remainder with no blank
                // frame between. Every other host keeps the hide-first
                // sequence while still reusing `cachedGhostStyle` to avoid a
                // per-key cross-process attribute query.
                let bundle = activeBundleIdentifier(for: client)
                if !Self.inlineTypeThroughBundleIdentifiers.contains(bundle) {
                    client.setMarkedText(
                        "",
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: Self.unset
                    )
                }
                client.insertText(text, replacementRange: Self.unset)
                if !remainder.isEmpty {
                    client.setMarkedText(
                        NSAttributedString(string: remainder, attributes: ghostStyle(client)),
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: Self.unset
                    )
                    GhostOutcomeLedger.noteVisibleCandidate(
                        characters: remainder.count,
                        wordCount: remainder.split(whereSeparator: \Character.isWhitespace).count
                    )
                }
            case let .show(text):
                // An @@ command, reply, or listening line owns the caret: a
                // suggestion never covers it (on Chromium/Electron hosts the
                // runway is also what keeps Return from reaching the page).
                if instructedReplyOwnsCaret {
                    _ = state.reduce(.dismiss)
                    recordInstructedReplyStage("ghost-blocked")
                    continue
                }
                suppressPendingCalmFailureNote()
                discardInstructedReplyDeclinedNote()
                discardInstructedReplyOverlays()
                client.setMarkedText(
                    NSAttributedString(string: text, attributes: ghostStyle(client)),
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: Self.unset
                )
                GhostOutcomeLedger.noteVisibleCandidate(
                    characters: text.count,
                    wordCount: text.split(whereSeparator: \Character.isWhitespace).count
                )
            case let .schedule(afterTyping: grapheme):
                scheduleSuggestion(for: client, afterUserTyped: grapheme)
            case .shown:
                let shownAt = ProcessInfo.processInfo.systemUptime
                ghostShownAtUptime = shownAt
                let source = presentedProvenance.flatMap { presented in
                    presented.ticket == state.visibleTicket ? presented.provenance.source.rawValue : nil
                } ?? TextFreeCandidateSource.unknownLegacy.rawValue
                openGhostLog = (shownAt, 0, source)
                GhostStats.recordSuggestionShown()
                recordOutcomeShown(client)
            case .accepted:
                GhostStats.recordSuggestionAccepted()
            }
        }
        if !state.isVisible {
            cachedGhostStyle = nil
            typeThroughChain.reset()
            visibleOrigin = nil
            logGhostClosed(pendingCloseReason ?? .replaced)
        }
        pendingCloseReason = nil
        syncClickMonitor(client)
    }

    private func ghostStyle(_ client: IMKTextInput) -> [NSAttributedString.Key: Any] {
        if let cachedGhostStyle { return cachedGhostStyle }

        var lineRect = NSRect.zero
        let reported = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineRect)
        let reportedFont = (reported?[NSAttributedString.Key.font.rawValue]
            ?? reported?[NSAttributedString.Key.font]) as? NSFont

        let pointSize = CGFloat(InlineGhostFontPolicy.resolvedPointSize(
            reportedPointSize: reportedFont.map { Double($0.pointSize) },
            measuredLineHeight: lineRect.height.isFinite ? Double(lineRect.height) : nil,
            fallbackPointSize: Double(NSFont.systemFontSize)
        ))
        let font: NSFont
        if let reportedFont, reportedFont.pointSize == pointSize {
            font = reportedFont
        } else if let reportedFont {
            font = NSFont(descriptor: reportedFont.fontDescriptor, size: pointSize)
                ?? .systemFont(ofSize: pointSize)
        } else {
            font = .systemFont(ofSize: pointSize)
        }

        let spec = InlineGhostColorSpec.markedText
        var style: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(
                calibratedWhite: CGFloat(spec.fillWhite),
                alpha: CGFloat(spec.fillAlpha)
            ),
        ]
        // Chromium and Electron ignore a composition's foreground colour and
        // always draw an underline under it; with no underline attribute of
        // our own that underline is thick and text-coloured, which is what
        // makes the ghost read as "underlined text" instead of grey text in
        // browsers. They do honour the underline's own style and colour, so
        // in those hosts the marked text carries a thin, faint underline —
        // the closest a Chromium composition can get to a ghost. Native
        // editors honour the grey fill and get no underline at all.
        if usesCalmReveal(for: activeBundleIdentifier(for: client)) {
            style[.underlineStyle] = NSUnderlineStyle.single.rawValue
            style[.underlineColor] = NSColor(calibratedWhite: CGFloat(spec.fillWhite), alpha: 0.45)
        }
        cachedGhostStyle = style
        return style
    }

    private func dismiss(_ client: IMKTextInput, reason: GhostCloseReason = .replaced) {
        emptyCursorFocusUntouchedSince = nil
        cancelPendingWork()
        pendingCloseReason = reason
        apply(state.reduce(.dismiss), to: client)
    }

    private func acceptSuggestion(
        _ client: IMKTextInput,
        observation: InsertionObservation
    ) -> Bool {
        guard canAcceptSuggestion(in: client) else {
            dismiss(client, reason: .fieldDrift)
            return false
        }
        let match = matchingVisibleState(for: client)
        let replyWasVisible = visibleReplyLabReply
        cancelPendingWork(preservingSpeculativeChain: true)
        let effects = state.reduce(.acceptNextWord(
            current: match?.ticket,
            boundedContext: match?.context ?? "",
            utf16Limit: Self.contextLimit
        ))
        guard case let .insert(accepted)? = effects.first(where: {
            if case .insert = $0 { return true }
            return false
        }) else {
            cancelSpeculativeChain()
            pendingCloseReason = .fieldDrift
            apply(effects, to: client)
            return false
        }
        if let match, let visible = state.visibleTicket {
            // The pre-accept state stays in the chain: a lagging host may
            // still report it at the next keystroke.
            typeThroughChain.append(.init(
                ticket: visible,
                context: InlineSuggestionTicket.advancedContext(
                    match.context,
                    appending: accepted,
                    selectionLocation: match.ticket.selectionLocation,
                    utf16Limit: Self.contextLimit
                )
            ))
        }
        visibleOrigin = nil
        pendingCloseReason = .accepted
        apply(effects, to: client)
        appendFallback(accepted, for: client)
        capturePersonalHistory(
            accepted,
            source: .acceptedSuggestion,
            client: client,
            secureInput: IsSecureEventInputEnabled(),
            observation: observation
        )
        GhostStats.recordAccepted(accepted)
        if let reply = replyWasVisible {
            reportCloudReplyOutcome(
                .acceptedWord,
                replyID: reply.replyID,
                acceptedCharacters: accepted.count,
                shownAt: reply.shownAt
            )
            noteReplyLabAccepted(reply.replyID)
        }
        GhostOutcomeLedger.noteAccepted(
            accepted,
            kind: .word,
            remainderVisible: state.isVisible
        )
        if state.isVisible {
            prefetchChainedContinuationIfEligible(
                bundleIdentifier: observation.bundle,
                beforeAccept: match?.context ?? "",
                accepted: accepted,
                remainder: state.visibleText,
                selectionLocation: match?.ticket.selectionLocation ?? -1
            )
        } else {
            chainAfterAcceptIfConsumed(
                client,
                bundleIdentifier: observation.bundle,
                beforeAccept: match?.context ?? "",
                accepted: accepted,
                selectionLocation: match?.ticket.selectionLocation ?? -1
            )
        }
        return true
    }

    // MARK: - Type-through continuity

    private struct BufferedPromotion {
        let text: String
        let ticket: InlineSuggestionTicket
        let provenance: GhostProvenance
        let context: String
    }

    /// A buffered (not yet revealed) ghost whose first character this key
    /// follows, while the field is still exactly where it was requested.
    private func promotableBufferedReveal(typed grapheme: String, client: IMKTextInput) -> BufferedPromotion? {
        guard let buffered = bufferedReveal,
              buffered.text.count > 1,
              let first = buffered.text.first,
              TypeThroughMatch.matches(typed: grapheme, ghost: first) else { return nil }
        let field = fieldSnapshot(client)
        guard field.selection.location != NSNotFound, field.selection.length == 0 else { return nil }
        let context = contextBeforeCaret(client, selection: field.selection)
        guard buffered.ticket.matchesFieldState(of: ticket(context: context, field: field)) else { return nil }
        return BufferedPromotion(
            text: buffered.text,
            ticket: buffered.ticket,
            provenance: buffered.provenance,
            context: context
        )
    }

    /// Makes the buffered ghost the visible presentation (recording its one
    /// `.shown`) without marking it, so the key being handled types through
    /// its first character and marks only the remainder.
    private func promoteBufferedReveal(_ promotion: BufferedPromotion, client: IMKTextInput) {
        presentedProvenance = (promotion.ticket, promotion.provenance)
        apply(state.reduce(.awaitSuggestion(promotion.ticket)), to: client)
        let effects = state.reduce(.present(promotion.text, promotion.ticket))
        guard state.visibleTicket == promotion.ticket else { return }
        typeThroughChain.reset(.init(ticket: promotion.ticket, context: promotion.context))
        visibleOrigin = (promotion.ticket, "")
        apply(effects.filter { if case .show = $0 { return false } else { return true } }, to: client)
        cancelCloudPauseWork(cancelInFlight: true)
    }

    private enum SpeculativeChainReach {
        /// The chain was keyed on exactly this context.
        case hit
        /// The chain was keyed on this context plus one separating space.
        case oneSeparatorAway
    }

    private func speculativeChainReach(context: String, selectionLocation: Int) -> SpeculativeChainReach? {
        guard let chain = speculativeChain,
              chain.key.clientIdentifier == suggestionSessionIdentifier else { return nil }
        if chain.key.contextFingerprint == InlineSuggestionTicket.fingerprint(context) { return .hit }
        let withSeparator = InlineSuggestionTicket.advancedContext(
            context,
            appending: " ",
            selectionLocation: selectionLocation,
            utf16Limit: Self.contextLimit
        )
        if chain.key.contextFingerprint == InlineSuggestionTicket.fingerprint(withSeparator) {
            return .oneSeparatorAway
        }
        return nil
    }

    /// The request a typed key schedules. A speculative continuation keyed on
    /// exactly this context is consumed instead of asked for again; one keyed
    /// one space ahead is routed through normal reveal timing when the key just
    /// exhausted a ghost and the continuation is already complete. While a
    /// prefetch is still in flight, never schedule a second concurrent local
    /// request on the helper's single slot.
    private func scheduleAfterTyping(
        _ grapheme: String,
        client: IMKTextInput,
        preKeyContext: String?,
        postKey: (context: String, selectionLocation: Int)?,
        exhaustedTicket: InlineSuggestionTicket?,
        priorChain: TypeThroughFieldChain
    ) {
        if let postKey, let chain = speculativeChain,
           let reach = speculativeChainReach(context: postKey.context, selectionLocation: postKey.selectionLocation) {
            switch reach {
            case .hit:
                chain.onComplete = nil
                speculativeChain = nil
                let revealNotBefore = typingRevealNotBefore(
                    afterUserTyped: grapheme,
                    bundleIdentifier: chain.key.bundleIdentifier,
                    chained: false
                )
                presentSpeculativeOrOverlappedChain(
                    client: client,
                    bundleIdentifier: chain.key.bundleIdentifier,
                    expectedKey: chain.key,
                    prefetched: chain,
                    projectedContext: postKey.context,
                    preAcceptContext: preKeyContext ?? "",
                    revealNotBefore: revealNotBefore,
                    holdTabWhilePending: false,
                    fallbackAfterUserTyped: grapheme
                )
                return
            case .oneSeparatorAway:
                if let exhaustedTicket,
                   let response = chain.completedResponse,
                   response.outcome == .suggestion,
                   let suggestion = response.suggestion,
                   !suggestion.isEmpty {
                    chain.onComplete = nil
                    speculativeChain = nil
                    let text = suggestion.first?.isWhitespace == true ? suggestion : " " + suggestion
                    presentCachedContinuation(
                        text,
                        response: response,
                        client: client,
                        expected: exhaustedTicket,
                        context: postKey.context,
                        priorChain: priorChain,
                        afterUserTyped: grapheme
                    )
                    return
                }
                if chain.isInFlight {
                    // Never schedule a second local request while the
                    // speculative prefetch is still running on the helper's
                    // single slot. When this key just exhausted a ghost, arm
                    // the in-flight prefetch to present through normal reveal
                    // timing once it completes while keeping it in
                    // `speculativeChain` so a following separator key can still
                    // consume it via `.hit`.
                    if let exhaustedTicket {
                        let expectedRevision = scheduleRevision
                        let expectedFieldGeneration = replyLabFieldGeneration
                        let revealNotBefore = typingRevealNotBefore(
                            afterUserTyped: grapheme,
                            bundleIdentifier: exhaustedTicket.bundleIdentifier,
                            chained: false
                        )
                        chain.onComplete = { [weak self, weak chain] response in
                            guard let self, let chain else { return }
                            self.completeInFlightExhaustedContinuation(
                                response,
                                chain: chain,
                                expectedRevision: expectedRevision,
                                expectedFieldGeneration: expectedFieldGeneration,
                                exhaustedTicket: exhaustedTicket,
                                context: postKey.context,
                                priorChain: priorChain,
                                afterUserTyped: grapheme,
                                revealNotBefore: revealNotBefore
                            )
                        }
                    }
                    return
                }
                if chain.completedResponse?.outcome == .suggestion {
                    scheduleSuggestion(for: client, afterUserTyped: grapheme, preservingSpeculativeChain: true)
                } else {
                    scheduleSuggestion(for: client, afterUserTyped: grapheme)
                }
                return
            }
        }
        scheduleSuggestion(for: client, afterUserTyped: grapheme)
    }

    /// Presents the continuation of a speculative prefetch that was still in
    /// flight when the writer exhausted the ghost one separator short of its
    /// key. Verifies the live field still matches the exhausted ticket (never
    /// instant, never over another ghost, never under Secure Input or field
    /// change) and drops silently if anything moved on.
    @MainActor
    private func completeInFlightExhaustedContinuation(
        _ response: GhostBrainResponse,
        chain: SpeculativeChainState,
        expectedRevision: Int,
        expectedFieldGeneration: Int,
        exhaustedTicket: InlineSuggestionTicket,
        context: String,
        priorChain: TypeThroughFieldChain,
        afterUserTyped grapheme: String,
        revealNotBefore: Date
    ) {
        guard speculativeChain === chain,
              scheduleRevision == expectedRevision,
              replyLabFieldGeneration == expectedFieldGeneration else {
            return
        }
        speculativeChain = nil
        ServedConfiguration.adopt(response)
        guard Self.suggestionsActiveInDefaults(),
              !state.isVisible,
              bufferedReveal == nil,
              let liveClient = activeClient(),
              !stopForSecureInput(liveClient) else {
            return
        }
        let field = fieldSnapshot(liveClient)
        guard field.bundleIdentifier == exhaustedTicket.bundleIdentifier,
              field.selection.location != NSNotFound,
              field.selection.length == 0 else {
            return
        }
        let liveContext = contextBeforeCaret(liveClient, selection: field.selection)
        let liveTicket = ticket(context: liveContext, field: field)
        let now = Date()
        let fieldMatches = liveTicket.matchesFieldState(of: exhaustedTicket)
        let settlingCalmHost = !fieldMatches
            && usesCalmReveal(for: field.bundleIdentifier)
            && now < revealNotBefore
            && priorChain.containsFieldState(matching: liveTicket)
        guard fieldMatches || settlingCalmHost else {
            return
        }
        guard SuggestionActivationPolicy.isAtGrowingEdge(
            trailingTextAfterCaret: trailingTextAfterCaret(liveClient, selection: field.selection)
        ) else {
            return
        }
        let fallbackToSchedule = {
            guard fieldMatches, self.scheduleRevision == expectedRevision else { return }
            self.scheduleSuggestion(for: liveClient, afterUserTyped: grapheme)
        }
        switch response.outcome {
        case .suggestion:
            guard let suggestion = response.suggestion, !suggestion.isEmpty else {
                fallbackToSchedule()
                return
            }
            let text = suggestion.first?.isWhitespace == true ? suggestion : " " + suggestion
            presentCachedContinuation(
                text,
                response: response,
                client: liveClient,
                expected: exhaustedTicket,
                context: context,
                priorChain: priorChain,
                afterUserTyped: grapheme,
                revealNotBefore: revealNotBefore,
                now: now,
                forceBuffer: !fieldMatches,
                fallbackToScheduleOnNonGrowingEdge: false
            )
        case .unavailable:
            Self.summonBrainIfNeeded()
            fallbackToSchedule()
        case .error, .timeout, .invalidRequest:
            GhostStats.recordFailure(response.outcome)
            fallbackToSchedule()
        case .silence:
            guard fieldMatches, scheduleRevision == expectedRevision else { return }
            let boundary = Self.opportunityBoundary(
                context: liveContext,
                allowsPunctuation: Self.requestsAfterPunctuation,
                allowsMidWordContinuation: false
            )
            let receipt = GhostDecisionReceipt(response)
            if boundary != nil,
               ServedConfiguration.cloudPauseEnabled,
               CloudPausePolicy.shouldEscalateAfterTier1Silence(reason: receipt.reason) {
                schedulePauseEscalationIfEligible(
                    expectedRevision: expectedRevision,
                    expectedBundle: exhaustedTicket.bundleIdentifier,
                    expectedContext: liveContext,
                    boundary: boundary,
                    receiptReason: receipt.reason
                )
            } else if chain.key.contextFingerprint != liveTicket.contextFingerprint {
                scheduleSuggestion(for: liveClient, afterUserTyped: grapheme)
            }
        case .recorded:
            break
        }
    }

    /// Routes a completed speculative continuation through normal flow-reveal
    /// timing when the writer types the last character of the ghost it
    /// continues.
    private func presentCachedContinuation(
        _ text: String,
        response: GhostBrainResponse,
        client: IMKTextInput,
        expected: InlineSuggestionTicket,
        context: String,
        priorChain: TypeThroughFieldChain,
        afterUserTyped grapheme: String,
        revealNotBefore providedRevealNotBefore: Date? = nil,
        now providedNow: Date? = nil,
        forceBuffer: Bool = false,
        fallbackToScheduleOnNonGrowingEdge: Bool = true
    ) {
        guard !stopForSecureInput(client) else { return }
        guard SuggestionActivationPolicy.isAtGrowingEdge(
            trailingTextAfterCaret: trailingTextAfterCaret(client)
        ) else {
            if fallbackToScheduleOnNonGrowingEdge {
                scheduleSuggestion(for: client, afterUserTyped: grapheme)
            }
            return
        }
        let revealNotBefore = providedRevealNotBefore ?? typingRevealNotBefore(
            afterUserTyped: grapheme,
            bundleIdentifier: expected.bundleIdentifier,
            chained: false
        )
        let now = providedNow ?? Date()
        cancelPendingWork()
        let continuationTicket = InlineSuggestionTicket(
            clientIdentifier: expected.clientIdentifier,
            bundleIdentifier: expected.bundleIdentifier,
            contextFingerprint: expected.contextFingerprint,
            selectionLocation: expected.selectionLocation,
            selectionLength: 0,
            requestIdentifier: scheduleRevision
        )
        ServedConfiguration.adopt(response)
        let provenance = GhostProvenance(receipt: response, hostBundleIdentifier: expected.bundleIdentifier)
        apply(state.reduce(.awaitSuggestion(continuationTicket)), to: client)
        if forceBuffer || now < revealNotBefore {
            bufferReveal(
                text,
                ticket: continuationTicket,
                until: revealNotBefore,
                provenance: provenance
            )
            Self.chainLogger.info("chain-prefetch hit=true trigger=type-through")
            return
        }
        presentedProvenance = (continuationTicket, provenance)
        apply(state.reduce(.present(text, continuationTicket)), to: client)
        guard state.visibleTicket == continuationTicket else { return }
        typeThroughChain = priorChain
        typeThroughChain.append(.init(ticket: continuationTicket, context: context))
        visibleOrigin = nil
        cancelCloudPauseWork(cancelInFlight: true)
        Self.chainLogger.info("chain-prefetch hit=true trigger=type-through")
    }

    /// With one word or less left and no local model request in flight or
    /// scheduled, ask for what follows the ghost so exhausting it can buffer
    /// the next words without waiting on inference.
    private func prefetchContinuationIfRemainderShort(
        bundleIdentifier: String,
        context: String,
        selectionLocation: Int
    ) {
        guard state.isVisible,
              inFlightModelRevision == nil,
              pendingScheduleRevision == nil else { return }
        let words = state.visibleText.split(whereSeparator: \Character.isWhitespace).count
        guard words <= 1 else { return }
        prefetchChainedContinuationIfEligible(
            bundleIdentifier: bundleIdentifier,
            beforeAccept: context,
            accepted: "",
            remainder: state.visibleText,
            selectionLocation: selectionLocation
        )
    }

    /// Speculatively computes chunk N+1 while the writer is stepping through
    /// chunk N (after a Tab accept, once a chained final settles, or when
    /// typing through a visible ghost leaves at most one word remaining).
    /// Respects the helper's single-slot invariant: skipped whenever a local
    /// model request is already in flight or scheduled, and cancelled if
    /// typing diverges away from the projected context.
    private func prefetchChainedContinuationIfEligible(
        bundleIdentifier: String,
        beforeAccept: String,
        accepted: String,
        remainder: String,
        selectionLocation: Int
    ) {
        guard Self.chainsAfterAccept,
              !beforeAccept.isEmpty,
              inFlightModelRevision == nil,
              pendingScheduleRevision == nil else { return }
        let projected = SpeculativeChainKey.projectedContext(
            beforeAccept: beforeAccept,
            accepted: accepted,
            remainder: remainder,
            utf16Limit: Self.contextLimit,
            selectionLocation: selectionLocation
        )
        guard RawContinuationPrompt.endsAtRequestBoundary(
            projected,
            allowingPunctuation: Self.requestsAfterPunctuation
        ) else { return }
        let key = SpeculativeChainKey(
            clientIdentifier: suggestionSessionIdentifier,
            bundleIdentifier: bundleIdentifier,
            context: projected
        )
        if speculativeChain?.key == key { return }
        cancelSpeculativeChain()
        let bundle = bundleIdentifier.isEmpty ? nil : bundleIdentifier
        let fieldSessionIdentifier = suggestionSessionIdentifier
        let experimentArm = h01SessionArm()?.rawValue
        let localHandler = localCompletionForTesting
        let stateBox = SpeculativeChainState(key: key)
        stateBox.task = Task<GhostBrainResponse, Never> { [weak self, weak stateBox] in
            let onPartial: @Sendable (GhostBrainResponse) -> Void = { [weak stateBox] partial in
                Task { @MainActor [weak stateBox] in
                    guard let stateBox else { return }
                    stateBox.latestPartial = partial
                    stateBox.onPartial?(partial)
                }
            }
            let response: GhostBrainResponse
            if let localHandler {
                response = await localHandler(projected, bundle, fieldSessionIdentifier, experimentArm, nil, onPartial)
            } else {
                response = await GhostBrainClient.complete(
                    context: projected,
                    app: bundle,
                    fieldSessionIdentifier: fieldSessionIdentifier,
                    experimentArm: experimentArm,
                    onPartial: onPartial
                )
            }
            let box = stateBox
            await MainActor.run { [weak self] in
                let onComplete = box?.onComplete
                box?.onComplete = nil
                if !Task.isCancelled {
                    box?.completedResponse = response
                }
                box?.task = nil
                if !Task.isCancelled {
                    onComplete?(response)
                    self?.onSpeculativeChainCompletedForTesting?()
                }
            }
            return response
        }
        speculativeChain = stateBox
    }

    /// The reward for a correct ghost used to be silence: accepting its last
    /// word left the caret at a word boundary with nothing scheduled until
    /// the next keystroke. When the profile chains, we first consume any
    /// matching speculative prefetch (0 ms inference wait); otherwise, in
    /// Chromium/Electron hosts we launch inference immediately in parallel
    /// with the host's caret-settle window instead of sleeping before even
    /// sending the request.
    private func chainAfterAcceptIfConsumed(
        _ client: IMKTextInput,
        bundleIdentifier: String,
        beforeAccept: String,
        accepted: String,
        selectionLocation: Int
    ) {
        guard Self.chainsAfterAccept, !state.isVisible else { return }
        let projected = SpeculativeChainKey.projectedContext(
            beforeAccept: beforeAccept,
            accepted: accepted,
            remainder: "",
            utf16Limit: Self.contextLimit,
            selectionLocation: selectionLocation
        )
        let expectedKey = SpeculativeChainKey(
            clientIdentifier: suggestionSessionIdentifier,
            bundleIdentifier: bundleIdentifier,
            context: projected
        )
        if let hit = speculativeChain, hit.key == expectedKey {
            hit.onComplete = nil
            speculativeChain = nil
            presentSpeculativeOrOverlappedChain(
                client: client,
                bundleIdentifier: bundleIdentifier,
                expectedKey: expectedKey,
                prefetched: hit,
                projectedContext: projected,
                preAcceptContext: beforeAccept
            )
            return
        }
        cancelSpeculativeChain()
        if usesCalmReveal(for: bundleIdentifier),
           !beforeAccept.isEmpty,
           RawContinuationPrompt.endsAtRequestBoundary(
               projected,
               allowingPunctuation: Self.requestsAfterPunctuation
           ) {
            let bundle = bundleIdentifier.isEmpty ? nil : bundleIdentifier
            let fieldSessionIdentifier = suggestionSessionIdentifier
            let experimentArm = h01SessionArm()?.rawValue
            let localHandler = localCompletionForTesting
            let stateBox = SpeculativeChainState(key: expectedKey)
            stateBox.task = Task<GhostBrainResponse, Never> { [weak stateBox] in
                let onPartial: @Sendable (GhostBrainResponse) -> Void = { [weak stateBox] partial in
                    Task { @MainActor [weak stateBox] in
                        guard let stateBox else { return }
                        stateBox.latestPartial = partial
                        stateBox.onPartial?(partial)
                    }
                }
                let response: GhostBrainResponse
                if let localHandler {
                    response = await localHandler(projected, bundle, fieldSessionIdentifier, experimentArm, nil, onPartial)
                } else {
                    response = await GhostBrainClient.complete(
                        context: projected,
                        app: bundle,
                        fieldSessionIdentifier: fieldSessionIdentifier,
                        experimentArm: experimentArm,
                        onPartial: onPartial
                    )
                }
                let box = stateBox
                await MainActor.run {
                    if !Task.isCancelled {
                        box?.completedResponse = response
                    }
                    box?.task = nil
                }
                return response
            }
            presentSpeculativeOrOverlappedChain(
                client: client,
                bundleIdentifier: bundleIdentifier,
                expectedKey: expectedKey,
                prefetched: stateBox,
                projectedContext: projected,
                preAcceptContext: beforeAccept
            )
            return
        }
        scheduleSuggestion(for: client, afterUserTyped: " ", chained: true, expectedBundle: bundleIdentifier)
        pendingChainedRevision = scheduleRevision
    }

    /// Presents a speculatively prefetched (or settle-overlapped) chained
    /// continuation once the host field has settled, verifying live caret,
    /// secure-input, fingerprint, and growing-edge invariants before touching
    /// marked text. Uses adaptive settle polling in Chromium/Electron (first
    /// check at 40 ms instead of a blind 90 ms stall, retrying up to 130 ms
    /// while the pre-accept context is still settling) and streams partials as
    /// soon as the field settles.
    private func presentSpeculativeOrOverlappedChain(
        client: IMKTextInput,
        bundleIdentifier: String,
        expectedKey: SpeculativeChainKey,
        prefetched: SpeculativeChainState,
        projectedContext: String,
        preAcceptContext: String,
        revealNotBefore: Date = .distantPast,
        holdTabWhilePending: Bool = true,
        fallbackAfterUserTyped: String = " "
    ) {
        lastScheduledContextTail = String(projectedContext.suffix(Self.contextLimit))
        cancelPendingWork(preservingSpeculativeChain: false)
        scheduleRevision += 1
        let revision = scheduleRevision
        pendingChainedRevision = holdTabWhilePending ? revision : nil
        let settleBeforeReading = usesCalmReveal(for: bundleIdentifier)
        let preAcceptFingerprint: UInt64? = preAcceptContext.isEmpty
            ? nil
            : InlineSuggestionTicket.fingerprint(preAcceptContext)
        inFlightModelRevision = revision
        modelTask = Task { @MainActor [weak self] in
            defer {
                prefetched.onPartial = nil
                if let self, self.pendingChainedRevision == revision {
                    self.pendingChainedRevision = nil
                }
                if let self, self.inFlightModelRevision == revision {
                    self.inFlightModelRevision = nil
                }
            }
            let settledField: FieldSnapshot
            let settledContext: String
            if settleBeforeReading {
                var matched: (FieldSnapshot, String)?
                var drifted = false
                for interval in SuggestionRevealDelayPolicy.calmChainSettleIntervalsNanoseconds {
                    try? await Task.sleep(nanoseconds: interval)
                    guard !Task.isCancelled,
                          let self,
                          self.scheduleRevision == revision,
                          let liveClient = self.activeClient(),
                          !self.stopForSecureInput(liveClient) else {
                        prefetched.task?.cancel()
                        Self.chainLogger.info("chain-bailed reason=superseded")
                        return
                    }
                    let field = self.fieldSnapshot(liveClient)
                    guard field.bundleIdentifier == bundleIdentifier,
                          field.selection.location != NSNotFound,
                          field.selection.length == 0 else {
                        prefetched.task?.cancel()
                        Self.chainLogger.info("chain-bailed reason=selection")
                        return
                    }
                    let liveContext = self.contextBeforeCaret(liveClient, selection: field.selection)
                    let verdict = SpeculativeChainKey.settleVerdict(
                        liveFingerprint: InlineSuggestionTicket.fingerprint(liveContext),
                        expectedFingerprint: expectedKey.contextFingerprint,
                        preAcceptFingerprint: preAcceptFingerprint
                    )
                    switch verdict {
                    case .settled:
                        matched = (field, liveContext)
                    case .stillSettling:
                        continue
                    case .drifted:
                        drifted = true
                    }
                    break
                }
                guard let self,
                      !Task.isCancelled,
                      self.scheduleRevision == revision,
                      let liveClient = self.activeClient(),
                      !self.stopForSecureInput(liveClient) else {
                    prefetched.task?.cancel()
                    Self.chainLogger.info("chain-bailed reason=superseded")
                    return
                }
                guard let (field, liveContext) = matched, !drifted else {
                    prefetched.task?.cancel()
                    Self.chainLogger.info("chain-bailed reason=context-drift")
                    self.scheduleSuggestion(
                        for: liveClient,
                        afterUserTyped: fallbackAfterUserTyped,
                        chained: holdTabWhilePending,
                        expectedBundle: bundleIdentifier
                    )
                    if holdTabWhilePending {
                        self.pendingChainedRevision = self.scheduleRevision
                    }
                    return
                }
                settledField = field
                settledContext = liveContext
            } else {
                guard !Task.isCancelled,
                      let self,
                      self.scheduleRevision == revision,
                      let liveClient = self.activeClient(),
                      !self.stopForSecureInput(liveClient) else {
                    prefetched.task?.cancel()
                    Self.chainLogger.info("chain-bailed reason=superseded")
                    return
                }
                let field = self.fieldSnapshot(liveClient)
                guard field.bundleIdentifier == bundleIdentifier,
                      field.selection.location != NSNotFound,
                      field.selection.length == 0 else {
                    prefetched.task?.cancel()
                    Self.chainLogger.info("chain-bailed reason=selection")
                    return
                }
                let liveContext = self.contextBeforeCaret(liveClient, selection: field.selection)
                guard InlineSuggestionTicket.fingerprint(liveContext) == expectedKey.contextFingerprint else {
                    prefetched.task?.cancel()
                    Self.chainLogger.info("chain-bailed reason=context-drift")
                    self.scheduleSuggestion(
                        for: liveClient,
                        afterUserTyped: fallbackAfterUserTyped,
                        chained: holdTabWhilePending,
                        expectedBundle: bundleIdentifier
                    )
                    if holdTabWhilePending {
                        self.pendingChainedRevision = self.scheduleRevision
                    }
                    return
                }
                settledField = field
                settledContext = liveContext
            }
            guard let self, let liveClient = self.activeClient() else {
                prefetched.task?.cancel()
                return
            }
            let trailingText = self.trailingTextAfterCaret(liveClient, selection: settledField.selection)
            let requestTicket = self.ticket(context: settledContext, field: settledField)
            _ = self.openOpportunity(ticket: requestTicket, context: settledContext, field: settledField)
            guard SuggestionActivationPolicy.allowsSuggestions(
                afterUserTyped: self.typedFallback,
                trailingTextAfterCaret: trailingText
            ) else {
                prefetched.task?.cancel()
                Self.chainLogger.info(
                    "chain-bailed reason=activation trailingChars=\(trailingText.count, privacy: .public)"
                )
                self.endOpenOpportunity(.notAtGrowingEdge, ticket: requestTicket)
                self.dismiss(liveClient, reason: .fieldDrift)
                return
            }
            self.apply(self.state.reduce(.awaitSuggestion(requestTicket)), to: liveClient)

            let wasAlreadyReady = prefetched.completedResponse != nil
            let result: GhostBrainResponse
            if let completedResponse = prefetched.completedResponse {
                result = completedResponse
            } else {
                // Stream any partial that already landed or lands before the
                // final response so fast Tab-chains reveal word 1 immediately.
                if let partial = prefetched.latestPartial,
                   let text = partial.suggestion,
                   !text.isEmpty {
                    ServedConfiguration.adopt(partial)
                    self.present(
                        text,
                        ticket: requestTicket,
                        revealNotBefore: revealNotBefore,
                        provenance: GhostProvenance(receipt: partial, hostBundleIdentifier: bundleIdentifier)
                    )
                }
                prefetched.onPartial = { [weak self] partial in
                    guard let self,
                          self.scheduleRevision == revision,
                          let text = partial.suggestion,
                          !text.isEmpty else { return }
                    ServedConfiguration.adopt(partial)
                    self.present(
                        text,
                        ticket: requestTicket,
                        revealNotBefore: revealNotBefore,
                        provenance: GhostProvenance(receipt: partial, hostBundleIdentifier: bundleIdentifier)
                    )
                }
                guard let prefetchedTask = prefetched.task else { return }
                result = await withTaskCancellationHandler {
                    await prefetchedTask.value
                } onCancel: {
                    prefetchedTask.cancel()
                }
            }
            prefetched.onPartial = nil
            if self.inFlightModelRevision == revision {
                self.inFlightModelRevision = nil
            }
            guard !Task.isCancelled,
                  self.scheduleRevision == revision,
                  let liveClientAfter = self.activeClient(),
                  !self.stopForSecureInput(liveClientAfter) else {
                self.endOpenOpportunity(.supersededByTyping, ticket: requestTicket, deadlineMissed: true)
                Self.chainLogger.info("chain-bailed reason=superseded")
                return
            }
            ServedConfiguration.adopt(result)
            Self.chainLogger.info(
                "chain-prefetch hit=true readyBeforeConsume=\(wasAlreadyReady, privacy: .public)"
            )
            let receipt = GhostDecisionReceipt(result)
            switch result.outcome {
            case .suggestion:
                if let text = result.suggestion, !text.isEmpty {
                    self.present(
                        text,
                        ticket: requestTicket,
                        revealNotBefore: revealNotBefore,
                        provenance: GhostProvenance(receipt: result, hostBundleIdentifier: bundleIdentifier),
                        isChainedFinal: holdTabWhilePending
                    )
                } else {
                    self.endOpenOpportunity(.emptyOutput, ticket: requestTicket, receipt: receipt)
                    self.settle(ticket: requestTicket)
                }
            case .unavailable:
                self.endOpenOpportunity(.runtimeUnavailable, ticket: requestTicket, receipt: receipt)
                self.settle(ticket: requestTicket)
                Self.summonBrainIfNeeded()
            case .error, .timeout, .invalidRequest:
                self.endOpenOpportunity(
                    result.outcome == .timeout ? .timeout : .protocolError,
                    ticket: requestTicket,
                    receipt: receipt
                )
                self.settle(ticket: requestTicket)
                GhostStats.recordFailure(result.outcome)
            case .silence, .recorded:
                self.endOpenOpportunity(.noSuggestion, ticket: requestTicket, receipt: receipt)
                self.settle(ticket: requestTicket)
                if result.outcome == .silence {
                    self.schedulePauseEscalationIfEligible(
                        expectedRevision: revision,
                        expectedBundle: bundleIdentifier,
                        expectedContext: settledContext,
                        boundary: Self.opportunityBoundary(
                            context: settledContext,
                            allowsPunctuation: Self.requestsAfterPunctuation,
                            allowsMidWordContinuation: false
                        ),
                        receiptReason: receipt.reason
                    )
                }
            }
        }
    }

    /// True while the request a consumed accept chained is still actively in
    /// flight. Cleared on every completion/bail/cancellation so an ordinary
    /// Tab is never held after a chain settles.
    private func awaitingChainedGhost() -> Bool {
        guard Self.chainsAfterAccept,
              let chained = pendingChainedRevision,
              chained == scheduleRevision else { return false }
        return true
    }

    private func acceptAllSuggestion(
        _ client: IMKTextInput,
        observation: InsertionObservation
    ) -> Bool {
        guard canAcceptSuggestion(in: client) else {
            dismiss(client, reason: .fieldDrift)
            return false
        }
        let match = matchingVisibleState(for: client)
        let replyWasVisible = visibleReplyLabReply
        cancelPendingWork(preservingSpeculativeChain: true)
        let effects = state.reduce(.acceptAll(
            current: match?.ticket,
            appendsSeparator: Self.chainsAfterAccept
        ))
        guard case let .insert(accepted)? = effects.first(where: {
            if case .insert = $0 { return true }
            return false
        }) else {
            cancelSpeculativeChain()
            pendingCloseReason = .fieldDrift
            apply(effects, to: client)
            return false
        }
        visibleOrigin = nil
        pendingCloseReason = .accepted
        apply(effects, to: client)
        appendFallback(accepted, for: client)
        capturePersonalHistory(
            accepted,
            source: .acceptedSuggestion,
            client: client,
            secureInput: IsSecureEventInputEnabled(),
            observation: observation
        )
        GhostStats.recordAccepted(accepted)
        if let reply = replyWasVisible {
            reportCloudReplyOutcome(
                .acceptedAll,
                replyID: reply.replyID,
                acceptedCharacters: accepted.count,
                shownAt: reply.shownAt
            )
            noteReplyLabAccepted(reply.replyID)
        }
        GhostOutcomeLedger.noteAccepted(
            accepted,
            kind: .all,
            remainderVisible: state.isVisible
        )
        chainAfterAcceptIfConsumed(
            client,
            bundleIdentifier: observation.bundle,
            beforeAccept: match?.context ?? "",
            accepted: accepted,
            selectionLocation: match?.ticket.selectionLocation ?? -1
        )
        return true
    }

    private func capturePersonalHistory(
        _ text: String,
        source: PersonalHistoryEventSource,
        client: IMKTextInput,
        secureInput: Bool,
        observation: InsertionObservation?
    ) {
        let bundle = observation?.bundle ?? client.bundleIdentifier()
        guard let permit = personalHistoryCapture.permit(
            appBundleIdentifier: bundle,
            secureInput: secureInput
        ) else {
            invalidateHistoryContinuity()
            return
        }
        let observed = observation ?? InsertionObservation(
            bundle: permit.appBundleIdentifier,
            selection: client.selectedRange()
        )
        guard prepareHistoryInsertion(text, observation: observed) else { return }
        if source == .typed {
            let cloudPauseActive = ServedConfiguration.cloudPauseEnabled
                && Self.suggestionsActiveInDefaults()
            if cloudPauseActive, !historySegmentCheckedLiveContext {
                historySegmentCheckedLiveContext = true
                // Read live context ONCE on the first typed character of each
                // new history segment (at the pre-insert caret in `observed`,
                // avoiding an extra selectedRange() IPC call and staying
                // consistent across sync and async hosts). Seeding the current
                // line holds edits resumed inside an existing `@@` command
                // after Backspace, clicks, or arrow keys without per-keystroke
                // live reads.
                if let liveBefore = Self.readableReplyLabContext(
                    isSecureInput: secureInput,
                    selection: observed.selection,
                    readSubstring: { client.attributedSubstring(from: $0)?.string }
                ), !liveBefore.isEmpty {
                    let ns = liveBefore as NSString
                    let lastNewline = ns.rangeOfCharacter(from: .newlines, options: .backwards)
                    historySegmentLinePrefix = lastNewline.location == NSNotFound
                        ? liveBefore
                        : ns.substring(from: NSMaxRange(lastNewline))
                }
            }
            if text.rangeOfCharacter(from: .newlines) != nil {
                historySegmentLinePrefix = ""
                let ns = text as NSString
                let lastNewline = ns.rangeOfCharacter(from: .newlines, options: .backwards)
                historySegmentTyped = lastNewline.location == NSNotFound
                    ? ""
                    : ns.substring(from: NSMaxRange(lastNewline))
            } else {
                historySegmentTyped += text
                if historySegmentTyped.utf16.count > Self.contextLimit {
                    historySegmentLinePrefix = ""
                    let ns = historySegmentTyped as NSString
                    historySegmentTyped = ns.substring(from: ns.length - Self.contextLimit)
                }
            }
            let combinedLine = historySegmentLinePrefix.isEmpty
                ? historySegmentTyped
                : historySegmentLinePrefix + historySegmentTyped
            let pendingSuffix = Self.pendingInstructedReplyCommandSuffix(combinedLine)
            if cloudPauseActive, let pendingSuffix {
                if heldHistorySegment?.id != historySegmentIdentifier {
                    discardHeldHistoryCommandSuffix()
                    personalHistoryCapture.holdSegment(sessionIdentifier: historySegmentIdentifier)
                }
                heldHistorySegment = (id: historySegmentIdentifier, commandSuffix: pendingSuffix)
            } else if heldHistorySegment != nil {
                if pendingSuffix == nil {
                    // Writer turned the pending prefix into ordinary text
                    // (e.g. non-letter after `@@`, second `@@`, newline, or
                    // past the instruction limit): release normally.
                    releaseHistorySegmentHold()
                } else {
                    // Cloud Pause or suggestions turned off mid-command: drop
                    // the half-typed command suffix rather than flushing it,
                    // and start a fresh segment so later typing is never joined
                    // across the discarded command.
                    discardHeldHistoryCommandSuffix()
                    historySegmentIdentifier = UUID().uuidString
                    historySegmentCheckedLiveContext = false
                    historySegmentLinePrefix = ""
                    historySegmentTyped = text
                }
            }
        }
        personalHistoryCapture.record(
            text: text,
            source: source,
            sessionIdentifier: historySegmentIdentifier,
            permit: permit
        )
    }

    // MARK: - Tickets and context

    /// One read of the client's cursor and identity, shared by everything
    /// that needs it within a single synchronous turn.
    ///
    /// Every `selectedRange()` / `bundleIdentifier()` is a cross-process call
    /// into the app being typed into, made on the same main thread that has to
    /// service the next keystroke — and `contextBeforeCaret`,
    /// ticket construction and `trailingTextAfterCaret` each used to make
    /// those calls independently, so one `present()` paid for three
    /// `selectedRange()` round trips and `updateSuggestion` for four. The
    /// client cannot change underneath us mid-turn, so reading once is exactly
    /// equivalent and materially cheaper — most of all in Electron hosts,
    /// whose own main thread is often already busy.
    struct FieldSnapshot {
        let selection: NSRange
        let bundleIdentifier: String
    }

    private func fieldSnapshot(_ client: IMKTextInput) -> FieldSnapshot {
        // Secure Event Input first, before any read. The readers below checked
        // this before touching the client at all, and routing them through a
        // snapshot must not quietly invert that ordering: in a password field
        // Tilde reads nothing, not even the caret or the host identity.
        guard !IsSecureEventInputEnabled() else {
            return FieldSnapshot(selection: Self.unset, bundleIdentifier: "")
        }
        return FieldSnapshot(
            selection: client.selectedRange(),
            bundleIdentifier: client.bundleIdentifier() ?? ""
        )
    }

    private func ticket(context: String, field: FieldSnapshot) -> InlineSuggestionTicket {
        InlineSuggestionTicket(
            clientIdentifier: suggestionSessionIdentifier,
            bundleIdentifier: field.bundleIdentifier,
            contextFingerprint: InlineSuggestionTicket.fingerprint(context),
            selectionLocation: field.selection.location == NSNotFound ? -1 : field.selection.location,
            selectionLength: field.selection.length == NSNotFound ? -1 : field.selection.length,
            requestIdentifier: scheduleRevision
        )
    }

    /// Re-read the bounded context on acceptance so a same-range field change
    /// cannot commit a stale suggestion. For Chromium/Electron hosts (`usesCalmReveal`),
    /// a live field that still shows one of the last states this ghost's own
    /// type-through chain produced is treated as still settling; native hosts
    /// require an exact match.
    private func matchingVisibleState(
        for client: IMKTextInput
    ) -> (ticket: InlineSuggestionTicket, context: String)? {
        guard let visible = state.visibleTicket else { return nil }
        let field = fieldSnapshot(client)
        let context = contextBeforeCaret(client, selection: field.selection)
        let current = ticket(context: context, field: field)
        let toleratesSettling = usesCalmReveal(for: field.bundleIdentifier)
        guard let entry = typeThroughChain.resolve(
            live: current,
            liveContext: context,
            visible: visible,
            toleratesSettling: toleratesSettling
        ).entry else { return nil }
        return (visible, entry.context)
    }

    /// The live context and caret, for keys that arrive with no ghost.
    private func liveContextAndCaret(_ client: IMKTextInput) -> (context: String, selectionLocation: Int)? {
        let field = fieldSnapshot(client)
        guard field.selection.location != NSNotFound, field.selection.length == 0 else { return nil }
        return (contextBeforeCaret(client, selection: field.selection), field.selection.location)
    }

    private func contextBeforeCaret(_ client: IMKTextInput) -> String {
        guard !IsSecureEventInputEnabled() else { return "" }
        return contextBeforeCaret(client, selection: client.selectedRange())
    }

    /// Takes the caret alone, never a whole `FieldSnapshot`: this reader has no
    /// use for the bundle identifier, and making it demand one would add a
    /// cross-process call per keystroke rather than remove one.
    private func contextBeforeCaret(_ client: IMKTextInput, selection: NSRange) -> String {
        guard !IsSecureEventInputEnabled() else { return "" }
        guard selection.location != NSNotFound, selection.length == 0 else { return "" }
        if selection.location > 0 {
            // Quantized start: once the field is past the limit, a window
            // that slides one character per keystroke moves every byte of
            // the prompt behind the scaffold and defeats the helper's
            // prompt-cache reuse for the rest of the session. The window is
            // never longer than the limit and never more than one quantum
            // shorter.
            let start = RawContinuationPrompt.stableWindowStart(
                end: selection.location,
                limit: Self.contextLimit
            )
            let range = NSRange(location: start, length: selection.location - start)
            if let text = client.attributedSubstring(from: range)?.string, !text.isEmpty {
                return text
            }
        }
        return fallbackOwner(for: client) == fallbackOwner ? typedFallback : ""
    }

    private func trailingTextAfterCaret(_ client: IMKTextInput) -> String {
        guard !IsSecureEventInputEnabled() else { return "" }
        return trailingTextAfterCaret(client, selection: client.selectedRange())
    }

    private func trailingTextAfterCaret(_ client: IMKTextInput, selection: NSRange) -> String {
        guard !IsSecureEventInputEnabled() else { return "" }
        guard let range = Self.trailingContextRange(
            selection: selection,
            markedRange: client.markedRange(),
            documentLength: client.length()
        ) else {
            return ""
        }
        return client.attributedSubstring(from: range)?.string ?? ""
    }

    private func canAcceptSuggestion(in client: IMKTextInput) -> Bool {
        SuggestionActivationPolicy.isAtGrowingEdge(
            trailingTextAfterCaret: trailingTextAfterCaret(client)
        )
    }

    // MARK: - Suggestion paths

    private func typingRevealNotBefore(
        afterUserTyped grapheme: String,
        bundleIdentifier: String,
        chained: Bool = false
    ) -> Date {
        let calm = usesCalmReveal(for: bundleIdentifier)
        let timing = SuggestionRevealDelayPolicy.schedule(
            afterUserTyped: grapheme,
            calmMarkedText: calm,
            chained: chained,
            calm: Self.calmRevealDelays,
            flow: Self.flowReveal,
            cadence: Self.cadence,
            refractory: refractory
        )
        return Date().addingTimeInterval(
            Double(timing.revealDelayNanoseconds) / 1_000_000_000
        )
    }

    private func scheduleSuggestion(
        for client: IMKTextInput,
        afterUserTyped grapheme: String,
        chained: Bool = false,
        expectedBundle providedBundle: String? = nil,
        preservingSpeculativeChain: Bool = false
    ) {
        cancelPendingWork(
            preservingSpeculativeChain: preservingSpeculativeChain,
            preservingInFlightCloudPause: !chained
        )
        scheduleRevision += 1
        let revision = scheduleRevision
        let expectedBundle = providedBundle ?? fallbackOwner?.bundle ?? client.bundleIdentifier() ?? ""
        let calm = usesCalmReveal(for: expectedBundle)
        let revealNotBefore = typingRevealNotBefore(
            afterUserTyped: grapheme,
            bundleIdentifier: expectedBundle,
            chained: chained
        )
        guard scheduleRevision == revision else { return }
        let settleBeforeReading = chained && calm
        pendingScheduleRevision = revision
        scheduleTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.pendingScheduleRevision == revision {
                    self.pendingScheduleRevision = nil
                    self.scheduleTask = nil
                }
            }
            if settleBeforeReading {
                try? await Task.sleep(nanoseconds: Self.chainedCalmSettleNanoseconds)
            }
            guard !Task.isCancelled,
                  let self,
                  self.scheduleRevision == revision,
                  let liveClient = self.activeClient() else {
                if chained { Self.chainLogger.info("chain-bailed reason=superseded") }
                if let self, self.pendingChainedRevision == revision {
                    self.pendingChainedRevision = nil
                }
                return
            }
            let field = self.fieldSnapshot(liveClient)
            guard field.bundleIdentifier == expectedBundle else {
                if chained { Self.chainLogger.info("chain-bailed reason=superseded") }
                if self.pendingChainedRevision == revision { self.pendingChainedRevision = nil }
                return
            }
            self.updateSuggestion(for: liveClient, field: field, revealNotBefore: revealNotBefore)
        }
    }

    /// Whether the current schedule is the one a consumed accept chained.
    private var isChainedSchedule: Bool {
        pendingChainedRevision == scheduleRevision
    }

    /// Whether `revision` is still the live schedule. A throttled request
    /// asks this after its wait: any keystroke, dismissal, or accept in the
    /// meantime has moved the revision on and already closed the opportunity.
    @MainActor
    private func isCurrentSchedule(_ revision: Int) -> Bool {
        scheduleRevision == revision
    }

    /// Chromium browsers and Electron apps render marked-text carets at the
    /// ghost's end. Their longer pause prevents visible caret ping-pong while
    /// keeping native editors on the near-instant path.
    private func usesCalmReveal(for bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        if let cached = calmRevealByBundle[bundleIdentifier] { return cached }
        let electronFramework = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .first?.bundleURL?
            .appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let electron = electronFramework.map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false
        let calm = SuggestionRevealDelayPolicy.requiresCalmMarkedText(
            bundleIdentifier: bundleIdentifier,
            hasElectronFramework: electron
        )
        calmRevealByBundle[bundleIdentifier] = calm
        return calm
    }

    private func updateSuggestion(
        for client: IMKTextInput,
        field providedField: FieldSnapshot? = nil,
        revealNotBefore: Date
    ) {
        guard !stopForSecureInput(client) else {
            if isChainedSchedule { pendingChainedRevision = nil }
            return
        }
        let field = providedField ?? fieldSnapshot(client)
        noteObservedBundle(field.bundleIdentifier)
        let selection = field.selection
        guard selection.location != NSNotFound, selection.length == 0 else {
            if isChainedSchedule {
                Self.chainLogger.info("chain-bailed reason=selection")
                pendingChainedRevision = nil
            }
            breakHistorySegment()
            dismiss(client, reason: .fieldDrift)
            resetFallback()
            return
        }
        let context = contextBeforeCaret(client, selection: field.selection)
        let contextTail = String(context.suffix(Self.contextLimit))
        if ContextResetDetector.isReset(previous: lastScheduledContextTail, current: contextTail) {
            bumpReplyLabFieldGeneration()
            cancelCloudPauseWork(cancelInFlight: true)
            notifyScreenMemory(.contentReset)
        }
        lastScheduledContextTail = contextTail
        let trailingText = trailingTextAfterCaret(client, selection: field.selection)
        let requestTicket = ticket(context: context, field: field)
        // A model request is the unit the flight recorder explains. A
        // dictionary-only pass under the caret runs no model and is recorded
        // only when it shows something.
        let boundary = Self.opportunityBoundary(
            context: context,
            allowsPunctuation: Self.requestsAfterPunctuation,
            allowsMidWordContinuation: Self.requestsMidWordContinuation
        )
        // Word and punctuation boundaries open their record now, so a host
        // that cannot render still ends it with a reason. A mid-word request
        // waits out the throttle first: only the request that actually
        // leaves is an opportunity, not every letter on the way there.
        let opportunityID = boundary != nil && boundary != .midWord
            ? openOpportunity(ticket: requestTicket, context: context, field: field)
            : nil
        guard SuggestionActivationPolicy.allowsSuggestions(
            afterUserTyped: typedFallback,
            trailingTextAfterCaret: trailingText
        ) else {
            if isChainedSchedule {
                Self.chainLogger.info(
                    "chain-bailed reason=activation trailingChars=\(trailingText.count, privacy: .public)"
                )
                pendingChainedRevision = nil
            }
            endOpenOpportunity(.notAtGrowingEdge, ticket: requestTicket)
            dismiss(client, reason: .fieldDrift)
            return
        }
        if isChainedSchedule {
            let tail = context.last.map { $0.isWhitespace ? "whitespace" : ($0.isLetter ? "letter" : "other") } ?? "empty"
            Self.chainLogger.info("chain-request tail=\(tail, privacy: .public)")
        }
        apply(state.reduce(.awaitSuggestion(requestTicket)), to: client)

        // Launch the async model request BEFORE the synchronous 3–5 ms
        // NSSpellChecker lookup so mid-word requests leave immediately; the
        // reducer is grow-only, so a model partial or final can still extend a
        // dictionary ghost cleanly regardless of arrival order.
        if let boundary {
            requestPhrase(
                bundleIdentifier: field.bundleIdentifier,
                context: context,
                field: field,
                ticket: requestTicket,
                revealNotBefore: revealNotBefore,
                boundary: boundary,
                opportunityID: opportunityID
            )
        } else if isChainedSchedule {
            pendingChainedRevision = nil
        }

        // Skip synchronous NSSpellChecker guesses when a mid-word LLM request
        // is already in flight: dictionary completions arrive in 3-5 ms and
        // occupy the grow-only slot, blocking context-aware model completions.
        if context.last?.isLetter == true, boundary != .midWord {
            let suffix = spellCheckerSuffix(for: context)
            // No model runs here, so the register is the host's own and
            // the source is the dictionary, never the base model's credit.
            let provenance = GhostProvenance(
                register: ContinuationRegister.from(bundleIdentifier: field.bundleIdentifier),
                source: .dictionary
            )
            Task { @MainActor [weak self] in
                self?.present(
                    suffix,
                    ticket: requestTicket,
                    revealNotBefore: revealNotBefore,
                    provenance: provenance
                )
            }
        }
    }

    /// The only synchronous predictor: one system completion lookup for a 3+
    /// letter partial word, run after the key callback has returned.
    private func spellCheckerSuffix(for context: String) -> String {
        let partial = RawContinuationPrompt.partialWord(in: context)
        guard partial.count >= RawContinuationPrompt.minimumMidWordPartialLetters else { return "" }
        let range = NSRange(location: 0, length: partial.utf16.count)
        let candidates = NSSpellChecker.shared.completions(
            forPartialWordRange: range,
            in: partial,
            language: "en",
            inSpellDocumentWithTag: 0
        ) ?? []
        return Self.dictionarySuffix(for: partial, candidates: candidates)
    }

    static func dictionarySuffix(for partial: String, candidates: [String]) -> String {
        guard partial.count >= RawContinuationPrompt.minimumMidWordPartialLetters else { return "" }
        let normalizedPartial = partial.lowercased()
        guard !candidates.contains(where: { $0.lowercased() == normalizedPartial }) else {
            return ""
        }
        guard let match = candidates.first(where: {
            $0.count > partial.count && $0.lowercased().hasPrefix(normalizedPartial)
        }) else { return "" }
        return String(match.dropFirst(partial.count))
    }

    /// The IME-to-app socket round trip, measured from this side.
    ///
    /// This was the one segment of the suggestion path with no timing
    /// anywhere — `script/latency_report.py`'s own docstring names it as the
    /// known gap. The app times from its side of the socket inward
    /// (`ghost-request-timing`), so the connect, the peer code-signature
    /// handshake, and the wire read on this side were invisible, and a
    /// regression in them could ship without tripping any budget.
    ///
    /// Cancelled requests are deliberately not recorded: the user typed past
    /// them, so their truncated durations would understate the real tail.
    ///
    /// Aggregate duration and a fixed outcome word only, never context and
    /// never a suggestion. `InlineGhostIME` does not depend on the app target
    /// and so cannot reach `DiagnosticsLog`; this goes to the same OSLog
    /// subsystem `slow-key` already writes to. Read it with:
    /// `log show --predicate 'subsystem == "bar.r3d.inputmethod.InlineGhost"'`
    private static func logRoundTrip(startedAt: TimeInterval, outcome: GhostBrainResponse.Outcome) {
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
        let milliseconds = Int((elapsed * 1_000).rounded())
        roundTripLogger.notice(
            "ghost-round-trip roundTripMilliseconds=\(milliseconds, privacy: .public) outcome=\(outcome.rawValue, privacy: .public)"
        )
    }

    /// One request to Tilde's app-owned model. A mid-word request waits out
    /// the served throttle first and opens its flight-recorder opportunity
    /// only if it survives the wait; the next keystroke moves the schedule
    /// on and the waiting request simply never leaves. Word and punctuation
    /// requests arrive with their opportunity already open.
    private func requestPhrase(
        bundleIdentifier: String,
        context: String,
        field: FieldSnapshot,
        ticket requestTicket: InlineSuggestionTicket,
        revealNotBefore: Date,
        boundary: TextFreeCursorBoundary,
        opportunityID openedOpportunityID: UUID?
    ) {
        let throttleNanoseconds = Self.requestThrottleNanoseconds(
            for: boundary,
            policy: ServedConfiguration.interaction,
            cadence: Self.cadence
        )
        let tail = String(context.suffix(Self.contextLimit))
        let bundle = bundleIdentifier.isEmpty ? nil : bundleIdentifier
        let fieldSessionIdentifier = requestTicket.clientIdentifier
        // After punctuation the ghost carries its own separator: the brain
        // strips leading whitespace on the wire, so the keyboard puts the
        // space back before the marked text. Accepting inserts it, and a
        // typed space consumes it as ordinary type-through.
        let separator = context.last.map(RawContinuationPrompt.requestPunctuation.contains) == true ? " " : ""
        // Session-pinned, and nil unless the H01 harness is explicitly on.
        let experimentArm = h01SessionArm()?.rawValue
        let localHandler = localCompletionForTesting
        // Enforce the helper's single-slot invariant: never run a local phrase
        // request concurrently with an in-flight speculative prefetch.
        if speculativeChain?.isInFlight == true {
            cancelSpeculativeChain()
        }
        let revision = scheduleRevision
        inFlightModelRevision = revision
        modelTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    if self?.pendingChainedRevision == revision {
                        self?.pendingChainedRevision = nil
                    }
                    if self?.inFlightModelRevision == revision {
                        self?.inFlightModelRevision = nil
                    }
                }
            }
            var opportunityID = openedOpportunityID
            if throttleNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: throttleNanoseconds)
                guard !Task.isCancelled,
                      await self?.isCurrentSchedule(revision) == true else { return }
            }
            if opportunityID == nil, boundary == .midWord {
                // A keystroke can land between the throttle check and this
                // hop; re-check on the actor so a cancelled request never
                // opens a record nothing will close, without aborting valid
                // mid-word requests in outcome-excluded apps.
                let checked: (stillCurrent: Bool, id: UUID?) = await MainActor.run {
                    guard let self, !Task.isCancelled, self.isCurrentSchedule(revision) else {
                        return (false, nil)
                    }
                    return (true, self.openOpportunity(ticket: requestTicket, context: context, field: field))
                }
                guard checked.stillCurrent else { return }
                opportunityID = checked.id
            }
            let startedAt = ProcessInfo.processInfo.systemUptime
            let onPartial: @Sendable (GhostBrainResponse) -> Void = { [weak self] partial in
                // Called on the socket worker; the ticket check in
                // `present` is what discards a partial that arrives late.
                let provenance = GhostProvenance(receipt: partial, hostBundleIdentifier: bundleIdentifier)
                Task { @MainActor [weak self] in
                    ServedConfiguration.adopt(partial)
                    self?.present(
                        separator + (partial.suggestion ?? ""),
                        ticket: requestTicket,
                        revealNotBefore: revealNotBefore,
                        provenance: provenance
                    )
                }
            }
            let result: GhostBrainResponse
            if let localHandler {
                result = await localHandler(
                    tail,
                    bundle,
                    fieldSessionIdentifier,
                    experimentArm,
                    opportunityID?.uuidString,
                    onPartial
                )
            } else {
                result = await GhostBrainClient.complete(
                    context: tail,
                    app: bundle,
                    fieldSessionIdentifier: fieldSessionIdentifier,
                    experimentArm: experimentArm,
                    opportunityID: opportunityID?.uuidString,
                    onPartial: onPartial
                )
            }
            await MainActor.run {
                if self?.inFlightModelRevision == revision {
                    self?.inFlightModelRevision = nil
                }
            }
            guard !Task.isCancelled else {
                // Superseded while in flight: the keystroke that cancelled us
                // may have run before this record existed, so close it here.
                await MainActor.run {
                    self?.endOpenOpportunity(.supersededByTyping, ticket: requestTicket, deadlineMissed: true)
                }
                return
            }
            Self.logRoundTrip(startedAt: startedAt, outcome: result.outcome)
            await MainActor.run { ServedConfiguration.adopt(result) }
            let receipt = GhostDecisionReceipt(result)
            switch result.outcome {
            case .suggestion:
                if let text = result.suggestion {
                    let chained = await MainActor.run { self?.pendingChainedRevision == revision }
                    await self?.present(
                        separator + text,
                        ticket: requestTicket,
                        revealNotBefore: revealNotBefore,
                        provenance: GhostProvenance(receipt: result, hostBundleIdentifier: bundleIdentifier),
                        isChainedFinal: chained
                    )
                } else {
                    await MainActor.run { self?.endOpenOpportunity(.emptyOutput, ticket: requestTicket, receipt: receipt) }
                    await self?.settle(ticket: requestTicket)
                }
            case .unavailable:
                await MainActor.run { self?.endOpenOpportunity(.runtimeUnavailable, ticket: requestTicket, receipt: receipt) }
                await self?.settle(ticket: requestTicket)
                Self.summonBrainIfNeeded()
            case .error, .timeout, .invalidRequest:
                await MainActor.run {
                    self?.endOpenOpportunity(
                        result.outcome == .timeout ? .timeout : .protocolError,
                        ticket: requestTicket,
                        receipt: receipt
                    )
                }
                await self?.settle(ticket: requestTicket)
                GhostStats.recordFailure(result.outcome)
            case .silence, .recorded:
                // The app's reason rides on the receipt; a pre-receipt app
                // leaves only "no suggestion".
                await MainActor.run {
                    self?.endOpenOpportunity(.noSuggestion, ticket: requestTicket, receipt: receipt)
                    self?.settle(ticket: requestTicket)
                    if result.outcome == .silence {
                        self?.schedulePauseEscalationIfEligible(
                            expectedRevision: revision,
                            expectedBundle: bundleIdentifier,
                            expectedContext: context,
                            boundary: boundary,
                            receiptReason: receipt.reason
                        )
                    }
                }
            }
        }
    }

    /// Shows a streamed or final suggestion for `requestTicket`. The reducer
    /// only ever grows the visible text, so a final that equals or trims the
    /// streamed prefix leaves the ghost exactly where the writer saw it.
    @MainActor
    private func present(
        _ text: String,
        ticket requestTicket: InlineSuggestionTicket,
        revealNotBefore: Date = .distantPast,
        provenance: GhostProvenance,
        isChainedFinal: Bool = false
    ) {
        // The `@@` spinner, armed hint, and flip label own the composition
        // until they resolve.
        guard instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyHint == nil,
              instructedReplyFlipLabel == nil else { return }
        guard let liveClient = activeClient() else { return }
        guard !stopForSecureInput(liveClient) else { return }
        let field = fieldSnapshot(liveClient)
        let currentContext = contextBeforeCaret(liveClient, selection: field.selection)
        let liveTicket = ticket(context: currentContext, field: field)
        // A later frame of the stream the writer is typing through: grow the
        // visible remainder, never replace or shrink it.
        if let origin = visibleOrigin,
           origin.ticket == requestTicket,
           state.isVisible,
           state.visibleTicket != requestTicket {
            presentTypedThroughFrame(
                text,
                originTicket: origin.ticket,
                consumed: origin.consumed,
                provenance: provenance,
                client: liveClient,
                field: field,
                liveTicket: liveTicket,
                liveContext: currentContext
            )
            return
        }
        guard liveTicket == requestTicket else {
            // The answer exists but the writer moved on before it could be
            // shown: generated, and too late.
            endOpenOpportunity(
                .supersededByTyping,
                ticket: requestTicket,
                receipt: provenance.receipt,
                deadlineMissed: true
            )
            apply(state.reduce(.dismissTicket(requestTicket)), to: liveClient)
            return
        }
        guard SuggestionActivationPolicy.isAtGrowingEdge(
            trailingTextAfterCaret: trailingTextAfterCaret(liveClient, selection: field.selection)
        ) else {
            endOpenOpportunity(.notAtGrowingEdge, ticket: requestTicket, receipt: provenance.receipt)
            dismiss(liveClient, reason: .fieldDrift)
            return
        }
        if Date() < revealNotBefore {
            bufferReveal(
                text,
                ticket: requestTicket,
                until: revealNotBefore,
                provenance: provenance,
                isChainedFinal: isChainedFinal
            )
            return
        }
        if bufferedReveal?.ticket == requestTicket { bufferedReveal = nil }
        let previousProvenance = presentedProvenance
        // Any ghost already on screen: this request's own earlier frame, or
        // a matching ghost a newer request may only grow. When a newer request
        // grows an already-visible ghost (via `presentPending`), keep Reply
        // Lab and ledger attribution on the original presentation instead of
        // silently retargeting.
        let wasVisible = state.isVisible
        let wasSameTicket = wasVisible && state.visibleTicket == requestTicket
        let belongsToVisiblePresentation = !wasVisible || previousProvenance?.ticket == requestTicket
        if belongsToVisiblePresentation {
            presentedProvenance = (requestTicket, provenance)
        }
        let effects = state.reduce(.update(text, requestTicket))
        if wasVisible, state.visibleTicket != requestTicket {
            presentedProvenance = previousProvenance
        }
        apply(effects, to: liveClient)
        if state.isVisible {
            cancelCloudPauseWork(cancelInFlight: true)
        }
        guard state.visibleTicket == requestTicket else { return }
        if !wasSameTicket || typeThroughChain.expected?.ticket != requestTicket {
            typeThroughChain.reset(.init(ticket: requestTicket, context: currentContext))
            visibleOrigin = (requestTicket, "")
        }
        if wasVisible {
            let grew = effects.contains { if case .show = $0 { return true } else { return false } }
            if !belongsToVisiblePresentation {
                // Request B extended request A's visible ghost: treat as an
                // update of A's presentation and discard B's pending
                // opportunity without retargeting A's ledger/Reply Lab record.
                if let open = openOpportunity, open.ticket == requestTicket {
                    openOpportunity = nil
                    GhostOutcomeLedger.discardPendingOpportunity(id: open.id)
                }
            } else if grew {
                // A ghost was already on screen for this ticket (the dictionary,
                // or an earlier partial). The model either grew it — one ghost,
                // one record, now credited to the model — or added nothing.
                let answered = openOpportunity.flatMap { $0.ticket == requestTicket ? $0 : nil }
                if answered != nil { openOpportunity = nil }
                GhostOutcomeLedger.noteModelExtendedVisibleCandidate(
                    opportunityID: answered?.id,
                    receipt: provenance.receipt
                )
            } else if provenance.source != .dictionary {
                endOpenOpportunity(.behindVisibleGhost, ticket: requestTicket, receipt: provenance.receipt)
            }
        }
        // The terminal line's timings fill in a record the model opened (or
        // took over); a rejected model answer never lends its timings to a
        // dictionary ghost, and a foreign request growing another ghost never
        // overwrites the original ghost's receipt.
        if belongsToVisiblePresentation, provenance.source != .dictionary, let receipt = provenance.receipt {
            GhostOutcomeLedger.noteReceipt(receipt)
        }
        // When a chained ghost settles on screen, the writer already opted
        // into Tab/`~` chaining and the helper slot is idle. Pre-warm the next
        // chunk immediately so both 1-word Tab chains and `~` full-accept
        // chains hit cache in 0/40 ms instead of waiting for inference.
        if isChainedFinal, !state.visibleText.isEmpty {
            prefetchChainedContinuationIfEligible(
                bundleIdentifier: field.bundleIdentifier,
                beforeAccept: currentContext,
                accepted: "",
                remainder: state.visibleText,
                selectionLocation: requestTicket.selectionLocation
            )
        }
    }

    /// A frame from the request whose ghost the writer has been typing
    /// through. The frame still starts with what they typed (tolerantly), so
    /// its tail past that is a candidate remainder; it is shown only when it
    /// grows the visible remainder and the field still matches the ghost.
    @MainActor
    private func presentTypedThroughFrame(
        _ text: String,
        originTicket: InlineSuggestionTicket,
        consumed: String,
        provenance: GhostProvenance,
        client liveClient: IMKTextInput,
        field: FieldSnapshot,
        liveTicket: InlineSuggestionTicket,
        liveContext: String
    ) {
        guard let visible = state.visibleTicket,
              let rebased = TypeThroughMatch.rebasedFrame(
                  text,
                  consumed: consumed,
                  visibleRemainder: state.visibleText
              ),
              typeThroughChain.resolve(
                  live: liveTicket,
                  liveContext: liveContext,
                  visible: visible,
                  toleratesSettling: usesCalmReveal(for: field.bundleIdentifier)
              ).entry != nil,
              SuggestionActivationPolicy.isAtGrowingEdge(
                  trailingTextAfterCaret: trailingTextAfterCaret(liveClient, selection: field.selection)
              ) else { return }
        let belongsToVisiblePresentation = presentedProvenance?.ticket == originTicket
        let previousSource = presentedProvenance?.provenance.source
        let effects = state.reduce(.update(rebased, visible))
        guard !effects.isEmpty else { return }
        apply(effects, to: liveClient)
        guard provenance.source != .dictionary else { return }
        guard belongsToVisiblePresentation else {
            if let open = openOpportunity, open.ticket == originTicket {
                openOpportunity = nil
                GhostOutcomeLedger.discardPendingOpportunity(id: open.id)
            }
            return
        }
        if let presented = presentedProvenance {
            presentedProvenance = (presented.ticket, provenance)
        }
        let answered = openOpportunity.flatMap { $0.ticket == originTicket ? $0 : nil }
        if answered != nil { openOpportunity = nil }
        if previousSource == .dictionary {
            GhostOutcomeLedger.noteModelExtendedVisibleCandidate(
                opportunityID: answered?.id,
                receipt: provenance.receipt
            )
        } else if let answered {
            GhostOutcomeLedger.noteModelExtendedVisibleCandidate(
                opportunityID: answered.id,
                receipt: provenance.receipt
            )
        } else if let receipt = provenance.receipt {
            GhostOutcomeLedger.noteReceipt(receipt)
        }
    }

    private func bufferReveal(
        _ text: String,
        ticket: InlineSuggestionTicket,
        until deadline: Date,
        provenance: GhostProvenance,
        isChainedFinal: Bool = false
    ) {
        guard !text.isEmpty else { return }
        var preservedChainedFinal = isChainedFinal
        if let bufferedReveal, bufferedReveal.ticket == ticket {
            preservedChainedFinal = preservedChainedFinal || bufferedReveal.isChainedFinal
            // Before anything has rendered to marked text, a model suggestion
            // may replace an unshown dictionary guess cleanly; otherwise stay
            // grow-only so partials never shrink on screen. A terminal frame
            // matching the buffered partial still upgrades its receipt and
            // chained-final flag.
            let replacesUnshownDictionary = bufferedReveal.provenance.source == .dictionary
                && provenance.source != .dictionary
            let upgradesTerminalReceipt = text == bufferedReveal.text
                && provenance.source != .dictionary
                && (isChainedFinal || provenance.receipt?.generatorMilliseconds != nil)
            if !replacesUnshownDictionary, !upgradesTerminalReceipt {
                guard text.count > bufferedReveal.text.count,
                      text.hasPrefix(bufferedReveal.text) else { return }
            }
        }
        bufferedReveal = (text, ticket, provenance, preservedChainedFinal)
        cancelCloudPauseWork(cancelInFlight: true)
        revealTask?.cancel()
        let nanoseconds = UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000)
        let sleep = sleepNanosecondsForTesting
        revealTask = Task { @MainActor [weak self] in
            if let sleep {
                try? await sleep(nanoseconds)
            } else {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled,
                  let self,
                  let buffered = self.bufferedReveal,
                  buffered.ticket == ticket else { return }
            self.bufferedReveal = nil
            self.present(
                buffered.text,
                ticket: buffered.ticket,
                provenance: buffered.provenance,
                isChainedFinal: buffered.isChainedFinal
            )
            self.onRevealTaskCompletedForTesting?()
        }
    }

    /// The request ended without a longer suggestion. A partial that is
    /// already visible stays — it passed the same cleaner — and silence and
    /// retraction are both worse than a shorter word-boundary ghost. Any
    /// still-buffered (not yet rendered) partial for this rejected ticket MUST
    /// be cancelled so a late reveal timer never pops an echo onto screen.
    @MainActor
    private func settle(ticket requestTicket: InlineSuggestionTicket) {
        if bufferedReveal?.ticket == requestTicket {
            revealTask?.cancel()
            revealTask = nil
            bufferedReveal = nil
        }
        guard state.visibleTicket != requestTicket, let liveClient = activeClient() else { return }
        apply(state.reduce(.dismissTicket(requestTicket)), to: liveClient)
    }

    /// `preservingModelTask` is for a key that types through the visible (or
    /// promoted) ghost: the request that produced it keeps streaming, its
    /// opportunity stays open, and the schedule revision does not move.
    /// Any stale `bufferedReveal` / `revealTask` is always cancelled so it
    /// cannot survive a type-through key.
    private func cancelPendingWork(
        preservingSpeculativeChain: Bool = false,
        preservingInFlightCloudPause: Bool = false,
        preservingModelTask: Bool = false
    ) {
        if !preservingModelTask {
            let bufferedReceipt = bufferedReveal?.provenance.receipt
            endOpenOpportunity(
                .supersededByTyping,
                receipt: bufferedReceipt,
                deadlineMissed: bufferedReceipt == nil
            )
            scheduleRevision += 1
            pendingChainedRevision = nil
            scheduleTask?.cancel()
            scheduleTask = nil
            pendingScheduleRevision = nil
            modelTask?.cancel()
            modelTask = nil
            inFlightModelRevision = nil
        }
        revealTask?.cancel()
        revealTask = nil
        bufferedReveal = nil
        if !preservingSpeculativeChain {
            cancelSpeculativeChain()
        }
        cancelCloudPauseWork(cancelInFlight: !preservingInFlightCloudPause)
    }

    private func cancelSpeculativeChain() {
        speculativeChain?.onPartial = nil
        speculativeChain?.onComplete = nil
        speculativeChain?.task?.cancel()
        speculativeChain?.task = nil
        speculativeChain = nil
    }

    // MARK: - Tier-2 Cloud Pause (empty-cursor prefetch & 500 ms silent-pause escalation)

    /// Maximum document length inspected when confirming a composer is
    /// whitespace-only for `.emptyCursor`. Longer documents (or unreadable
    /// fields where `attributedSubstring` returns `nil`) fail closed.
    private static let emptyCursorMaximumInspectableLength = 64

    /// Strict empty-composer confirmation for `.emptyCursor` prefetch and
    /// presentation. Never treats an unreadable field (`readDocumentText`
    /// returning `nil`) or a caret at `0` above existing text as empty.
    static func isConfirmedEmptyComposer(
        selection: NSRange,
        documentLength: Int,
        readDocumentText: (NSRange) -> String?
    ) -> Bool {
        guard selection.location == 0, selection.length == 0 else { return false }
        guard documentLength >= 0 else { return false }
        if documentLength == 0 {
            return true
        }
        guard documentLength <= emptyCursorMaximumInspectableLength else { return false }
        guard let text = readDocumentText(NSRange(location: 0, length: documentLength)) else {
            return false
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isConfirmedEmptyComposer(client: IMKTextInput, field: FieldSnapshot) -> Bool {
        Self.isConfirmedEmptyComposer(
            selection: field.selection,
            documentLength: client.length(),
            readDocumentText: { range in
                client.attributedSubstring(from: range)?.string
            }
        )
    }

    private static func suggestionsActiveInDefaults() -> Bool {
        let defaults = UserDefaults.standard
        let suggestionsEnabled = defaults.object(forKey: "GhostSuggestionsEnabled") as? Bool ?? true
        let paused = defaults.double(forKey: "GhostPausedUntil") > Date().timeIntervalSince1970
        return suggestionsEnabled && !paused
    }

    /// Pure presentation gate for arriving Tier-2 Cloud Pause suggestions.
    /// Enforces every hard invariant in one testable place: never overwrites a
    /// visible or buffered Tier-1 ghost, respects Secure Event Input, excluded
    /// apps, Cloud Pause toggle, growing edge, and slices any matching prefix
    /// the writer typed while the cloud call was in flight.
    static func resolveCloudPausePresentation(
        kind: GhostBrainRequestKind = .pauseEscalation,
        suggestion: String,
        requestContext: String,
        currentContext: String,
        typedFallback: String = "",
        trailingTextAfterCaret: String,
        isGhostVisible: Bool,
        hasBufferedReveal: Bool,
        isSecureInput: Bool,
        cloudPauseEnabled: Bool,
        bundleIdentifier: String
    ) -> String? {
        guard cloudPauseEnabled,
              !isSecureInput,
              !isGhostVisible,
              !hasBufferedReveal,
              !isOutcomeExcluded(bundleIdentifier: bundleIdentifier, secureInput: isSecureInput),
              SuggestionActivationPolicy.isAtGrowingEdge(trailingTextAfterCaret: trailingTextAfterCaret) else {
            return nil
        }
        if kind == .emptyCursor, !currentContext.isEmpty {
            guard currentContext == typedFallback else {
                return nil
            }
        }
        return CloudPausePolicy.sliceMatchingPrefix(
            suggestion: suggestion,
            requestContext: requestContext,
            currentContext: currentContext
        )
    }

    /// Returns `true` when a printable keystroke arrives before an in-flight
    /// `.pauseEscalation` prefetch has satisfied the 500 ms minimum pause floor.
    ///
    /// - `.pauseEscalation` before `revealNotBefore` (e.g. writer resumes typing
    ///   at 350 ms): returns `true` so brief `<500 ms` hesitations never reveal
    ///   a cloud ghost.
    /// - `.pauseEscalation` at or after `revealNotBefore` (e.g. writer resumes
    ///   typing at 550 ms while the cloud call is still completing): returns
    ///   `false` to keep the in-flight request alive for speculative prefix
    ///   slicing.
    /// - `.emptyCursor` (or no in-flight cloud request): returns `false` so
    ///   focus-prefetched empty-cursor starters preserve first-keystroke prefix
    ///   slicing.
    static func shouldCancelInFlightCloudPauseOnTyping(
        kind: GhostBrainRequestKind?,
        revealNotBefore: ContinuousClock.Instant?,
        now: ContinuousClock.Instant = ContinuousClock.now
    ) -> Bool {
        guard kind == .pauseEscalation else {
            return false
        }
        guard let revealNotBefore else {
            return true
        }
        return now < revealNotBefore
    }

    private func cancelCloudPauseWork(cancelInFlight: Bool) {
        cloudPauseTimerTask?.cancel()
        cloudPauseTimerTask = nil
        if cancelInFlight {
            cloudPauseRevision += 1
            inFlightCloudPauseTask?.cancel()
            inFlightCloudPauseTask = nil
            activeCloudPauseKind = nil
            activePauseRevealNotBefore = nil
        }
    }

    /// Schedules a debounced (~120 ms) background empty-cursor reply starter
    /// when a field is focused so the ~1.2 s warm cloud call overlaps while the
    /// user reads the incoming message. No socket is opened if Cloud Pause is OFF.
    private func scheduleEmptyCursorPrefetch(focusedAt: Date = Date()) {
        cancelCloudPauseWork(cancelInFlight: true)
        emptyCursorFocusUntouchedSince = focusedAt
        let revision = cloudPauseRevision
        cloudPauseTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: CloudPausePolicy.emptyCursorDebounceNanoseconds)
            guard !Task.isCancelled,
                  let self,
                  self.cloudPauseRevision == revision else { return }
            self.cloudPauseTimerTask = nil
            self.beginEmptyCursorPrefetchIfEligible(focusedAt: focusedAt, revision: revision)
        }
    }

    /// If the very first `.textFieldFocused` handshake after IME launch flips
    /// `cloudPauseEnabled` from `false` to `true` after the initial focus
    /// debounce already stood down, schedule the prefetch now while the field
    /// is still confirmed empty and untouched.
    @MainActor
    private func scheduleEmptyCursorPrefetchIfStillUntouchedAfterFocus() {
        guard let focusedAt = emptyCursorFocusUntouchedSince,
              ServedConfiguration.cloudPauseEnabled,
              Self.suggestionsActiveInDefaults(),
              cloudPauseTimerTask == nil,
              inFlightCloudPauseTask == nil,
              !state.isVisible,
              bufferedReveal == nil,
              typedFallback.isEmpty,
              let liveClient = activeClient(),
              !stopForSecureInput(liveClient) else { return }
        let field = fieldSnapshot(liveClient)
        guard !field.bundleIdentifier.isEmpty,
              !Self.isOutcomeExcluded(bundleIdentifier: field.bundleIdentifier),
              isConfirmedEmptyComposer(client: liveClient, field: field) else { return }
        scheduleEmptyCursorPrefetch(focusedAt: focusedAt)
    }

    @MainActor
    private func beginEmptyCursorPrefetchIfEligible(focusedAt: Date, revision: Int) {
        guard instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyHint == nil,
              instructedReplyFlipLabel == nil,
              ServedConfiguration.cloudPauseEnabled,
              Self.suggestionsActiveInDefaults(),
              !state.isVisible,
              bufferedReveal == nil,
              let liveClient = activeClient(),
              !stopForSecureInput(liveClient) else { return }
        let field = fieldSnapshot(liveClient)
        guard !field.bundleIdentifier.isEmpty,
              !Self.isOutcomeExcluded(bundleIdentifier: field.bundleIdentifier),
              isConfirmedEmptyComposer(client: liveClient, field: field) else { return }
        let context = contextBeforeCaret(liveClient, selection: field.selection)
        guard context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let trailingText = trailingTextAfterCaret(liveClient, selection: field.selection)
        guard SuggestionActivationPolicy.isAtGrowingEdge(trailingTextAfterCaret: trailingText) else {
            return
        }
        emptyCursorFocusUntouchedSince = nil
        let revealNotBefore = focusedAt.addingTimeInterval(
            Double(CloudPausePolicy.emptyCursorMinimumRevealAgeNanoseconds) / 1_000_000_000
        )
        launchCloudPauseRequest(
            kind: .emptyCursor,
            requestContext: context,
            bundleIdentifier: field.bundleIdentifier,
            separator: "",
            revealNotBeforeIfEmpty: revealNotBefore,
            pauseRevealNotBefore: nil,
            revision: revision
        )
    }

    /// After a standard Tier-1 request ends in silence at a word/punctuation
    /// boundary with `>= 3` typed characters, starts a speculative Tier-2
    /// prefetch after 250 ms while enforcing a 500 ms minimum pause reveal
    /// floor. Cancelled immediately by any keystroke, blur, or ghost display.
    @MainActor
    private func schedulePauseEscalationIfEligible(
        expectedRevision: Int,
        expectedBundle: String,
        expectedContext: String,
        boundary: TextFreeCursorBoundary?,
        receiptReason: SuggestionDecisionReason?
    ) {
        guard ServedConfiguration.cloudPauseEnabled,
              Self.suggestionsActiveInDefaults(),
              scheduleRevision == expectedRevision,
              !state.isVisible,
              bufferedReveal == nil,
              boundary == .wordBoundary || boundary == .sentenceBoundary,
              CloudPausePolicy.shouldEscalateAfterTier1Silence(reason: receiptReason),
              let liveClient = activeClient(),
              !stopForSecureInput(liveClient) else { return }
        let field = fieldSnapshot(liveClient)
        guard field.bundleIdentifier == expectedBundle,
              !field.bundleIdentifier.isEmpty,
              field.selection.location != NSNotFound,
              field.selection.length == 0,
              !Self.isOutcomeExcluded(bundleIdentifier: field.bundleIdentifier) else { return }
        let liveContext = contextBeforeCaret(liveClient, selection: field.selection)
        let trailingText = trailingTextAfterCaret(liveClient, selection: field.selection)
        guard liveContext == expectedContext,
              CloudPausePolicy.shouldSchedulePauseEscalation(
                  context: liveContext,
                  typedText: typedFallback,
                  trailingTextAfterCaret: trailingText,
                  allowsPunctuation: Self.requestsAfterPunctuation
              ) else { return }

        let pauseStartedAt = ContinuousClock.now
        let pauseRevealNotBefore = pauseStartedAt + .nanoseconds(
            Int64(CloudPausePolicy.pauseEscalationMinimumRevealAgeNanoseconds)
        )
        cloudPauseTimerTask?.cancel()
        cloudPauseTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: CloudPausePolicy.pauseEscalationPrefetchDelayNanoseconds)
            guard !Task.isCancelled,
                  let self,
                  self.scheduleRevision == expectedRevision,
                  ServedConfiguration.cloudPauseEnabled,
                  Self.suggestionsActiveInDefaults(),
                  !self.state.isVisible,
                  self.bufferedReveal == nil,
                  let liveClient = self.activeClient(),
                  !self.stopForSecureInput(liveClient) else { return }
            self.cloudPauseTimerTask = nil
            let liveField = self.fieldSnapshot(liveClient)
            guard liveField.bundleIdentifier == expectedBundle,
                  liveField.selection.location != NSNotFound,
                  liveField.selection.length == 0,
                  !Self.isOutcomeExcluded(bundleIdentifier: liveField.bundleIdentifier) else { return }
            let currentContext = self.contextBeforeCaret(liveClient, selection: liveField.selection)
            let currentTrailing = self.trailingTextAfterCaret(liveClient, selection: liveField.selection)
            guard currentContext == expectedContext,
                  CloudPausePolicy.shouldSchedulePauseEscalation(
                      context: currentContext,
                      typedText: self.typedFallback,
                      trailingTextAfterCaret: currentTrailing,
                      allowsPunctuation: Self.requestsAfterPunctuation
                  ) else { return }
            let separator = currentContext.last.map(RawContinuationPrompt.requestPunctuation.contains) == true
                ? " "
                : ""
            self.cloudPauseRevision += 1
            let escalationRevision = self.cloudPauseRevision
            self.launchCloudPauseRequest(
                kind: .pauseEscalation,
                requestContext: currentContext,
                bundleIdentifier: liveField.bundleIdentifier,
                separator: separator,
                revealNotBeforeIfEmpty: nil,
                pauseRevealNotBefore: pauseRevealNotBefore,
                revision: escalationRevision
            )
        }
    }

    @MainActor
    private func launchCloudPauseRequest(
        kind: GhostBrainRequestKind,
        requestContext: String,
        bundleIdentifier: String,
        separator: String,
        revealNotBeforeIfEmpty: Date?,
        pauseRevealNotBefore: ContinuousClock.Instant?,
        revision: Int
    ) {
        inFlightCloudPauseTask?.cancel()
        activeCloudPauseKind = kind
        activePauseRevealNotBefore = pauseRevealNotBefore
        let tail = String(requestContext.suffix(Self.contextLimit))
        let fieldSessionIdentifier = suggestionSessionIdentifier
        let replyID = UUID().uuidString
        inFlightCloudPauseTask = Task { [weak self] in
            let result = await GhostBrainClient.complete(
                context: tail,
                app: bundleIdentifier,
                fieldSessionIdentifier: fieldSessionIdentifier,
                opportunityID: replyID,
                requestKind: kind
            )
            guard !Task.isCancelled else { return }
            await self?.presentCloudPauseResponse(
                result,
                expectedReplyID: replyID,
                kind: kind,
                requestContext: requestContext,
                expectedBundle: bundleIdentifier,
                separator: separator,
                revealNotBeforeIfEmpty: revealNotBeforeIfEmpty,
                pauseRevealNotBefore: pauseRevealNotBefore,
                revision: revision
            )
        }
    }

    @MainActor
    private func presentCloudPauseResponse(
        _ result: GhostBrainResponse,
        expectedReplyID: String,
        kind: GhostBrainRequestKind,
        requestContext: String,
        expectedBundle: String,
        separator: String,
        revealNotBeforeIfEmpty: Date?,
        pauseRevealNotBefore: ContinuousClock.Instant?,
        revision: Int
    ) async {
        defer {
            if cloudPauseRevision == revision {
                inFlightCloudPauseTask = nil
                activeCloudPauseKind = nil
                activePauseRevealNotBefore = nil
            }
        }
        guard !Task.isCancelled, cloudPauseRevision == revision else { return }
        ServedConfiguration.adopt(result)
        guard instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyHint == nil,
              instructedReplyFlipLabel == nil else { return }
        guard result.outcome == .suggestion,
              let rawSuggestion = result.suggestion,
              !rawSuggestion.isEmpty else {
            return
        }

        if kind == .emptyCursor,
           let revealNotBeforeIfEmpty,
           let liveClient = activeClient(),
           !IsSecureEventInputEnabled() {
            let preField = fieldSnapshot(liveClient)
            let preContext = contextBeforeCaret(liveClient, selection: preField.selection)
            let remaining = revealNotBeforeIfEmpty.timeIntervalSinceNow
            if preContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               isConfirmedEmptyComposer(client: liveClient, field: preField),
               remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled, cloudPauseRevision == revision else { return }
            }
        } else if kind == .pauseEscalation,
                  let pauseRevealNotBefore {
            let remaining = ContinuousClock.now.duration(to: pauseRevealNotBefore)
            if remaining > .zero {
                try? await Task.sleep(for: remaining, clock: ContinuousClock())
                guard !Task.isCancelled, cloudPauseRevision == revision else { return }
            }
        }

        guard Self.suggestionsActiveInDefaults(),
              let liveClient = activeClient(),
              !stopForSecureInput(liveClient) else { return }
        let field = fieldSnapshot(liveClient)
        guard field.bundleIdentifier == expectedBundle,
              field.selection.location != NSNotFound,
              field.selection.length == 0 else { return }

        let liveContext = contextBeforeCaret(liveClient, selection: field.selection)
        if kind == .emptyCursor {
            if liveContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Confirm the composer is genuinely empty (not an unreadable field
                // or caret at 0 above existing text) whenever no prefix was typed.
                guard isConfirmedEmptyComposer(client: liveClient, field: field) else {
                    return
                }
            }
            if !liveContext.isEmpty {
                // Verify the writer actually typed this prefix into this field
                // since focus so a same-app field switch to an unrelated field
                // with matching prefix can never receive the slice.
                guard liveContext == typedFallback else {
                    return
                }
            }
        }
        let liveTrailing = trailingTextAfterCaret(liveClient, selection: field.selection)
        let candidateWithSeparator = separator + rawSuggestion

        guard let sliced = Self.resolveCloudPausePresentation(
            kind: kind,
            suggestion: candidateWithSeparator,
            requestContext: requestContext,
            currentContext: liveContext,
            typedFallback: typedFallback,
            trailingTextAfterCaret: liveTrailing,
            isGhostVisible: state.isVisible,
            hasBufferedReveal: bufferedReveal != nil,
            isSecureInput: IsSecureEventInputEnabled(),
            cloudPauseEnabled: ServedConfiguration.cloudPauseEnabled,
            bundleIdentifier: field.bundleIdentifier
        ) else {
            return
        }

        // Cancel any pending Tier-1 task/timer without touching visible state
        // (guaranteed empty above) so a slower Tier-1 answer cannot clobber the
        // cloud-pause ghost once shown. Clear any open Tier-1 opportunity
        // without fabricating a `.supersededByTyping` / `deadlineMissed: true`
        // failure (the writer did not type past it; Tier-2 answered instead).
        if let open = openOpportunity {
            openOpportunity = nil
            GhostOutcomeLedger.discardPendingOpportunity(id: open.id)
        }
        cloudPauseTimerTask?.cancel()
        cloudPauseTimerTask = nil
        modelTask?.cancel()
        modelTask = nil
        revealTask?.cancel()
        revealTask = nil
        bufferedReveal = nil
        pendingChainedRevision = nil
        scheduleRevision += 1

        let liveTicket = ticket(context: liveContext, field: field)
        let provenance = GhostProvenance(
            receipt: result,
            hostBundleIdentifier: field.bundleIdentifier
        )
        presentedProvenance = (liveTicket, provenance)
        apply(state.reduce(.awaitSuggestion(liveTicket)), to: liveClient)
        apply(state.reduce(.present(sliced, liveTicket)), to: liveClient)
        if state.visibleTicket == liveTicket {
            typeThroughChain.reset(.init(ticket: liveTicket, context: liveContext))
            visibleOrigin = nil
        }
        finalizeCloudReplyPresentation(
            isVisible: state.isVisible,
            result: result,
            expectedReplyID: expectedReplyID,
            field: field
        )
    }

    func finalizeCloudReplyPresentation(
        isVisible: Bool,
        result: GhostBrainResponse,
        expectedReplyID: String,
        field: FieldSnapshot
    ) {
        if isVisible {
            if field.selection.location != NSNotFound,
               field.selection.length == 0 {
                let liveOwner = FallbackOwner(
                    bundle: field.bundleIdentifier,
                    caret: field.selection.location
                )
                if fallbackOwner != liveOwner {
                    typedFallback = ""
                    fallbackOwner = liveOwner
                }
            }
            guard ServedConfiguration.replyLabEnabled else {
                clearActiveCloudReply()
                return
            }
            if let echoedReplyID = result.opportunityID,
               echoedReplyID == expectedReplyID,
               UUID(uuidString: echoedReplyID) != nil {
                noteObservedBundle(field.bundleIdentifier)
                activeCloudReply = ActiveCloudReply(
                    replyID: echoedReplyID,
                    bundleIdentifier: field.bundleIdentifier,
                    fieldGeneration: replyLabFieldGeneration,
                    shownAt: Date()
                )
                reportCloudReplyOutcome(.shown, replyID: echoedReplyID)
            } else {
                clearActiveCloudReply()
            }
        } else {
            clearActiveCloudReply()
        }
    }

    // MARK: - Instructed replies (`@@ <instruction>` + Return)

    /// What the writer typed after the last `@@`, ready to send. `draft` is
    /// the text already typed before `@@` (inside the bounded window);
    /// `commandText` is the exact `@@…` span up to the caret and
    /// `commandRange` its position in document coordinates.
    struct InstructedReplyCommand: Equatable {
        let instruction: String
        let draft: String
        let commandText: String
        let commandRange: NSRange
    }

    /// A boundary `@@` command still being typed at the caret: the `@@…`
    /// span, where it starts in document coordinates, and its instruction so
    /// far (empty for a bare `@@` or `@@ `).
    struct PendingInstructedReplyCommand: Equatable {
        let commandText: String
        let commandLocation: Int
        let instruction: String
    }

    /// One `@@` request in flight. Memory-only: the original command stays
    /// untouched in the field while the waiting animation is marked after it
    /// at the caret, and is replaced only once the reply is ready and
    /// verified. For a steering follow-up, `commandText`/`commandRange` cover
    /// the previous reply plus the new command, replaced together.
    private struct InstructedReplyJob {
        let id: UUID
        let replyID: String
        let bundleIdentifier: String
        let commandText: String
        let commandRange: NSRange
        let spinnerStartLocation: Int
        let draftTailFingerprint: String
        let draftTailRange: NSRange
        let style: [NSAttributedString.Key: Any]
        let isCalmHost: Bool
        let launchedAt: Date
        /// A steering follow-up rewriting the previous fresh reply.
        let isRefine: Bool
        /// The exact marked string on screen right now (launch, loom, or
        /// arrival frame). Every committed-artifact cleanup matches on it.
        var spinnerFrame: String
        var launchFrames: [FeelFrame]
        /// Index of the launch frame last shown; past the end once the loom runs.
        var launchIndex = 0
        var loomTick = 0
        var phase: WritingPhase
        var phaseStartedAt: Date
        var enteredDrafting = false
        /// Set once a verified reply is typing itself out as marked text.
        var reveal: InstructedReplyReveal?
        /// The speed scoreboard: when the writer sent (Return, or letting
        /// go of a held Space), whether they spoke, and when the first
        /// reply character showed.
        var requestedAt: Date?
        var isSpoken = false
        var firstVisibleAt: Date?
        /// The app landed take 1 before take 2 was finished; take 2 is
        /// fetched with this ticket after the reply lands.
        var alternateTicket: String?
        var requestTask: Task<Void, Never>?
        var spinnerTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var revealTask: Task<Void, Never>?

        var host: FeelHost { isCalmHost ? .calm : .native }

        func cancelTasks() {
            requestTask?.cancel()
            spinnerTask?.cancel()
            timeoutTask?.cancel()
            revealTask?.cancel()
        }
    }

    /// The arrival animation for a reply that passed every pre-insert gate.
    private struct InstructedReplyReveal {
        let text: String
        let alternate: String?
        let frames: [FeelFrame]
        var index: Int
    }

    private enum InstructedReplyRevealStep {
        case shown
        /// The reveal cannot continue safely: land the reply the instant way.
        case fallBack
        /// The job already ended (restored, discarded, or replaced).
        case aborted
    }

    /// The armed hint or live runway after the caret while an `@@` command is
    /// typed. `frameText` is the exact marked string ("" until it is marked).
    private struct InstructedReplyHint {
        enum Kind: Equatable {
            case armed
            case runway
            case needsCloudPause
        }

        let id: UUID
        let kind: Kind
        let bundleIdentifier: String
        let commandLocation: Int
        let commandText: String
        let fieldGeneration: Int
        let style: [NSAttributedString.Key: Any]
        let isCalmHost: Bool
        var frameText: String
        var task: Task<Void, Never>?

        var caretLocation: Int { commandLocation + commandText.utf16.count }
        var commandRange: NSRange { NSRange(location: commandLocation, length: commandText.utf16.count) }
    }

    private struct InstructedReplyHintPlan {
        let kind: InstructedReplyHint.Kind
        let bundleIdentifier: String
        let commandLocation: Int
        let commandText: String
        let previous: InstructedReplyHint?
        let typed: String?
    }

    /// The last verified `@@` reply and its takes. `location` is where the
    /// visible take starts in document coordinates.
    private struct FreshInstructedReply {
        let replyID: String
        var takes: [String]
        var index: Int
        let location: Int
        let bundleIdentifier: String
        let fieldGeneration: Int
        let insertedAt: Date

        var current: String { takes[index] }
        var range: NSRange { NSRange(location: location, length: current.utf16.count) }
    }

    private struct InstructedReplyFlipLabel {
        let id: UUID
        let bundleIdentifier: String
        let anchorRange: NSRange
        let anchorText: String
        let startLocation: Int
        let style: [NSAttributedString.Key: Any]
        let isCalmHost: Bool
        var text: String
        var dimTask: Task<Void, Never>?
        var dismissTask: Task<Void, Never>?

        func cancelTasks() {
            dimTask?.cancel()
            dismissTask?.cancel()
        }
    }

    private struct PendingInstructedReplyFlip {
        let id: UUID
        let toIndex: Int
        let bundle: String
        let fieldGeneration: Int
        let task: Task<Void, Never>
    }

    private struct PendingInstructedReplySend {
        let generation: Int
        let bundleIdentifier: String
        let snapshot: String
        /// The field the reply was sent from; a key in any other field
        /// never confirms it.
        let fieldGeneration: Int
        /// Chromium/Electron hosts can keep answering reads with the
        /// pre-send text long after the page cleared the composer, so an
        /// inconclusive timer check waits for the writer's next key in the
        /// same field instead of giving up.
        let isCalmHost: Bool
        let armedAt: Date
        /// Keys whose pre-key read was still inconclusive. Chromium answers a
        /// key's own read before applying it, so the read after a page
        /// cleared the composer only catches up one key later.
        var inconclusiveKeys = 0
    }

    /// A steering follow-up: the previous fresh reply, whatever whitespace
    /// sits between it and the new command, and the command itself, replaced
    /// together by the rewrite.
    private struct InstructedReplyRefine {
        let range: NSRange
        let text: String
        let draft: String
        let previousReply: String
    }

    private enum InstructedReplyStartOutcome {
        case started
        case swallowed
        case notRequested(prefetchedSnapshot: (bundle: String, text: String?)?)
    }

    /// Why an instructed reply ended without inserting a message. Fixed
    /// tokens for the text-free lifecycle log.
    enum InstructedReplyRestoreReason: String {
        case escape
        case typed
        case click
        case commitComposition = "commit-composition"
        case focusLost = "focus-lost"
        case failed
        case timeout
        case secureInput = "secure-input"
    }

    /// Brief ghost note shown after the command when an `@@` request ends
    /// without a message: either a genuine model decline / post-generation
    /// filter rejection or an infrastructure / gate / timeout failure.
    enum InstructedReplyFailureNoteKind: Equatable {
        case declined
        case unreachable

        var ghostNote: String {
            switch self {
            case .declined: GhostInputController.instructedReplyDeclinedGhostNote
            case .unreachable: GhostInputController.instructedReplyUnreachableGhostNote
            }
        }

        var diagnosticStage: String {
            switch self {
            case .declined: "declined-note"
            case .unreachable: "unreachable-note"
            }
        }

        /// The menu bar's failure reason for this note.
        var eventReason: InstructedReplyEvent.Reason {
            switch self {
            case .declined: .declined
            case .unreachable: .unreachable
            }
        }

        var cue: FeelSoundCue {
            switch self {
            case .declined: .declined
            case .unreachable: .fail
            }
        }
    }

    /// How long the A/B flip label stays before it clears itself.
    static let defaultInstructedReplyFlipLabelNanoseconds: UInt64 = 6_000_000_000
    /// How long the just-flipped label stays bright before it dims.
    static let instructedReplyFlipDimNanoseconds: UInt64 = 300_000_000
    /// After this long in `drafting`, the loom says `still drafting`.
    static let instructedReplyStillDraftingSeconds: TimeInterval = 8
    /// The `.wait` cue plays on entering `drafting` only after this long.
    static let instructedReplyWaitCueMinimumSeconds: TimeInterval = 0.6
    /// At most this many spaces may separate a fresh reply from a steering
    /// follow-up's `@@`.
    static let instructedReplyMaximumRefineGap = 3

    static func nanoseconds(milliseconds: Int) -> UInt64 {
        UInt64(max(0, milliseconds)) * 1_000_000
    }

    /// The marked strings the waiting animation shows, in order, while no
    /// progress arrives: the launch frames, then the loom in `.starting`
    /// (`.refining` for a steering follow-up). For tests and diagnostics.
    static func instructedReplyWaitingFrameTexts(host: FeelHost, count: Int, refine: Bool = false) -> [String] {
        let launch = refine
            ? InstructedReplyFeel.launchFrames(host: host, refine: true)
            : InstructedReplyFeel.launchFrames(host: host)
        var texts = launch.map(\.text)
        var tick = 0
        while texts.count < count {
            texts.append(InstructedReplyFeel.loomFrame(
                tick: tick,
                phase: refine ? .refining : .starting,
                phaseAgeMilliseconds: 1_000,
                host: host
            ).text)
            tick += 1
        }
        return Array(texts.prefix(count))
    }

    /// The arrival frame for `reply`: the whole finished reply at once,
    /// tinted, after a ghost arrow ("command → reply"), with the arrival
    /// cue. It lands as real text (the app's own color) after
    /// `arrivalTintMilliseconds`: "ink dries".
    static func instructedReplyRevealFrames(reply: String, host: FeelHost) -> [FeelFrame] {
        let arrow = host == .native
            ? FeelRun.plain(" → ", .ghost)
            : FeelRun.plain(" → ", .ghost).underlined(.single, alpha: 0.5)
        return [FeelFrame(
            runs: [arrow, .plain(reply, .accent)],
            delayMilliseconds: InstructedReplyFeel.arrivalTintMilliseconds,
            cue: .arrive
        )]
    }

    /// The other take worth offering for `primary`, trimmed like it.
    static func instructedReplyAlternate(_ response: GhostBrainResponse, primary: String) -> String? {
        guard let alternate = response.usableAlternate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !alternate.isEmpty,
              alternate != primary else { return nil }
        return alternate
    }

    /// Phase order for monotonic progress: a line never moves the loom back.
    static func instructedReplyPhaseOrder(_ phase: WritingPhase) -> Int {
        switch phase {
        case .starting, .refining: -1
        case .reading: 0
        case .notes: 1
        case .drafting: 2
        case .stillDrafting: 3
        }
    }

    static func writingPhase(for progress: InstructedReplyProgress) -> WritingPhase {
        switch progress {
        case .reading: .reading
        case .notes: .notes
        case .drafting: .drafting
        }
    }
    /// Brief ghost note shown after the command when an `@@` request returns a
    /// genuine model decline or post-generation filter/grounding rejection.
    /// Never inserted as real text.
    static let instructedReplyDeclinedGhostNote = "  I need a bit more to go on"
    /// Brief ghost note shown after the command when an `@@` request fails due
    /// to infrastructure, a signed-out CLI, network, a gate block,
    /// cancellation, or timeout. Never inserted as real text.
    static let instructedReplyUnreachableGhostNote = " — couldn't reach the writer"
    static let defaultInstructedReplyDeclinedNoteNanoseconds: UInt64 = 2_500_000_000
    /// Deferred post-insert check delay for async (`usesCalmReveal` /
    /// Chromium/Electron) hosts so `insertText` has time to settle before
    /// judging whether `replacementRange` was honored.
    static let instructedReplyAsyncPostInsertVerifyNanoseconds: UInt64 = 100_000_000
    /// How long after a Secure Input abort the next plain Return/keypad Enter
    /// stays swallowed under Secure Input (cleared immediately by any other key).
    static let secureInputReturnLatchSeconds: TimeInterval = 10
    /// Maximum characters before `commandRange` fingerprinted to verify the
    /// field did not shift underneath an in-flight instructed reply.
    static let instructedReplyDraftTailLength = 16
    /// After this long the spinner is removed and the untouched command remains.
    static let defaultInstructedReplyTimeoutSeconds: TimeInterval = 20

    private static let instructedReplyLogger = Logger(
        subsystem: TildeProductProfile.current.inputMethodBundleIdentifier,
        category: "instructed-reply"
    )

    private func recordInstructedReplyStage(_ stage: String, reason: InstructedReplyRestoreReason? = nil) {
        if let reason {
            Self.instructedReplyLogger.notice(
                "instructed-reply stage=\(stage, privacy: .public) reason=\(reason.rawValue, privacy: .public)"
            )
        } else {
            Self.instructedReplyLogger.notice("instructed-reply stage=\(stage, privacy: .public)")
        }
        onInstructedReplyStageForTesting?(stage)
    }

    /// The command marker Tilde types when Space summons it in an empty box.
    static let instructedReplyPencil = "✎"
    /// Every marker that starts a command: the pencil, and the typed `@@`
    /// it replaced (kept as a fallback where Space cannot summon).
    static let instructedReplyMarkers = [instructedReplyPencil, "@@"]

    /// The last marker of either kind that ends before `searchEnd`.
    static func lastInstructedReplyMarker(in ns: NSString, before searchEnd: Int) -> NSRange {
        var best = NSRange(location: NSNotFound, length: 0)
        for marker in instructedReplyMarkers where searchEnd >= (marker as NSString).length {
            let found = ns.range(of: marker, options: .backwards, range: NSRange(location: 0, length: searchEnd))
            if found.location != NSNotFound, best.location == NSNotFound || found.location > best.location {
                best = found
            }
        }
        return best
    }

    static func containsInstructedReplyMarker(_ ns: NSString, in range: NSRange) -> Bool {
        instructedReplyMarkers.contains { ns.range(of: $0, range: range).location != NSNotFound }
    }

    /// The marker a command's text starts with.
    static func instructedReplyMarker(ofCommand commandText: String) -> String {
        instructedReplyMarkers.first(where: commandText.hasPrefix) ?? "@@"
    }

    /// A command's text after its marker.
    static func instructedReplyBody(ofCommand commandText: String) -> String {
        String(commandText.dropFirst(instructedReplyMarker(ofCommand: commandText).count))
    }

    /// Returns the trailing `@@…` slice starting at the last boundary `@@` on
    /// the current line when `text` looks like an in-progress instructed-reply
    /// command (`@@`, `@@ `, or `@@ <letter…>` with no earlier `@@` on the
    /// same line, no newline, no `U+FFFC`, and within the instruction limit).
    /// Returns `nil` once the text no longer parses as a command start.
    static func pendingInstructedReplyCommandSuffix(_ text: String) -> String? {
        let ns = text as NSString
        guard ns.length >= 1 else { return nil }
        let lastNewline = ns.rangeOfCharacter(from: .newlines, options: .backwards)
        let lineStart = lastNewline.location == NSNotFound ? 0 : NSMaxRange(lastNewline)
        var searchEnd = ns.length
        while searchEnd >= 1 {
            let found = lastInstructedReplyMarker(in: ns, before: searchEnd)
            guard found.location != NSNotFound, found.location >= lineStart else { return nil }
            let atBoundary: Bool
            if found.location == 0 {
                atBoundary = true
            } else {
                atBoundary = UnicodeScalar(ns.character(at: found.location - 1)).map {
                    CharacterSet.whitespacesAndNewlines.contains($0)
                } ?? false
            }
            if atBoundary {
                let earlierOnLine = NSRange(location: lineStart, length: found.location - lineStart)
                if earlierOnLine.length > 0, containsInstructedReplyMarker(ns, in: earlierOnLine) {
                    return nil
                }
                let raw = ns.substring(from: found.location + found.length)
                guard raw.rangeOfCharacter(from: .newlines) == nil,
                      !raw.unicodeScalars.contains("\u{FFFC}") else {
                    return nil
                }
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    return ns.substring(from: found.location)
                }
                guard let first = trimmed.first,
                      first.isLetter,
                      trimmed.count <= GhostBrainRequest.maximumInstructionCharacters else {
                    return nil
                }
                return ns.substring(from: found.location)
            }
            searchEnd = found.location + found.length - 1
        }
        return nil
    }

    /// The in-progress command ending at the caret, in document coordinates:
    /// `pendingInstructedReplyCommandSuffix` plus the rule that an `@@` at
    /// the very start of a window that begins mid-document is not a field
    /// start. Pure; `nil` when no command is being typed.
    static func pendingInstructedReplyCommand(
        textBeforeCaret text: String,
        caretLocation: Int
    ) -> PendingInstructedReplyCommand? {
        guard caretLocation != NSNotFound, caretLocation >= 0 else { return nil }
        let ns = text as NSString
        let windowStart = caretLocation - ns.length
        guard windowStart >= 0,
              let suffix = pendingInstructedReplyCommandSuffix(text) else { return nil }
        let start = ns.length - (suffix as NSString).length
        guard start > 0 || windowStart == 0 else { return nil }
        return PendingInstructedReplyCommand(
            commandText: suffix,
            commandLocation: windowStart + start,
            instruction: instructedReplyBody(ofCommand: suffix).trimmingCharacters(in: .whitespaces)
        )
    }

    /// Finds an `@@` command ending at the caret: the LAST `@@` that sits at
    /// the start of the field or right after whitespace, with no other `@@`
    /// earlier on the same line, no rich-text attachment (`U+FFFC`) inside the
    /// command span, no newline between it and the caret, and a non-blank
    /// instruction starting with a letter and of at most
    /// `GhostBrainRequest.maximumInstructionCharacters`. `textBeforeCaret`
    /// must be the strict read of the window ending at `caretLocation`. Pure;
    /// `nil` means plain Return.
    static func instructedReplyCommand(
        textBeforeCaret text: String,
        caretLocation: Int
    ) -> InstructedReplyCommand? {
        guard caretLocation != NSNotFound, caretLocation >= 0 else { return nil }
        let ns = text as NSString
        let windowStart = caretLocation - ns.length
        guard windowStart >= 0 else { return nil }
        let lastNewline = ns.rangeOfCharacter(from: .newlines, options: .backwards)
        let lineStart = lastNewline.location == NSNotFound ? 0 : NSMaxRange(lastNewline)
        var searchEnd = ns.length
        while searchEnd >= 1 {
            let found = lastInstructedReplyMarker(in: ns, before: searchEnd)
            guard found.location != NSNotFound else { return nil }
            // Any newline between `@@` and the caret means no command on this line.
            guard found.location >= lineStart else { return nil }
            let atBoundary: Bool
            if found.location == 0 {
                // The window may start mid-document; only a real field start counts.
                atBoundary = windowStart == 0
            } else {
                atBoundary = UnicodeScalar(ns.character(at: found.location - 1)).map {
                    CharacterSet.whitespacesAndNewlines.contains($0)
                } ?? false
            }
            if atBoundary {
                // Git diff hunk headers (`@@ -1,2 +1,3 @@ def foo():`) and
                // lines with an earlier `@@` must never trigger.
                let earlierOnLine = NSRange(location: lineStart, length: found.location - lineStart)
                if earlierOnLine.length > 0, containsInstructedReplyMarker(ns, in: earlierOnLine) {
                    return nil
                }
                let afterStart = found.location + found.length
                let raw = ns.substring(from: afterStart)
                guard raw.rangeOfCharacter(from: .newlines) == nil else { return nil }
                // Rich-text attachments / mentions (`U+FFFC`) inside the
                // command span would be lost on replacement.
                guard !raw.unicodeScalars.contains("\u{FFFC}") else { return nil }
                let instruction = raw.trimmingCharacters(in: .whitespaces)
                guard let first = instruction.first,
                      first.isLetter,
                      instruction.count <= GhostBrainRequest.maximumInstructionCharacters else { return nil }
                return InstructedReplyCommand(
                    instruction: instruction,
                    draft: ns.substring(to: found.location),
                    commandText: ns.substring(from: found.location),
                    commandRange: NSRange(location: windowStart + found.location, length: ns.length - found.location)
                )
            }
            searchEnd = found.location + found.length - 1
        }
        return nil
    }

    /// Whether a plain Return may even look for an `@@` command: Cloud Pause
    /// on (as the app last served it), suggestions not paused, no Secure
    /// Input, and a known host that is not on the exclusion list. Pure.
    static func isInstructedReplyEligible(
        cloudPauseEnabled: Bool,
        suggestionsActive: Bool,
        isSecureInput: Bool,
        bundleIdentifier: String
    ) -> Bool {
        cloudPauseEnabled
            && suggestionsActive
            && !isSecureInput
            && !bundleIdentifier.isEmpty
            && !isOutcomeExcluded(bundleIdentifier: bundleIdentifier, secureInput: isSecureInput)
    }

    /// Plain Return over a valid `@@` command with Cloud Pause on: swallow
    /// the Return, leave the command untouched in place, mark the launch
    /// frames after it at the caret, and ask the app to write the message.
    /// A command right after a fresh, unedited `@@` reply steers that reply
    /// instead (`refineText`), replacing reply and command together. A bare
    /// `@@` / `@@ ` swallows Return and re-shows the armed hint. `.swallowed`
    /// also swallows Return without sending when document coordinates
    /// mismatch; `.notRequested` leaves Return as it always was and carries
    /// any already-read snapshot so `noteCommitKey` need not repeat the read.
    private func beginInstructedReplyIfRequested(_ client: IMKTextInput) -> InstructedReplyStartOutcome {
        guard instructedReplyJob == nil, voiceListening == nil, !isSecureEventInputEnabled() else {
            return .notRequested(prefetchedSnapshot: nil)
        }
        let bundle = client.bundleIdentifier() ?? ""
        guard Self.isInstructedReplyEligible(
            cloudPauseEnabled: ServedConfiguration.cloudPauseEnabled,
            suggestionsActive: Self.suggestionsActiveInDefaults(),
            isSecureInput: isSecureEventInputEnabled(),
            bundleIdentifier: bundle
        ) else {
            return .notRequested(prefetchedSnapshot: nil)
        }
        let selection = client.selectedRange()
        let text = Self.readableReplyLabContext(
            isSecureInput: false,
            selection: selection,
            readSubstring: { client.attributedSubstring(from: $0)?.string }
        )
        guard let text,
              let command = Self.instructedReplyCommand(
                  textBeforeCaret: text,
                  caretLocation: selection.location
              ) else {
            // A bare `@@` / `@@ ` is an armed command with nothing to ask yet:
            // the chat never receives a stray `@@`, and the hint comes back.
            if let text,
               let pending = Self.pendingInstructedReplyCommand(
                   textBeforeCaret: text,
                   caretLocation: selection.location
               ),
               pending.instruction.isEmpty {
                // With the voice option on, a bare `@@` + Return listens.
                if ServedConfiguration.instructedReplyVoice,
                   startVoiceListening(pending, textBeforeCaret: text, bundle: bundle, selection: selection, client: client) {
                    return .swallowed
                }
                showArmedHintAfterSwallowedReturn(pending, bundle: bundle, selection: selection, client: client)
                recordInstructedReplyStage("armed-return")
                return .swallowed
            }
            return .notRequested(prefetchedSnapshot: (bundle: bundle, text: text))
        }
        // Confirm the host's document coordinates actually hold the command
        // text before starting (catches UTF-16 offset misreports). Swallow
        // only the first Return for a given mismatch so an uncooperative host
        // cannot lock out Return forever — note that on offset-mismatch hosts,
        // pressing Return a second time on the unchanged text passes through
        // to the host and sends the literal `@@` command.
        guard client.attributedSubstring(from: command.commandRange)?.string == command.commandText else {
            let signature = OffsetMismatchSignature(
                bundleIdentifier: bundle,
                caretLocation: selection.location,
                commandText: command.commandText
            )
            if lastSwallowedOffsetMismatch == signature {
                lastSwallowedOffsetMismatch = nil
                return .notRequested(prefetchedSnapshot: (bundle: bundle, text: text))
            }
            lastSwallowedOffsetMismatch = signature
            recordInstructedReplyStage("offset-mismatch")
            return .swallowed
        }
        lastSwallowedOffsetMismatch = nil
        launchInstructedReply(
            command,
            textBeforeCaret: text,
            selection: selection,
            bundle: bundle,
            client: client,
            instructionIsSpoken: false
        )
        return .started
    }

    /// Starts writing the message for a verified `command`: the launch
    /// frames go after the untouched command at the caret, and the app is
    /// asked for the reply. Shared by a typed `@@ <instruction>` + Return and
    /// a spoken instruction (the voice option), whose transcript arrives as
    /// `command.instruction` over a bare `@@`.
    private func launchInstructedReply(
        _ command: InstructedReplyCommand,
        textBeforeCaret text: String,
        selection: NSRange,
        bundle: String,
        client: IMKTextInput,
        instructionIsSpoken: Bool,
        requestedAt: Date? = nil
    ) {
        speculationTimer?.cancel()
        speculationTimer = nil
        cancelPendingInstructedReplyVerification()
        cancelPendingCalmArtifactCleanup()
        clearInstructedReplyDeclinedNote(client)

        let refine = refinableInstructedReply(
            command: command,
            textBeforeCaret: text,
            caretLocation: selection.location,
            bundle: bundle,
            client: client
        )
        let jobCommandText = refine?.text ?? command.commandText
        let jobCommandRange = refine?.range ?? command.commandRange
        let jobDraft = refine?.draft ?? command.draft

        // Any visible ghost goes first and is never committed.
        dismiss(client, reason: .replaced)
        cancelCloudPauseWork(cancelInFlight: true)
        let style = ghostStyle(client)
        cachedGhostStyle = nil
        let isCalmHost = usesCalmReveal(for: bundle)
        let host: FeelHost = isCalmHost ? .calm : .native
        let launchFrames = refine != nil
            ? InstructedReplyFeel.launchFrames(host: host, refine: true)
            : InstructedReplyFeel.launchFrames(host: host)
        let firstFrame = launchFrames[0]
        dropCommandFromHistory(commandText: command.commandText)
        resetFallback()

        let draftTail = String(jobDraft.suffix(Self.instructedReplyDraftTailLength))
        let draftTailUTF16 = draftTail.utf16.count
        let draftTailRange = NSRange(
            location: max(0, jobCommandRange.location - draftTailUTF16),
            length: min(draftTailUTF16, jobCommandRange.location)
        )
        let jobID = UUID()
        let replyID = UUID().uuidString
        let now = currentTime()
        instructedReplyJob = InstructedReplyJob(
            id: jobID,
            replyID: replyID,
            bundleIdentifier: bundle,
            commandText: jobCommandText,
            commandRange: jobCommandRange,
            spinnerStartLocation: selection.location,
            draftTailFingerprint: draftTail,
            draftTailRange: draftTailRange,
            style: style,
            isCalmHost: isCalmHost,
            launchedAt: now,
            isRefine: refine != nil,
            spinnerFrame: firstFrame.text,
            launchFrames: launchFrames,
            phase: refine != nil ? .refining : .starting,
            phaseStartedAt: now
        )
        instructedReplyJob?.requestedAt = min(requestedAt ?? now, now)
        instructedReplyJob?.isSpoken = instructionIsSpoken
        startInstructedReplyTasks(
            jobID: jobID,
            replyID: replyID,
            bundle: bundle,
            instruction: command.instruction,
            draft: jobDraft,
            refineText: refine?.previousReply,
            instructionIsSpoken: instructionIsSpoken
        )
        // The request is already on its way: the synchronous mark into the
        // host never delays it. Leave the command untouched in the field;
        // mark the launch AFTER it at the caret so any host quirk or early
        // abort never destroys the command (state first: a key IMKit
        // delivers during the mark finds the job to restore).
        client.setMarkedText(
            FeelMarkedText.attributedString(firstFrame, base: style, calm: isCalmHost),
            selectionRange: NSRange(location: firstFrame.text.utf16.count, length: 0),
            replacementRange: Self.unset
        )
        guard instructedReplyJob?.id == jobID else { return }
        playFeel(firstFrame)
        installClickMonitorIfNeeded(bundle: bundle)
        recordInstructedReplyStage(instructionIsSpoken ? "writing-spoken" : "writing")
    }

    private func startInstructedReplyTasks(
        jobID: UUID,
        replyID: String,
        bundle: String,
        instruction: String,
        draft rawDraft: String,
        refineText: String?,
        instructionIsSpoken: Bool = false
    ) {
        guard var job = instructedReplyJob, job.id == jobID else { return }
        let sleep = sleepNanosecondsForTesting
        let firstDelay = instructedReplyWaitingDelayNanoseconds(after: job)
        job.spinnerTask = Task { @MainActor [weak self] in
            var delay = firstDelay
            while !Task.isCancelled {
                if let sleep {
                    try? await sleep(delay)
                } else {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled,
                      let self,
                      let next = self.advanceInstructedReplySpinner(jobID: jobID) else { return }
                delay = next
            }
        }
        let timeoutNanoseconds = UInt64(max(0, instructedReplyTimeoutSeconds) * 1_000_000_000)
        job.timeoutTask = Task { @MainActor [weak self] in
            if let sleep {
                try? await sleep(timeoutNanoseconds)
            } else {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            }
            guard !Task.isCancelled, let self, let liveJob = self.instructedReplyJob, liveJob.id == jobID else { return }
            self.handleInstructedReplyTimeout(job: liveJob)
        }
        let fieldSessionIdentifier = suggestionSessionIdentifier
        // Progress lines are text-free; asking for them is what lets the loom
        // say what the writer is really doing instead of guessing.
        let streamResponses = true
        let draft = GhostBrainRequest.fittedInstructedReplyDraft(
            rawDraft,
            instruction: instruction,
            app: bundle,
            fieldSessionIdentifier: fieldSessionIdentifier,
            opportunityID: replyID,
            refineText: refineText,
            streamResponses: streamResponses,
            instructionIsSpoken: instructionIsSpoken ? true : nil
        )
        let completion = instructedReplyCompletionForTesting
        let onPartial: @Sendable (GhostBrainResponse) -> Void = { [weak self] partial in
            guard let progress = partial.instructedReplyProgress else { return }
            Task { @MainActor [weak self] in
                self?.noteInstructedReplyProgress(progress, response: partial, jobID: jobID)
            }
        }
        job.requestTask = Task { [weak self] in
            let response: GhostBrainResponse
            if let completion {
                response = await completion(
                    InstructedReplyTestRequest(
                        draft: draft,
                        instruction: instruction,
                        refineText: refineText,
                        app: bundle,
                        replyID: replyID,
                        streamResponses: streamResponses,
                        instructionIsSpoken: instructionIsSpoken
                    ),
                    onPartial
                )
            } else {
                response = await GhostBrainClient.complete(
                    context: draft,
                    app: bundle,
                    fieldSessionIdentifier: fieldSessionIdentifier,
                    opportunityID: replyID,
                    requestKind: .instructedReply,
                    instruction: instruction,
                    refineText: refineText,
                    streamResponses: streamResponses,
                    instructionIsSpoken: instructionIsSpoken ? true : nil,
                    onPartial: onPartial
                )
            }
            guard !Task.isCancelled else { return }
            await self?.finishInstructedReply(jobID: jobID, response: response)
        }
        instructedReplyJob = job
    }

    /// The wait before the waiting animation's next step: the next launch
    /// frame's own delay, then the loom's step for this host.
    private func instructedReplyWaitingDelayNanoseconds(after job: InstructedReplyJob) -> UInt64 {
        if let override = instructedReplySpinnerIntervalNanoseconds { return override }
        let next = job.launchIndex + 1
        let milliseconds = next < job.launchFrames.count
            ? job.launchFrames[next].delayMilliseconds
            : InstructedReplyFeel.loomStepMilliseconds(host: job.host)
        return Self.nanoseconds(milliseconds: milliseconds)
    }

    /// Advances `job` by one waiting step: the next launch frame, then the
    /// loom in the job's current phase (promoting a long `drafting` to
    /// `stillDrafting`).
    private static func nextInstructedReplyWaitingFrame(_ job: inout InstructedReplyJob, now: Date) -> FeelFrame {
        if job.launchIndex + 1 < job.launchFrames.count {
            job.launchIndex += 1
            return job.launchFrames[job.launchIndex]
        }
        job.launchIndex = job.launchFrames.count
        if job.phase == .drafting,
           now.timeIntervalSince(job.phaseStartedAt) >= instructedReplyStillDraftingSeconds {
            job.phase = .stillDrafting
            job.phaseStartedAt = now
        }
        let age = max(0, Int((now.timeIntervalSince(job.phaseStartedAt) * 1_000).rounded()))
        let frame = InstructedReplyFeel.loomFrame(
            tick: job.loomTick,
            phase: job.phase,
            phaseAgeMilliseconds: age,
            host: job.host
        )
        job.loomTick += 1
        return frame
    }

    /// Marks the next waiting frame and returns the delay before the one
    /// after it, or `nil` to stop animating.
    private func advanceInstructedReplySpinner(jobID: UUID) -> UInt64? {
        guard var job = instructedReplyJob, job.id == jobID, job.reveal == nil, let client = activeClient() else {
            return nil
        }
        guard !isSecureEventInputEnabled() else {
            restoreInstructedReply(client, reason: .secureInput)
            onInstructedReplySpinnerTickForTesting?()
            return nil
        }
        let marked = client.markedRange()
        guard marked.location != NSNotFound, marked.length > 0 else {
            // No marked text exists anymore (the host committed or cleared it).
            // Never re-mark a second frame; if a committed frame sits at the
            // recorded spinner start, finish/restore removes it. Either way,
            // stop animating.
            job.spinnerTask = nil
            instructedReplyJob = job
            onInstructedReplySpinnerTickForTesting?()
            return nil
        }
        let frame = Self.nextInstructedReplyWaitingFrame(&job, now: currentTime())
        job.spinnerFrame = frame.text
        instructedReplyJob = job
        client.setMarkedText(
            FeelMarkedText.attributedString(frame, base: job.style, calm: job.isCalmHost),
            selectionRange: NSRange(location: frame.text.utf16.count, length: 0),
            replacementRange: Self.unset
        )
        playFeel(frame)
        onInstructedReplySpinnerTickForTesting?()
        return instructedReplyWaitingDelayNanoseconds(after: job)
    }

    /// Adopts a real, text-free progress line for the live job: the loom
    /// only ever moves forward, and `.wait` plays once on entering
    /// `drafting` when the writer has already waited a moment.
    @MainActor
    private func noteInstructedReplyProgress(
        _ progress: InstructedReplyProgress,
        response: GhostBrainResponse,
        jobID: UUID
    ) {
        guard var job = instructedReplyJob, job.id == jobID, job.reveal == nil else { return }
        if let opportunityID = response.opportunityID, opportunityID != job.replyID { return }
        ServedConfiguration.adopt(response)
        let phase = Self.writingPhase(for: progress)
        guard Self.instructedReplyPhaseOrder(phase) > Self.instructedReplyPhaseOrder(job.phase) else { return }
        let now = currentTime()
        job.phase = phase
        job.phaseStartedAt = now
        var playsWait = false
        if phase == .drafting, !job.enteredDrafting {
            job.enteredDrafting = true
            playsWait = now.timeIntervalSince(job.launchedAt) >= Self.instructedReplyWaitCueMinimumSeconds
        }
        instructedReplyJob = job
        Self.instructedReplyLogger.notice("instructed-reply phase=\(phase.rawValue, privacy: .public)")
        onInstructedReplyPhaseForTesting?(phase)
        if playsWait {
            playFeelCue(.wait)
        }
    }

    /// Checks whether the job's current spinner frame was committed as real
    /// text starting exactly at `location`. Matching only the active frame
    /// avoids eating unrelated trailing punctuation (such as `".."`).
    private static func committedSpinnerRange(
        at location: Int,
        frame: String,
        client: IMKTextInput
    ) -> NSRange? {
        guard location != NSNotFound, location >= 0, !frame.isEmpty else { return nil }
        let range = NSRange(location: location, length: frame.utf16.count)
        return client.attributedSubstring(from: range)?.string == frame ? range : nil
    }

    /// Distinguishes a genuine model decline / post-generation rejection
    /// (`.declined` — "try adding a detail") from an infrastructure, gate,
    /// cancellation, or timeout failure (`.unreachable` — "couldn't reach the
    /// writer"). Returns `nil` when `response` does not match `expectedReplyID`.
    static func instructedReplyFailureNoteKind(
        for response: GhostBrainResponse,
        expectedReplyID: String
    ) -> InstructedReplyFailureNoteKind? {
        let matchingReplyID = response.opportunityID.map { $0 == expectedReplyID } ?? true
        guard matchingReplyID else { return nil }

        if let parsedReason = response.reason.flatMap(SuggestionDecisionReason.init(rawValue:)) {
            switch parsedReason {
            // Pre- or post-inference privacy, target, scene, or runtime blocks
            // are never a model decline — even if a raw candidate arrived
            // before the gate flipped.
            case .suggestionsPaused, .fieldTargetLost, .promptInjectionScene,
                 .runtimeUnavailable, .timeout, .protocolError,
                 .sensitiveScene, .noIncomingTurn, .resolvedConversation,
                 .ambiguousChoice, .nonActionableScene, .completeSentenceScene,
                 .multipleQuestionsScene, .ambiguousReferenceScene, .emptyPrompt:
                return .unreachable
            case .unsafeCharacter, .promptLeak, .prefixReplay, .contextReplay,
                 .selfRepetition, .sceneEcho, .unsupportedFact, .lowConfidence:
                return .declined
            case .emptyOutput, .noSuggestion:
                return response.generated == true ? .declined : .unreachable
            case .shown, .supersededByTyping, .notAtGrowingEdge, .behindVisibleGhost:
                break
            }
        }

        switch response.outcome {
        case .suggestion:
            let trimmed = response.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? .declined : nil
        case .silence:
            return response.generated == true ? .declined : .unreachable
        case .unavailable, .timeout, .error, .invalidRequest, .recorded:
            return .unreachable
        }
    }

    @MainActor
    private func handleInstructedReplyTimeout(job: InstructedReplyJob) {
        reportInstructedReplyFailure(.timeout, job: job)
        if ServedConfiguration.cloudPauseEnabled,
           Self.suggestionsActiveInDefaults(),
           !isSecureEventInputEnabled(),
           let client = activeClient(),
           (client.bundleIdentifier() ?? "") == job.bundleIdentifier,
           !Self.isOutcomeExcluded(bundleIdentifier: job.bundleIdentifier) {
            showInstructedReplyFailureNote(.unreachable, for: job, client: client)
            return
        }
        restoreInstructedReply(activeClient(), reason: .timeout)
    }

    @MainActor
    private func finishInstructedReply(jobID: UUID, response: GhostBrainResponse) {
        guard let job = instructedReplyJob, job.id == jobID, job.reveal == nil else { return }
        ServedConfiguration.adopt(response)
        let text = response.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matchingReplyID = response.opportunityID.map { $0 == job.replyID } ?? true
        guard response.outcome == .suggestion,
              !text.isEmpty,
              matchingReplyID,
              ServedConfiguration.cloudPauseEnabled,
              Self.suggestionsActiveInDefaults() else {
            if let noteKind = Self.instructedReplyFailureNoteKind(for: response, expectedReplyID: job.replyID),
               ServedConfiguration.cloudPauseEnabled,
               Self.suggestionsActiveInDefaults(),
               !isSecureEventInputEnabled(),
               let client = activeClient(),
               (client.bundleIdentifier() ?? "") == job.bundleIdentifier,
               !Self.isOutcomeExcluded(bundleIdentifier: job.bundleIdentifier) {
                reportInstructedReplyFailure(noteKind.eventReason, job: job)
                showInstructedReplyFailureNote(noteKind, for: job, client: client)
                return
            }
            if isSecureEventInputEnabled() {
                restoreInstructedReply(activeClient(), reason: .secureInput)
            } else {
                restoreInstructedReply(activeClient(), reason: .failed)
            }
            return
        }
        guard let client = activeClient() else {
            discardInstructedReply()
            return
        }
        guard !isSecureEventInputEnabled() else {
            restoreInstructedReply(client, reason: .secureInput)
            return
        }
        let bundle = client.bundleIdentifier() ?? ""
        guard bundle == job.bundleIdentifier else {
            // Never write into a different app; every app change already
            // removed the spinner where it was marked.
            discardInstructedReply()
            return
        }
        guard !Self.isOutcomeExcluded(bundleIdentifier: bundle) else {
            restoreInstructedReply(client, reason: .failed)
            return
        }
        // A steering follow-up is one rewrite; only a fresh `@@` offers a
        // second take.
        // One version only (owner decision, 2026-11-29): no alternate take,
        // no flip. A different result comes from asking again.
        let alternate: String? = nil
        if beginInstructedReplyReveal(jobID: jobID, client: client, text: text, alternate: alternate) {
            return
        }
        completeInstructedReply(jobID: jobID, text: text, alternate: alternate, showsFlipLabel: true, client: client)
    }

    /// Types the verified reply out as marked text after the untouched
    /// command (" → reply"), then lands it exactly the instant way. Returns
    /// `false`, touching nothing, whenever the reveal cannot run safely: no
    /// marked frame to replace, a non-empty selection, or a command or draft
    /// tail that no longer reads back exactly.
    private func beginInstructedReplyReveal(
        jobID: UUID,
        client: IMKTextInput,
        text: String,
        alternate: String?
    ) -> Bool {
        guard var job = instructedReplyJob, job.id == jobID, job.reveal == nil else { return false }
        let selection = client.selectedRange()
        guard selection.location != NSNotFound, selection.length == 0 else { return false }
        let marked = client.markedRange()
        guard marked.location != NSNotFound, marked.length > 0 else { return false }
        guard client.attributedSubstring(from: job.commandRange)?.string == job.commandText,
              job.draftTailFingerprint.isEmpty
                || client.attributedSubstring(from: job.draftTailRange)?.string == job.draftTailFingerprint else {
            return false
        }
        let frames = Self.instructedReplyRevealFrames(reply: text, host: job.host)
        guard !frames.isEmpty else { return false }
        job.spinnerTask?.cancel()
        job.spinnerTask = nil
        job.timeoutTask?.cancel()
        job.timeoutTask = nil
        job.requestTask = nil
        job.reveal = InstructedReplyReveal(text: text, alternate: alternate, frames: frames, index: 0)
        instructedReplyJob = job
        switch markInstructedReplyRevealFrame(jobID: jobID, index: 0, client: client) {
        case .shown:
            if instructedReplyJob?.id == jobID {
                instructedReplyJob?.firstVisibleAt = currentTime()
            }
        case .fallBack:
            completeInstructedReply(jobID: jobID, text: text, alternate: alternate, showsFlipLabel: true, client: client)
            return true
        case .aborted:
            return true
        }
        Self.instructedReplyLogger.notice("instructed-reply stage=revealing")
        let feelSleep = feelSleeper()
        let hold = Self.nanoseconds(milliseconds: frames.last?.delayMilliseconds ?? 0)
        let task = Task { @MainActor [weak self] in
            for index in frames.indices.dropFirst() {
                try? await feelSleep(Self.nanoseconds(milliseconds: frames[index].delayMilliseconds))
                guard !Task.isCancelled, let controller = self else { return }
                switch controller.markInstructedReplyRevealFrame(jobID: jobID, index: index, client: nil) {
                case .shown:
                    continue
                case .fallBack:
                    controller.completeInstructedReply(jobID: jobID, text: text, alternate: alternate, showsFlipLabel: true)
                    return
                case .aborted:
                    return
                }
            }
            // Hold the finished reply for one beat, then land it.
            try? await feelSleep(hold)
            guard !Task.isCancelled, let controller = self else { return }
            controller.completeInstructedReply(jobID: jobID, text: text, alternate: alternate, showsFlipLabel: true)
        }
        instructedReplyJob?.revealTask = task
        return true
    }

    private func markInstructedReplyRevealFrame(
        jobID: UUID,
        index: Int,
        client providedClient: IMKTextInput?
    ) -> InstructedReplyRevealStep {
        guard var job = instructedReplyJob,
              job.id == jobID,
              var reveal = job.reveal,
              index < reveal.frames.count else { return .aborted }
        guard !isSecureEventInputEnabled() else {
            restoreInstructedReply(providedClient ?? activeClient(), reason: .secureInput)
            return .aborted
        }
        guard let client = providedClient ?? activeClient() else { return .fallBack }
        if providedClient == nil {
            guard (client.bundleIdentifier() ?? "") == job.bundleIdentifier else { return .fallBack }
            let marked = client.markedRange()
            guard marked.location != NSNotFound, marked.length > 0 else { return .fallBack }
        }
        let frame = reveal.frames[index]
        // State first (see `markInstructedReplyHintFrame`): a key delivered
        // during the synchronous call may restore or land this job, and a
        // stale write-back afterwards would resurrect it.
        reveal.index = index
        job.reveal = reveal
        job.spinnerFrame = frame.text
        instructedReplyJob = job
        client.setMarkedText(
            FeelMarkedText.attributedString(frame, base: job.style, calm: job.isCalmHost),
            selectionRange: NSRange(location: frame.text.utf16.count, length: 0),
            replacementRange: Self.unset
        )
        guard instructedReplyJob?.id == jobID, instructedReplyJob?.reveal != nil else { return .aborted }
        playFeel(frame)
        return .shown
    }

    /// A key during the arrival lands the reply now instead of waiting.
    private func finishInstructedReplyRevealNow(jobID: UUID, showsFlipLabel: Bool, client: IMKTextInput? = nil) {
        guard let job = instructedReplyJob, job.id == jobID, let reveal = job.reveal else { return }
        job.revealTask?.cancel()
        completeInstructedReply(
            jobID: jobID,
            text: reveal.text,
            alternate: reveal.alternate,
            showsFlipLabel: showsFlipLabel,
            client: client
        )
    }

    /// Today's verified insert: re-check every gate, clear the marked frame,
    /// re-verify the command text and draft tail, and replace exactly
    /// `job.commandRange` with the reply in one `insertText` (one undo step).
    private func completeInstructedReply(
        jobID: UUID,
        text: String,
        alternate: String?,
        showsFlipLabel: Bool,
        client providedClient: IMKTextInput? = nil
    ) {
        guard let job = instructedReplyJob, job.id == jobID else { return }
        guard let client = providedClient ?? activeClient() else {
            discardInstructedReply()
            return
        }
        guard !isSecureEventInputEnabled() else {
            restoreInstructedReply(client, reason: .secureInput)
            return
        }
        let bundle = client.bundleIdentifier() ?? ""
        guard bundle == job.bundleIdentifier else {
            discardInstructedReply()
            return
        }
        guard !Self.isOutcomeExcluded(bundleIdentifier: bundle),
              ServedConfiguration.cloudPauseEnabled,
              Self.suggestionsActiveInDefaults() else {
            restoreInstructedReply(client, reason: .failed)
            return
        }
        instructedReplyJob = nil
        job.cancelTasks()
        removeClickMonitorIfIdle()

        let selection = client.selectedRange()
        let hasNonEmptySelection = selection.location != NSNotFound && selection.length > 0
        if hasNonEmptySelection {
            // Never touch a non-empty selection; clear only explicitly marked
            // spinner text and log "lost".
            let marked = client.markedRange()
            if marked.location != NSNotFound, marked.length > 0 {
                client.setMarkedText(
                    "",
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: Self.unset
                )
            }
            recordInstructedReplyStage("lost")
            reportInstructedReplyFailure(.lost, job: job)
            reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
            return
        }

        // Decide from `markedRange()` BEFORE mutating, and never extend
        // `insertText`'s `replacementRange` past `job.commandRange`. Even if a
        // host both reads a stale cache and misreports `markedRange() == NSNotFound`
        // (while the spinner is actually still marked), clearing marked text
        // removes the hidden spinner and replacing ONLY `job.commandRange`
        // can never delete real characters after the caret. Any genuinely
        // committed trailing spinner frame (from host unmark or commit-on-clear)
        // is cleaned up in `verifyAndCompleteInstructedReplyInsert` once the
        // insert has settled.
        let isCalmHost = usesCalmReveal(for: bundle)
        let markedBeforeClear = client.markedRange()
        let hadMarkedSpinner = markedBeforeClear.location != NSNotFound && markedBeforeClear.length > 0
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )

        // Re-verify the command text and draft tail after clearing the spinner.
        let commandStillPresent = client.attributedSubstring(from: job.commandRange)?.string == job.commandText
        let draftTailMatches = job.draftTailFingerprint.isEmpty
            || client.attributedSubstring(from: job.draftTailRange)?.string == job.draftTailFingerprint
        let postClearSelection = client.selectedRange()
        let postClearNonEmptySelection = postClearSelection.location != NSNotFound && postClearSelection.length > 0
        guard commandStillPresent, draftTailMatches, !postClearNonEmptySelection else {
            if !isCalmHost {
                // On synchronous hosts, a fresh read after `setMarkedText("")`
                // is reliable — check regardless of `hadMarkedSpinner` so
                // commit-on-clear hosts never leave the spinner as real text.
                if !postClearNonEmptySelection,
                   let committed = Self.committedSpinnerRange(
                       at: job.spinnerStartLocation,
                       frame: job.spinnerFrame,
                       client: client
                   ) {
                    client.insertText("", replacementRange: committed)
                }
            } else if !hadMarkedSpinner, !postClearNonEmptySelection {
                // On calm/async hosts when `markedRange()` reported `NSNotFound`,
                // wait ~100 ms for `setMarkedText("")` to settle before deciding
                // whether a pre-committed spinner remains after the untouched command.
                scheduleCalmArtifactCleanup(
                    .spinner(
                        bundle: bundle,
                        commandRange: job.commandRange,
                        commandText: job.commandText,
                        startLocation: job.spinnerStartLocation,
                        frame: job.spinnerFrame,
                        restoreReason: nil
                    )
                )
            }
            recordInstructedReplyStage("lost")
            reportInstructedReplyFailure(.lost, job: job)
            reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
            return
        }

        client.insertText(text, replacementRange: job.commandRange)
        // This keyboard's own edit, not a different conversation: the next
        // scheduled read must not mistake it for a content reset.
        lastScheduledContextTail = ""
        breakHistorySegment()
        resetFallback()

        if isCalmHost {
            // Async (Chromium/Electron) hosts apply `insertText` after the
            // call returns; defer the post-insert check so we neither log a
            // false "replacement-ignored" nor drop Reply Lab outcomes. Any key
            // arriving within this window probes the host at the top of
            // `handle()`: if the command is already gone we complete
            // synchronously; if it is still visible we treat the early read as
            // inconclusive, keep this timer running, and attribute Reply Lab
            // outcomes provisionally.
            let expectedFieldGeneration = replyLabFieldGeneration
            let sleep = sleepNanosecondsForTesting
            let delay = Self.instructedReplyAsyncPostInsertVerifyNanoseconds
            cancelPendingInstructedReplyVerification()
            let task = Task { @MainActor [weak self] in
                if let sleep {
                    try? await sleep(delay)
                } else {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled,
                      let self,
                      let pending = self.pendingInstructedReplyVerification,
                      pending.job.id == job.id else {
                    return
                }
                self.pendingInstructedReplyVerification = nil
                guard !self.isSecureEventInputEnabled(),
                      let liveClient = self.activeClient(),
                      (liveClient.bundleIdentifier() ?? "") == pending.bundle,
                      self.replyLabFieldGeneration == pending.expectedFieldGeneration else {
                    return
                }
                self.verifyAndCompleteInstructedReplyInsert(
                    client: liveClient,
                    job: pending.job,
                    text: pending.text,
                    bundle: pending.bundle,
                    alternate: pending.alternate,
                    showsFlipLabel: pending.showsFlipLabel,
                    alreadyAttributed: pending.provisionallyAttributed
                )
            }
            pendingInstructedReplyVerification = PendingInstructedReplyVerification(
                job: job,
                text: text,
                bundle: bundle,
                alternate: alternate,
                showsFlipLabel: showsFlipLabel,
                expectedFieldGeneration: expectedFieldGeneration,
                task: task
            )
            return
        }

        verifyAndCompleteInstructedReplyInsert(
            client: client,
            job: job,
            text: text,
            bundle: bundle,
            alternate: alternate,
            showsFlipLabel: showsFlipLabel
        )
    }

    private func cancelPendingInstructedReplyVerification() {
        pendingInstructedReplyVerification?.task.cancel()
        pendingInstructedReplyVerification = nil
    }

    private func flushPendingInstructedReplyVerificationIfNeeded(client: IMKTextInput) {
        guard var pending = pendingInstructedReplyVerification else { return }
        guard !isSecureEventInputEnabled(),
              (client.bundleIdentifier() ?? "") == pending.bundle,
              replyLabFieldGeneration == pending.expectedFieldGeneration else {
            cancelPendingInstructedReplyVerification()
            return
        }
        // On async (`usesCalmReveal` / Chromium / Electron) hosts, a key can
        // arrive before the renderer has refreshed `attributedSubstring`. If
        // the command text is still visible here, treat the early flush as
        // inconclusive — keep the deferred timer/verification and attribute
        // provisionally — instead of concluding "replacement-ignored" and
        // clearing `activeCloudReply`.
        if client.attributedSubstring(from: pending.job.commandRange)?.string == pending.job.commandText {
            if !pending.provisionallyAttributed {
                attributeInsertedInstructedReply(
                    job: pending.job,
                    text: pending.text,
                    bundle: pending.bundle
                )
                pending.provisionallyAttributed = true
                pending.expectedFieldGeneration = replyLabFieldGeneration
                pendingInstructedReplyVerification = pending
            }
            return
        }
        pendingInstructedReplyVerification = nil
        pending.task.cancel()
        // A key is already arriving: no flip label that it would take down.
        verifyAndCompleteInstructedReplyInsert(
            client: client,
            job: pending.job,
            text: pending.text,
            bundle: pending.bundle,
            alternate: pending.alternate,
            showsFlipLabel: false,
            alreadyAttributed: pending.provisionallyAttributed,
            commandVerifiedAbsent: true
        )
    }

    @MainActor
    private func showInstructedReplyFailureNote(
        _ kind: InstructedReplyFailureNoteKind,
        for job: InstructedReplyJob,
        client: IMKTextInput
    ) {
        instructedReplyJob = nil
        job.cancelTasks()
        discardInstructedReplyDeclinedNote()

        let noteText = kind.ghostNote
        let isCalmHost = usesCalmReveal(for: job.bundleIdentifier)
        let markedBeforeClear = client.markedRange()
        let hadMarkedSpinner = markedBeforeClear.location != NSNotFound && markedBeforeClear.length > 0
        if hadMarkedSpinner {
            // Atomically replace the marked spinner with the brief ghost note
            // (never inserted as real text).
            client.setMarkedText(
                NSAttributedString(string: noteText, attributes: job.style),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: Self.unset
            )
            armInstructedReplyDeclinedNote(kind, for: job)
            reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
            return
        }

        let selection = client.selectedRange()
        if selection.location != NSNotFound, selection.length > 0 {
            if !state.isVisible { removeClickMonitor() }
            recordInstructedReplyStage("lost", reason: .failed)
            reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
            return
        }
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        if isCalmHost {
            // On calm/async hosts when `markedRange()` reported `NSNotFound`,
            // never delete a committed spinner synchronously (reads may still
            // reflect a just-cleared hidden marked spinner). Wait ~100 ms for
            // the clear to settle before removing any genuinely committed
            // spinner and showing the failure note.
            scheduleCalmArtifactCleanup(
                .failureNote(job: job, noteKind: kind, suppressed: false)
            )
            reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
            return
        }
        if let committed = Self.committedSpinnerRange(
            at: job.spinnerStartLocation,
            frame: job.spinnerFrame,
            client: client
        ) {
            client.insertText("", replacementRange: committed)
        }
        guard client.attributedSubstring(from: job.commandRange)?.string == job.commandText else {
            if !state.isVisible { removeClickMonitor() }
            recordInstructedReplyStage("lost", reason: .failed)
            reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
            return
        }
        client.setMarkedText(
            NSAttributedString(string: noteText, attributes: job.style),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        armInstructedReplyDeclinedNote(kind, for: job)
        reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
    }

    @MainActor
    private func armInstructedReplyDeclinedNote(
        _ kind: InstructedReplyFailureNoteKind,
        for job: InstructedReplyJob
    ) {
        let noteText = kind.ghostNote
        let noteID = UUID()
        let delay = instructedReplyDeclinedNoteNanoseconds
        let sleep = sleepNanosecondsForTesting
        let dismissTask = Task { @MainActor [weak self] in
            if let sleep {
                try? await sleep(delay)
            } else {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled,
                  let self,
                  self.instructedReplyDeclinedNote?.id == noteID else {
                return
            }
            self.clearInstructedReplyDeclinedNote(self.activeClient())
        }
        instructedReplyDeclinedNote = InstructedReplyDeclinedNote(
            id: noteID,
            bundleIdentifier: job.bundleIdentifier,
            commandRange: job.commandRange,
            commandText: job.commandText,
            startLocation: job.spinnerStartLocation,
            text: noteText,
            dismissTask: dismissTask
        )
        installClickMonitorIfNeeded(bundle: job.bundleIdentifier)
        recordInstructedReplyStage(kind.diagnosticStage)
        playFeelCue(kind.cue)
    }

    private func clearInstructedReplyDeclinedNote(_ client: IMKTextInput?) {
        guard let note = instructedReplyDeclinedNote else { return }
        instructedReplyDeclinedNote = nil
        note.dismissTask?.cancel()
        removeClickMonitorIfIdle()
        let deferredCalmCleanup = clearInstructedReplyOverlay(
            client,
            bundle: note.bundleIdentifier,
            anchorRange: note.commandRange,
            anchorText: note.commandText,
            startLocation: note.startLocation,
            text: note.text,
            signalsNoteCleared: true
        )
        if !deferredCalmCleanup {
            onInstructedReplyDeclinedNoteClearedForTesting?()
        }
    }

    /// Removes marked text this keyboard placed right after `anchorText`
    /// (a brief note, the armed hint, or the flip label) without ever
    /// committing it: clears the marked range, and on a synchronous host
    /// deletes an exact committed copy at `startLocation`. Under Secure Input
    /// reads nothing beyond `markedRange`; never touches a non-empty
    /// selection or another app. Returns `true` when a calm host's check was
    /// deferred until `setMarkedText("")` settles.
    @discardableResult
    private func clearInstructedReplyOverlay(
        _ client: IMKTextInput?,
        bundle: String,
        anchorRange: NSRange,
        anchorText: String,
        startLocation: Int,
        text: String,
        signalsNoteCleared: Bool = false
    ) -> Bool {
        guard let client else { return false }
        let isCalmHost = usesCalmReveal(for: bundle)
        let markedBeforeClear = client.markedRange()
        let hadMarked = markedBeforeClear.location != NSNotFound && markedBeforeClear.length > 0
        if isSecureEventInputEnabled() {
            if hadMarked {
                client.setMarkedText(
                    "",
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: Self.unset
                )
            }
            return false
        }
        guard (client.bundleIdentifier() ?? "") == bundle else { return false }
        if hadMarked {
            client.setMarkedText(
                "",
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: Self.unset
            )
            if !isCalmHost {
                // Sync commit-on-clear hosts may commit the marked text on
                // `setMarkedText("")`; a fresh read is reliable here.
                let postSelection = client.selectedRange()
                let postSelectionEmpty = postSelection.location == NSNotFound || postSelection.length == 0
                if postSelectionEmpty,
                   let committed = Self.committedSpinnerRange(at: startLocation, frame: text, client: client) {
                    client.insertText("", replacementRange: committed)
                }
            }
            return false
        }
        let selection = client.selectedRange()
        guard selection.location == NSNotFound || selection.length == 0 else { return false }
        client.setMarkedText(
            "",
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        if isCalmHost {
            // Calm host where `markedRange()` reported `NSNotFound`: wait
            // ~100 ms for the clear to settle before deleting an exact
            // committed copy (only if the anchor is still in place and the
            // selection is empty).
            scheduleCalmArtifactCleanup(
                .note(
                    bundle: bundle,
                    commandRange: anchorRange,
                    commandText: anchorText,
                    startLocation: startLocation,
                    text: text,
                    signalsNoteCleared: signalsNoteCleared
                )
            )
            return true
        }
        if let committed = Self.committedSpinnerRange(at: startLocation, frame: text, client: client) {
            client.insertText("", replacementRange: committed)
        }
        return false
    }

    private func discardInstructedReplyDeclinedNote() {
        guard let note = instructedReplyDeclinedNote else { return }
        instructedReplyDeclinedNote = nil
        note.dismissTask?.cancel()
        removeClickMonitorIfIdle()
    }

    private func scheduleCalmArtifactCleanup(_ kind: PendingInstructedReplyCalmCleanup.Kind) {
        cancelPendingCalmArtifactCleanup()
        let pending = PendingInstructedReplyCalmCleanup(kind: kind)
        let pendingID = pending.id
        let sleep = sleepNanosecondsForTesting
        let delay = Self.instructedReplyAsyncPostInsertVerifyNanoseconds
        pending.task = Task { @MainActor [weak self] in
            if let sleep {
                try? await sleep(delay)
            } else {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled,
                  let self,
                  let live = self.pendingCalmArtifactCleanup,
                  live.id == pendingID else {
                return
            }
            self.pendingCalmArtifactCleanup = nil
            self.finishCalmArtifactCleanup(live.kind)
        }
        pendingCalmArtifactCleanup = pending
    }

    private func suppressPendingCalmFailureNote() {
        guard let pending = pendingCalmArtifactCleanup else { return }
        if case let .failureNote(job, noteKind, false) = pending.kind {
            pending.kind = .failureNote(job: job, noteKind: noteKind, suppressed: true)
        }
    }

    private func cancelPendingCalmArtifactCleanup() {
        pendingCalmArtifactCleanup?.task?.cancel()
        pendingCalmArtifactCleanup = nil
    }

    @MainActor
    private func finishCalmArtifactCleanup(_ kind: PendingInstructedReplyCalmCleanup.Kind) {
        switch kind {
        case let .spinner(bundle, commandRange, commandText, startLocation, frame, restoreReason):
            let intact: Bool
            if !isSecureEventInputEnabled(),
               let liveClient = activeClient(),
               (liveClient.bundleIdentifier() ?? "") == bundle {
                let selection = liveClient.selectedRange()
                let selectionEmpty = selection.location == NSNotFound || selection.length == 0
                let commandStillPresent = liveClient.attributedSubstring(from: commandRange)?.string == commandText
                if selectionEmpty, commandStillPresent {
                    if let committed = Self.committedSpinnerRange(
                        at: startLocation,
                        frame: frame,
                        client: liveClient
                    ) {
                        liveClient.insertText("", replacementRange: committed)
                    }
                    intact = true
                } else {
                    intact = false
                }
            } else {
                intact = false
            }
            if let restoreReason {
                recordInstructedReplyStage(intact ? "restored" : "lost", reason: restoreReason)
            }
            onInstructedReplyCalmCleanupCompletedForTesting?()

        case let .failureNote(job, noteKind, suppressed):
            var showedNote = false
            if !isSecureEventInputEnabled(),
               let liveClient = activeClient(),
               (liveClient.bundleIdentifier() ?? "") == job.bundleIdentifier {
                let selection = liveClient.selectedRange()
                let selectionEmpty = selection.location == NSNotFound || selection.length == 0
                let commandStillPresent = liveClient.attributedSubstring(from: job.commandRange)?.string == job.commandText
                if selectionEmpty, commandStillPresent {
                    if let committed = Self.committedSpinnerRange(
                        at: job.spinnerStartLocation,
                        frame: job.spinnerFrame,
                        client: liveClient
                    ) {
                        liveClient.insertText("", replacementRange: committed)
                    }
                    if !suppressed,
                       instructedReplyJob == nil,
                       instructedReplyDeclinedNote == nil,
                       ServedConfiguration.cloudPauseEnabled,
                       Self.suggestionsActiveInDefaults(),
                       !Self.isOutcomeExcluded(bundleIdentifier: job.bundleIdentifier) {
                        liveClient.setMarkedText(
                            NSAttributedString(string: noteKind.ghostNote, attributes: job.style),
                            selectionRange: NSRange(location: 0, length: 0),
                            replacementRange: Self.unset
                        )
                        armInstructedReplyDeclinedNote(noteKind, for: job)
                        showedNote = true
                    }
                }
            }
            if !showedNote, !suppressed {
                if !state.isVisible && instructedReplyJob == nil && instructedReplyDeclinedNote == nil {
                    removeClickMonitor()
                }
                recordInstructedReplyStage("lost", reason: .failed)
            }
            onInstructedReplyCalmCleanupCompletedForTesting?()

        case let .note(bundle, commandRange, commandText, startLocation, text, signalsNoteCleared):
            if !isSecureEventInputEnabled(),
               let liveClient = activeClient(),
               (liveClient.bundleIdentifier() ?? "") == bundle {
                let selection = liveClient.selectedRange()
                let selectionEmpty = selection.location == NSNotFound || selection.length == 0
                let commandStillPresent = liveClient.attributedSubstring(from: commandRange)?.string == commandText
                if selectionEmpty, commandStillPresent,
                   let committed = Self.committedSpinnerRange(
                       at: startLocation,
                       frame: text,
                       client: liveClient
                   ) {
                    liveClient.insertText("", replacementRange: committed)
                }
            }
            if signalsNoteCleared {
                onInstructedReplyDeclinedNoteClearedForTesting?()
            }
            onInstructedReplyCalmCleanupCompletedForTesting?()
        }
    }

    private func attributeInsertedInstructedReply(
        job: InstructedReplyJob,
        text: String,
        bundle: String
    ) {
        // Reply Lab: the inserted message was shown and accepted whole, and a
        // later Return that clears the field reports `.sent` for it.
        guard ServedConfiguration.replyLabEnabled else {
            clearActiveCloudReply()
            return
        }
        guard UUID(uuidString: job.replyID) != nil else { return }
        noteObservedBundle(bundle)
        let shownAt = Date()
        activeCloudReply = ActiveCloudReply(
            replyID: job.replyID,
            bundleIdentifier: bundle,
            fieldGeneration: replyLabFieldGeneration,
            shownAt: shownAt
        )
        reportCloudReplyOutcome(.shown, replyID: job.replyID)
        reportCloudReplyOutcome(
            .acceptedAll,
            replyID: job.replyID,
            acceptedCharacters: min(text.count, ReplyOutcomeEvent.maximumAcceptedCharacters),
            shownAt: shownAt
        )
        noteReplyLabAccepted(job.replyID)
    }

    private func verifyAndCompleteInstructedReplyInsert(
        client: IMKTextInput,
        job: InstructedReplyJob,
        text: String,
        bundle: String,
        alternate: String? = nil,
        showsFlipLabel: Bool = false,
        alreadyAttributed: Bool = false,
        commandVerifiedAbsent: Bool = false
    ) {
        // Post-insert check: if the command text is still present at
        // commandRange (host ignored replacementRange), never insert again.
        if !commandVerifiedAbsent,
           client.attributedSubstring(from: job.commandRange)?.string == job.commandText {
            let retractedShownAt = activeCloudReply?.replyID == job.replyID ? activeCloudReply?.shownAt : nil
            clearActiveCloudReply()
            if alreadyAttributed {
                messageAcceptedReplyIDs.removeAll { $0 == job.replyID }
                if var pendingSend = pendingReplyLabSend {
                    if pendingSend.replyID == job.replyID {
                        pendingSend.replyID = nil
                    }
                    pendingSend.linkedReplyIDs.removeAll { $0 == job.replyID }
                    pendingReplyLabSend = pendingSend
                }
                reportCloudReplyOutcome(.retracted, replyID: job.replyID, shownAt: retractedShownAt)
            }
            recordInstructedReplyStage("replacement-ignored")
            reportInstructedReplyFailure(.replacementIgnored, job: job)
            return
        }

        // Defensive cleanup: if the job's current spinner frame still sits
        // right after the inserted reply, remove it with an empty replacement.
        let postSelection = client.selectedRange()
        let postSelectionEmpty = postSelection.location == NSNotFound || postSelection.length == 0
        if postSelectionEmpty,
           let trailingSpinner = Self.committedSpinnerRange(
               at: job.commandRange.location + text.utf16.count,
               frame: job.spinnerFrame,
               client: client
           ) {
            client.insertText("", replacementRange: trailingSpinner)
        }

        recordInstructedReplyStage("inserted")
        reportInstructedReplyLatency(job: job)
        if !alreadyAttributed {
            attributeInsertedInstructedReply(job: job, text: text, bundle: bundle)
        }
        rememberFreshInstructedReply(job: job, text: text, alternate: alternate, bundle: bundle)
        if showsFlipLabel, showsInstructedReplyLandedCheck {
            showInstructedReplyLandedCheck(client)
        }
    }

    /// Removes only the spinner (the command itself was never removed):
    /// clears marked text (always with an empty selection even if `markedRange`
    /// misreports `NSNotFound`, mirroring ghost dismissal), and on synchronous
    /// hosts replaces an exact committed spinner frame at `spinnerStartLocation`
    /// with `""`. Under Secure Input reads nothing beyond `markedRange` and
    /// arms a short latch to swallow the next plain Return/keypad Enter. Never
    /// rewrites the command and never touches a non-empty selection.
    private func restoreInstructedReply(_ client: IMKTextInput?, reason: InstructedReplyRestoreReason) {
        guard let job = instructedReplyJob else { return }
        instructedReplyJob = nil
        job.cancelTasks()
        removeClickMonitorIfIdle()
        if reason == .secureInput {
            secureInputReturnLatchUntil = currentTime().addingTimeInterval(Self.secureInputReturnLatchSeconds)
        }
        if let client {
            // Decide from `markedRange()` BEFORE mutating: when a marked range
            // exists, clearing marked text removes the spinner without reading
            // stale caches on async hosts. On synchronous hosts, check for a
            // committed frame after clearing regardless of `hadMarkedSpinner`
            // so commit-on-clear hosts never leave the spinner as real text.
            // On calm/async hosts when `markedRange()` reports `NSNotFound`,
            // schedule the ~100 ms settle check before checking for a committed
            // frame and logging `"restored"` vs `"lost"`.
            let isCalmHost = usesCalmReveal(for: job.bundleIdentifier)
            let markedBeforeClear = client.markedRange()
            let hadMarkedSpinner = markedBeforeClear.location != NSNotFound && markedBeforeClear.length > 0
            if isSecureEventInputEnabled() {
                if hadMarkedSpinner {
                    client.setMarkedText(
                        "",
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: Self.unset
                    )
                    recordInstructedReplyStage("restored", reason: reason)
                } else {
                    recordInstructedReplyStage("lost", reason: reason)
                }
            } else if hadMarkedSpinner {
                client.setMarkedText(
                    "",
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: Self.unset
                )
                if !isCalmHost {
                    let postSelection = client.selectedRange()
                    let postSelectionEmpty = postSelection.location == NSNotFound || postSelection.length == 0
                    if postSelectionEmpty,
                       let committed = Self.committedSpinnerRange(
                           at: job.spinnerStartLocation,
                           frame: job.spinnerFrame,
                           client: client
                       ) {
                        client.insertText("", replacementRange: committed)
                    }
                }
                recordInstructedReplyStage("restored", reason: reason)
            } else {
                let selection = client.selectedRange()
                if selection.location != NSNotFound, selection.length > 0 {
                    recordInstructedReplyStage("lost", reason: reason)
                } else {
                    // No marked range reported and empty selection: clear any
                    // hidden marked text (for hosts that misreport
                    // `markedRange() == NSNotFound`).
                    client.setMarkedText(
                        "",
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: Self.unset
                    )
                    if isCalmHost {
                        scheduleCalmArtifactCleanup(
                            .spinner(
                                bundle: job.bundleIdentifier,
                                commandRange: job.commandRange,
                                commandText: job.commandText,
                                startLocation: job.spinnerStartLocation,
                                frame: job.spinnerFrame,
                                restoreReason: reason
                            )
                        )
                    } else {
                        let postSelection = client.selectedRange()
                        let postSelectionEmpty = postSelection.location == NSNotFound || postSelection.length == 0
                        if postSelectionEmpty,
                           let committed = Self.committedSpinnerRange(
                               at: job.spinnerStartLocation,
                               frame: job.spinnerFrame,
                               client: client
                           ) {
                            client.insertText("", replacementRange: committed)
                        }
                        if postSelectionEmpty,
                           client.attributedSubstring(from: job.commandRange)?.string == job.commandText {
                            recordInstructedReplyStage("restored", reason: reason)
                        } else {
                            recordInstructedReplyStage("lost", reason: reason)
                        }
                    }
                }
            }
        } else {
            recordInstructedReplyStage("lost", reason: reason)
        }
        reportCloudReplyOutcome(.dismissed, replyID: job.replyID)
    }

    /// Ends a job without touching any host (the field it belonged to is gone).
    private func discardInstructedReply() {
        guard let job = instructedReplyJob else { return }
        instructedReplyJob = nil
        job.cancelTasks()
        removeClickMonitorIfIdle()
        recordInstructedReplyStage("discarded")
    }

    // MARK: - Voice option (a bare `@@` + Return listens)

    /// One listening session after a bare `@@`. Memory-only: the `@@` stays
    /// untouched in the field, the listening line is marked after it at the
    /// caret, and the app holds the microphone only while the session's
    /// connection is open. `textBeforeCaret` and `selection` are the field
    /// as it stood when listening began; any key other than Return or Escape
    /// ends listening, so the writer cannot change it in between.
    private struct VoiceListening {
        let id: String
        let bundleIdentifier: String
        let command: PendingInstructedReplyCommand
        let textBeforeCaret: String
        let selection: NSRange
        let fieldGeneration: Int
        let style: [NSAttributedString.Key: Any]
        let isCalmHost: Bool
        /// Holding Space (let go to send) or hands-free after Return.
        let mode: InstructedReplyFeel.ListeningMode
        /// Hold mode only: Space read as down when listening began, so its
        /// physical state is trusted to notice the let-go even if a host
        /// never delivers the key up.
        let pollsSpaceKey: Bool
        var frameText: String
        var tail = ""
        var elapsedMilliseconds = 0
        var levels: [Int] = []
        /// When the live words last changed (listening clock): a pause in
        /// the words is when a speculative reply is worth starting.
        var tailStableSince = 0
        /// Hold mode: when the held Space last repeated. Repeats stopping
        /// means it was let go (key ups never reach an input method).
        var lastSpaceRepeatUptime: TimeInterval?
        /// When the writer let go of Space or pressed Return: the start of
        /// the wait they feel.
        var finishRequestedAt: Date?
        var finishing = false
        /// Set once the host stops reporting the marked line: never re-mark.
        var framesStopped = false
        /// The meter is drawn by the keyboard over a gap in the line. Off
        /// when there is no presenter, or once the host has failed to say
        /// where the gap is: then the line carries the text meter.
        var drawsMeter = false
        /// Whether the drawn meter has been placed at least once.
        var meterPlaced = false
        /// Consecutive listening lines on which the host gave no usable
        /// place for the meter.
        var meterMisses = 0
        /// Chromium and Electron hosts: the latest measurement of how the
        /// host answers for the gap, how many lines in a row agreed on it,
        /// and (once two have) the first answer it was measured at: while
        /// that answer stands, a line only checks it.
        var meterCalibration: VoiceMeterCalibration?
        var meterAgreeingLines = 0
        var meterSettledFirstAnswer: NSRect?
        /// Whether this host counts the characters it is asked about from
        /// the start of the whole field rather than from the start of the
        /// marked line (see `placeVoiceMeter`).
        var meterCountsFromFieldStart = false
        /// Chromium and Electron hosts: whether the next line carries the
        /// refresh mark (it alternates until the meter is first placed).
        var meterRefreshMark = false
        /// When a place for the meter was first looked for.
        var meterFirstTriedAt: TimeInterval?
        /// For the per-app scoreboard: whether this session ever tried to
        /// draw the meter, the lines it looked for a place on, the lines
        /// the host gave one, and the last place's size.
        var meterAttempted = false
        var meterLines = 0
        var meterDrawnLines = 0
        var meterLastGap: NSRect?
        var task: Task<Void, Never>?

        var host: FeelHost { isCalmHost ? .calm : .native }
        var caretLocation: Int { command.commandLocation + command.commandText.utf16.count }
        var commandRange: NSRange { NSRange(location: command.commandLocation, length: command.commandText.utf16.count) }

        /// The text typed before `@@` inside the read window.
        var draft: String {
            let ns = textBeforeCaret as NSString
            let windowStart = selection.location - ns.length
            let local = command.commandLocation - windowStart
            guard local >= 0, local <= ns.length else { return "" }
            return ns.substring(to: local)
        }
    }

    /// Brief notes shown after the `@@` when listening ends with nothing to
    /// send. Never inserted as real text.
    static let voiceNoSpeechGhostNote = " — didn't catch that, hold space to try again"
    static let voiceMicrophoneGhostNote = " — Tilde needs the microphone · System Settings › Privacy"
    static let voiceSpeechUnavailableGhostNote = " — on-device speech isn't ready yet, try again soon"
    static let voiceFailedGhostNote = " — couldn't listen"

    /// The note for a terminal listening line without a transcript, or `nil`
    /// when the armed hint should come back instead (the option was turned
    /// off mid-listen).
    static func voiceListeningNote(for response: GhostBrainResponse) -> String? {
        switch response.voiceStopReason {
        case .off: nil
        case .noSpeech: voiceNoSpeechGhostNote
        case .microphoneDenied: voiceMicrophoneGhostNote
        case .speechUnavailable: voiceSpeechUnavailableGhostNote
        case .blocked, .busy, .failed, nil: voiceFailedGhostNote
        }
    }

    /// Starts listening after a bare `@@` + Return (hands-free) or a held
    /// Space (hold). Returns `false` (and changes nothing) when the caret is
    /// not at the field's growing edge.
    private func startVoiceListening(
        _ pending: PendingInstructedReplyCommand,
        textBeforeCaret text: String,
        bundle: String,
        selection: NSRange,
        client: IMKTextInput,
        mode: InstructedReplyFeel.ListeningMode = .handsFree,
        pollsSpaceKey: Bool = false
    ) -> Bool {
        guard voiceListening == nil, instructedReplyJob == nil else { return false }
        // Any visible ghost goes first and is never committed.
        dismiss(client, reason: .replaced)
        guard SuggestionActivationPolicy.isAtGrowingEdge(
            trailingTextAfterCaret: trailingTextAfterCaret(client, selection: selection)
        ) else { return false }
        discardInstructedReplyHint()
        cancelPendingWork()
        cancelCloudPauseWork(cancelInFlight: true)
        let style = ghostStyle(client)
        cachedGhostStyle = nil
        let calm = usesCalmReveal(for: bundle)
        let drawsMeter = voiceMeterPresenter != nil
        let first = InstructedReplyFeel.listeningStartFrame(
            host: calm ? .calm : .native,
            mode: mode,
            drawnMeter: drawsMeter
        )
        let id = UUID().uuidString
        // State first (see `markInstructedReplyHintFrame`): a key IMKit
        // delivers during the synchronous mark must find the session to
        // cancel it.
        voiceListening = VoiceListening(
            id: id,
            bundleIdentifier: bundle,
            command: pending,
            textBeforeCaret: text,
            selection: selection,
            fieldGeneration: replyLabFieldGeneration,
            style: style,
            isCalmHost: calm,
            mode: mode,
            pollsSpaceKey: pollsSpaceKey,
            frameText: first.text
        )
        voiceListening?.drawsMeter = drawsMeter
        voiceListening?.meterAttempted = drawsMeter
        client.setMarkedText(
            FeelMarkedText.attributedString(first, base: style, calm: calm),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        // A key during the mark already cancelled it: nothing to start.
        guard voiceListening?.id == id else { return true }
        placeVoiceMeter(client: client)
        playFeel(first)
        installClickMonitorIfNeeded(bundle: bundle)
        recordInstructedReplyStage(mode == .hold ? "listening-hold" : "listening")
        let listen = voiceListenForTesting
        // The draft the reply will carry, so the app can start writing it
        // the moment the transcript is final. A steering follow-up of a
        // fresh reply is sent differently: never written ahead.
        let replyDraft: String? = freshInstructedReply == nil ? voiceListening?.draft : nil
        let fieldSessionIdentifier = suggestionSessionIdentifier
        voiceListenRequestForTesting = (replyDraft, fieldSessionIdentifier)
        let onPartial: @Sendable (GhostBrainResponse) -> Void = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.noteVoiceListening(line, id: id)
            }
        }
        voiceListening?.task = Task { [weak self] in
            let response: GhostBrainResponse
            if let listen {
                response = await listen(id, bundle, onPartial)
            } else {
                response = await GhostBrainClient.listenForVoiceInstruction(
                    sessionID: id,
                    app: bundle,
                    replyDraft: replyDraft,
                    fieldSessionIdentifier: fieldSessionIdentifier,
                    onPartial: onPartial
                )
            }
            guard !Task.isCancelled else { return }
            await self?.endVoiceListening(response, id: id)
        }
        return true
    }

    /// One live listening line from the app: re-mark the line with the
    /// latest words and the elapsed time.
    @MainActor
    private func noteVoiceListening(_ line: GhostBrainResponse, id: String) {
        ServedConfiguration.adopt(line)
        guard var listening = voiceListening, listening.id == id, !listening.finishing,
              let live = line.voiceListening else { return }
        guard !isSecureEventInputEnabled() else {
            cancelVoiceListening(activeClient(), reason: .secureInput)
            return
        }
        if live.tail != listening.tail {
            listening.tailStableSince = live.elapsedMilliseconds
        }
        listening.tail = live.tail
        listening.elapsedMilliseconds = live.elapsedMilliseconds
        listening.levels = live.levels
        if live.elapsedMilliseconds - listening.tailStableSince >= Self.spokenSpeculationStableMilliseconds {
            speculateSpokenInstruction(listening)
        }
        if listening.mode == .hold, isHeldSpaceReleased(listening), let client = activeClient() {
            // Space was let go without a key up reaching this keyboard.
            voiceListening = listening
            finishVoiceListening(client)
            return
        }
        guard !listening.framesStopped,
              let client = activeClient(),
              (client.bundleIdentifier() ?? "") == listening.bundleIdentifier else {
            voiceListening = listening
            return
        }
        let marked = client.markedRange()
        guard marked.location != NSNotFound, marked.length > 0 else {
            // The host no longer shows the line; never mark a second copy.
            listening.framesStopped = true
            voiceListening = listening
            voiceMeterPresenter?.hide(owner: listening.id)
            return
        }
        // A Chromium host reports where characters are one text change
        // late: until the meter has its place, every line differs from the
        // last by one invisible mark, so the host catches up at once.
        // Once placed, every few lines still differ, so a page that moves
        // under a silent writer (a message arriving above the box) is
        // noticed within a moment instead of at the next spoken word.
        if listening.isCalmHost, listening.drawsMeter {
            if !listening.meterPlaced || listening.meterLines % Self.voiceMeterRefreshLines == 0 {
                listening.meterRefreshMark.toggle()
            }
        } else {
            listening.meterRefreshMark = false
        }
        let frame = InstructedReplyFeel.listeningFrame(
            tail: live.tail,
            elapsedMilliseconds: live.elapsedMilliseconds,
            levels: live.levels,
            tick: live.elapsedMilliseconds / VoiceListeningPulse.milliseconds,
            host: listening.host,
            mode: listening.mode,
            drawnMeter: listening.drawsMeter,
            refreshMark: listening.meterRefreshMark
        )
        // State first: a key IMKit delivers during the synchronous mark may
        // cancel listening, and a write-back afterwards would resurrect it.
        listening.frameText = frame.text
        voiceListening = listening
        client.setMarkedText(
            FeelMarkedText.attributedString(frame, base: listening.style, calm: listening.isCalmHost),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        guard voiceListening?.id == id else { return }
        placeVoiceMeter(client: client)
    }

    /// Once the meter is placed on a Chromium or Electron host, how many
    /// listening lines pass between lines that carry (or drop) the refresh
    /// mark: about seven times a second.
    static let voiceMeterRefreshLines = 3

    /// How many listening lines in a row may come back without a usable
    /// place before the session gives up on the drawn meter.
    static let voiceMeterMaximumMisses = 4
    /// How long a session keeps looking for the meter's first place before
    /// those misses count: a busy host may not have laid the line out yet.
    static let voiceMeterStartupSeconds: TimeInterval = 1

    /// The narrowest and widest a place for the meter may be, as shares of
    /// its height. Slimmer is a gap cut short (wrapped onto the next line,
    /// or clipped) or set in a font whose figure space is a sliver, where
    /// the dots would be a smudge; wider is not the gap
    /// (four figure spaces are never this wide) but some longer stretch of
    /// the line.
    static let voiceMeterMinimumAspect: CGFloat = 1.2
    static let voiceMeterMaximumAspect: CGFloat = 3.2

    /// Whether `rect` (screen coordinates) can be a gap in a line of text:
    /// a real size, shaped like the gap, wholly on one screen. A caret-thin
    /// or empty rectangle means the host did not say where the gap is.
    static func isUsableVoiceMeterRect(_ rect: NSRect, screens: [NSRect]) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.height >= 6, rect.height <= 160,
              rect.width >= max(8, rect.height * voiceMeterMinimumAspect),
              rect.width <= rect.height * voiceMeterMaximumAspect else { return false }
        return screens.contains { $0.contains(rect) }
    }

    /// Whether `rect` lies inside one of `windows` (the on-screen windows
    /// of the app being typed in). A place outside them is an answer in
    /// the wrong coordinates, or for a window on another Space.
    static func voiceMeterRect(_ rect: NSRect, isInsideOneOf windows: [NSRect]) -> Bool {
        windows.contains { $0.insetBy(dx: -1, dy: -1).contains(rect) }
    }

    /// The gap's place on screen from a native host's two answers: `first`
    /// (the rectangle of the gap's characters) says where the gap starts
    /// and how wide it is; `line` (the line the gap is on) says how high it
    /// sits, which is the answer hosts keep right for candidate windows. A
    /// host that gives no line keeps `first` whole.
    static func voiceMeterRect(first: NSRect, line: NSRect, screens: [NSRect]) -> NSRect {
        guard line.origin.y.isFinite, line.height >= 6, line.height <= 160,
              screens.contains(where: { $0.intersects(line.insetBy(dx: -1, dy: 0)) }) else { return first }
        return NSRect(x: first.minX, y: line.minY, width: first.width, height: line.height)
    }

    /// Whether `line` (a native host's answer for where the gap's first
    /// character is: a thin rectangle as high as its line) stands where
    /// the gap's rectangle `first` starts, give or take one figure space.
    /// An answer somewhere else on screen is for some other character.
    static func voiceMeterLine(_ line: NSRect, startsWith first: NSRect, figures: Int) -> Bool {
        guard line.origin.x.isFinite, line.origin.y.isFinite, line.height >= 6, line.height <= 160,
              first.width > 0 else { return false }
        return abs(line.minX - first.minX) <= max(2, first.width / CGFloat(max(1, figures)))
    }

    /// Whether a native host answered for the range it was asked about. A
    /// host that says its rectangle covers some other stretch of text has
    /// not said where the gap is. (A host that leaves the range unset is
    /// taken at its word.)
    static func voiceMeterAnswerCovers(_ asked: NSRange, actual: NSRange) -> Bool {
        actual.location == NSNotFound || actual.length == 0 || actual == asked
    }

    /// How far past the gap's left edge (where the caret stands) the dots
    /// start, as a share of the line height: close to the pencil, never on
    /// top of the caret.
    static let voiceMeterGapClearance: CGFloat = 0.12
    /// The furthest ahead a host may answer and still be believed.
    static let voiceMeterMaximumLead = 2

    /// How a Chromium or Electron host answers when asked where one
    /// character of the gap is.
    struct VoiceMeterCalibration: Equatable {
        /// One figure space's width on screen.
        var figureWidth: CGFloat
        /// How many characters past the one asked about the answer is: a
        /// plain Chromium text box answers with a character's far edge
        /// (1), other editors differ.
        var lead: Int
        /// Which answer the gap is placed from: the first (0), or the
        /// second (1) where the first is no use. The caret stands on the
        /// gap's first character, and some editors answer for it with
        /// wherever the caret was a while ago.
        var anchor = 0

        /// Whether `other` is the same measurement, give or take the
        /// whole-point rounding hosts answer in.
        func agrees(with other: VoiceMeterCalibration) -> Bool {
            lead == other.lead && anchor == other.anchor && abs(figureWidth - other.figureWidth) <= 0.5
        }
    }

    /// The furthest answer the gap may be placed from.
    static let voiceMeterMaximumAnchor = 1

    /// How close two answers must be to count as one place, in points.
    private static let voiceMeterSamePlace: CGFloat = 0.5
    /// How far a step may be from the figure-space width and still be one
    /// (hosts answer in whole points, so equal characters land 7, 8, 7
    /// apart), and how wide the end mark's step may be and still be none.
    private static func voiceMeterStepTolerance(_ figure: CGFloat) -> CGFloat { max(1.01, figure * 0.15) }
    private static let voiceMeterEndMarkStep: CGFloat = 1.01

    private static func voiceMeterAnswers(_ a: NSRect, _ b: NSRect) -> Bool {
        abs(a.minY - b.minY) < 1 && abs(a.height - b.height) < 1
    }

    /// Measures a Chromium or Electron host from where it says the gap's
    /// characters and the two after them are (`answers[i]` is the answer
    /// for the marked line's character `i`; the gap is `figures` figure
    /// spaces and then the end mark, which has no width). Neighboring
    /// answers are one character apart, so they step by one figure space
    /// along the gap and by nothing across the end mark: where that empty
    /// step falls says how far ahead the host answers.
    ///
    /// `nil` unless the answers show exactly that shape on one line: equal
    /// figure steps (two at least), then the empty one, with the gap
    /// starting no more than `voiceMeterMaximumLead` characters before
    /// the answer it is read from. Answers for some other text (a host
    /// that has not caught up with the line), for a wrapped or clipped
    /// gap, or from a host that does not answer per character never pass.
    /// A first answer that is no use is skipped; the rest must still show
    /// the shape.
    static func voiceMeterCalibration(answers: [NSRect], figures: Int) -> VoiceMeterCalibration? {
        guard figures > voiceMeterMaximumLead else { return nil }
        for anchor in 0...voiceMeterMaximumAnchor {
            if let found = voiceMeterCalibration(answers: answers, figures: figures, anchor: anchor) { return found }
        }
        return nil
    }

    private static func voiceMeterCalibration(answers: [NSRect], figures: Int, anchor: Int) -> VoiceMeterCalibration? {
        guard answers.count >= figures + 2, answers.count >= anchor + 4 else { return nil }
        let first = answers[anchor]
        guard first.origin.x.isFinite, first.origin.y.isFinite, first.height >= 6, first.height <= 160 else { return nil }
        let figure = answers[anchor + 1].minX - first.minX
        guard voiceMeterAnswers(answers[anchor + 1], first), figure.isFinite,
              figure >= first.height * 0.2, figure <= first.height * 1.2 else { return nil }
        let tolerance = voiceMeterStepTolerance(figure)
        for index in (anchor + 2)..<answers.count {
            let answer = answers[index]
            let step = answer.minX - answers[index - 1].minX
            guard voiceMeterAnswers(answer, first), step.isFinite else { return nil }
            if abs(step - figure) <= tolerance { continue }
            // The first step that is not a figure space must be the end mark's.
            let figureSteps = index - 1 - anchor
            let lead = figures - figureSteps
            guard abs(step) <= voiceMeterEndMarkStep, (0...voiceMeterMaximumLead).contains(lead) else { return nil }
            return VoiceMeterCalibration(
                figureWidth: (answers[index - 1].minX - first.minX) / CGFloat(figureSteps),
                lead: lead,
                anchor: anchor
            )
        }
        return nil
    }

    /// Whether a host that was measured a moment ago still answers the
    /// same way for the gap's first two characters: both on one line, one
    /// figure space apart, the first where it was.
    static func voiceMeterStillStands(
        first: NSRect,
        second: NSRect,
        settledFirst: NSRect,
        calibration: VoiceMeterCalibration
    ) -> Bool {
        guard abs(first.minX - settledFirst.minX) <= voiceMeterSamePlace,
              abs(first.minY - settledFirst.minY) <= voiceMeterSamePlace,
              abs(first.height - settledFirst.height) <= voiceMeterSamePlace,
              voiceMeterAnswers(second, first) else { return false }
        return abs(second.minX - first.minX - calibration.figureWidth) <= voiceMeterStepTolerance(calibration.figureWidth)
    }

    /// The gap's place on a Chromium or Electron host. Those hosts cancel
    /// the marked line when asked for the rectangle of part of it (and then
    /// type the held Space into the box), so they are only asked where one
    /// character is: `firstAnswer` is the answer for the gap's first
    /// character, `calibration.lead` figure spaces past the gap's left
    /// edge. The place is the whole gap, starting just clear of that edge,
    /// so the dots never reach the first word.
    static func voiceMeterRect(
        firstAnswer: NSRect,
        calibration: VoiceMeterCalibration,
        figures: Int,
        screens: [NSRect]
    ) -> NSRect? {
        guard firstAnswer.origin.x.isFinite, firstAnswer.origin.y.isFinite,
              firstAnswer.height >= 6, firstAnswer.height <= 160, firstAnswer.width <= 40 else { return nil }
        let place = voiceMeterRect(clearOfCaretIn: NSRect(
            x: firstAnswer.minX - CGFloat(calibration.lead) * calibration.figureWidth,
            y: firstAnswer.minY,
            width: CGFloat(figures) * calibration.figureWidth,
            height: firstAnswer.height
        ))
        return isUsableVoiceMeterRect(place, screens: screens) ? place : nil
    }

    /// `gap` without its left sliver, where the caret stands.
    static func voiceMeterRect(clearOfCaretIn gap: NSRect) -> NSRect {
        let clearance = min(gap.width / 4, gap.height * voiceMeterGapClearance)
        return NSRect(x: gap.minX + clearance, y: gap.minY, width: gap.width - clearance, height: gap.height)
    }

    /// Test seam: the on-screen windows of the app being typed in (screen
    /// coordinates). Unit tests, which have no windows, skip that check
    /// unless they set this.
    var voiceMeterWindowsForTesting: ((String) -> [NSRect])?
    private var voiceMeterWindowsCache: (bundle: String, at: TimeInterval, frames: [NSRect])?

    /// The on-screen windows of the app with `bundle`, in screen
    /// coordinates, read at most four times a second. Sizes and owners
    /// only (no titles, no contents), which needs no permission. `nil`
    /// where the check does not apply.
    private func voiceMeterClientWindows(bundle: String) -> [NSRect]? {
        if let voiceMeterWindowsForTesting { return voiceMeterWindowsForTesting(bundle) }
        guard clientOverrideForTesting == nil else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if let cache = voiceMeterWindowsCache, cache.bundle == bundle, now - cache.at < 0.25, now >= cache.at {
            return cache.frames
        }
        let owners = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier))
        guard !owners.isEmpty, let primaryHeight = NSScreen.screens.first?.frame.height,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let frames = list.compactMap { window -> NSRect? in
            guard let owner = window[kCGWindowOwnerPID as String] as? pid_t, owners.contains(owner),
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let quartz = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  quartz.width > 0, quartz.height > 0 else { return nil }
            // Window bounds count down from the top of the first screen.
            return NSRect(x: quartz.minX, y: primaryHeight - quartz.maxY, width: quartz.width, height: quartz.height)
        }
        voiceMeterWindowsCache = (bundle, now, frames)
        return frames
    }

    /// The per-app scoreboard line for a listening session that tried to
    /// draw the meter: which app, whether the dots held or the text meter
    /// stood in, and what the keyboard measured. No text, no position.
    private func reportVoiceMeter(_ ended: VoiceListening) {
        guard ended.meterAttempted, ended.meterLines > 0 else { return }
        let calibration = ended.isCalmHost ? ended.meterCalibration : nil
        let outcome: VoiceMeterReport.Outcome = !ended.drawsMeter ? .text : (ended.meterPlaced ? .drawn : .unplaced)
        sendInstructedReplyEvent(InstructedReplyEvent(kind: .meter, meter: VoiceMeterReport(
            app: ended.bundleIdentifier,
            outcome: outcome,
            chromium: ended.isCalmHost,
            lines: ended.meterLines,
            drawnLines: ended.meterDrawnLines,
            lead: calibration?.lead,
            figureWidth: (calibration?.figureWidth ?? ended.meterLastGap.map {
                $0.width / CGFloat(InstructedReplyFeel.voiceMeterGapFigures)
            }).map { Int($0.rounded()) },
            lineHeight: ended.meterLastGap.map { Int($0.height.rounded()) }
        )))
    }

    /// Puts the drawn meter over the gap the listening line reserves for
    /// it after the pencil, where the host says that gap is. Nothing is
    /// ever drawn on a guess: a line whose answers do not show the gap
    /// leaves it empty, and a host that keeps failing gets the text meter
    /// for the rest of the session.
    private func placeVoiceMeter(client: IMKTextInput) {
        guard var listening = voiceListening, listening.drawsMeter, !listening.framesStopped,
              let presenter = voiceMeterPresenter else { return }
        let now = voiceUptime()
        if listening.meterFirstTriedAt == nil { listening.meterFirstTriedAt = now }
        var rect: NSRect?
        var gapRect: NSRect?
        let marked = client.markedRange()
        let gap = (listening.frameText as NSString).range(of: InstructedReplyFeel.voiceMeterGapText)
        let figures = InstructedReplyFeel.voiceMeterGapFigures
        if marked.location != NSNotFound, marked.length > 0, gap.location != NSNotFound,
           (client.bundleIdentifier() ?? "") == listening.bundleIdentifier {
            let screens = voiceMeterScreensForTesting ?? NSScreen.screens.map(\.frame)
            // "Where is this character" counts from the start of the marked
            // line. Hosts that count from the start of the whole field
            // exist too, so when the first way shows no gap the other is
            // tried, and the one that worked is asked first from then on.
            let lineStart = gap.location
            let fieldStart = marked.location + gap.location
            func ask(_ start: Int, _ count: Int) -> [NSRect] {
                (0..<count).map { offset in
                    var answer = NSRect.zero
                    _ = client.attributes(forCharacterIndex: start + offset, lineHeightRectangle: &answer)
                    return answer
                }
            }
            var starts = listening.meterCountsFromFieldStart ? [fieldStart, lineStart] : [lineStart, fieldStart]
            if fieldStart == lineStart { starts = [lineStart] }
            if listening.isCalmHost {
                // One question per character, never a range (see
                // `voiceMeterRect(firstAnswer:...)`).
                let asked = max(0, min(figures + 2, marked.length - gap.location))
                var answers: [NSRect] = []
                var anchorAnswer: NSRect?
                var calibration: VoiceMeterCalibration?
                if asked >= 2, let settledFirst = listening.meterSettledFirstAnswer, let settled = listening.meterCalibration {
                    // Measured and unmoved: two questions confirm it.
                    answers = ask(starts[0] + settled.anchor, 2)
                    if Self.voiceMeterStillStands(first: answers[0], second: answers[1], settledFirst: settledFirst, calibration: settled) {
                        calibration = settled
                        anchorAnswer = answers[0]
                    } else {
                        listening.meterSettledFirstAnswer = nil
                        listening.meterAgreeingLines = 0
                    }
                }
                if calibration == nil, asked >= figures + 2 {
                    for start in starts {
                        answers = ask(start, asked)
                        guard let measured = Self.voiceMeterCalibration(answers: answers, figures: figures) else { continue }
                        let fromFieldStart = start == fieldStart && fieldStart != lineStart
                        let agrees = fromFieldStart == listening.meterCountsFromFieldStart
                            && (listening.meterCalibration.map(measured.agrees(with:)) ?? false)
                        listening.meterAgreeingLines = agrees ? listening.meterAgreeingLines + 1 : 1
                        listening.meterCountsFromFieldStart = fromFieldStart
                        listening.meterCalibration = measured
                        calibration = measured
                        anchorAnswer = answers[measured.anchor]
                        if listening.meterAgreeingLines >= 2 { listening.meterSettledFirstAnswer = answers[measured.anchor] }
                        break
                    }
                    if calibration == nil { listening.meterAgreeingLines = 0 }
                }
                // Drawn only from what this very line's answers confirm.
                if let calibration, let first = anchorAnswer {
                    rect = Self.voiceMeterRect(firstAnswer: first, calibration: calibration, figures: figures, screens: screens)
                    if rect != nil {
                        gapRect = NSRect(
                            x: first.minX - CGFloat(calibration.lead) * calibration.figureWidth,
                            y: first.minY,
                            width: CGFloat(figures) * calibration.figureWidth,
                            height: first.height
                        )
                    }
                }
            } else {
                var actual = NSRange(location: NSNotFound, length: 0)
                let asked = NSRange(location: marked.location + gap.location, length: gap.length)
                let first = client.firstRect(forCharacterRange: asked, actualRange: &actual)
                // The line the gap is on: the answer for the gap's first
                // character that stands where the gap starts.
                var line = NSRect.zero
                var lines: [NSRect] = []
                for start in starts {
                    let answer = ask(start, 1)[0]
                    lines.append(answer)
                    if Self.voiceMeterLine(answer, startsWith: first, figures: figures) {
                        line = answer
                        listening.meterCountsFromFieldStart = start == fieldStart && fieldStart != lineStart
                        break
                    }
                }
                let candidate = Self.voiceMeterRect(first: first, line: line, screens: screens)
                // A host that gives line rectangles, none of them at the
                // gap, has not said which line the gap is on.
                let lineKnown = line != .zero || lines.allSatisfy { $0.height < 6 }
                if lineKnown, Self.voiceMeterAnswerCovers(asked, actual: actual),
                   Self.isUsableVoiceMeterRect(candidate, screens: screens) {
                    gapRect = candidate
                    rect = Self.voiceMeterRect(clearOfCaretIn: candidate)
                }
            }
            // Only ever inside a window of the app being typed in.
            if let found = rect, let windows = voiceMeterClientWindows(bundle: listening.bundleIdentifier),
               !Self.voiceMeterRect(found, isInsideOneOf: windows) {
                rect = nil
                gapRect = nil
            }
        }
        listening.meterLines += 1
        if let rect {
            listening.meterLastGap = gapRect
            presenter.show(
                over: rect,
                loudness: listening.finishing ? 0 : VoiceDotMatrix.loudness(levels: listening.levels),
                owner: listening.id
            )
            if !listening.meterPlaced { recordInstructedReplyStage("meter-drawn") }
            listening.meterPlaced = true
            listening.meterMisses = 0
            listening.meterDrawnLines += 1
        } else {
            // Nothing is drawn where the host did not say: the gap stays
            // empty for this line.
            presenter.hide(owner: listening.id)
            listening.meterMisses += 1
            let started = listening.meterFirstTriedAt ?? now
            let patient = !listening.meterPlaced && now - started < Self.voiceMeterStartupSeconds && now >= started
            if listening.meterMisses >= Self.voiceMeterMaximumMisses, !patient {
                // The next line carries the text meter instead.
                listening.drawsMeter = false
                recordInstructedReplyStage("meter-text")
            }
        }
        voiceListening = listening
    }

    private enum VoiceListeningPulse {
        static let milliseconds = 500
    }

    /// Return (or letting go of a held Space) while listening: ask the app
    /// to stop and send what it heard.
    /// The transcript arrives as the listen connection's terminal line.
    private func finishVoiceListening(_ client: IMKTextInput) {
        guard var listening = voiceListening, !listening.finishing else { return }
        // Every way here (a key, a listening line, the let-go timer) fails
        // closed under Secure Input: nothing is marked, asked, or sent.
        guard !isSecureEventInputEnabled() else {
            cancelVoiceListening(client, reason: .secureInput)
            return
        }
        listening.finishing = true
        listening.finishRequestedAt = currentTime()
        let id = listening.id
        var frame: FeelFrame?
        if !listening.framesStopped {
            let marked = client.markedRange()
            // With the drawn meter and nothing heard, the line stays as it
            // is until the transcript arrives: the finishing line would be
            // the bare gap, an invisible line that a host which mishandles
            // two quick changes could leave behind unseen.
            let bareGap = listening.drawsMeter && listening.tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if marked.location != NSNotFound, marked.length > 0, !bareGap {
                frame = InstructedReplyFeel.listeningFinishingFrame(
                    tail: listening.tail,
                    host: listening.host,
                    drawnMeter: listening.drawsMeter
                )
                listening.frameText = frame!.text
            }
        }
        // State first (see `noteVoiceListening`).
        voiceListening = listening
        if let frame {
            client.setMarkedText(
                FeelMarkedText.attributedString(frame, base: listening.style, calm: listening.isCalmHost),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: Self.unset
            )
            // A key during the mark cancelled listening: send nothing.
            guard voiceListening?.id == id else { return }
            placeVoiceMeter(client: client)
        }
        recordInstructedReplyStage("listening-finish")
        if let onVoiceFinishForTesting {
            onVoiceFinishForTesting(id)
        } else {
            Task.detached(priority: .userInitiated) {
                _ = await GhostBrainClient.finishVoiceInstruction(sessionID: id)
            }
        }
    }

    /// The listen connection's terminal line: a transcript becomes the
    /// instruction over the untouched `@@` and the reply is written exactly
    /// like a typed `@@ <instruction>`; anything else shows a brief note.
    @MainActor
    private func endVoiceListening(_ response: GhostBrainResponse, id: String) {
        ServedConfiguration.adopt(response)
        guard let listening = voiceListening, listening.id == id else { return }
        voiceListening = nil
        removeClickMonitorIfIdle()
        guard let client = activeClient(),
              !isSecureEventInputEnabled(),
              (client.bundleIdentifier() ?? "") == listening.bundleIdentifier,
              listening.fieldGeneration == replyLabFieldGeneration else {
            clearVoiceListeningLine(listening, client: activeClient())
            recordInstructedReplyStage("listening-lost")
            return
        }
        let commandIntact = client.attributedSubstring(from: listening.commandRange)?.string
            == listening.command.commandText
        if response.final,
           response.outcome == .suggestion,
           let transcript = response.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !transcript.isEmpty {
            guard commandIntact, ServedConfiguration.cloudPauseEnabled else {
                clearVoiceListeningLine(listening, client: client)
                recordInstructedReplyStage("listening-lost")
                return
            }
            let command = InstructedReplyCommand(
                instruction: VoiceInstructionPolicy.boundedTranscript(transcript),
                draft: listening.draft,
                commandText: listening.command.commandText,
                commandRange: listening.commandRange
            )
            launchInstructedReply(
                command,
                textBeforeCaret: listening.textBeforeCaret,
                selection: listening.selection,
                bundle: listening.bundleIdentifier,
                client: client,
                instructionIsSpoken: true,
                requestedAt: listening.finishRequestedAt
            )
            return
        }
        clearVoiceListeningLine(listening, client: client)
        recordInstructedReplyStage("listening-" + (response.voiceStopReason?.rawValue ?? "failed"))
        guard commandIntact else { return }
        guard let note = Self.voiceListeningNote(for: response) else {
            showArmedHintAfterSwallowedReturn(
                listening.command,
                bundle: listening.bundleIdentifier,
                selection: listening.selection,
                client: client
            )
            return
        }
        showVoiceListeningNote(note, listening: listening, client: client, cue: response.voiceStopReason == .noSpeech ? .declined : .fail)
    }

    private func showVoiceListeningNote(
        _ note: String,
        listening: VoiceListening,
        client: IMKTextInput,
        cue: FeelSoundCue
    ) {
        discardInstructedReplyDeclinedNote()
        client.setMarkedText(
            NSAttributedString(string: note, attributes: listening.style),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        let noteID = UUID()
        let delay = instructedReplyDeclinedNoteNanoseconds
        let sleep = sleepNanosecondsForTesting
        let dismissTask = Task { @MainActor [weak self] in
            if let sleep {
                try? await sleep(delay)
            } else {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled,
                  let self,
                  self.instructedReplyDeclinedNote?.id == noteID else {
                return
            }
            self.clearInstructedReplyDeclinedNote(self.activeClient())
        }
        instructedReplyDeclinedNote = InstructedReplyDeclinedNote(
            id: noteID,
            bundleIdentifier: listening.bundleIdentifier,
            commandRange: listening.commandRange,
            commandText: listening.command.commandText,
            startLocation: listening.caretLocation,
            text: note,
            dismissTask: dismissTask
        )
        installClickMonitorIfNeeded(bundle: listening.bundleIdentifier)
        playFeelCue(cue)
    }

    // MARK: Speculative @@ (write the reply before the send)

    static let maximumSpeculationsPerCommand = 3
    static let typedSpeculationDelayNanoseconds: UInt64 = 450_000_000
    static let spokenSpeculationStableMilliseconds = 400
    /// An instruction this short is rarely the final one.
    static let minimumSpeculationWords = 3

    /// A pause while typing the instruction: after a short wait with no
    /// further key, ask the app to start writing the reply.
    private func scheduleTypedSpeculation(bundle: String) {
        speculationTimer?.cancel()
        let sleep = speculationSleepForTesting
        speculationTimer = Task { @MainActor [weak self] in
            if let sleep {
                await sleep(Self.typedSpeculationDelayNanoseconds)
            } else {
                try? await Task.sleep(nanoseconds: Self.typedSpeculationDelayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            self?.speculateTypedInstruction(bundle: bundle)
        }
    }

    @MainActor
    private func speculateTypedInstruction(bundle: String) {
        guard instructedReplyJob == nil, voiceListening == nil,
              let client = activeClient(),
              (client.bundleIdentifier() ?? "") == bundle else { return }
        let selection = client.selectedRange()
        guard selection.location != NSNotFound, selection.length == 0,
              let text = Self.readableReplyLabContext(
                  isSecureInput: isSecureEventInputEnabled(),
                  selection: selection,
                  readSubstring: { client.attributedSubstring(from: $0)?.string }
              ),
              let command = Self.instructedReplyCommand(textBeforeCaret: text, caretLocation: selection.location),
              refinableInstructedReply(command: command, textBeforeCaret: text, caretLocation: selection.location, bundle: bundle, client: client) == nil else { return }
        speculateInstructedReply(command, bundle: bundle, spoken: false)
    }

    /// The live words have held still for a moment while listening.
    private func speculateSpokenInstruction(_ listening: VoiceListening) {
        let heard = listening.tail.trimmingCharacters(in: .whitespacesAndNewlines)
        // A cut tail is not the whole instruction; never speculate on it.
        guard !heard.isEmpty, !heard.hasPrefix("…"),
              let client = activeClient(),
              (client.bundleIdentifier() ?? "") == listening.bundleIdentifier else { return }
        let command = InstructedReplyCommand(
            instruction: VoiceInstructionPolicy.boundedTranscript(heard),
            draft: listening.draft,
            commandText: listening.command.commandText,
            commandRange: listening.commandRange
        )
        guard refinableInstructedReply(
            command: command,
            textBeforeCaret: listening.textBeforeCaret,
            caretLocation: listening.selection.location,
            bundle: listening.bundleIdentifier,
            client: client
        ) == nil else { return }
        speculateInstructedReply(command, bundle: listening.bundleIdentifier, spoken: true)
    }

    /// Sends one speculative request built exactly like the real one would
    /// be for `command` (same draft fitting, field session, and flags), so
    /// the app can serve the real request from it when they match.
    private func speculateInstructedReply(_ command: InstructedReplyCommand, bundle: String, spoken: Bool) {
        guard ServedConfiguration.cloudPauseEnabled,
              !isSecureEventInputEnabled(),
              instructedReplyJob == nil,
              Self.isInstructedReplyEligible(
                  cloudPauseEnabled: ServedConfiguration.cloudPauseEnabled,
                  suggestionsActive: Self.suggestionsActiveInDefaults(),
                  isSecureInput: false,
                  bundleIdentifier: bundle
              ),
              command.instruction.split(whereSeparator: { $0.isWhitespace }).count >= Self.minimumSpeculationWords else {
            return
        }
        let commandKey = "\(bundle)|\(replyLabFieldGeneration)|\(command.commandRange.location)|\(spoken)"
        let key = commandKey + "|" + command.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key != lastSpeculationKey else { return }
        let sent = speculationCount?.command == commandKey ? speculationCount?.count ?? 0 : 0
        guard sent < Self.maximumSpeculationsPerCommand else { return }
        speculationCount = (commandKey, sent + 1)
        lastSpeculationKey = key
        let fieldSessionIdentifier = suggestionSessionIdentifier
        let opportunityID = UUID().uuidString
        let draft = GhostBrainRequest.fittedInstructedReplyDraft(
            command.draft,
            instruction: command.instruction,
            app: bundle,
            fieldSessionIdentifier: fieldSessionIdentifier,
            opportunityID: opportunityID,
            refineText: nil,
            streamResponses: true,
            instructionIsSpoken: spoken ? true : nil
        )
        recordInstructedReplyStage(spoken ? "speculate-spoken" : "speculate")
        if let onInstructedReplySpeculationForTesting {
            onInstructedReplySpeculationForTesting(InstructedReplyTestRequest(
                draft: draft,
                instruction: command.instruction,
                refineText: nil,
                app: bundle,
                replyID: opportunityID,
                streamResponses: true,
                instructionIsSpoken: spoken
            ))
            return
        }
        let instruction = command.instruction
        Task.detached(priority: .userInitiated) {
            _ = await GhostBrainClient.speculateInstructedReply(
                context: draft,
                app: bundle,
                fieldSessionIdentifier: fieldSessionIdentifier,
                opportunityID: opportunityID,
                instruction: instruction,
                instructionIsSpoken: spoken
            )
        }
    }

    // MARK: Space in an empty box summons @@

    /// Space pressed in a completely empty, eligible text box: Tilde types
    /// `@@` itself and arms the command. With Talk to `@@` on, the same
    /// Space then decides tap (command mode, `@@ `) or hold (listen),
    /// exactly as it does after a typed `@@`. Returns `false` (and changes
    /// nothing) anywhere else, so Space types a space as always.
    private func summonInstructedReplyInEmptyField(_ client: IMKTextInput) -> Bool {
        guard instructedReplyJob == nil, voiceListening == nil, voiceHoldPending == nil,
              instructedReplyFlipLabel == nil, pendingInstructedReplyFlip == nil,
              !isSecureEventInputEnabled() else { return false }
        let bundle = client.bundleIdentifier() ?? ""
        guard Self.isInstructedReplyEligible(
            cloudPauseEnabled: ServedConfiguration.cloudPauseEnabled,
            suggestionsActive: Self.suggestionsActiveInDefaults(),
            isSecureInput: false,
            bundleIdentifier: bundle
        ), InstructedReplySummonPolicy.allowsSummon(bundleIdentifier: bundle) else { return false }
        // A drafted reply ghost in the empty box gives way to the summon.
        if state.isVisible { dismiss(client, reason: .replaced) }
        let selection = client.selectedRange()
        guard selection.location == 0, selection.length == 0,
              client.markedRange().location == NSNotFound,
              client.length() == 0 else { return false }
        cancelPendingWork()
        cancelCloudPauseWork(cancelInFlight: true)
        client.insertText(Self.instructedReplyPencil, replacementRange: Self.unset)
        typedFallback = ""
        fallbackOwner = FallbackOwner(bundle: bundle, caret: 0)
        appendFallback(Self.instructedReplyPencil, for: client)
        summonedCommand = (bundle, replyLabFieldGeneration)
        prewarmFeelSoundsIfNeeded()
        recordInstructedReplyStage("summon")
        let style = ghostStyle(client)
        cachedGhostStyle = nil
        let hint = InstructedReplyHint(
            id: UUID(),
            kind: .armed,
            bundleIdentifier: bundle,
            commandLocation: 0,
            commandText: Self.instructedReplyPencil,
            fieldGeneration: replyLabFieldGeneration,
            style: style,
            isCalmHost: usesCalmReveal(for: bundle),
            frameText: ""
        )
        if beginVoiceHoldIfArmed(hint, client: client) {
            playFeelCue(.arm)
            return true
        }
        // Talk to `@@` is off: the Space is the command's space.
        client.insertText(" ", replacementRange: Self.unset)
        appendFallback(" ", for: client)
        showArmedHint(for: hint, commandText: Self.instructedReplyPencil + " ", client: client)
        playFeelCue(.arm)
        return true
    }

    /// Backspace on a summoned command that is still just `@@` or `@@ `
    /// removes all of it, so a stray Space in an empty box costs one key.
    private func removeSummonedCommand(_ client: IMKTextInput) -> Bool {
        guard let summoned = summonedCommand else { return false }
        summonedCommand = nil
        guard summoned.bundle == (client.bundleIdentifier() ?? ""),
              summoned.fieldGeneration == replyLabFieldGeneration,
              instructedReplyJob == nil, voiceListening == nil else { return false }
        dropVoiceHold()
        let length = client.length()
        guard length >= 1, length <= 3,
              let text = client.attributedSubstring(from: NSRange(location: 0, length: length))?.string,
              Self.instructedReplyMarkers.contains(where: { text == $0 || text == $0 + " " }) else { return false }
        client.insertText("", replacementRange: NSRange(location: 0, length: length))
        resetFallback()
        seedFallbackOwnerOnFocus(client: client)
        recordInstructedReplyStage("summon-removed")
        return true
    }

    // MARK: Hold Space to talk

    /// A Space after a bare `@@`, swallowed until it proves to be a tap or
    /// a hold. `hint` is the armed hint the Space arrived over.
    private struct VoiceHoldPending {
        let id: UUID
        let hint: InstructedReplyHint
        var task: Task<Void, Never>?
    }

    /// The writer's key repeat timing (System Settings › Keyboard), read
    /// once: macOS starts repeating a held key after `initial` and then
    /// every `interval`. Hold-to-talk is built on those repeats because an
    /// input method never receives key ups.
    static let keyRepeat: (initial: TimeInterval, interval: TimeInterval) = {
        let defaults = UserDefaults.standard
        let initialTicks = defaults.object(forKey: "InitialKeyRepeat") as? Int ?? 25
        let intervalTicks = defaults.object(forKey: "KeyRepeat") as? Int ?? 6
        return (
            initial: min(2.0, max(0.1, Double(initialTicks) * 0.015)),
            interval: min(1.0, max(0.015, Double(intervalTicks) * 0.015))
        )
    }()

    /// How long a Space after a bare `@@` may wait for its first repeat
    /// before it counts as a tap.
    static var voiceHoldNanoseconds: UInt64 {
        UInt64((keyRepeat.initial + 0.15) * 1_000_000_000)
    }

    /// Repeats stopping for this long means Space was let go.
    static var voiceHoldReleaseGap: TimeInterval {
        max(0.15, keyRepeat.interval * 4)
    }
    /// Whether this keyboard has ever received a Space key up; once it has,
    /// a missing key up means Space is still held.
    private var observedSpaceKeyUp = false

    /// Starts the tap-or-hold wait when Space arrives over the armed hint of
    /// a bare `@@` with Talk to `@@` on. The hint goes back up meanwhile.
    private func beginVoiceHoldIfArmed(_ hint: InstructedReplyHint, client: IMKTextInput) -> Bool {
        guard ServedConfiguration.instructedReplyVoice,
              voiceListening == nil,
              voiceHoldPending == nil,
              instructedReplyJob == nil,
              !isSecureEventInputEnabled(),
              hint.kind == .armed,
              hint.bundleIdentifier == (client.bundleIdentifier() ?? ""),
              hint.fieldGeneration == replyLabFieldGeneration,
              Self.instructedReplyBody(ofCommand: hint.commandText).trimmingCharacters(in: .whitespaces).isEmpty else {
            return false
        }
        showArmedHint(for: hint, commandText: hint.commandText, client: client)
        let id = UUID()
        let sleep = voiceHoldSleepForTesting
        voiceHoldPending = VoiceHoldPending(id: id, hint: hint)
        voiceHoldPending?.task = Task { @MainActor [weak self] in
            if let sleep {
                await sleep(Self.voiceHoldNanoseconds)
            } else {
                try? await Task.sleep(nanoseconds: Self.voiceHoldNanoseconds)
            }
            guard !Task.isCancelled else { return }
            self?.voiceHoldDelayElapsed(id: id)
        }
        recordInstructedReplyStage("hold-wait")
        return true
    }

    /// No repeat arrived in time. If neither a key up nor the window server
    /// can confirm Space is held, it was a tap.
    @MainActor
    private func voiceHoldDelayElapsed(id: UUID) {
        guard let pending = voiceHoldPending, pending.id == id else { return }
        guard let client = activeClient(),
              (client.bundleIdentifier() ?? "") == pending.hint.bundleIdentifier else {
            dropVoiceHold()
            return
        }
        guard spaceKeyIsDown() || observedSpaceKeyUp else {
            resolveVoiceHoldAsSpace(client)
            return
        }
        confirmVoiceHold(client: client, byRepeat: false)
    }

    /// Space is held: listen until it is let go.
    /// A Space auto-repeat over an armed, still-empty command with nothing
    /// pending: the writer is holding Space (repeats exist only while a key
    /// is down). This happens when the first repeat reaches the keyboard
    /// after the tap wait ran out, as on the Space that summons the pencil.
    /// Listening starts now; the space already typed stays part of the
    /// empty command. Returns `false` when Talk is off or the command is
    /// not an empty armed one, so the repeat types as usual.
    private func beginVoiceHoldFromRepeat(_ hint: InstructedReplyHint, client: IMKTextInput) -> Bool {
        guard ServedConfiguration.instructedReplyVoice,
              voiceListening == nil,
              voiceHoldPending == nil,
              instructedReplyJob == nil,
              !isSecureEventInputEnabled(),
              hint.kind == .armed,
              hint.bundleIdentifier == (client.bundleIdentifier() ?? ""),
              hint.fieldGeneration == replyLabFieldGeneration,
              Self.instructedReplyBody(ofCommand: hint.commandText).trimmingCharacters(in: .whitespaces).isEmpty else {
            return false
        }
        let selection = client.selectedRange()
        guard selection.location != NSNotFound, selection.length == 0,
              let text = Self.readableReplyLabContext(
                  isSecureInput: false,
                  selection: selection,
                  readSubstring: { client.attributedSubstring(from: $0)?.string }
              ),
              let command = Self.pendingInstructedReplyCommand(textBeforeCaret: text, caretLocation: selection.location),
              command.instruction.isEmpty,
              startVoiceListening(
                  command,
                  textBeforeCaret: text,
                  bundle: hint.bundleIdentifier,
                  selection: selection,
                  client: client,
                  mode: .hold,
                  pollsSpaceKey: spaceKeyIsDown()
              ) else {
            // The field cannot be read as the empty command right now:
            // keep the hint and swallow the repeat rather than type a run
            // of spaces.
            showArmedHint(for: hint, commandText: hint.commandText, client: client)
            return true
        }
        voiceListening?.lastSpaceRepeatUptime = voiceUptime()
        scheduleVoiceReleaseCheck()
        recordInstructedReplyStage("hold-late-repeat")
        return true
    }

    private func confirmVoiceHold(client: IMKTextInput, byRepeat: Bool) {
        guard let pending = voiceHoldPending,
              (client.bundleIdentifier() ?? "") == pending.hint.bundleIdentifier else {
            dropVoiceHold()
            return
        }
        pending.task?.cancel()
        let physicallyDown = spaceKeyIsDown()
        voiceHoldPending = nil
        suspendInstructedReplyHint(client)
        let selection = client.selectedRange()
        guard selection.location != NSNotFound, selection.length == 0,
              let text = Self.readableReplyLabContext(
                  isSecureInput: isSecureEventInputEnabled(),
                  selection: selection,
                  readSubstring: { client.attributedSubstring(from: $0)?.string }
              ),
              let command = Self.pendingInstructedReplyCommand(textBeforeCaret: text, caretLocation: selection.location),
              command.instruction.isEmpty,
              startVoiceListening(
                  command,
                  textBeforeCaret: text,
                  bundle: pending.hint.bundleIdentifier,
                  selection: selection,
                  client: client,
                  mode: .hold,
                  pollsSpaceKey: physicallyDown
              ) else {
            showArmedHint(for: pending.hint, commandText: pending.hint.commandText, client: client)
            return
        }
        if byRepeat {
            voiceListening?.lastSpaceRepeatUptime = voiceUptime()
            scheduleVoiceReleaseCheck()
        }
    }

    /// The pending release check of a hold, at most one: it wakes when the
    /// repeats would have stopped for `voiceHoldReleaseGap` and sends then,
    /// instead of waiting for the app's next listening line (up to 50 ms
    /// more, plus that line's trip).
    private var voiceReleaseCheck: Task<Void, Never>?

    private func scheduleVoiceReleaseCheck() {
        guard voiceReleaseCheck == nil,
              let listening = voiceListening, listening.mode == .hold, !listening.finishing,
              let last = listening.lastSpaceRepeatUptime else { return }
        let sleep: @Sendable (UInt64) async -> Void
        if let hook = voiceReleaseSleepForTesting {
            sleep = hook
        } else if voiceUptimeForTesting == nil {
            sleep = { try? await Task.sleep(nanoseconds: $0) }
        } else {
            return
        }
        let id = listening.id
        // Just past the deadline, so the gap has really elapsed. Where the
        // window server reports Space as down, its let-go is read every
        // 10 ms as well.
        var wait = max(0, last + Self.voiceHoldReleaseGap - voiceUptime()) + 0.002
        if listening.pollsSpaceKey { wait = min(wait, 0.01) }
        voiceReleaseCheck = Task { @MainActor [weak self] in
            await sleep(UInt64(wait * 1_000_000_000))
            guard let self else { return }
            self.voiceReleaseCheck = nil
            guard !Task.isCancelled,
                  let listening = self.voiceListening, listening.id == id,
                  listening.mode == .hold, !listening.finishing else { return }
            if self.isHeldSpaceReleased(listening), let client = self.activeClient() {
                self.finishVoiceListening(client)
            } else {
                // A repeat arrived meanwhile: wait for the new deadline.
                self.scheduleVoiceReleaseCheck()
            }
        }
    }

    /// Whether a held Space has been let go, from whichever signal this
    /// session can trust: repeats that stopped, or the window server.
    private func isHeldSpaceReleased(_ listening: VoiceListening) -> Bool {
        if listening.pollsSpaceKey, !spaceKeyIsDown() { return true }
        if let last = listening.lastSpaceRepeatUptime,
           voiceUptime() - last > Self.voiceHoldReleaseGap {
            return true
        }
        return false
    }

    private func voiceUptime() -> TimeInterval {
        voiceUptimeForTesting?() ?? ProcessInfo.processInfo.systemUptime
    }

    /// The Space was a tap: type it now, after the `@@`, and bring the
    /// armed hint back after `@@ `.
    private func resolveVoiceHoldAsSpace(_ client: IMKTextInput) {
        guard let pending = voiceHoldPending else { return }
        voiceHoldPending = nil
        pending.task?.cancel()
        suspendInstructedReplyHint(client)
        guard !isSecureEventInputEnabled(),
              (client.bundleIdentifier() ?? "") == pending.hint.bundleIdentifier else { return }
        client.insertText(" ", replacementRange: Self.unset)
        // Record it exactly as a typed space, or the next key reads the
        // caret one ahead of what this keyboard expects, treats it as a field
        // switch, and drops the runway (and its Return protection).
        appendFallback(" ", for: client)
        recordInstructedReplyStage("hold-tap")
        showArmedHint(for: pending.hint, commandText: pending.hint.commandText + " ", client: client)
    }

    /// Forgets a pending tap-or-hold Space without typing it.
    private func dropVoiceHold() {
        guard let pending = voiceHoldPending else { return }
        voiceHoldPending = nil
        pending.task?.cancel()
    }

    private func showArmedHint(for hint: InstructedReplyHint, commandText: String, client: IMKTextInput) {
        let plan = InstructedReplyHintPlan(
            kind: .armed,
            bundleIdentifier: hint.bundleIdentifier,
            commandLocation: hint.commandLocation,
            commandText: commandText,
            previous: hint,
            typed: nil
        )
        showInstructedReplyHint(
            plan,
            frames: [InstructedReplyFeel.armedHintFrame(
                host: hint.isCalmHost ? .calm : .native,
                cloudPauseEnabled: true,
                voiceEnabled: ServedConfiguration.instructedReplyVoice
            )],
            client: client,
            delaysOnCalmHost: false
        )
    }

    /// Key ups reach this keyboard only for Talk to `@@`: letting go of a
    /// held Space sends, and a quick one types the space. Every other key
    /// up goes to the host.
    private func handleKeyUp(_ event: NSEvent, client: IMKTextInput?) -> Bool {
        guard event.keyCode == 49 else { return false }
        observedSpaceKeyUp = true
        guard let client = client ?? activeClient() else { return false }
        if isSecureEventInputEnabled() {
            dropVoiceHold()
            cancelVoiceListening(client, reason: .secureInput)
            return false
        }
        if voiceHoldPending != nil {
            resolveVoiceHoldAsSpace(client)
            return true
        }
        if let listening = voiceListening, listening.mode == .hold, !listening.finishing {
            finishVoiceListening(client)
            return true
        }
        return false
    }

    private func spaceKeyIsDown() -> Bool {
        if let spaceKeyIsDownForTesting { return spaceKeyIsDownForTesting() }
        return CGEventSource.keyState(.combinedSessionState, key: 49)
    }

    /// Ends listening without sending: the app turns the microphone off when
    /// the connection closes, and only the marked line is removed.
    private func cancelVoiceListening(_ client: IMKTextInput?, reason: InstructedReplyRestoreReason) {
        dropVoiceHold()
        guard let listening = voiceListening else { return }
        voiceListening = nil
        listening.task?.cancel()
        removeClickMonitorIfIdle()
        clearVoiceListeningLine(listening, client: client)
        recordInstructedReplyStage("listening-cancelled", reason: reason)
    }

    private func clearVoiceListeningLine(_ listening: VoiceListening, client: IMKTextInput?) {
        clearInstructedReplyOverlay(
            client,
            bundle: listening.bundleIdentifier,
            anchorRange: listening.commandRange,
            anchorText: listening.command.commandText,
            startLocation: listening.caretLocation,
            text: listening.frameText
        )
    }

    // MARK: - Instructed reply feel (armed hint, flip, steering, menu bar)

    /// Sound for one `@@` cue: only while the app stamps `@@` sounds on (the
    /// setting and Cloud Pause), never under Secure Input. Ghost suggestions
    /// never call this.
    private func playFeelCue(_ cue: FeelSoundCue) {
        guard ServedConfiguration.instructedReplySounds, !isSecureEventInputEnabled() else { return }
        if let onFeelCueForTesting {
            onFeelCueForTesting(cue)
            return
        }
        FeelSoundPlayer.shared.play(cue)
    }

    /// Renders the `@@` sounds off the key path ahead of their first use.
    private func prewarmFeelSoundsIfNeeded() {
        guard ServedConfiguration.instructedReplySounds, onFeelCueForTesting == nil else { return }
        FeelSoundPlayer.shared.prewarm()
    }

    private func playFeelHaptic() {
        guard ServedConfiguration.cloudPauseEnabled, !isSecureEventInputEnabled() else { return }
        if let onFeelHapticForTesting {
            onFeelHapticForTesting()
            return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func playFeel(_ frame: FeelFrame) {
        if let cue = frame.cue {
            playFeelCue(cue)
        }
        if frame.haptic {
            playFeelHaptic()
        }
    }

    private func feelSleeper() -> @Sendable (UInt64) async throws -> Void {
        if let feelSleepNanosecondsForTesting {
            return feelSleepNanosecondsForTesting
        }
        return { try await Task.sleep(nanoseconds: $0) }
    }

    /// Text-free `@@` pulse for the menu bar. Fire-and-forget, and nothing
    /// at all while Cloud Pause is off.
    private func sendInstructedReplyEvent(_ event: InstructedReplyEvent) {
        guard ServedConfiguration.cloudPauseEnabled, event.isValid else { return }
        if let onInstructedReplyEventForTesting {
            onInstructedReplyEventForTesting(event)
            return
        }
        Task.detached(priority: .utility) {
            _ = await GhostBrainClient.recordInstructedReplyEvent(event)
        }
    }

    /// The `@@` speed scoreboard for one landed reply: send → first
    /// character on screen, and send → landed. Numbers only.
    private func reportInstructedReplyLatency(job: InstructedReplyJob) {
        let landedAt = currentTime()
        let sentAt = job.requestedAt ?? job.launchedAt
        let milliseconds: (Date) -> Int = { max(0, Int(($0.timeIntervalSince(sentAt) * 1_000).rounded())) }
        sendInstructedReplyEvent(.landed(
            firstVisibleMilliseconds: milliseconds(job.firstVisibleAt ?? landedAt),
            landedMilliseconds: milliseconds(landedAt),
            spoken: job.isSpoken,
            // Release to launch: transcript finishing plus the round trip.
            voiceMilliseconds: job.isSpoken ? milliseconds(job.launchedAt) : nil
        ))
    }

    private func reportInstructedReplyFailure(_ reason: InstructedReplyEvent.Reason, job: InstructedReplyJob?) {
        let elapsed = job.map {
            max(0, Int((currentTime().timeIntervalSince($0.launchedAt) * 1_000).rounded()))
        }
        sendInstructedReplyEvent(InstructedReplyEvent(kind: .failed, reason: reason, elapsedMilliseconds: elapsed))
    }

    // MARK: Armed hint and live runway

    /// Whether the key just typed keeps (or starts) an `@@` command at the
    /// caret, and which hint belongs after it. Reads the field only when an
    /// `@` (or the space after `@@`) could start a command; while a hint is
    /// up it follows the command from the keys it saw.
    private func planInstructedReplyHint(
        typed grapheme: String,
        previous: InstructedReplyHint?,
        observation: InsertionObservation,
        client: IMKTextInput,
        secureInput: Bool
    ) -> InstructedReplyHintPlan? {
        guard !secureInput,
              instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyDeclinedNote == nil else { return nil }
        let bundle = observation.bundle
        guard !bundle.isEmpty, !Self.isOutcomeExcluded(bundleIdentifier: bundle) else { return nil }
        let selection = observation.selection
        guard selection.location != NSNotFound, selection.length == 0 else { return nil }
        if grapheme == "@" {
            // One key ahead of the arm cue, so its first play never renders
            // on the key path.
            prewarmFeelSoundsIfNeeded()
        }
        let commandLocation: Int
        let commandText: String
        if let previous,
           previous.bundleIdentifier == bundle,
           previous.fieldGeneration == replyLabFieldGeneration,
           Self.caretMatchesOverlay(
               reported: selection.location,
               expected: previous.caretLocation,
               lowerBound: previous.commandLocation + (Self.instructedReplyMarker(ofCommand: previous.commandText) as NSString).length,
               overlayLength: previous.frameText.utf16.count,
               calm: previous.isCalmHost
           ) {
            commandLocation = previous.commandLocation
            commandText = previous.commandText + grapheme
        } else if (grapheme == "@" && (typedFallback.isEmpty || typedFallback.hasSuffix("@")))
                    || (grapheme == " " && Self.instructedReplyMarkers.contains(where: typedFallback.hasSuffix))
                    // Mid-command with no hint up (something drew over it):
                    // read the field and bring the runway back.
                    || (ServedConfiguration.cloudPauseEnabled
                        && Self.pendingInstructedReplyCommandSuffix(typedFallback + grapheme) != nil) {
            guard let before = Self.readableReplyLabContext(
                isSecureInput: false,
                selection: selection,
                readSubstring: { client.attributedSubstring(from: $0)?.string }
            ), let pending = Self.pendingInstructedReplyCommand(
                textBeforeCaret: before + grapheme,
                caretLocation: selection.location + grapheme.utf16.count
            ) else { return nil }
            // Like a ghost, the hint belongs only at the growing edge.
            guard SuggestionActivationPolicy.isAtGrowingEdge(
                trailingTextAfterCaret: trailingTextAfterCaret(client, selection: selection)
            ) else { return nil }
            commandLocation = pending.commandLocation
            commandText = pending.commandText
        } else {
            return nil
        }
        guard Self.pendingInstructedReplyCommandSuffix(commandText) == commandText else { return nil }
        let instruction = Self.instructedReplyBody(ofCommand: commandText).trimmingCharacters(in: .whitespaces)
        let kind: InstructedReplyHint.Kind
        if instruction.isEmpty {
            kind = ServedConfiguration.cloudPauseEnabled ? .armed : .needsCloudPause
        } else {
            // The live runway re-marks after every key. Calm (Chromium /
            // Electron) hosts need it most: they hand a key to the page
            // BEFORE the input method unless a composition is already
            // marked, so without the runway a chat composer sends the
            // literal command on Return before Tilde can swallow it.
            guard ServedConfiguration.cloudPauseEnabled else { return nil }
            kind = .runway
        }
        return InstructedReplyHintPlan(
            kind: kind,
            bundleIdentifier: bundle,
            commandLocation: commandLocation,
            commandText: commandText,
            previous: previous,
            typed: grapheme
        )
    }

    private func instructedReplyHintFrames(for plan: InstructedReplyHintPlan) -> [FeelFrame] {
        let host: FeelHost = usesCalmReveal(for: plan.bundleIdentifier) ? .calm : .native
        switch plan.kind {
        case .needsCloudPause:
            return [InstructedReplyFeel.armedHintFrame(host: host, cloudPauseEnabled: false)]
        case .armed:
            let voice = ServedConfiguration.instructedReplyVoice
            if plan.previous?.kind == .armed {
                return [InstructedReplyFeel.armedHintFrame(host: host, cloudPauseEnabled: true, voiceEnabled: voice)]
            }
            return InstructedReplyFeel.armFrames(host: host, cloudPauseEnabled: true, voiceEnabled: voice)
        case .runway:
            if plan.typed == " " {
                return InstructedReplyFeel.runwayPulseFrames(host: host)
            }
            return [InstructedReplyFeel.runwayRestFrame(host: host)]
        }
    }

    private func showArmedHintAfterSwallowedReturn(
        _ pending: PendingInstructedReplyCommand,
        bundle: String,
        selection: NSRange,
        client: IMKTextInput
    ) {
        // Any visible ghost goes first and is never committed.
        dismiss(client, reason: .replaced)
        guard SuggestionActivationPolicy.isAtGrowingEdge(
            trailingTextAfterCaret: trailingTextAfterCaret(client, selection: selection)
        ) else { return }
        let plan = InstructedReplyHintPlan(
            kind: .armed,
            bundleIdentifier: bundle,
            commandLocation: pending.commandLocation,
            commandText: pending.commandText,
            previous: nil,
            typed: nil
        )
        let host: FeelHost = usesCalmReveal(for: bundle) ? .calm : .native
        showInstructedReplyHint(
            plan,
            frames: [InstructedReplyFeel.armedHintFrame(
                host: host,
                cloudPauseEnabled: true,
                voiceEnabled: ServedConfiguration.instructedReplyVoice
            )],
            client: client,
            delaysOnCalmHost: false
        )
    }

    /// Marks `frames` after the caret (selection at the frame's start, the
    /// way a ghost sits), playing later frames on their own delays. On calm
    /// hosts the first frame waits out the calm post-key delay, exactly like
    /// a calm ghost, and re-checks the field first.
    private func showInstructedReplyHint(
        _ plan: InstructedReplyHintPlan,
        frames: [FeelFrame],
        client: IMKTextInput,
        delaysOnCalmHost: Bool = true
    ) {
        if plan.kind == .runway {
            scheduleTypedSpeculation(bundle: plan.bundleIdentifier)
        } else {
            speculationTimer?.cancel()
        }
        guard let first = frames.first,
              !state.isVisible,
              instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyDeclinedNote == nil,
              instructedReplyFlipLabel == nil,
              !isSecureEventInputEnabled() else { return }
        discardInstructedReplyHint()
        // The command owns the caret: no ghost request may land over it.
        cancelPendingWork()
        cancelCloudPauseWork(cancelInFlight: true)
        let calm = usesCalmReveal(for: plan.bundleIdentifier)
        let style: [NSAttributedString.Key: Any]
        if let previous = plan.previous, previous.bundleIdentifier == plan.bundleIdentifier {
            style = previous.style
        } else {
            style = ghostStyle(client)
            cachedGhostStyle = nil
        }
        let hint = InstructedReplyHint(
            id: UUID(),
            kind: plan.kind,
            bundleIdentifier: plan.bundleIdentifier,
            commandLocation: plan.commandLocation,
            commandText: plan.commandText,
            fieldGeneration: replyLabFieldGeneration,
            style: style,
            isCalmHost: calm,
            frameText: ""
        )
        let hintID = hint.id
        instructedReplyHint = hint
        installClickMonitorIfNeeded(bundle: plan.bundleIdentifier)
        let remaining = Array(frames.dropFirst())
        let feelSleep = feelSleeper()
        if calm, delaysOnCalmHost {
            let delay = Self.calmRevealDelays.postSpaceNanoseconds
            let task = Task { @MainActor [weak self] in
                try? await feelSleep(delay)
                guard !Task.isCancelled,
                      let controller = self,
                      controller.markInstructedReplyHintFrame(first, hintID: hintID, client: nil, isFirst: true) else { return }
                await controller.playInstructedReplyHintFrames(remaining, hintID: hintID, sleep: feelSleep)
            }
            instructedReplyHint?.task = task
            return
        }
        guard markInstructedReplyHintFrame(first, hintID: hintID, client: client, isFirst: true),
              !remaining.isEmpty else { return }
        let task = Task { @MainActor [weak self] in
            guard let controller = self else { return }
            await controller.playInstructedReplyHintFrames(remaining, hintID: hintID, sleep: feelSleep)
        }
        instructedReplyHint?.task = task
    }

    @MainActor
    private func playInstructedReplyHintFrames(
        _ frames: [FeelFrame],
        hintID: UUID,
        sleep: @Sendable (UInt64) async throws -> Void
    ) async {
        for frame in frames {
            try? await sleep(Self.nanoseconds(milliseconds: frame.delayMilliseconds))
            guard !Task.isCancelled,
                  markInstructedReplyHintFrame(frame, hintID: hintID, client: nil, isFirst: false) else { return }
        }
    }

    /// Marks one hint frame. `client == nil` means a timer fired: re-check
    /// the app and, for a first frame, that the field is exactly where the
    /// command left it with nothing else marked; for a later frame, that the
    /// previous frame is still marked (a host that committed or cleared it
    /// stops the animation, and the next key or click cleans up).
    @discardableResult
    private func markInstructedReplyHintFrame(
        _ frame: FeelFrame,
        hintID: UUID,
        client providedClient: IMKTextInput?,
        isFirst: Bool
    ) -> Bool {
        guard var hint = instructedReplyHint, hint.id == hintID else { return false }
        guard !isSecureEventInputEnabled() else {
            suspendInstructedReplyHint(providedClient ?? activeClient())
            return false
        }
        guard let client = providedClient ?? activeClient() else {
            discardInstructedReplyHint()
            return false
        }
        if providedClient == nil {
            guard (client.bundleIdentifier() ?? "") == hint.bundleIdentifier else {
                // Never touch another app.
                discardInstructedReplyHint()
                return false
            }
            let marked = client.markedRange()
            if isFirst {
                guard hint.fieldGeneration == replyLabFieldGeneration,
                      !state.isVisible,
                      instructedReplyJob == nil,
                      marked.location == NSNotFound,
                      client.selectedRange() == NSRange(location: hint.caretLocation, length: 0) else {
                    discardInstructedReplyHint()
                    return false
                }
            } else {
                guard marked.location != NSNotFound, marked.length > 0 else { return false }
            }
        }
        // State first: `setMarkedText` is a synchronous call into the host,
        // and IMKit can deliver the writer's next key while it is in flight.
        // Writing a stale copy back afterwards would resurrect a hint that
        // key already replaced and lose the command for the rest of the line.
        hint.frameText = frame.text
        instructedReplyHint = hint
        client.setMarkedText(
            FeelMarkedText.attributedString(frame, base: hint.style, calm: hint.isCalmHost),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        guard instructedReplyHint?.id == hintID else { return false }
        playFeel(frame)
        return true
    }

    /// Takes the hint down without ever committing it and returns what it
    /// was, so a typed key can carry the command forward.
    @discardableResult
    private func suspendInstructedReplyHint(_ client: IMKTextInput?) -> InstructedReplyHint? {
        guard let hint = instructedReplyHint else { return nil }
        instructedReplyHint = nil
        hint.task?.cancel()
        if !hint.frameText.isEmpty {
            clearInstructedReplyOverlay(
                client,
                bundle: hint.bundleIdentifier,
                anchorRange: hint.commandRange,
                anchorText: hint.commandText,
                startLocation: hint.caretLocation,
                text: hint.frameText
            )
        }
        removeClickMonitorIfIdle()
        return hint
    }

    /// Forgets the hint without touching any host.
    private func discardInstructedReplyHint() {
        guard let hint = instructedReplyHint else { return }
        instructedReplyHint = nil
        hint.task?.cancel()
        removeClickMonitorIfIdle()
    }

    /// A ghost's own `setMarkedText` replaced whatever hint or label was
    /// marked; forget them without touching the host again.
    /// Whether an `@@` command (its armed hint or runway), a reply being
    /// written, a listening line, or a Space deciding tap-or-hold owns the
    /// caret right now.
    private var instructedReplyOwnsCaret: Bool {
        instructedReplyHint != nil || instructedReplyJob != nil || voiceListening != nil || voiceHoldPending != nil
    }

    private func discardInstructedReplyOverlays() {
        if let hint = instructedReplyHint {
            instructedReplyHint = nil
            hint.task?.cancel()
        }
        if let label = instructedReplyFlipLabel {
            instructedReplyFlipLabel = nil
            label.cancelTasks()
        }
    }

    // MARK: Fresh reply, A/B flip, and steering

    private func rememberFreshInstructedReply(
        job: InstructedReplyJob,
        text: String,
        alternate: String?,
        bundle: String
    ) {
        pendingInstructedReplyFlip?.task.cancel()
        pendingInstructedReplyFlip = nil
        freshInstructedReply = FreshInstructedReply(
            replyID: job.replyID,
            takes: alternate.map { [text, $0] } ?? [text],
            index: 0,
            location: job.commandRange.location,
            bundleIdentifier: bundle,
            fieldGeneration: replyLabFieldGeneration,
            insertedAt: currentTime()
        )
        if alternate == nil, let ticket = job.alternateTicket {
            fetchLateAlternate(ticket: ticket, replyID: job.replyID)
        }
    }

    /// Take 1 landed while take 2 was still being written: fetch take 2
    /// and offer the ⌥Tab flip when it arrives, if the reply is still the
    /// fresh, untouched one.
    private func fetchLateAlternate(ticket: String, replyID: String) {
        let fetch = instructedReplyAlternateForTesting
        Task { [weak self] in
            let alternate: String?
            if let fetch {
                alternate = await fetch(ticket)
            } else {
                alternate = await GhostBrainClient.fetchInstructedReplyAlternate(ticket: ticket)
            }
            guard let alternate else { return }
            await self?.attachLateAlternate(alternate, replyID: replyID)
        }
    }

    @MainActor
    private func attachLateAlternate(_ alternate: String, replyID: String) {
        guard var fresh = freshInstructedReply,
              fresh.replyID == replyID,
              fresh.takes.count == 1,
              fresh.index == 0 else { return }
        let trimmed = alternate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != fresh.current else { return }
        fresh.takes.append(trimmed)
        freshInstructedReply = fresh
        recordInstructedReplyStage("late-alternate")
        guard let client = activeClient(),
              (client.bundleIdentifier() ?? "") == fresh.bundleIdentifier,
              instructedReplyFlipLabel == nil else { return }
        showInstructedReplyFlipLabel(client, justFlipped: false)
    }

    /// The fresh reply, while it still belongs to this exact field.
    /// Whether a host-reported caret still sits where Tilde's own overlay
    /// left it. Native hosts report it exactly. Chromium/Electron hosts
    /// answer `selectedRange()` a beat late and may still count a marked
    /// overlay Tilde just cleared, so for them any caret from `lowerBound`
    /// through `expected + overlayLength` counts. This only ever decides
    /// whether to keep drawing Tilde's own marked text or to attempt a swap
    /// whose replaced range is verified by its exact text first.
    static func caretMatchesOverlay(
        reported: Int,
        expected: Int,
        lowerBound: Int,
        overlayLength: Int,
        calm: Bool
    ) -> Bool {
        guard reported != NSNotFound else { return false }
        if reported == expected { return true }
        guard calm else { return false }
        return reported >= min(lowerBound, expected) && reported <= expected + max(0, overlayLength)
    }

    private func liveFreshInstructedReply(bundle: String) -> FreshInstructedReply? {
        guard let fresh = freshInstructedReply else { return nil }
        guard fresh.bundleIdentifier == bundle,
              fresh.fieldGeneration == replyLabFieldGeneration,
              currentTime().timeIntervalSince(fresh.insertedAt) < Self.cloudReplyOutcomeWindowSeconds else {
            forgetFreshInstructedReply()
            return nil
        }
        return fresh
    }

    private func forgetFreshInstructedReply() {
        freshInstructedReply = nil
        pendingInstructedReplyFlip?.task.cancel()
        pendingInstructedReplyFlip = nil
    }

    /// A command typed right after a fresh, unedited `@@` reply (only spaces
    /// between them) steers that reply. Every piece is read back from the
    /// host before it counts.
    private func refinableInstructedReply(
        command: InstructedReplyCommand,
        textBeforeCaret text: String,
        caretLocation: Int,
        bundle: String,
        client: IMKTextInput
    ) -> InstructedReplyRefine? {
        guard freshInstructedReply != nil, let fresh = liveFreshInstructedReply(bundle: bundle) else { return nil }
        let previous = fresh.current
        guard previous.count <= GhostBrainRequest.maximumRefineCharacters,
              !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let ns = text as NSString
        let windowStart = caretLocation - ns.length
        let replyRange = fresh.range
        let replyStart = replyRange.location - windowStart
        let gapLength = command.commandRange.location - NSMaxRange(replyRange)
        guard windowStart >= 0,
              replyStart >= 0,
              gapLength >= 0,
              gapLength <= Self.instructedReplyMaximumRefineGap,
              replyStart + replyRange.length + gapLength <= ns.length else { return nil }
        let gap = ns.substring(with: NSRange(location: replyStart + replyRange.length, length: gapLength))
        guard gap.allSatisfy({ $0 == " " }),
              ns.substring(with: NSRange(location: replyStart, length: replyRange.length)) == previous,
              client.attributedSubstring(from: replyRange)?.string == previous else { return nil }
        return InstructedReplyRefine(
            range: NSRange(location: replyRange.location, length: NSMaxRange(command.commandRange) - replyRange.location),
            text: ns.substring(from: replyStart),
            draft: ns.substring(to: replyStart),
            previousReply: previous
        )
    }

    /// ⌥Tab over a fresh two-take reply: replace the visible take with the
    /// other one in one `insertText`, verified like the main insert. Only
    /// while the label is up or the reply is untouched with the caret at its
    /// end; anything else leaves ⌥Tab to the host.
    private func handleInstructedReplyFlip(_ client: IMKTextInput) -> Bool {
        guard freshInstructedReply != nil,
              instructedReplyJob == nil,
              ServedConfiguration.cloudPauseEnabled,
              Self.suggestionsActiveInDefaults(),
              !isSecureEventInputEnabled() else { return false }
        let bundle = client.bundleIdentifier() ?? ""
        guard let fresh = liveFreshInstructedReply(bundle: bundle), fresh.takes.count > 1 else { return false }
        let calmHost = usesCalmReveal(for: bundle)
        let labelLength = instructedReplyFlipLabel?.text.utf16.count ?? 0
        clearInstructedReplyFlipLabel(client)
        let range = fresh.range
        let selection = client.selectedRange()
        guard Self.caretMatchesOverlay(
                  reported: selection.location,
                  expected: NSMaxRange(range),
                  lowerBound: NSMaxRange(range),
                  overlayLength: labelLength,
                  calm: calmHost
              ),
              selection.length == 0,
              client.attributedSubstring(from: range)?.string == fresh.current else { return false }
        let toIndex = (fresh.index + 1) % fresh.takes.count
        let other = fresh.takes[toIndex]
        dismiss(client, reason: .replaced)
        lastScheduledContextTail = ""
        breakHistorySegment()
        resetFallback()
        guard usesCalmReveal(for: bundle) else {
            client.insertText(other, replacementRange: range)
            finishInstructedReplyFlip(client: client, toIndex: toIndex, showsLabel: true, settled: true)
            return true
        }
        // Chromium/Electron ignore `replacementRange` on an insert made while
        // they are still handling the key down (the text lands at the caret
        // instead), so the swap runs just after this key returns, after the
        // take, caret, and app are re-verified.
        let flipID = UUID()
        let sleep = sleepNanosecondsForTesting
        let delay = Self.instructedReplyAsyncPostInsertVerifyNanoseconds
        let expectedCurrent = fresh.current
        let task = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled,
                  let self,
                  let pending = self.pendingInstructedReplyFlip,
                  pending.id == flipID else { return }
            guard !self.isSecureEventInputEnabled(),
                  let liveClient = self.activeClient(),
                  (liveClient.bundleIdentifier() ?? "") == pending.bundle,
                  self.replyLabFieldGeneration == pending.fieldGeneration,
                  liveClient.selectedRange().length == 0,
                  Self.caretMatchesOverlay(
                      reported: liveClient.selectedRange().location,
                      expected: NSMaxRange(range),
                      lowerBound: NSMaxRange(range),
                      overlayLength: labelLength,
                      calm: true
                  ),
                  liveClient.attributedSubstring(from: range)?.string == expectedCurrent else {
                self.pendingInstructedReplyFlip = nil
                self.forgetFreshInstructedReply()
                return
            }
            liveClient.insertText(other, replacementRange: range)
            if let sleep {
                try? await sleep(delay)
            } else {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled,
                  let settling = self.pendingInstructedReplyFlip,
                  settling.id == flipID else { return }
            self.pendingInstructedReplyFlip = nil
            guard !self.isSecureEventInputEnabled(),
                  let settledClient = self.activeClient(),
                  (settledClient.bundleIdentifier() ?? "") == settling.bundle,
                  self.replyLabFieldGeneration == settling.fieldGeneration else {
                self.forgetFreshInstructedReply()
                return
            }
            self.finishInstructedReplyFlip(client: settledClient, toIndex: settling.toIndex, showsLabel: true, settled: true)
        }
        pendingInstructedReplyFlip = PendingInstructedReplyFlip(
            id: flipID,
            toIndex: toIndex,
            bundle: bundle,
            fieldGeneration: replyLabFieldGeneration,
            task: task
        )
        return true
    }

    /// A key arriving while a calm-host flip settles: verify now. An
    /// unsettled read is inconclusive, so freshness ends quietly instead of
    /// reporting a false `replacement-ignored`.
    private func flushPendingInstructedReplyFlipIfNeeded(client: IMKTextInput) {
        guard let pending = pendingInstructedReplyFlip else { return }
        pendingInstructedReplyFlip = nil
        pending.task.cancel()
        guard !isSecureEventInputEnabled(),
              (client.bundleIdentifier() ?? "") == pending.bundle,
              replyLabFieldGeneration == pending.fieldGeneration else {
            forgetFreshInstructedReply()
            return
        }
        finishInstructedReplyFlip(client: client, toIndex: pending.toIndex, showsLabel: false, settled: false)
    }

    private func finishInstructedReplyFlip(client: IMKTextInput, toIndex: Int, showsLabel: Bool, settled: Bool) {
        guard var fresh = freshInstructedReply, toIndex < fresh.takes.count else { return }
        let other = fresh.takes[toIndex]
        let newRange = NSRange(location: fresh.location, length: other.utf16.count)
        let selection = client.selectedRange()
        // A Chromium/Electron caret read can still trail the swap; the exact
        // text in the replaced range is the proof there (a host that ignored
        // `replacementRange` leaves the old take in it).
        let applied = client.attributedSubstring(from: newRange)?.string == other
            && (usesCalmReveal(for: fresh.bundleIdentifier)
                || (selection.location == NSMaxRange(newRange) && selection.length == 0))
        guard applied else {
            // The host did not replace the take where expected: never insert
            // again, and stop offering flips for this reply.
            forgetFreshInstructedReply()
            if settled {
                recordInstructedReplyStage("replacement-ignored")
                reportInstructedReplyFailure(.replacementIgnored, job: nil)
            } else {
                recordInstructedReplyStage("flip-unsettled")
            }
            return
        }
        fresh.index = toIndex
        freshInstructedReply = fresh
        recordInstructedReplyStage("flipped")
        if showsLabel {
            showInstructedReplyFlipLabel(client, justFlipped: true)
        }
    }

    /// Marks the `1/2 ⇅` label right after the fresh reply, caret before it,
    /// for a few seconds. A just-flipped label plays its cue and dims.
    /// A small check after a reply that just landed; it fades and removes
    /// itself. The reply is already real text, so this never delays it.
    /// Uses the flip label's slot and cleanup, so every key, click, blur,
    /// and Secure Input path already takes it down.
    private func showInstructedReplyLandedCheck(_ client: IMKTextInput) {
        guard let fresh = freshInstructedReply,
              instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyHint == nil,
              instructedReplyDeclinedNote == nil,
              !state.isVisible,
              !isSecureEventInputEnabled() else { return }
        discardInstructedReplyFlipLabel()
        let range = fresh.range
        let calm = usesCalmReveal(for: fresh.bundleIdentifier)
        let selection = client.selectedRange()
        if calm {
            guard selection.length == 0,
                  client.attributedSubstring(from: range)?.string == fresh.current else { return }
        } else {
            guard selection.location == NSMaxRange(range),
                  selection.length == 0,
                  client.markedRange().location == NSNotFound else { return }
        }
        let frames = InstructedReplyFeel.landedCheckFrames(host: calm ? .calm : .native)
        guard let first = frames.first else { return }
        let style = ghostStyle(client)
        cachedGhostStyle = nil
        let labelID = UUID()
        var label = InstructedReplyFlipLabel(
            id: labelID,
            bundleIdentifier: fresh.bundleIdentifier,
            anchorRange: range,
            anchorText: fresh.current,
            startLocation: NSMaxRange(range),
            style: style,
            isCalmHost: calm,
            text: first.text
        )
        let feelSleep = feelSleeper()
        let later = Array(frames.dropFirst())
        label.dimTask = Task { @MainActor [weak self] in
            for frame in later {
                try? await feelSleep(Self.nanoseconds(milliseconds: frame.delayMilliseconds))
                guard !Task.isCancelled, let self else { return }
                self.dimInstructedReplyFlipLabel(to: frame, labelID: labelID)
            }
            try? await feelSleep(Self.nanoseconds(milliseconds: 230))
            guard !Task.isCancelled, let self, self.instructedReplyFlipLabel?.id == labelID else { return }
            self.clearInstructedReplyFlipLabel(self.activeClient())
        }
        instructedReplyFlipLabel = label
        client.setMarkedText(
            FeelMarkedText.attributedString(first, base: style, calm: calm),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        guard instructedReplyFlipLabel?.id == labelID else { return }
        installClickMonitorIfNeeded(bundle: fresh.bundleIdentifier)
        recordInstructedReplyStage("landed-check")
    }

    private func showInstructedReplyFlipLabel(_ client: IMKTextInput, justFlipped: Bool) {
        guard let fresh = freshInstructedReply,
              fresh.takes.count > 1,
              instructedReplyJob == nil,
              voiceListening == nil,
              instructedReplyHint == nil,
              instructedReplyDeclinedNote == nil,
              !state.isVisible,
              !isSecureEventInputEnabled() else { return }
        discardInstructedReplyFlipLabel()
        let range = fresh.range
        let calm = usesCalmReveal(for: fresh.bundleIdentifier)
        let selection = client.selectedRange()
        if calm {
            // The caret read may trail a swap made a moment ago; the take
            // itself must read back exactly before the label goes after it.
            guard selection.length == 0,
                  client.attributedSubstring(from: range)?.string == fresh.current else { return }
        } else {
            guard selection.location == NSMaxRange(range),
                  selection.length == 0,
                  client.markedRange().location == NSNotFound else { return }
        }
        let host: FeelHost = calm ? .calm : .native
        let style = ghostStyle(client)
        cachedGhostStyle = nil
        let frame = InstructedReplyFeel.flipLabel(
            index: fresh.index,
            count: fresh.takes.count,
            justFlipped: justFlipped,
            host: host
        )
        let labelID = UUID()
        var label = InstructedReplyFlipLabel(
            id: labelID,
            bundleIdentifier: fresh.bundleIdentifier,
            anchorRange: range,
            anchorText: fresh.current,
            startLocation: NSMaxRange(range),
            style: style,
            isCalmHost: calm,
            text: frame.text
        )
        if justFlipped {
            let rest = InstructedReplyFeel.flipLabel(
                index: fresh.index,
                count: fresh.takes.count,
                justFlipped: false,
                host: host
            )
            let feelSleep = feelSleeper()
            label.dimTask = Task { @MainActor [weak self] in
                try? await feelSleep(Self.instructedReplyFlipDimNanoseconds)
                guard !Task.isCancelled, let self else { return }
                self.dimInstructedReplyFlipLabel(to: rest, labelID: labelID)
            }
        }
        let sleep = sleepNanosecondsForTesting
        let lifetime = instructedReplyFlipLabelNanoseconds
        label.dismissTask = Task { @MainActor [weak self] in
            if let sleep {
                try? await sleep(lifetime)
            } else {
                try? await Task.sleep(nanoseconds: lifetime)
            }
            guard !Task.isCancelled, let self, self.instructedReplyFlipLabel?.id == labelID else { return }
            self.clearInstructedReplyFlipLabel(self.activeClient())
        }
        // Stored before the synchronous mark, so a key IMKit delivers while
        // it is in flight sees the label and takes it down.
        instructedReplyFlipLabel = label
        client.setMarkedText(
            FeelMarkedText.attributedString(frame, base: style, calm: calm),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
        guard instructedReplyFlipLabel?.id == labelID else { return }
        playFeel(frame)
        installClickMonitorIfNeeded(bundle: fresh.bundleIdentifier)
        recordInstructedReplyStage(justFlipped ? "flip-label-flipped" : "flip-label")
    }

    private func dimInstructedReplyFlipLabel(to frame: FeelFrame, labelID: UUID) {
        guard var label = instructedReplyFlipLabel,
              label.id == labelID,
              !isSecureEventInputEnabled(),
              let client = activeClient(),
              (client.bundleIdentifier() ?? "") == label.bundleIdentifier else { return }
        let marked = client.markedRange()
        guard marked.location != NSNotFound, marked.length > 0 else { return }
        label.text = frame.text
        instructedReplyFlipLabel = label
        client.setMarkedText(
            FeelMarkedText.attributedString(frame, base: label.style, calm: label.isCalmHost),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: Self.unset
        )
    }

    private func clearInstructedReplyFlipLabel(_ client: IMKTextInput?) {
        guard let label = instructedReplyFlipLabel else { return }
        instructedReplyFlipLabel = nil
        label.cancelTasks()
        clearInstructedReplyOverlay(
            client,
            bundle: label.bundleIdentifier,
            anchorRange: label.anchorRange,
            anchorText: label.anchorText,
            startLocation: label.startLocation,
            text: label.text
        )
        removeClickMonitorIfIdle()
    }

    private func discardInstructedReplyFlipLabel() {
        guard let label = instructedReplyFlipLabel else { return }
        instructedReplyFlipLabel = nil
        label.cancelTasks()
    }

    // MARK: Sent check

    /// A plain Return over a field that holds a fresh `@@` reply: watch for
    /// the field to clear (the message really sent) so the menu bar can show
    /// its check. Works with Reply Lab on or off; costs nothing while Cloud
    /// Pause is off or no fresh reply exists.
    private func armPendingInstructedReplySend(
        _ client: IMKTextInput,
        prefetchedSnapshot: (bundle: String, text: String?)?
    ) -> Int? {
        cancelPendingInstructedReplySend()
        guard freshInstructedReply != nil,
              ServedConfiguration.cloudPauseEnabled,
              !isSecureEventInputEnabled() else { return nil }
        let bundle = prefetchedSnapshot?.bundle ?? (client.bundleIdentifier() ?? "")
        guard let fresh = liveFreshInstructedReply(bundle: bundle) else { return nil }
        let snapshot = prefetchedSnapshot != nil
            ? prefetchedSnapshot?.text
            : readableReplyLabContextBeforeCaret(client)
        guard let snapshot, snapshot.contains(fresh.current) else { return nil }
        instructedReplySendGeneration &+= 1
        pendingInstructedReplySend = PendingInstructedReplySend(
            generation: instructedReplySendGeneration,
            bundleIdentifier: bundle,
            snapshot: snapshot,
            fieldGeneration: replyLabFieldGeneration,
            isCalmHost: usesCalmReveal(for: bundle),
            armedAt: currentTime()
        )
        return instructedReplySendGeneration
    }

    private func cancelPendingInstructedReplySend() {
        pendingInstructedReplySend = nil
        instructedReplySendGeneration &+= 1
    }

    private func resolvePendingInstructedReplySend(client providedClient: IMKTextInput?, final: Bool, generation: Int?) {
        guard let pending = pendingInstructedReplySend else { return }
        if let generation, pending.generation != generation { return }
        guard ServedConfiguration.cloudPauseEnabled, !isSecureEventInputEnabled() else {
            cancelPendingInstructedReplySend()
            return
        }
        // A key-time check only counts in the same field, soon after the send.
        if generation == nil,
           pending.fieldGeneration != replyLabFieldGeneration
            || currentTime().timeIntervalSince(pending.armedAt) > Self.instructedReplySendNextKeyWindowSeconds {
            cancelPendingInstructedReplySend()
            return
        }
        guard let client = providedClient ?? activeClient() else {
            if final { cancelPendingInstructedReplySend() }
            return
        }
        guard (client.bundleIdentifier() ?? "") == pending.bundleIdentifier else {
            cancelPendingInstructedReplySend()
            return
        }
        switch Self.evaluatePendingReplyLabSend(
            snapshot: pending.snapshot,
            postCommitContext: readableReplyLabContextBeforeCaret(client),
            final: final
        ) {
        case .send:
            cancelPendingInstructedReplySend()
            forgetFreshInstructedReply()
            recordInstructedReplyStage("sent")
            sendInstructedReplyEvent(InstructedReplyEvent(kind: .sent))
            playFeelCue(.send)
        case .wait:
            break
        case .drop:
            // A calm host's reads can still be the pre-send text: keep
            // waiting through the writer's next few keys in this field.
            if pending.isCalmHost {
                if generation != nil { break }
                if pending.inconclusiveKeys + 1 < Self.instructedReplyCalmSendKeyChecks {
                    var waiting = pending
                    waiting.inconclusiveKeys += 1
                    pendingInstructedReplySend = waiting
                    break
                }
            }
            cancelPendingInstructedReplySend()
        }
    }

    /// Keys a calm host gets to show its cleared composer before an `@@`
    /// send check gives up (each costs one field read on the key path).
    static let instructedReplyCalmSendKeyChecks = 3

    /// How long after a calm-host send the writer's next key in the same
    /// field may still confirm it.
    static let instructedReplySendNextKeyWindowSeconds: TimeInterval = 120
    /// Extra timer checks for calm hosts, after the shared commit-clear ones.
    static let instructedReplyCalmSendCheckDelaysMilliseconds = [1_500, 4_000]

    var instructedReplyHintTextForTesting: String? { instructedReplyHint?.frameText }
    var instructedReplyFlipLabelTextForTesting: String? { instructedReplyFlipLabel?.text }
    var isInstructedReplyRevealingForTesting: Bool { instructedReplyJob?.reveal != nil }
    var freshInstructedReplyTakeForTesting: String? { freshInstructedReply?.current }
    var instructedReplyPhaseForTesting: WritingPhase? { instructedReplyJob?.phase }

    var isInstructedReplyWritingForTesting: Bool { instructedReplyJob != nil }
    var isVoiceListeningForTesting: Bool { voiceListening != nil }
    var isInstructedReplyDeclinedNoteVisibleForTesting: Bool { instructedReplyDeclinedNote != nil }
    var instructedReplyIDForTesting: String? { instructedReplyJob?.replyID }
    var scheduleRevisionForTesting: Int { scheduleRevision }
    var hasScheduledSuggestionWorkForTesting: Bool { scheduleTask != nil || cloudPauseTimerTask != nil }

    var activeCloudReplyIDForTesting: String? { activeCloudReply?.replyID }
    var isGhostVisibleForTesting: Bool { state.isVisible }
    var visibleGhostTextForTesting: String { state.visibleText }
    var hasBufferedRevealForTesting: Bool { bufferedReveal != nil }
    var hasRevealTaskForTesting: Bool { revealTask != nil }
    var refractoryRejectStreakForTesting: Int { refractory.rejectStreak }
    var hasClickMonitorForTesting: Bool { clickMonitor != nil }
    var hasOpenOpportunityForTesting: Bool { openOpportunity != nil }
    var openOpportunityIDForTesting: UUID? { openOpportunity?.id }
    var hasActiveSpeculativeChainForTesting: Bool { speculativeChain != nil }
    var isModelTaskInFlightForTesting: Bool { inFlightModelRevision != nil }
    var isCloudReplyVisibleForTesting: Bool { isCloudReplyVisible }
    var isLocalReplyVisibleForTesting: Bool { isLocalReplyVisible }
    var typeThroughChainEntryCountForTesting: Int { typeThroughChain.entries.count }

    /// Shows `text` as a fresh ghost for the client's current field, the way
    /// `present` does once a request answers.
    @discardableResult
    func presentGhostForTesting(
        _ text: String,
        client: IMKTextInput,
        source: TextFreeCandidateSource = .baseModel
    ) -> InlineSuggestionTicket {
        let field = fieldSnapshot(client)
        let context = contextBeforeCaret(client, selection: field.selection)
        let requestTicket = ticket(context: context, field: field)
        presentedProvenance = (
            requestTicket,
            GhostProvenance(
                register: ContinuationRegister.from(bundleIdentifier: field.bundleIdentifier),
                source: source
            )
        )
        apply(state.reduce(.awaitSuggestion(requestTicket)), to: client)
        apply(state.reduce(.present(text, requestTicket)), to: client)
        typeThroughChain.reset(.init(ticket: requestTicket, context: context))
        visibleOrigin = (requestTicket, "")
        return requestTicket
    }

    /// Holds `text` behind the reveal gate for the client's current field.
    func bufferRevealForTesting(_ text: String, client: IMKTextInput, delaySeconds: TimeInterval = 0) {
        let field = fieldSnapshot(client)
        let context = contextBeforeCaret(client, selection: field.selection)
        let requestTicket = ticket(context: context, field: field)
        let provenance = GhostProvenance(
            register: ContinuationRegister.from(bundleIdentifier: field.bundleIdentifier),
            source: .baseModel
        )
        if delaySeconds > 0 {
            bufferReveal(
                text,
                ticket: requestTicket,
                until: Date().addingTimeInterval(delaySeconds),
                provenance: provenance
            )
        } else {
            bufferedReveal = (text, requestTicket, provenance, false)
        }
    }

    @MainActor
    func openOpportunityForTesting(client: IMKTextInput, ticket requestTicket: InlineSuggestionTicket) -> UUID? {
        let field = fieldSnapshot(client)
        let context = contextBeforeCaret(client, selection: field.selection)
        return openOpportunity(ticket: requestTicket, context: context, field: field)
    }

    @MainActor
    func awaitAndPresentForTesting(
        _ text: String,
        client: IMKTextInput,
        response: GhostBrainResponse,
        openOpportunity: Bool = false
    ) -> InlineSuggestionTicket {
        scheduleRevision += 1
        let field = fieldSnapshot(client)
        let context = contextBeforeCaret(client, selection: field.selection)
        let requestTicket = ticket(context: context, field: field)
        if openOpportunity {
            _ = self.openOpportunity(ticket: requestTicket, context: context, field: field)
        }
        apply(state.reduce(.awaitSuggestion(requestTicket)), to: client)
        present(
            text,
            ticket: requestTicket,
            revealNotBefore: .distantPast,
            provenance: GhostProvenance(receipt: response, hostBundleIdentifier: field.bundleIdentifier)
        )
        return requestTicket
    }

    @MainActor
    func presentFrameForTesting(
        _ text: String,
        ticket requestTicket: InlineSuggestionTicket,
        response: GhostBrainResponse,
        bundleIdentifier: String
    ) {
        present(
            text,
            ticket: requestTicket,
            revealNotBefore: .distantPast,
            provenance: GhostProvenance(receipt: response, hostBundleIdentifier: bundleIdentifier)
        )
    }

    func seedCompletedSpeculativeChainForTesting(
        context: String,
        bundleIdentifier: String,
        response: GhostBrainResponse
    ) {
        let key = SpeculativeChainKey(
            clientIdentifier: suggestionSessionIdentifier,
            bundleIdentifier: bundleIdentifier,
            context: context
        )
        let stateBox = SpeculativeChainState(key: key)
        stateBox.completedResponse = response
        speculativeChain = stateBox
    }

    func seedInFlightSpeculativeChainForTesting(
        context: String,
        bundleIdentifier: String,
        task: Task<GhostBrainResponse, Never>
    ) {
        let key = SpeculativeChainKey(
            clientIdentifier: suggestionSessionIdentifier,
            bundleIdentifier: bundleIdentifier,
            context: context
        )
        let stateBox = SpeculativeChainState(key: key)
        stateBox.task = Task<GhostBrainResponse, Never> { [weak self, weak stateBox] in
            let response = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            let box = stateBox
            await MainActor.run { [weak self] in
                let onComplete = box?.onComplete
                box?.onComplete = nil
                if !Task.isCancelled {
                    box?.completedResponse = response
                }
                box?.task = nil
                if !Task.isCancelled {
                    onComplete?(response)
                    self?.onSpeculativeChainCompletedForTesting?()
                }
            }
            return response
        }
        speculativeChain = stateBox
    }

    func seedInFlightModelRevisionForTesting() {
        inFlightModelRevision = scheduleRevision
    }

    static func resetCadenceForTesting() {
        cadence = TypingCadenceTracker()
    }
    var hasPendingReplyLabSendForTesting: Bool { pendingReplyLabSend != nil }
    var pendingReplyLabSendReplyIDForTesting: String? { pendingReplyLabSend?.replyID }
    var pendingReplyLabSendLinkedReplyIDsForTesting: [String]? { pendingReplyLabSend?.linkedReplyIDs }
    var activeLocalReplyIDForTesting: String? { activeLocalReply?.replyID }
    var messageAcceptedReplyIDsForTesting: [String] { messageAcceptedReplyIDs }
    var suggestionSessionIdentifierForTesting: String { suggestionSessionIdentifier }
    var replyLabFieldGenerationForTesting: Int { replyLabFieldGeneration }
    var fallbackOwnerForTesting: FallbackOwner? { fallbackOwner }

    func noteCommitKeyForTesting(_ client: IMKTextInput, sends: Bool = true) {
        noteCommitKey(client, sends: sends)
    }

    func resolvePendingReplyLabSendForTesting(client: IMKTextInput, final: Bool) {
        resolvePendingReplyLabSend(
            client: client,
            postCommitContext: readableReplyLabContextBeforeCaret(client),
            final: final
        )
    }

    func noteContentResetForTesting() {
        bumpReplyLabFieldGeneration()
    }

    func appendFallbackForTesting(_ text: String, client: IMKTextInput) {
        appendFallback(text, for: client)
    }

    func recordOutcomeShownForTesting(_ client: IMKTextInput) {
        recordOutcomeShown(client)
    }

    /// A sent message only counts toward a reply's outcome when it is sent
    /// within this many seconds of the reply first appearing.
    static let cloudReplyOutcomeWindowSeconds: TimeInterval = 600

    /// True while the visible ghost is the Tier-2 cloud reply.
    private var isCloudReplyVisible: Bool {
        state.isVisible
            && activeCloudReply != nil
            && presentedProvenance?.provenance.source == .cloudPause
    }

    /// True while the visible ghost is a Tier-1 local suggestion Reply Lab
    /// is tracking.
    private var isLocalReplyVisible: Bool {
        state.isVisible
            && activeLocalReply != nil
            && presentedProvenance?.provenance.source != .cloudPause
    }

    /// The reply (cloud or local) on screen right now, if Reply Lab tracks it.
    private var visibleReplyLabReply: (replyID: String, shownAt: Date)? {
        if isCloudReplyVisible, let reply = activeCloudReply {
            return (reply.replyID, reply.shownAt)
        }
        if isLocalReplyVisible, let reply = activeLocalReply {
            return (reply.replyID, reply.shownAt)
        }
        return nil
    }

    static func latencyMilliseconds(since shownAt: Date, now: Date = Date()) -> Int {
        max(0, Int((now.timeIntervalSince(shownAt) * 1_000).rounded()))
    }

    private func noteReplyLabAccepted(_ replyID: String) {
        guard ServedConfiguration.replyLabEnabled else { return }
        if messageStartedAt == nil { messageStartedAt = Date() }
        if !messageAcceptedReplyIDs.contains(replyID) {
            messageAcceptedReplyIDs.append(replyID)
            if messageAcceptedReplyIDs.count > ReplyOutcomeEvent.maximumLinkedReplyIDs {
                messageAcceptedReplyIDs.removeFirst(
                    messageAcceptedReplyIDs.count - ReplyOutcomeEvent.maximumLinkedReplyIDs
                )
            }
        }
    }

    private func resetReplyLabMessage() {
        activeLocalReply = nil
        messageAcceptedReplyIDs = []
        messageStartedAt = nil
    }

    static func shouldReportCloudReplyOutcome(
        replyLabEnabled: Bool,
        isSecureInput: Bool
    ) -> Bool {
        replyLabEnabled && !isSecureInput
    }

    private func reportCloudReplyOutcome(
        _ kind: ReplyOutcomeEvent.Kind,
        replyID: String,
        acceptedCharacters: Int? = nil,
        sentText: String? = nil,
        shownAt: Date? = nil,
        app: String? = nil,
        linkedReplyIDs: [String]? = nil,
        fieldSessionIdentifier: String? = nil
    ) {
        guard Self.shouldReportCloudReplyOutcome(
            replyLabEnabled: ServedConfiguration.replyLabEnabled,
            isSecureInput: isSecureEventInputEnabled()
        ) else { return }
        let event = ReplyOutcomeEvent(
            replyID: replyID,
            kind: kind,
            acceptedCharacters: acceptedCharacters,
            sentText: sentText,
            latencyMilliseconds: kind == .shown ? nil : shownAt.map { Self.latencyMilliseconds(since: $0) },
            app: app,
            linkedReplyIDs: linkedReplyIDs,
            fieldSessionIdentifier: fieldSessionIdentifier
        )
        guard event.isValid else { return }
        if let onReplyLabOutcomeForTesting {
            onReplyLabOutcomeForTesting(event)
            return
        }
        Task.detached(priority: .utility) {
            _ = await GhostBrainClient.recordReplyOutcome(event)
        }
    }

    private func discardHeldHistoryCommandSuffix() {
        guard let held = heldHistorySegment else { return }
        heldHistorySegment = nil
        personalHistoryCapture.discardCommandSuffix(held.commandSuffix, sessionIdentifier: held.id)
    }

    private func releaseHistorySegmentHold() {
        guard let held = heldHistorySegment else { return }
        heldHistorySegment = nil
        personalHistoryCapture.releaseSegmentHold(sessionIdentifier: held.id)
    }

    private func breakHistorySegment() {
        discardHeldHistoryCommandSuffix()
        historySegmentIdentifier = UUID().uuidString
        historyOwner = nil
        historySegmentCheckedLiveContext = false
        historySegmentLinePrefix = ""
        historySegmentTyped = ""
    }

    /// Ends the current Personal History segment AND discards the `@@ …`
    /// command suffix (preserving any earlier draft text in the same segment
    /// when the buffered tail matches, or falling back to dropping the segment
    /// so command keystrokes never become personalization data or voice
    /// examples).
    private func dropCommandFromHistory(commandText: String) {
        let segment = historySegmentIdentifier
        heldHistorySegment = nil
        historySegmentIdentifier = UUID().uuidString
        historyOwner = nil
        historySegmentCheckedLiveContext = false
        historySegmentLinePrefix = ""
        historySegmentTyped = ""
        personalHistoryCapture.discardCommandSuffix(commandText, sessionIdentifier: segment)
    }

    private func invalidateHistoryContinuity() {
        if historyOwner != nil { breakHistorySegment() }
    }

    /// Tracks only known app/caret boundaries. IMKit cannot distinguish two
    /// same-app fields at the same caret without broader system permissions.
    private func prepareHistoryInsertion(
        _ text: String,
        observation: InsertionObservation
    ) -> Bool {
        let selection = observation.selection
        guard selection.location != NSNotFound else {
            breakHistorySegment()
            return false
        }
        let current = FallbackOwner(bundle: observation.bundle, caret: selection.location)
        if selection.length != 0 || (historyOwner != nil && historyOwner != current) {
            breakHistorySegment()
        }
        historyOwner = FallbackOwner(
            bundle: current.bundle,
            caret: current.caret + text.utf16.count
        )
        return true
    }

    // MARK: - App watchdog

    private static var lastBrainSummon = Date.distantPast

    private static func summonBrainIfNeeded() {
        DispatchQueue.main.async {
            guard Date().timeIntervalSince(lastBrainSummon) >= 60 else { return }
            guard !UserDefaults.standard.bool(forKey: "GhostBrainQuietQuit") else { return }
            guard let url = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: TildeProductProfile.current.appBundleIdentifier
            ) else {
                return
            }
            lastBrainSummon = Date()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }
}
