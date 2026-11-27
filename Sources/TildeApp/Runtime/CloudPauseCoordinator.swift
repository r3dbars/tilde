import CryptoKit
import Foundation
import TildeCore

/// Coordinates Tier-2 Cloud Pause completions across on-device Transcripted
/// memory retrieval (`LocalTranscriptedMemoryStore`), scrubbed prompt assembly
/// (`CloudPausePromptBuilder`), and the selected isolated local CLI backend
/// (`AntigravityCloudPauseClient` for Google Gemini 4 Neon / Hydrogen, or
/// `CodexCloudPauseClient` for OpenAI GPT-6.2 Sol).
///
/// Privacy & zero-work invariants:
/// - `init` performs zero disk I/O, zero embedding calls, and zero subprocess
///   launches.
/// - While `isEnabled()` is `false`, `complete(_:)` returns `nil` immediately
///   and tears down any warm state; `handleBackendChanged(_:)` performs zero
///   work when disabled.
/// - At most one cloud backend client is ever active at a time: switching
///   backends stops the previous client cleanly before creating or prewarming
///   the newly selected client.
/// - Personal History is NEVER sent off-device: `personalVoiceScaffold` is
///   unconditionally `nil`.
actor CloudPauseCoordinator {
    static let defaultTurnTimeoutNanoseconds: UInt64 = 6_000_000_000
    static let defaultMemoryResultLimit = 4
    static let maxRetrievalQueryCharacters = 600

    private let isEnabled: @Sendable () -> Bool
    private let backendProvider: (@Sendable () -> CloudPauseBackendChoice)?
    private let memoryStore: LocalTranscriptedMemoryStore
    private let clientFactory: @Sendable (CloudPauseBackendChoice) -> any CloudPauseCompletionServing
    private let turnTimeoutNanoseconds: UInt64

    private var selectedBackend: CloudPauseBackendChoice
    private var activeBackend: CloudPauseBackendChoice?
    private var activeClient: (any CloudPauseCompletionServing)?
    private var backendSwitchGeneration: UInt64 = 0
    private var retiringTask: Task<Void, Never>?
    private var retiringTaskID: UInt64 = 0

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        backendProvider: (@Sendable () -> CloudPauseBackendChoice)? = nil,
        memoryStore: LocalTranscriptedMemoryStore,
        clientFactory: @escaping @Sendable (CloudPauseBackendChoice) -> any CloudPauseCompletionServing,
        turnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultTurnTimeoutNanoseconds
    ) {
        self.isEnabled = isEnabled
        self.backendProvider = backendProvider
        self.memoryStore = memoryStore
        self.clientFactory = clientFactory
        self.turnTimeoutNanoseconds = max(1_000_000, turnTimeoutNanoseconds)
        self.selectedBackend = backendProvider?() ?? .antigravityNeon
        self.activeBackend = nil
        self.activeClient = nil
    }

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        memoryStore: LocalTranscriptedMemoryStore,
        codexClient: any CloudPauseCompletionServing,
        turnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultTurnTimeoutNanoseconds
    ) {
        self.isEnabled = isEnabled
        self.backendProvider = { .codexSol }
        self.memoryStore = memoryStore
        self.clientFactory = { _ in codexClient }
        self.turnTimeoutNanoseconds = max(1_000_000, turnTimeoutNanoseconds)
        self.selectedBackend = .codexSol
        self.activeBackend = .codexSol
        self.activeClient = codexClient
    }

    private func desiredBackend() -> CloudPauseBackendChoice {
        backendProvider?() ?? selectedBackend
    }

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
            await stop()
        }
    }

    func handleBackendChanged(_ backend: CloudPauseBackendChoice) async {
        backendSwitchGeneration &+= 1
        let switchGen = backendSwitchGeneration
        selectedBackend = backend

        if activeClient != nil, activeBackend != backend {
            await retireActiveClient()
        } else {
            await waitForRetiringTasks()
        }

        guard backendSwitchGeneration == switchGen else { return }
        guard isEnabled() else {
            await retireActiveClient()
            return
        }

        await startIfEnabled()
    }

    func stop() async {
        _ = enqueueRetireActiveClient()
        await memoryStore.stopAndClearMemoryCache()
        await retireActiveClient()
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
        _ = enqueueRetireActiveClient()
        await memoryStore.deleteIndex()
        await retireActiveClient()
    }

    func complete(_ request: CloudPauseRequest) async -> CloudPauseProviderResponse? {
        guard isEnabled() else {
            await stop()
            return nil
        }

        let promptKind: CloudPauseRequestKind
        switch request.kind {
        case .emptyCursor:
            promptKind = .emptyCursor
        case .pauseEscalation:
            guard !request.scrubbedContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            promptKind = .pauseEscalation
        case .standard:
            return nil
        }

        let retrievalQuery = Self.buildRetrievalQuery(
            context: request.scrubbedContext,
            scene: request.scrubbedScene
        )

        if await !memoryStore.isEnabled {
            await memoryStore.setEnabled(true)
        }
        guard isEnabled(), !Task.isCancelled else {
            if !isEnabled() { await stop() }
            return nil
        }

        let memories: [RetrievedMemorySnippet]
        if retrievalQuery.isEmpty {
            memories = []
        } else {
            memories = await memoryStore.retrieve(
                query: retrievalQuery,
                limit: Self.defaultMemoryResultLimit
            )
        }

        guard isEnabled(), !Task.isCancelled else {
            if !isEnabled() { await stop() }
            return nil
        }

        // Keep the local Transcripted index fresh opportunistically without
        // blocking the live turn; coalesced inside `LocalTranscriptedMemoryStore`.
        let enabledCheck = isEnabled
        let store = memoryStore
        Task(priority: .utility) {
            guard enabledCheck() else { return }
            await store.refreshIfNeeded()
        }

        // CRITICAL: `personalVoiceScaffold` MUST always be `nil` — Personal
        // History is strictly on-device and is never sent off-device.
        let builtPrompt = CloudPausePromptBuilder.build(
            requestKind: promptKind,
            textBeforeCursor: request.scrubbedContext,
            register: request.register,
            scene: request.scrubbedScene,
            retrievedMemories: memories,
            personalVoiceScaffold: nil
        )
        let prompt = builtPrompt.combinedPrompt
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if promptKind == .pauseEscalation,
           builtPrompt.userPrompt.contains("TextBeforeCursor: \"\"") {
            return nil
        }

        let scopeKey = Self.makeScopeKey(
            appBundleIdentifier: request.appBundleIdentifier,
            fieldSessionIdentifier: request.fieldSessionIdentifier,
            scene: request.scrubbedScene
        )
        guard let (usedBackend, client) = await resolveActiveClient() else {
            return nil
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
            return nil
        }
        let result = await client.complete(
            prompt: prompt,
            timeoutNanoseconds: turnTimeoutNanoseconds,
            scopeKey: scopeKey
        )
        guard isEnabled() else {
            let wasActive = (client === activeClient)
            await stop()
            if !wasActive {
                await client.stop()
            }
            return nil
        }
        guard client === activeClient,
              activeBackend == usedBackend else {
            await client.stop()
            return nil
        }
        guard !Task.isCancelled,
              result.outcome == .completed,
              let raw = result.text,
              !raw.isEmpty else {
            return nil
        }

        guard let cleaned = CloudPausePromptBuilder.cleanAndSliceCloudOutput(
            raw: raw,
            textBeforeCursor: request.scrubbedContext,
            isEmptyCursor: promptKind == .emptyCursor,
            baselineTextBeforeCursor: request.scrubbedContext
        ), !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        return CloudPauseProviderResponse(
            text: cleaned,
            groundingSnippets: memories.map(\.text)
        )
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

    /// Privacy-safe SHA-256 scope key built from `appBundleIdentifier`,
    /// `fieldSessionIdentifier`, and scrubbed `scene.windowTitle` so warm Codex
    /// threads stay strictly isolated per `(app, field session, window)` while
    /// raw window titles and session IDs never appear in keys or diagnostics.
    ///
    /// Returns `nil` whenever any of the three components is missing or empty,
    /// disabling warm reuse for that turn so the client promotes a clean
    /// zero-data standby thread with zero risk of cross-conversation bleed.
    static func makeScopeKey(
        appBundleIdentifier: String?,
        fieldSessionIdentifier: String?,
        scene: ScreenScene.Scene?
    ) -> String? {
        guard let app = appBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !app.isEmpty,
              let session = fieldSessionIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !session.isEmpty,
              let title = scene?.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return nil
        }
        let raw = "\(app)|\(session)|\(title)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
