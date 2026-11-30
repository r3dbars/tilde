import CryptoKit
import Foundation
import TildeCore

/// Coordinates Tier-2 Cloud Pause completions across on-device Transcripted
/// memory retrieval (`LocalTranscriptedMemoryStore`), scrubbed prompt assembly
/// (`CloudPausePromptBuilder`), memory-only empty-cursor read-ahead caching,
/// and the selected isolated local CLI backend (`AntigravityCloudPauseClient`
/// for Google Gemini 4 Hydrogen [default] / Neon, or `CodexCloudPauseClient`
/// for OpenAI GPT-6.2 Sol).
///
/// Privacy & zero-work invariants:
/// - `init` performs zero disk I/O, zero embedding calls, and zero subprocess
///   launches.
/// - While `isEnabled()` is `false`, `complete(_:)` and
///   `prefetchEmptyCursorIfNeeded(_:)` return immediately and tear down any
///   warm state; `handleBackendChanged(_:)` performs zero work when disabled.
/// - Read-ahead cache is strictly memory-only (never persisted to disk) and is
///   wiped immediately on `stop()`, toggle-off, backend switch, Screen Memory
///   off, and `deleteAllMemoryIndex()`.
/// - At most one cloud backend client is ever active at a time: switching
///   backends stops the previous client cleanly before creating or prewarming
///   the newly selected client.
/// - Personal History stays on-device by default: `personalVoiceScaffold` is
///   `nil` unless the owner-approved `CloudPauseSendsPersonalVoice` opt-in
///   supplies `voiceScaffoldProvider` (the prompt builder still scrubs it).
/// - `.instructedReply` (the writer's explicit `@@` request) is a live turn
///   only: never read ahead, never cached, and never reads or writes the
///   empty-cursor cache.
/// - Every cached read-ahead reply remembers the scrub mode
///   (`CloudPauseRequest.richContext`) it was built under; a request in the
///   other mode never reuses it and lazily wipes stale cache/in-flight state
///   (and `handleRichContextChanged()` can wipe it immediately).
actor CloudPauseCoordinator {
    static let defaultTurnTimeoutNanoseconds: UInt64 = 6_000_000_000
    /// A whole instructed message takes longer than a reply starter; the
    /// keyboard restores the writer's command after ~20 s.
    static let defaultInstructedReplyTurnTimeoutNanoseconds: UInt64 = 18_000_000_000
    /// A read-ahead reply stays valid while the same incoming message is the
    /// newest turn in the thread (the key is content-based), so it can be
    /// held for a long read before the click.
    static let defaultReadAheadTTLNanoseconds: UInt64 = 180_000_000_000
    static let defaultMemoryResultLimit = 4
    static let maxRetrievalQueryCharacters = 600

    private let isEnabled: @Sendable () -> Bool
    private let screenMemoryEnabled: @Sendable () -> Bool
    private let backendProvider: (@Sendable () -> CloudPauseBackendChoice)?
    private let memoryStore: LocalTranscriptedMemoryStore
    private let clientFactory: @Sendable (CloudPauseBackendChoice) -> any CloudPauseCompletionServing
    /// Owner-approved opt-in: the writer's own past messages as style
    /// examples for the cloud prompt. `nil` (the default) sends none.
    private let voiceScaffoldProvider: (@Sendable (ContinuationRegister, String?) -> String?)?
    private let turnTimeoutNanoseconds: UInt64
    private let instructedReplyTurnTimeoutNanoseconds: UInt64
    private let readAheadTTLNanoseconds: UInt64
    private let nowNanoseconds: @Sendable () -> UInt64
    private let diagnostics: DiagnosticsLog

    private var selectedBackend: CloudPauseBackendChoice
    private var activeBackend: CloudPauseBackendChoice?
    private var activeClient: (any CloudPauseCompletionServing)?
    private var backendSwitchGeneration: UInt64 = 0
    private var retiringTask: Task<Void, Never>?
    private var retiringTaskID: UInt64 = 0
    private var activeLiveTurnCount = 0
    private var activeJoinedReadAheadCount = 0
    private var readAheadEpoch: UInt64 = 0

    // Strictly memory-only read-ahead state (never persisted to disk).
    private var cachedReadAhead: (
        sceneKey: CloudPausePolicy.EmptyCursorThreadSignature,
        backend: CloudPauseBackendChoice,
        richContext: Bool,
        response: CloudPauseProviderResponse,
        createdAtNanos: UInt64
    )?
    private var inFlightReadAhead: (
        sceneKey: CloudPausePolicy.EmptyCursorThreadSignature,
        backend: CloudPauseBackendChoice,
        richContext: Bool,
        token: UUID,
        task: Task<CloudPauseProviderResponse?, Never>
    )?
    private var lastPrefetchedSceneKey: (key: CloudPausePolicy.EmptyCursorThreadSignature, atNanos: UInt64)?

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        screenMemoryEnabled: @escaping @Sendable () -> Bool = { true },
        backendProvider: (@Sendable () -> CloudPauseBackendChoice)? = nil,
        memoryStore: LocalTranscriptedMemoryStore,
        clientFactory: @escaping @Sendable (CloudPauseBackendChoice) -> any CloudPauseCompletionServing,
        voiceScaffoldProvider: (@Sendable (ContinuationRegister, String?) -> String?)? = nil,
        turnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultTurnTimeoutNanoseconds,
        instructedReplyTurnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultInstructedReplyTurnTimeoutNanoseconds,
        readAheadTTLNanoseconds: UInt64 = CloudPauseCoordinator.defaultReadAheadTTLNanoseconds,
        nowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        diagnostics: DiagnosticsLog = .shared
    ) {
        self.isEnabled = isEnabled
        self.screenMemoryEnabled = screenMemoryEnabled
        self.backendProvider = backendProvider
        self.memoryStore = memoryStore
        self.clientFactory = clientFactory
        self.voiceScaffoldProvider = voiceScaffoldProvider
        self.turnTimeoutNanoseconds = max(1_000_000, turnTimeoutNanoseconds)
        self.instructedReplyTurnTimeoutNanoseconds = max(1_000_000, instructedReplyTurnTimeoutNanoseconds)
        self.readAheadTTLNanoseconds = max(1_000_000, readAheadTTLNanoseconds)
        self.nowNanoseconds = nowNanoseconds
        self.diagnostics = diagnostics
        self.selectedBackend = backendProvider?() ?? .antigravityHydrogen
        self.activeBackend = nil
        self.activeClient = nil
    }

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        screenMemoryEnabled: @escaping @Sendable () -> Bool = { true },
        memoryStore: LocalTranscriptedMemoryStore,
        codexClient: any CloudPauseCompletionServing,
        voiceScaffoldProvider: (@Sendable (ContinuationRegister, String?) -> String?)? = nil,
        turnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultTurnTimeoutNanoseconds,
        instructedReplyTurnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultInstructedReplyTurnTimeoutNanoseconds,
        readAheadTTLNanoseconds: UInt64 = CloudPauseCoordinator.defaultReadAheadTTLNanoseconds,
        nowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        diagnostics: DiagnosticsLog = .shared
    ) {
        self.isEnabled = isEnabled
        self.screenMemoryEnabled = screenMemoryEnabled
        self.backendProvider = { .codexSol }
        self.memoryStore = memoryStore
        self.clientFactory = { _ in codexClient }
        self.voiceScaffoldProvider = voiceScaffoldProvider
        self.turnTimeoutNanoseconds = max(1_000_000, turnTimeoutNanoseconds)
        self.instructedReplyTurnTimeoutNanoseconds = max(1_000_000, instructedReplyTurnTimeoutNanoseconds)
        self.readAheadTTLNanoseconds = max(1_000_000, readAheadTTLNanoseconds)
        self.nowNanoseconds = nowNanoseconds
        self.diagnostics = diagnostics
        self.selectedBackend = .codexSol
        self.activeBackend = .codexSol
        self.activeClient = codexClient
    }

    private func desiredBackend() -> CloudPauseBackendChoice {
        backendProvider?() ?? selectedBackend
    }

    private func isWithinReadAheadTTL(_ createdAtNanos: UInt64, now: UInt64) -> Bool {
        guard now >= createdAtNanos else { return false }
        return (now - createdAtNanos) < readAheadTTLNanoseconds
    }

    private func recordReadAheadOutcome(_ outcome: String, app: String? = nil, reason: String? = nil) {
        var metadata = ["outcome": outcome]
        if let app, !app.isEmpty { metadata["app"] = app }
        if let reason { metadata["reason"] = reason }
        diagnostics.record("cloud-pause-readahead", metadata: metadata)
    }

    private func clearReadAheadState() {
        readAheadEpoch &+= 1
        inFlightReadAhead?.task.cancel()
        inFlightReadAhead = nil
        cachedReadAhead = nil
        lastPrefetchedSceneKey = nil
    }

    func clearReadAheadCache() {
        clearReadAheadState()
    }

    /// Explicitly wipes the memory-only read-ahead state when
    /// `CloudPauseSendsRichContext` changes. Even without an eager call, the
    /// next read-ahead or empty-cursor request lazily wipes any cached or
    /// in-flight entry whose `richContext` mismatches.
    func handleRichContextChanged() {
        clearReadAheadState()
    }

    /// Evicts any cached or in-flight read-ahead entry matching `request`'s
    /// thread signature (for example when `GhostBrainServerHost` rejects a
    /// served reply after the provider call) so the next request performs a
    /// fresh cloud turn instead of repeating the rejected reply.
    func evictReadAhead(for request: CloudPauseRequest) {
        guard request.kind == .emptyCursor,
              let app = request.appBundleIdentifier,
              !app.isEmpty,
              let scene = request.scrubbedScene,
              let sceneKey = Self.makeReadAheadSceneKey(
                  appBundleIdentifier: app,
                  scene: scene,
                  windowTitleDigest: request.windowTitleDigest
              ) else {
            return
        }
        if let cached = cachedReadAhead, cached.sceneKey.matches(sceneKey) {
            cachedReadAhead = nil
        }
        if let inFlight = inFlightReadAhead, inFlight.sceneKey.matches(sceneKey) {
            inFlight.task.cancel()
            inFlightReadAhead = nil
        }
    }

    /// Test helper: waits for any active in-flight read-ahead task to settle.
    func waitForInFlightReadAhead() async {
        let task = inFlightReadAhead?.task
        _ = await task?.value
    }

    var hasCachedReadAheadForTesting: Bool { cachedReadAhead != nil }
    var hasInFlightReadAheadForTesting: Bool { inFlightReadAhead != nil }

    private func clearRetiringTaskIfMatching(_ id: UInt64) {
        if retiringTaskID == id {
            retiringTask = nil
        }
    }

    private func waitForRetiringTasks() async {
        while let pending = retiringTask {
            await pending.value
        }
    }

    @discardableResult
    private func enqueueRetireActiveClient() -> Task<Void, Never>? {
        guard let previous = activeClient else {
            return retiringTask
        }
        activeClient = nil
        activeBackend = nil

        let priorTask = retiringTask
        retiringTaskID &+= 1
        let taskID = retiringTaskID
        let task = Task {
            await priorTask?.value
            await previous.stop()
            await self.clearRetiringTaskIfMatching(taskID)
        }
        retiringTask = task
        return task
    }

    private func retireActiveClient() async {
        _ = enqueueRetireActiveClient()
        await waitForRetiringTasks()
    }

    private func resolveActiveClient() async -> (CloudPauseBackendChoice, any CloudPauseCompletionServing)? {
        while true {
            await waitForRetiringTasks()
            guard isEnabled() else {
                await retireActiveClient()
                return nil
            }
            let desired = desiredBackend()
            if let current = activeClient {
                if activeBackend == desired {
                    return (desired, current)
                }
                await retireActiveClient()
                continue
            }
            let next = clientFactory(desired)
            activeBackend = desired
            activeClient = next
            return (desired, next)
        }
    }

    func startIfEnabled() async {
        await waitForRetiringTasks()
        guard isEnabled() else {
            await stop()
            return
        }
        let desired = desiredBackend()
        if activeClient != nil, activeBackend != desired {
            await retireActiveClient()
        }
        guard isEnabled() else {
            await stop()
            return
        }
        await memoryStore.setEnabled(true)
        guard isEnabled() else {
            await stop()
            return
        }
        await memoryStore.refreshIfNeeded()
        guard isEnabled() else {
            await stop()
            return
        }
        guard let (resolvedBackend, client) = await resolveActiveClient() else {
            return
        }
        guard isEnabled() else {
            let wasActive = (client === activeClient)
            await stop()
            if !wasActive {
                await client.stop()
            }
            return
        }
        guard client === activeClient, activeBackend == resolvedBackend else {
            await client.stop()
            return
        }
        await client.prewarm()
        guard isEnabled() else {
            let wasActive = (client === activeClient)
            await stop()
            if !wasActive {
                await client.stop()
            }
            return
        }
        if client !== activeClient || activeBackend != resolvedBackend {
            await client.stop()
        }
    }

    func handleEnabledChanged(_ enabled: Bool) async {
        if enabled {
            await startIfEnabled()
        } else {
            clearReadAheadState()
            await stop()
        }
    }

    func handleBackendChanged(_ backend: CloudPauseBackendChoice) async {
        clearReadAheadState()
        backendSwitchGeneration &+= 1
        let switchGen = backendSwitchGeneration
        selectedBackend = backend

        if activeClient != nil, activeBackend != backend {
            await retireActiveClient()
        } else {
            await waitForRetiringTasks()
        }

        clearReadAheadState()
        guard backendSwitchGeneration == switchGen else { return }
        guard isEnabled() else {
            await retireActiveClient()
            clearReadAheadState()
            return
        }

        await startIfEnabled()
        clearReadAheadState()
    }

    func stop() async {
        clearReadAheadState()
        _ = enqueueRetireActiveClient()
        await memoryStore.stopAndClearMemoryCache()
        await retireActiveClient()
        clearReadAheadState()
    }

    /// Bounded synchronous quit-time teardown used by `AppDelegate.applicationWillTerminate`.
    nonisolated func stopSynchronously(timeoutSeconds: Double = 2.0) {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [self] in
            await self.stop()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + max(0.1, timeoutSeconds))
    }

    func deleteAllMemoryIndex() async {
        clearReadAheadState()
        _ = enqueueRetireActiveClient()
        await memoryStore.deleteIndex()
        await retireActiveClient()
        clearReadAheadState()
    }

    /// Speculatively prefetches an empty-cursor reply for an actionable
    /// unanswered incoming screen scene into the memory-only read-ahead cache
    /// so clicking into the empty reply box hits in ~0 ms or joins the
    /// in-flight turn. Strictly gated fail-closed and coalesced by scene key.
    func prefetchEmptyCursorIfNeeded(_ request: CloudPauseRequest) async {
        guard isEnabled() else {
            clearReadAheadState()
            return
        }
        guard screenMemoryEnabled() else {
            clearReadAheadState()
            recordReadAheadOutcome("skipped")
            return
        }
        guard activeLiveTurnCount == 0, activeJoinedReadAheadCount == 0 else {
            recordReadAheadOutcome("skipped")
            return
        }
        guard request.kind == .emptyCursor,
              let scene = request.scrubbedScene,
              let app = request.appBundleIdentifier,
              !app.isEmpty,
              let sceneKey = Self.makeReadAheadSceneKey(
                  appBundleIdentifier: app,
                  scene: scene,
                  windowTitleDigest: request.windowTitleDigest
              ) else {
            recordReadAheadOutcome("skipped")
            return
        }

        let backend = desiredBackend()
        let now = nowNanoseconds()

        // A scrub-mode change since the last prefetch invalidates everything.
        if cachedReadAhead.map({ $0.richContext != request.richContext }) ?? false
            || inFlightReadAhead.map({ $0.richContext != request.richContext }) ?? false {
            clearReadAheadState()
        }

        if let cached = cachedReadAhead,
           cached.sceneKey.matches(sceneKey),
           cached.backend == backend,
           isWithinReadAheadTTL(cached.createdAtNanos, now: now) {
            recordReadAheadOutcome("skipped")
            return
        }

        if let inFlight = inFlightReadAhead,
           inFlight.sceneKey.isSameThreadForPrefetch(sceneKey),
           inFlight.backend == backend {
            recordReadAheadOutcome("skipped")
            return
        }

        if let last = lastPrefetchedSceneKey,
           last.key.matches(sceneKey),
           isWithinReadAheadTTL(last.atNanos, now: now) {
            recordReadAheadOutcome("skipped")
            return
        }

        if let staleInFlight = inFlightReadAhead {
            staleInFlight.task.cancel()
            inFlightReadAhead = nil
        }
        if let cached = cachedReadAhead,
           !cached.sceneKey.matches(sceneKey) || cached.backend != backend || !isWithinReadAheadTTL(cached.createdAtNanos, now: now) {
            cachedReadAhead = nil
        }

        let token = UUID()
        let epoch = readAheadEpoch
        lastPrefetchedSceneKey = (key: sceneKey, atNanos: now)
        recordReadAheadOutcome("started", app: app)

        let prefetchRequest = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: request.register,
            scrubbedScene: scene,
            appBundleIdentifier: app,
            fieldSessionIdentifier: nil,
            windowTitleDigest: request.windowTitleDigest,
            richContext: request.richContext
        )

        let task = Task<CloudPauseProviderResponse?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.runReadAheadTurn(
                prefetchRequest,
                expectedBackend: backend,
                sceneKey: sceneKey,
                token: token,
                epoch: epoch
            )
        }
        inFlightReadAhead = (
            sceneKey: sceneKey,
            backend: backend,
            richContext: request.richContext,
            token: token,
            task: task
        )
    }

    private func runReadAheadTurn(
        _ request: CloudPauseRequest,
        expectedBackend: CloudPauseBackendChoice,
        sceneKey: CloudPausePolicy.EmptyCursorThreadSignature,
        token: UUID,
        epoch: UInt64
    ) async -> CloudPauseProviderResponse? {
        let (response, emptyReason) = await executeCloudTurnDetailed(
            request,
            promptKind: .emptyCursor,
            useStandbyScope: true,
            requiredBackend: expectedBackend,
            expectedReadAheadEpoch: epoch
        )

        let tokenMatches = (inFlightReadAhead?.token == token)
        if tokenMatches {
            inFlightReadAhead = nil
        }

        guard isEnabled(),
              screenMemoryEnabled(),
              readAheadEpoch == epoch,
              !Task.isCancelled,
              activeBackend == expectedBackend,
              tokenMatches,
              let response else {
            // `declined`: the model answered with the no-suggestion
            // sentinel. `filtered`: it answered but the output cleaner
            // rejected it. `stale`: the turn never completed or state moved
            // on mid-call (toggle, backend, epoch, cancellation, timeout).
            let stillCurrent = isEnabled()
                && screenMemoryEnabled()
                && readAheadEpoch == epoch
                && !Task.isCancelled
                && activeBackend == expectedBackend
                && tokenMatches
            recordReadAheadOutcome(
                "dropped",
                app: request.appBundleIdentifier,
                reason: stillCurrent && emptyReason != .incomplete ? emptyReason.rawValue : "stale"
            )
            return nil
        }
        recordReadAheadOutcome("stored", app: request.appBundleIdentifier)

        cachedReadAhead = (
            sceneKey: sceneKey,
            backend: expectedBackend,
            richContext: request.richContext,
            response: response,
            createdAtNanos: nowNanoseconds()
        )
        return response
    }

    func complete(_ request: CloudPauseRequest) async -> CloudPauseProviderResponse? {
        guard isEnabled() else {
            await stop()
            return nil
        }

        let promptKind: CloudPauseRequestKind
        var emptyCursorSceneKey: CloudPausePolicy.EmptyCursorThreadSignature?
        switch request.kind {
        case .emptyCursor:
            promptKind = .emptyCursor
            let backend = desiredBackend()
            let now = nowNanoseconds()
            let sceneKey: CloudPausePolicy.EmptyCursorThreadSignature? = {
                guard let app = request.appBundleIdentifier,
                      !app.isEmpty,
                      let scene = request.scrubbedScene else {
                    return nil
                }
                return Self.makeReadAheadSceneKey(
                    appBundleIdentifier: app,
                    scene: scene,
                    windowTitleDigest: request.windowTitleDigest
                )
            }()
            emptyCursorSceneKey = sceneKey

            if cachedReadAhead.map({ $0.richContext != request.richContext }) ?? false
                || inFlightReadAhead.map({ $0.richContext != request.richContext }) ?? false {
                clearReadAheadState()
            }

            if screenMemoryEnabled(), let sceneKey {
                // 1. Instant cache hit (~0 ms). The entry stays cached so a
                // blur-and-refocus on the same unanswered message pops the
                // same reply again instantly; it is replaced as soon as the
                // newest incoming message changes and expires with the TTL.
                if let cached = cachedReadAhead,
                   cached.sceneKey.matches(sceneKey),
                   cached.backend == backend,
                   isWithinReadAheadTTL(cached.createdAtNanos, now: now) {
                    recordReadAheadOutcome("hit", app: request.appBundleIdentifier)
                    return cached.response.withOrigin(.readAheadHit)
                }

                // 2. Join matching in-flight read-ahead without firing a duplicate cloud request.
                if let inFlight = inFlightReadAhead,
                   inFlight.sceneKey.matches(sceneKey),
                   inFlight.backend == backend {
                    activeJoinedReadAheadCount += 1
                    defer { activeJoinedReadAheadCount -= 1 }
                    recordReadAheadOutcome("joined", app: request.appBundleIdentifier)
                    let joinedTask = inFlight.task
                    let joinedResponse = await withTaskCancellationHandler {
                        await joinedTask.value
                    } onCancel: {
                        joinedTask.cancel()
                    }
                    guard isEnabled(), screenMemoryEnabled(), !Task.isCancelled, desiredBackend() == backend else {
                        if !isEnabled() { await stop() }
                        if !screenMemoryEnabled() { clearReadAheadState() }
                        return nil
                    }
                    return joinedResponse?.withOrigin(.readAheadJoined)
                }
            }

        case .pauseEscalation:
            guard !request.scrubbedContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            promptKind = .pauseEscalation

        case .instructedReply:
            // The writer's explicit request: a live turn only, never read
            // ahead, never cached, and the empty-cursor cache is left alone.
            guard let instruction = request.instruction,
                  !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            promptKind = .instructedReply

        case .standard:
            return nil
        }

        // Guard active live turns BEFORE cancelling/superseding read-ahead or touching
        // `activeClient` so background read-ahead can never abort an active user turn.
        activeLiveTurnCount += 1
        defer { activeLiveTurnCount -= 1 }

        if let staleInFlight = inFlightReadAhead {
            staleInFlight.task.cancel()
            inFlightReadAhead = nil
        }
        if promptKind == .emptyCursor,
           let cached = cachedReadAhead,
           !screenMemoryEnabled()
               || emptyCursorSceneKey.map({ !cached.sceneKey.matches($0) }) ?? true
               || cached.backend != desiredBackend()
               || !isWithinReadAheadTTL(cached.createdAtNanos, now: nowNanoseconds()) {
            cachedReadAhead = nil
            if let last = lastPrefetchedSceneKey,
               emptyCursorSceneKey.map({ !last.key.matches($0) }) ?? true {
                lastPrefetchedSceneKey = nil
            }
        }

        let liveBackend = desiredBackend()
        let liveEpoch = readAheadEpoch
        let liveResponse = await executeCloudTurn(
            request,
            promptKind: promptKind,
            useStandbyScope: false,
            requiredBackend: nil
        )
        // A live empty-cursor reply is cached exactly like a read-ahead one,
        // so blurring and refocusing the same unanswered message re-pops it
        // instantly instead of paying for (and waiting on) a second turn.
        if promptKind == .emptyCursor,
           let liveResponse,
           let emptyCursorSceneKey,
           readAheadEpoch == liveEpoch,
           isEnabled(),
           screenMemoryEnabled(),
           !Task.isCancelled,
           activeBackend == liveBackend {
            let cachedAt = nowNanoseconds()
            cachedReadAhead = (
                sceneKey: emptyCursorSceneKey,
                backend: liveBackend,
                richContext: request.richContext,
                response: liveResponse,
                createdAtNanos: cachedAt
            )
            lastPrefetchedSceneKey = (key: emptyCursorSceneKey, atNanos: cachedAt)
        }
        return liveResponse
    }

    /// Why a cloud turn produced no reply, for fixed-token diagnostics only.
    enum EmptyTurnReason: String {
        /// The model answered with the no-suggestion sentinel (or nothing).
        case declined
        /// The model answered but the output cleaner rejected every line.
        case filtered
        /// The turn never completed (gates, timeout, cancellation, backend).
        case incomplete
    }

    private func executeCloudTurn(
        _ request: CloudPauseRequest,
        promptKind: CloudPauseRequestKind,
        useStandbyScope: Bool,
        requiredBackend: CloudPauseBackendChoice?,
        expectedReadAheadEpoch: UInt64? = nil
    ) async -> CloudPauseProviderResponse? {
        await executeCloudTurnDetailed(
            request,
            promptKind: promptKind,
            useStandbyScope: useStandbyScope,
            requiredBackend: requiredBackend,
            expectedReadAheadEpoch: expectedReadAheadEpoch
        ).response
    }

    private func executeCloudTurnDetailed(
        _ request: CloudPauseRequest,
        promptKind: CloudPauseRequestKind,
        useStandbyScope: Bool,
        requiredBackend: CloudPauseBackendChoice?,
        expectedReadAheadEpoch: UInt64? = nil
    ) async -> (response: CloudPauseProviderResponse?, emptyReason: EmptyTurnReason) {
        if let expectedReadAheadEpoch {
            guard activeLiveTurnCount == 0,
                  screenMemoryEnabled(),
                  readAheadEpoch == expectedReadAheadEpoch else {
                return (nil, .incomplete)
            }
        }

        // A steering follow-up ("shorter") says little on its own; the
        // message it rewrites is what the relevant memories are about.
        let retrievalQuery = Self.buildRetrievalQuery(
            context: [request.instruction, request.refineText, request.scrubbedContext]
                .compactMap { $0 }
                .joined(separator: " "),
            scene: request.scrubbedScene
        )

        if await !memoryStore.isEnabled {
            await memoryStore.setEnabled(true)
        }
        guard isEnabled(), !Task.isCancelled else {
            if !isEnabled() { await stop() }
            return (nil, .incomplete)
        }
        if let expectedReadAheadEpoch {
            guard activeLiveTurnCount == 0,
                  screenMemoryEnabled(),
                  readAheadEpoch == expectedReadAheadEpoch else {
                return (nil, .incomplete)
            }
        }

        let timing = promptKind == .instructedReply ? InstructedReplyTimingTrace.current : nil
        let memoryStartedAt = ProcessInfo.processInfo.systemUptime
        let memories: [RetrievedMemorySnippet]
        if retrievalQuery.isEmpty {
            memories = []
        } else {
            memories = await memoryStore.retrieve(
                query: retrievalQuery,
                limit: Self.defaultMemoryResultLimit
            )
        }
        timing?.set("memoryMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: memoryStartedAt))
        timing?.set("memories", count: memories.count)
        // A fresh @@ reply may land with its first take while the second is
        // still being written; the host's fact check needs the memories now.
        let takeOne = promptKind == .instructedReply && request.refineText == nil
            ? InstructedReplyTakeOneSink.current : nil
        takeOne?.setGroundingSnippets(memories.map(\.text))

        guard isEnabled(), !Task.isCancelled else {
            if !isEnabled() { await stop() }
            return (nil, .incomplete)
        }
        if let expectedReadAheadEpoch {
            guard activeLiveTurnCount == 0,
                  screenMemoryEnabled(),
                  readAheadEpoch == expectedReadAheadEpoch else {
                return (nil, .incomplete)
            }
        }

        // Keep the local Transcripted index fresh opportunistically without
        // blocking the live turn; coalesced inside `LocalTranscriptedMemoryStore`.
        let enabledCheck = isEnabled
        let store = memoryStore
        Task(priority: .utility) {
            guard enabledCheck() else { return }
            await store.refreshIfNeeded()
        }

        // Personal History stays on-device unless the owner-approved
        // `CloudPauseSendsPersonalVoice` opt-in supplied a provider; the
        // builder scrubs whatever it returns (`SecretRules` + local paths).
        let promptStartedAt = ProcessInfo.processInfo.systemUptime
        let builtPrompt = CloudPausePromptBuilder.build(
            requestKind: promptKind,
            textBeforeCursor: request.scrubbedContext,
            register: request.register,
            scene: request.scrubbedScene,
            retrievedMemories: memories,
            personalVoiceScaffold: voiceScaffoldProvider?(request.register, request.appBundleIdentifier),
            instruction: request.instruction,
            refineText: promptKind == .instructedReply ? request.refineText : nil,
            instructionIsSpoken: promptKind == .instructedReply && request.instructionIsSpoken,
            retriesAfterUnsupportedFact: promptKind == .instructedReply && request.retriesAfterUnsupportedFact,
            richContext: request.richContext
        )
        let prompt = builtPrompt.combinedPrompt
        timing?.set("promptBuildMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: promptStartedAt))
        timing?.set("promptChars", count: prompt.count)
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, .incomplete)
        }
        if promptKind == .pauseEscalation,
           builtPrompt.userPrompt.contains("TextBeforeCursor: \"\"") {
            return (nil, .incomplete)
        }
        // An instruction that scrubbed to nothing fails closed.
        if promptKind == .instructedReply,
           builtPrompt.userPrompt.contains("Instruction: \"\"") {
            return (nil, .incomplete)
        }
        // So does a steering follow-up whose previous message scrubbed to
        // nothing: rewriting an empty message would be a different request.
        if promptKind == .instructedReply,
           request.refineText != nil,
           builtPrompt.userPrompt.contains("PreviousMessage (the message you just wrote for the writer): \"\"") {
            return (nil, .incomplete)
        }
        // Text-free `@@` progress: "notes" only once the built prompt really
        // carries on-device memory snippets (before the CLI client is
        // resolved, which can take a moment). Read-ahead and other kinds
        // never carry a sink.
        if promptKind == .instructedReply, builtPrompt.includedMemoryCount > 0 {
            InstructedReplyProgressSink.current?.emit(.notes)
        }

        let scopeKey: String? = (useStandbyScope || promptKind == .instructedReply)
            ? nil
            : Self.makeScopeKey(
                appBundleIdentifier: request.appBundleIdentifier,
                fieldSessionIdentifier: request.fieldSessionIdentifier,
                scene: request.scrubbedScene,
                requestKind: promptKind,
                richContext: request.richContext
            )
        let clientStartedAt = ProcessInfo.processInfo.systemUptime
        guard let (usedBackend, client) = await resolveActiveClient() else {
            return (nil, .incomplete)
        }
        if let requiredBackend, usedBackend != requiredBackend {
            return (nil, .incomplete)
        }
        guard isEnabled(), !Task.isCancelled else {
            if !isEnabled() {
                let wasActive = (client === activeClient)
                await stop()
                if !wasActive {
                    await client.stop()
                }
            } else if client !== activeClient {
                await client.stop()
            }
            return (nil, .incomplete)
        }
        if let expectedReadAheadEpoch {
            guard activeLiveTurnCount == 0,
                  screenMemoryEnabled(),
                  readAheadEpoch == expectedReadAheadEpoch else {
                if client !== activeClient {
                    await client.stop()
                }
                return (nil, .incomplete)
            }
        }
        // "drafting" only now that the cloud turn is actually starting.
        if promptKind == .instructedReply {
            InstructedReplyProgressSink.current?.emit(.drafting)
        }
        timing?.set("clientMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: clientStartedAt))
        let cloudStartedAt = ProcessInfo.processInfo.systemUptime
        var onText: (@Sendable (String) -> Void)?
        if let sink = takeOne {
            onText = { @Sendable (streamed: String) -> Void in
                if let first = CloudPausePromptBuilder.completedFirstTake(inStreamed: streamed) {
                    sink.offer(first)
                }
            }
        }
        let result = await client.complete(
            prompt: prompt,
            timeoutNanoseconds: promptKind == .instructedReply
                ? instructedReplyTurnTimeoutNanoseconds
                : turnTimeoutNanoseconds,
            scopeKey: scopeKey,
            onText: onText
        )
        timing?.set("cloudMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: cloudStartedAt))
        if let firstToken = result.firstTokenMilliseconds {
            timing?.set("firstTokenMilliseconds", milliseconds: firstToken)
        }
        timing?.set("outputChars", count: result.text?.count ?? 0)
        guard isEnabled() else {
            let wasActive = (client === activeClient)
            await stop()
            if !wasActive {
                await client.stop()
            }
            return (nil, .incomplete)
        }
        guard client === activeClient,
              activeBackend == usedBackend else {
            await client.stop()
            return (nil, .incomplete)
        }
        if let expectedReadAheadEpoch {
            guard screenMemoryEnabled(),
                  readAheadEpoch == expectedReadAheadEpoch else {
                return (nil, .incomplete)
            }
        }
        guard !Task.isCancelled else {
            return (nil, .incomplete)
        }
        let turn = CloudPauseTurnTrace(
            model: usedBackend.rawValue,
            prompt: prompt,
            rawOutput: result.text
        )
        CloudPauseAttemptSink.current?.record(turn)
        switch result.outcome {
        case .completed:
            break
        case .empty:
            return (nil, .declined)
        default:
            return (nil, .incomplete)
        }
        guard let raw = result.text, !raw.isEmpty else {
            return (nil, .declined)
        }

        let cleanStartedAt = ProcessInfo.processInfo.systemUptime
        defer {
            timing?.set("cleanMilliseconds", milliseconds: InstructedReplyTimingTrace.milliseconds(since: cleanStartedAt))
        }
        // An instructed reply keeps every take that cleans, one per line
        // group with the delimiter between them, so a two-take answer is
        // never joined into one paragraph or cut to the first take; the host
        // re-splits and runs each take through every serving filter.
        let cleanedOutput = promptKind == .instructedReply
            ? Self.joinedInstructedReplyTakes(
                CloudPausePromptBuilder.cleanInstructedReplyTakes(
                    raw: raw,
                    richContext: request.richContext
                )
            )
            : CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: raw,
                textBeforeCursor: request.scrubbedContext,
                isEmptyCursor: promptKind == .emptyCursor,
                baselineTextBeforeCursor: request.scrubbedContext,
                richContext: request.richContext
            )
        guard let cleaned = cleanedOutput,
              !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, CloudPausePromptBuilder.isExplicitDecline(raw) ? .declined : .filtered)
        }

        return (CloudPauseProviderResponse(
            text: cleaned,
            groundingSnippets: memories.map(\.text),
            origin: .live,
            turn: turn
        ), .incomplete)
    }

    /// Cleaned instructed-reply takes as one provider text: `nil` when none
    /// survived, otherwise the takes separated by the delimiter line.
    static func joinedInstructedReplyTakes(_ takes: [String]) -> String? {
        guard !takes.isEmpty else { return nil }
        return takes.joined(separator: "\n\(CloudPausePromptBuilder.instructedReplyTakeDelimiter)\n")
    }

    static func buildRetrievalQuery(
        context: String,
        scene: ScreenScene.Scene?
    ) -> String {
        var parts: [String] = []
        if let scene {
            for turn in scene.conversationTurns.suffix(3) {
                let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(trimmed)
                }
            }
            for snippet in scene.referenceSnippets.prefix(2) {
                let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(trimmed)
                }
            }
        }
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedContext.isEmpty {
            parts.append(String(trimmedContext.suffix(300)))
        }
        let joined = parts.joined(separator: " ")
        guard joined.count > maxRetrievalQueryCharacters else {
            return joined
        }
        return String(joined.suffix(maxRetrievalQueryCharacters))
    }

    /// Privacy-safe SHA-256 scene fingerprint for memory-only empty-cursor
    /// read-ahead caching. Delegates to `CloudPausePolicy.emptyCursorThreadSignature`.
    static func makeReadAheadSceneKey(
        appBundleIdentifier: String,
        scene: ScreenScene.Scene,
        windowTitleDigest: String? = nil
    ) -> CloudPausePolicy.EmptyCursorThreadSignature? {
        CloudPausePolicy.emptyCursorThreadSignature(
            appBundleIdentifier: appBundleIdentifier,
            scene: scene,
            windowTitleDigest: windowTitleDigest
        )
    }

    /// Privacy-safe SHA-256 scope key built from `appBundleIdentifier`,
    /// `fieldSessionIdentifier`, scrubbed `scene.windowTitle`, `requestKind`,
    /// and `richContext` so warm provider threads stay strictly isolated per
    /// `(app, field session, window, request kind, scrub mode)` while raw
    /// window titles and session IDs never appear in keys or diagnostics.
    ///
    /// Returns `nil` for `.instructedReply` (each explicit `@@` turn runs on a
    /// clean thread and never shares a warm thread with pause turns) and
    /// whenever any of the identity components is missing or empty, disabling
    /// warm reuse for that turn so the client promotes a clean zero-data
    /// standby thread with zero risk of cross-conversation bleed.
    static func makeScopeKey(
        appBundleIdentifier: String?,
        fieldSessionIdentifier: String?,
        scene: ScreenScene.Scene?,
        requestKind: CloudPauseRequestKind = .pauseEscalation,
        richContext: Bool = false
    ) -> String? {
        guard requestKind != .instructedReply else { return nil }
        guard let app = appBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !app.isEmpty,
              let session = fieldSessionIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !session.isEmpty,
              let title = scene?.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return nil
        }
        let raw = "\(app)|\(session)|\(title)|\(requestKind.rawValue)|rich=\(richContext ? 1 : 0)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
