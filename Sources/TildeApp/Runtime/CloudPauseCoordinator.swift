import CryptoKit
import Foundation
import TildeCore

/// Coordinates Tier-2 Cloud Pause completions across on-device Transcripted
/// memory retrieval (`LocalTranscriptedMemoryStore`), scrubbed prompt assembly
/// (`CloudPausePromptBuilder`), and the isolated `codex app-server` client
/// (`CloudPauseCompletionServing`).
///
/// Privacy & zero-work invariants:
/// - `init` performs zero disk I/O, zero embedding calls, and zero subprocess
///   launches.
/// - While `isEnabled()` is `false`, `complete(_:)` returns `nil` immediately
///   and tears down any warm state.
/// - Personal History is NEVER sent off-device: `personalVoiceScaffold` is
///   unconditionally `nil`.
actor CloudPauseCoordinator {
    static let defaultTurnTimeoutNanoseconds: UInt64 = CodexCloudPauseClient.defaultTimeoutNanoseconds
    static let defaultMemoryResultLimit = 4
    static let maxRetrievalQueryCharacters = 600

    private let isEnabled: @Sendable () -> Bool
    private let memoryStore: LocalTranscriptedMemoryStore
    private let codexClient: any CloudPauseCompletionServing
    private let turnTimeoutNanoseconds: UInt64

    init(
        isEnabled: @escaping @Sendable () -> Bool,
        memoryStore: LocalTranscriptedMemoryStore,
        codexClient: any CloudPauseCompletionServing,
        turnTimeoutNanoseconds: UInt64 = CloudPauseCoordinator.defaultTurnTimeoutNanoseconds
    ) {
        self.isEnabled = isEnabled
        self.memoryStore = memoryStore
        self.codexClient = codexClient
        self.turnTimeoutNanoseconds = max(1_000_000, turnTimeoutNanoseconds)
    }

    func startIfEnabled() async {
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
        await codexClient.prewarm()
        guard isEnabled() else {
            await stop()
            return
        }
    }

    func handleEnabledChanged(_ enabled: Bool) async {
        if enabled {
            await startIfEnabled()
        } else {
            await stop()
        }
    }

    func stop() async {
        await memoryStore.stopAndClearMemoryCache()
        await codexClient.stop()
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
        await memoryStore.deleteIndex()
        await codexClient.stop()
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
        let result = await codexClient.complete(
            prompt: prompt,
            timeoutNanoseconds: turnTimeoutNanoseconds,
            scopeKey: scopeKey
        )
        guard isEnabled() else {
            await stop()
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
