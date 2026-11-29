import Darwin
import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

private struct StubPersonalHistoryIngester: PersonalHistoryIngesting {
    func ingest(_ events: [PersonalHistoryEvent]) async -> Bool { true }
}

private actor StubPersonalHistoryStore: PersonalHistoryStore {
    nonisolated let location = URL(fileURLWithPath: "/dev/null")
    private(set) var deleteAllCalls = 0

    @discardableResult
    func append(
        _ events: [PersonalHistoryEvent],
        checkpoint: PersonalNextWordStoredCheckpoint?
    ) async throws -> Int64 { 0 }

    func loadReplay(maximumBytes: Int64) async throws -> PersonalHistoryReplay {
        PersonalHistoryReplay(records: [], checkpoint: nil)
    }

    func saveTrainedModel(_ model: PersonalNextWordStoredModel) async throws {}

    func deleteAll() async throws {
        deleteAllCalls += 1
    }

    func summary() async throws -> PersonalHistorySummary {
        PersonalHistorySummary(location: location, approximateBytes: 0)
    }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) { self.value = initial }

    var current: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class PromptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var prompts: [String] = []

    func append(_ prompt: String) {
        lock.withLock { prompts.append(prompt) }
    }

    var all: [String] {
        lock.withLock { prompts }
    }
}

/// Deterministic topic-bucket embedder for end-to-end integration tests.
private actor IntegrationMockEmbedder: LocalEmbeddingProviding {
    nonisolated let embeddingModelIdentifier = "embeddinggemma-2-Q8_0.gguf"
    private(set) var singleCallCount = 0
    private(set) var batchCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var resumeCallCount = 0
    private var isStopped = false

    func embed(_ text: String, timeout: Duration) async -> [Float]? {
        singleCallCount += 1
        guard !isStopped else { return nil }
        return Self.vector(for: text)
    }

    func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?] {
        batchCallCount += 1
        guard !isStopped else {
            return Array(repeating: nil, count: texts.count)
        }
        return texts.map(Self.vector(for:))
    }

    func stop() async {
        stopCallCount += 1
        isStopped = true
    }

    func resume() async {
        resumeCallCount += 1
        isStopped = false
    }

    private static func vector(for text: String) -> [Float] {
        let lower = text.lowercased()
        var v: [Float] = [0.05, 0.05, 0.05, 0.05]
        if lower.contains("port") || lower.contains("staging") || lower.contains("proxy") || lower.contains("dana") || lower.contains("8443") {
            v[0] += 1.0
        }
        if lower.contains("deploy") || lower.contains("thursday") || lower.contains("release") || lower.contains("ship") {
            v[1] += 1.0
        }
        if lower.contains("email") || lower.contains("alice") || lower.contains("contact") || lower.contains("redacted") {
            v[2] += 1.0
        }
        if lower.contains("coffee") || lower.contains("grocery") {
            v[3] += 1.0
        }
        return SemanticMemoryRanker.l2Normalize(v) ?? [1, 0, 0, 0]
    }
}

private final class IntegrationMockCodexSession: CodexProcessSession, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var _isRunning = true
    private var _terminateCount = 0
    private var _turnCounter = 0
    private var _threadCounter = 0

    var onTurnPrompt: (@Sendable (String) -> String)?

    var isRunning: Bool { lock.withLock { _isRunning } }
    var terminateCount: Int { lock.withLock { _terminateCount } }

    init(onTurnPrompt: (@Sendable (String) -> String)? = nil) {
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.incomingLines = stream
        self.continuation = cont
        self.onTurnPrompt = onTurnPrompt
    }

    func sendLine(_ line: Data) async throws {
        guard isRunning else { throw CodexProcessTransportError.sessionClosed }
        guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let method = msg["method"] as? String else {
            return
        }
        let id = msg["id"]
        switch method {
        case "initialize":
            emit(["jsonrpc": "2.0", "id": id as Any, "result": ["serverInfo": ["name": "codex"]]])
        case "thread/start":
            let threadNum = lock.withLock { () -> Int in
                _threadCounter += 1
                return _threadCounter
            }
            emit([
                "jsonrpc": "2.0",
                "id": id as Any,
                "result": ["thread": ["id": "thr-int-\(threadNum)"]],
            ])
        case "turn/start":
            let params = msg["params"] as? [String: Any] ?? [:]
            let threadId = params["threadId"] as? String ?? ""
            let prompt = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            let turnNum = lock.withLock { () -> Int in
                _turnCounter += 1
                return _turnCounter
            }
            let turnId = "turn-int-\(turnNum)"
            let reply = onTurnPrompt?(prompt) ?? ""
            emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
            if !reply.isEmpty {
                emit([
                    "jsonrpc": "2.0",
                    "method": "item/agentMessage/delta",
                    "params": ["threadId": threadId, "turnId": turnId, "itemId": "item-1", "delta": reply],
                ])
                emit([
                    "jsonrpc": "2.0",
                    "method": "item/completed",
                    "params": [
                        "threadId": threadId,
                        "turnId": turnId,
                        "item": ["type": "agentMessage", "text": reply],
                    ],
                ])
            }
            emit([
                "jsonrpc": "2.0",
                "method": "turn/completed",
                "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
            ])
        default:
            break
        }
    }

    func terminate() async {
        lock.withLock {
            _isRunning = false
            _terminateCount += 1
        }
        continuation.finish()
    }

    private func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        continuation.yield(data)
    }
}

private final class IntegrationMockCodexTransport: CodexProcessTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sessions: [IntegrationMockCodexSession] = []
    private var _launchCount = 0
    private var replyHandler: @Sendable (String) -> String

    init(replyHandler: @escaping @Sendable (String) -> String) {
        self.replyHandler = replyHandler
    }

    var launchCount: Int { lock.withLock { _launchCount } }
    var sessions: [IntegrationMockCodexSession] { lock.withLock { _sessions } }

    func setReplyHandler(_ handler: @escaping @Sendable (String) -> String) {
        lock.withLock {
            replyHandler = handler
            for session in _sessions {
                session.onTurnPrompt = handler
            }
        }
    }

    func launch(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) async throws -> any CodexProcessSession {
        let handler = lock.withLock { replyHandler }
        let session = IntegrationMockCodexSession(onTurnPrompt: handler)
        lock.withLock {
            _launchCount += 1
            _sessions.append(session)
        }
        return session
    }
}

/// Real temporary filesystem fixture resolved via POSIX `realpath` so
/// `SecureLocalStorage`'s `O_NOFOLLOW` path checks pass cleanly on macOS.
private struct IntegrationTempFixture {
    let rootURL: URL
    let capturesURL: URL
    let indexURL: URL
    let codexHomeURL: URL
    let codexCwdURL: URL
    let authSourceURL: URL

    init() throws {
        let rawTempPath = FileManager.default.temporaryDirectory.path
        let resolvedTempPath: String
        if let cPath = realpath(rawTempPath, nil) {
            resolvedTempPath = String(cString: cPath)
            free(cPath)
        } else {
            resolvedTempPath = rawTempPath
        }
        let base = URL(fileURLWithPath: resolvedTempPath, isDirectory: true)
        rootURL = base.appendingPathComponent("tilde-hybrid-int-\(UUID().uuidString)", isDirectory: true)
        capturesURL = rootURL.appendingPathComponent("captures", isDirectory: true)
        indexURL = rootURL.appendingPathComponent("TranscriptedMemory", isDirectory: true)
        codexHomeURL = rootURL.appendingPathComponent("codex-home", isDirectory: true)
        codexCwdURL = rootURL.appendingPathComponent("codex-cwd", isDirectory: true)
        let authDir = rootURL.appendingPathComponent("source-codex", isDirectory: true)
        authSourceURL = authDir.appendingPathComponent("auth.json")

        let fm = FileManager.default
        for lane in ["meetings", "dictations", "writing"] {
            try fm.createDirectory(
                at: capturesURL.appendingPathComponent(lane, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        try fm.createDirectory(at: authDir, withIntermediateDirectories: true)
        try Data(#"{"tokens":{"access_token":"dummy-test-token"}}"#.utf8).write(to: authSourceURL)
    }

    func writeCapture(lane: String, name: String, content: String) throws {
        let url = capturesURL
            .appendingPathComponent(lane, isDirectory: true)
            .appendingPathComponent(name)
        try Data(content.utf8).write(to: url, options: .atomic)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

@Suite("Hybrid Cloud Pause end-to-end integration")
struct HybridCloudPauseIntegrationTests {
    private let sessionID = UUID().uuidString

    private func makeStack(
        fixture: IntegrationTempFixture,
        enabled: AtomicBoolBox,
        scene: ScreenScene.Scene?,
        personalVoiceScaffold: String? = "UNIQUE_PERSONAL_HISTORY_SENTINEL_NEVER_CLOUD",
        replyHandler: @escaping @Sendable (String) -> String
    ) -> (
        host: GhostBrainServerHost,
        coordinator: CloudPauseCoordinator,
        store: LocalTranscriptedMemoryStore,
        embedder: IntegrationMockEmbedder,
        transport: IntegrationMockCodexTransport
    ) {
        let embedder = IntegrationMockEmbedder()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: embedder,
            nowProvider: { Date(timeIntervalSince1970: 1_795_737_600) } // 2026-11-27
        )
        let transport = IntegrationMockCodexTransport(replyHandler: replyHandler)
        let codexClient = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { enabled.current },
            codexHomeURL: fixture.codexHomeURL,
            codexCwdURL: fixture.codexCwdURL,
            authSourceURL: fixture.authSourceURL,
            diagnostics: .disabled
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            memoryStore: store,
            codexClient: codexClient,
            turnTimeoutNanoseconds: 2_000_000_000
        )
        let runtime = LlamaServerProcessHost(port: 19_921, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: StubPersonalHistoryIngester(),
            sceneProvider: { _, _, _, _ in scene },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            personalVoiceScaffoldProvider: { _, _ in personalVoiceScaffold },
            cloudPauseProvider: { request in
                await coordinator.complete(request)
            },
            cloudPauseGate: { enabled.current },
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            productProfile: .production
        )
        return (host, coordinator, store, embedder, transport)
    }

    @Test("1. OFF by default returns silence with cloudPauseEnabled=false, zero embed calls, and zero Codex launches")
    func offByDefaultMakesZeroCalls() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-standup.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Dana confirmed the staging proxy listens on port 8443 after rollout.
            """
        )

        let enabled = AtomicBoolBox(false)
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Which port should we use for the staging proxy deployment?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack"
        )

        let stack = makeStack(fixture: fixture, enabled: enabled, scene: scene) { _ in
            "I'll confirm port 8443 with Dana."
        }

        #expect(!stack.host.isCloudPauseEnabled)

        let emptyResp = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        ).stamped(cloudPauseEnabled: stack.host.isCloudPauseEnabled)
        let pauseResp = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "We should deploy on ",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .pauseEscalation
            )
        ).stamped(cloudPauseEnabled: stack.host.isCloudPauseEnabled)

        #expect(emptyResp.outcome == .silence)
        #expect(emptyResp.cloudPauseEnabled == false)
        #expect(pauseResp.outcome == .silence)
        #expect(pauseResp.cloudPauseEnabled == false)
        #expect(await stack.embedder.singleCallCount == 0)
        #expect(await stack.embedder.batchCallCount == 0)
        #expect(stack.transport.launchCount == 0)
    }

    @Test("2. Actionable empty-cursor reply grounds Transcripted RAG fact and scrubs secrets, local paths, and Personal History")
    func emptyCursorReplyWithTranscriptedRAGFact() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-infra.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            ## Summary
            Dana confirmed the staging proxy deployment runs on port 8443.
            Never leak token sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456 or path /Users/alice/private/deploy.env.
            """
        )

        let enabled = AtomicBoolBox(true)
        let prompts = PromptRecorder()
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Which port should we use for the staging proxy deployment?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack"
        )

        let stack = makeStack(fixture: fixture, enabled: enabled, scene: scene) { prompt in
            prompts.append(prompt)
            return "I'll confirm port 8443 with Dana."
        }
        defer { Task { await stack.coordinator.stop() } }

        await stack.store.refreshNow()
        #expect(stack.host.isCloudPauseEnabled)

        let response = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        ).stamped(cloudPauseEnabled: stack.host.isCloudPauseEnabled)

        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == "I'll confirm port 8443 with Dana.")
        #expect(response.source == TextFreeCandidateSource.cloudPause.rawValue)
        #expect(response.cloudPauseEnabled == true)

        let sentPrompt = try #require(prompts.all.first)
        #expect(sentPrompt.contains("Dana"))
        #expect(sentPrompt.contains("8443"))
        #expect(sentPrompt.contains("staging proxy deployment"))
        #expect(!sentPrompt.contains("sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"))
        #expect(!sentPrompt.contains("/Users/alice/private/deploy.env"))
        #expect(!sentPrompt.contains("UNIQUE_PERSONAL_HISTORY_SENTINEL_NEVER_CLOUD"))
        #expect(!sentPrompt.contains("VoiceExamples (style only"))
    }

    @Test("2b. makeScopeKey requires app, fieldSessionIdentifier, and windowTitle and hashes them via SHA-256")
    func makeScopeKeyIsolatesConversationsWithoutLeakingRawMetadata() throws {
        let dmScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [],
            referenceSnippets: [],
            windowTitle: "DM - Secret Project"
        )
        let generalScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [],
            referenceSnippets: [],
            windowTitle: "#general"
        )
        let emptyTitleScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [],
            referenceSnippets: [],
            windowTitle: "   "
        )
        let nilTitleScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [],
            referenceSnippets: [],
            windowTitle: nil
        )

        // Missing or empty scene/windowTitle -> nil (disables warm reuse, promotes clean standby).
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-alpha",
            scene: nil
        ) == nil)
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-alpha",
            scene: nilTitleScene
        ) == nil)
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-alpha",
            scene: emptyTitleScene
        ) == nil)

        // Missing or empty fieldSessionIdentifier -> nil.
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: nil,
            scene: dmScene
        ) == nil)
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "   \n ",
            scene: dmScene
        ) == nil)

        // Missing or empty appBundleIdentifier -> nil.
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: nil,
            fieldSessionIdentifier: "session-alpha",
            scene: dmScene
        ) == nil)
        #expect(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "",
            fieldSessionIdentifier: "session-alpha",
            scene: dmScene
        ) == nil)

        // Different fieldSessionIdentifiers with same app & title -> distinct non-nil keys.
        let keySessionA = try #require(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-alpha-secret",
            scene: dmScene
        ))
        let keySessionB = try #require(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-beta-secret",
            scene: dmScene
        ))
        let keyOtherWindow = try #require(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-alpha-secret",
            scene: generalScene
        ))
        let keyOtherApp = try #require(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: "session-alpha-secret",
            scene: dmScene
        ))
        let keySessionARepeat = try #require(CloudPauseCoordinator.makeScopeKey(
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: "session-alpha-secret",
            scene: dmScene
        ))

        #expect(keySessionA.count == 64)
        #expect(keySessionA == keySessionARepeat)
        #expect(keySessionA != keySessionB)
        #expect(keySessionA != keyOtherWindow)
        #expect(keySessionA != keyOtherApp)

        // Raw window title, session ID, and app bundle ID never appear in the hashed key.
        #expect(!keySessionA.contains("Secret Project"))
        #expect(!keySessionA.contains("session-alpha-secret"))
        #expect(!keySessionA.contains("slackmacgap"))
    }

    @Test("3. 500 ms pause escalation grounds Transcripted RAG fact and serves clean continuation")
    func pauseEscalationWithTranscriptedRAGFact() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "writing",
            name: "2026-11-27-release-notes.md",
            content: """
            ---
            date: 2026-11-27
            kind: writing
            ---
            Deployment checklist: ship after Thursday release once staging passes smoke tests.
            """
        )

        let enabled = AtomicBoolBox(true)
        let prompts = PromptRecorder()
        let stack = makeStack(fixture: fixture, enabled: enabled, scene: nil) { prompt in
            prompts.append(prompt)
            return "Thursday after the release"
        }
        defer { Task { await stack.coordinator.stop() } }

        await stack.store.refreshNow()

        let response = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "We should deploy on ",
                app: "com.apple.Notes",
                fieldSessionIdentifier: sessionID,
                requestKind: .pauseEscalation
            )
        ).stamped(cloudPauseEnabled: stack.host.isCloudPauseEnabled)

        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == "Thursday after the release")
        #expect(response.source == TextFreeCandidateSource.cloudPause.rawValue)
        #expect(response.cloudPauseEnabled == true)

        let sentPrompt = try #require(prompts.all.first)
        #expect(sentPrompt.contains("We should deploy on "))
        #expect(sentPrompt.contains("Thursday release"))
    }

    @Test("4. Hallucinated name/number absent from scene, context, and Transcripted snippets is rejected as unsupportedFact")
    func hallucinationRejectedEndToEnd() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-infra.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Dana confirmed the staging proxy deployment runs on port 8443.
            """
        )

        let enabled = AtomicBoolBox(true)
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Which port should we use for the staging proxy deployment?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack"
        )

        let stack = makeStack(fixture: fixture, enabled: enabled, scene: scene) { _ in
            "Check with Marcus on port 9999"
        }
        defer { Task { await stack.coordinator.stop() } }

        await stack.store.refreshNow()

        let response = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        )

        #expect(response.outcome == .silence)
        #expect(response.reason == SuggestionDecisionReason.unsupportedFact.rawValue)
    }

    @Test("5. Email in Transcripted note is scrubbed before Codex and echoed redaction token is rejected end-to-end")
    func echoedRedactionTokenRejectedEndToEnd() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-contacts.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            For billing contact questions reach out to alice@example.com right away.
            """
        )

        let enabled = AtomicBoolBox(true)
        let prompts = PromptRecorder()
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Who should I email for billing contact questions?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Mail"
        )

        let stack = makeStack(fixture: fixture, enabled: enabled, scene: scene) { prompt in
            prompts.append(prompt)
            return "You can reach her at ⟨redacted:email⟩ today."
        }
        defer { Task { await stack.coordinator.stop() } }

        await stack.store.refreshNow()

        let response = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.apple.mail",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        )

        #expect(response.outcome == .silence)
        let sentPrompt = try #require(prompts.all.first)
        #expect(!sentPrompt.contains("alice@example.com"))
        #expect(sentPrompt.contains("\u{27E8}redacted:email\u{27E9}"))
    }

    @Test("6. Toggle ON -> OFF terminates mock Codex session, clears memory cache, and blocks subsequent calls")
    func toggleOnToOffTeardownAndZeroSubsequentWork() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-infra.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Dana confirmed the staging proxy deployment runs on port 8443.
            """
        )

        let enabled = AtomicBoolBox(true)
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Which port should we use for the staging proxy deployment?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack"
        )

        let stack = makeStack(fixture: fixture, enabled: enabled, scene: scene) { _ in
            "I'll confirm port 8443 with Dana."
        }

        await stack.coordinator.handleEnabledChanged(true)
        await stack.store.refreshNow()

        let first = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        )
        #expect(first.outcome == .suggestion)
        #expect(await stack.store.indexedChunkCount > 0)
        let session = try #require(stack.transport.sessions.first)
        #expect(session.isRunning)

        // Toggle OFF
        enabled.current = false
        await stack.coordinator.handleEnabledChanged(false)

        #expect(session.terminateCount >= 1)
        #expect(!session.isRunning)
        #expect(await stack.store.indexedChunkCount == 0)
        #expect(await !stack.store.isEnabled)

        let singleCallsAfterOff = await stack.embedder.singleCallCount
        let batchCallsAfterOff = await stack.embedder.batchCallCount
        let launchesAfterOff = stack.transport.launchCount

        let afterOffHost = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        )
        let afterOffDirect = await stack.coordinator.complete(
            CloudPauseRequest(
                kind: .emptyCursor,
                scrubbedContext: "",
                register: .chat,
                scrubbedScene: scene,
                appBundleIdentifier: "com.tinyspeck.slackmacgap"
            )
        )

        #expect(afterOffHost.outcome == .silence)
        #expect(afterOffDirect == nil)
        #expect(await stack.embedder.singleCallCount == singleCallsAfterOff)
        #expect(await stack.embedder.batchCallCount == batchCallsAfterOff)
        #expect(stack.transport.launchCount == launchesAfterOff)
    }

    @Test("7. deleteAllMemoryIndex wipes index.bin on disk and tears down Codex session")
    func deleteAllMemoryIndexWipesIndexBinOnDisk() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-infra.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Dana confirmed the staging proxy deployment runs on port 8443.
            """
        )

        let enabled = AtomicBoolBox(true)
        let stack = makeStack(fixture: fixture, enabled: enabled, scene: nil) { _ in
            "port 8443"
        }

        await stack.coordinator.startIfEnabled()
        await stack.store.refreshNow()

        let indexPath = await stack.store.indexFileURL.path
        #expect(FileManager.default.fileExists(atPath: indexPath))
        let session = try #require(stack.transport.sessions.first)
        #expect(session.isRunning)

        await stack.coordinator.deleteAllMemoryIndex()

        #expect(!FileManager.default.fileExists(atPath: indexPath))
        #expect(await stack.store.indexedChunkCount == 0)
        #expect(session.terminateCount >= 1)
    }

    @MainActor
    @Test("8. Settings ViewModel wires onCloudPauseThinkerEnabledChanged and deleteLearningData memory-index wipe")
    func settingsViewModelToggleAndDeleteLearningDataWiring() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "writing",
            name: "2026-11-27-note.md",
            content: """
            ---
            date: 2026-11-27
            kind: writing
            ---
            Ship the staging release after Thursday verification passes.
            """
        )

        let kbSuite = "tilde.tests.hybrid-vm-kb.\(UUID().uuidString)"
        let appSuite = "tilde.tests.hybrid-vm-app.\(UUID().uuidString)"
        let kbDefaults = UserDefaults(suiteName: kbSuite)!
        let appDefaults = UserDefaults(suiteName: appSuite)!
        kbDefaults.removePersistentDomain(forName: kbSuite)
        appDefaults.removePersistentDomain(forName: appSuite)
        defer {
            kbDefaults.removePersistentDomain(forName: kbSuite)
            appDefaults.removePersistentDomain(forName: appSuite)
        }
        let settings = TildeSettings(keyboard: kbDefaults, app: appDefaults)

        let embedder = IntegrationMockEmbedder()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: embedder
        )
        let transport = IntegrationMockCodexTransport { _ in "Thursday verification" }
        let isEnabledFromDefaults: @Sendable () -> Bool = {
            UserDefaults(suiteName: appSuite)?.object(forKey: "CloudPauseThinkerEnabled") as? Bool ?? false
        }
        let codexClient = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: isEnabledFromDefaults,
            codexHomeURL: fixture.codexHomeURL,
            codexCwdURL: fixture.codexCwdURL,
            authSourceURL: fixture.authSourceURL,
            diagnostics: .disabled
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: isEnabledFromDefaults,
            memoryStore: store,
            codexClient: codexClient
        )

        let historyStore = StubPersonalHistoryStore()
        var observedToggleEvents: [Bool] = []
        let deletedIndex = AtomicBoolBox(false)
        var outcomeStoresDeleted = 0

        let model = TildeSettingsViewModel(
            appDelegate: nil,
            personalHistory: PersonalHistoryController(
                store: historyStore,
                settings: settings
            ),
            settings: settings,
            onCloudPauseThinkerEnabledChanged: { enabled in
                observedToggleEvents.append(enabled)
                Task { await coordinator.handleEnabledChanged(enabled) }
            },
            onDeleteCloudPauseMemoryIndex: {
                await coordinator.deleteAllMemoryIndex()
                deletedIndex.current = true
            },
            deleteLocalOutcomeStores: {
                outcomeStoresDeleted += 1
            }
        )

        #expect(!model.cloudPauseThinkerEnabled)
        model.setCloudPauseThinkerEnabled(true)
        #expect(observedToggleEvents == [true])
        #expect(settings.cloudPauseThinkerEnabled)

        await store.refreshNow()
        let indexPath = await store.indexFileURL.path
        #expect(FileManager.default.fileExists(atPath: indexPath))

        model.deleteLearningData()
        for _ in 0..<100 where model.isDeletingLearningData || !deletedIndex.current {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(deletedIndex.current)
        #expect(outcomeStoresDeleted == 1)
        #expect(await historyStore.deleteAllCalls == 1)
        #expect(!FileManager.default.fileExists(atPath: indexPath))

        model.setCloudPauseThinkerEnabled(false)
        #expect(observedToggleEvents == [true, false])
        #expect(!settings.cloudPauseThinkerEnabled)
        await coordinator.stop()
    }

    @Test("9. Fast ON->OFF toggle before startIfEnabled/handleEnabledChanged(true) completes leaves indexing and Codex stopped")
    func staleEnableToggleAfterFlipOffDoesNotStartWork() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-infra.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Dana confirmed the staging proxy deployment runs on port 8443.
            """
        )

        let enabled = AtomicBoolBox(false)
        let stack = makeStack(fixture: fixture, enabled: enabled, scene: nil) { _ in
            "port 8443"
        }

        // Simulates a stale Task { await coordinator.handleEnabledChanged(true) }
        // executing after the user already flipped the setting back OFF.
        await stack.coordinator.handleEnabledChanged(true)
        await stack.coordinator.startIfEnabled()

        #expect(await !stack.store.isEnabled)
        #expect(await stack.store.indexedChunkCount == 0)
        #expect(await stack.embedder.batchCallCount == 0)
        #expect(stack.transport.launchCount == 0)
    }

    @Test("10. Switching Cloud Pause backends stops the old client, prewarms the new one, and does zero work while OFF")
    func switchingBackendsStopsOldAndPrewarmsNew() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        #expect(CloudPauseCoordinator.defaultTurnTimeoutNanoseconds == 6_000_000_000)

        let enabled = AtomicBoolBox(false)
        final class AtomicBackendBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CloudPauseBackendChoice
            init(_ initial: CloudPauseBackendChoice) { self.value = initial }
            var current: CloudPauseBackendChoice {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let backendBox = AtomicBackendBox(.antigravityNeon)

        let neonClient = SpyCloudPauseClient(label: "neon")
        let hydrogenClient = SpyCloudPauseClient(label: "hydrogen")
        let codexClient = SpyCloudPauseClient(label: "codex")

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { backendBox.current },
            memoryStore: store,
            clientFactory: { choice in
                switch choice {
                case .antigravityNeon: neonClient
                case .antigravityHydrogen: hydrogenClient
                case .antigravityFlash, .antigravitySonnet: hydrogenClient
                case .codexSol: codexClient
                }
            }
        )

        // While OFF, switching backends performs ZERO prewarms or launches.
        backendBox.current = .codexSol
        await coordinator.handleBackendChanged(.codexSol)
        #expect(await neonClient.prewarmCount == 0)
        #expect(await codexClient.prewarmCount == 0)

        // Enable on default Gemini 4 Neon -> prewarms only Neon.
        backendBox.current = .antigravityNeon
        enabled.current = true
        await coordinator.handleEnabledChanged(true)
        #expect(await neonClient.prewarmCount == 1)
        #expect(await neonClient.stopCount == 0)
        #expect(await hydrogenClient.prewarmCount == 0)
        #expect(await codexClient.prewarmCount == 0)

        // Switch Neon -> Hydrogen: stops Neon first, then prewarms Hydrogen.
        backendBox.current = .antigravityHydrogen
        await coordinator.handleBackendChanged(.antigravityHydrogen)
        #expect(await neonClient.stopCount == 1)
        #expect(await hydrogenClient.prewarmCount == 1)
        #expect(await codexClient.prewarmCount == 0)

        // Switch Hydrogen -> Codex: stops Hydrogen first, then prewarms Codex.
        backendBox.current = .codexSol
        await coordinator.handleBackendChanged(.codexSol)
        #expect(await hydrogenClient.stopCount == 1)
        #expect(await codexClient.prewarmCount == 1)

        await coordinator.stop()
        #expect(await codexClient.stopCount == 1)
    }

    @Test("11. End-to-end GhostBrainServerHost -> CloudPauseCoordinator -> AntigravityCloudPauseClient (Gemini 4 Neon default)")
    func endToEndAntigravityACPIntegration() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-infra.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Dana confirmed the staging proxy deployment runs on port 8443.
            """
        )

        let geminiDir = fixture.rootURL.appendingPathComponent(".gemini", isDirectory: true)
        let antigravityDir = geminiDir.appendingPathComponent("antigravity", isDirectory: true)
        let antigravityCwd = fixture.rootURL.appendingPathComponent("antigravity-cwd", isDirectory: true)
        try FileManager.default.createDirectory(at: antigravityDir, withIntermediateDirectories: true)

        let enabled = AtomicBoolBox(true)
        let prompts = PromptRecorder()
        let embedder = IntegrationMockEmbedder()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: embedder,
            nowProvider: { Date(timeIntervalSince1970: 1_795_737_600) }
        )

        let acpTransport = IntegrationMockAntigravityTransport { prompt in
            prompts.append(prompt)
            return "I'll confirm port 8443 with Dana."
        }
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { .antigravityNeon },
            memoryStore: store,
            clientFactory: { choice in
                let modelId = (choice == .antigravityHydrogen)
                    ? AntigravityCloudPauseClient.hydrogenModel
                    : AntigravityCloudPauseClient.defaultModel
                return AntigravityCloudPauseClient(
                    modelId: modelId,
                    transport: acpTransport,
                    executablePathProvider: { "/mock/bin/agy" },
                    isEnabledProvider: { enabled.current },
                    cwdURL: antigravityCwd,
                    geminiDirURL: geminiDir,
                    enableStandbyPriming: false,
                    diagnostics: .disabled
                )
            }
        )
        defer { Task { await coordinator.stop() } }

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Which port should we use for the staging proxy deployment?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack"
        )
        let runtime = LlamaServerProcessHost(port: 19_922, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: StubPersonalHistoryIngester(),
            sceneProvider: { _, _, _, _ in scene },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            personalVoiceScaffoldProvider: { _, _ in "UNIQUE_PERSONAL_HISTORY_SENTINEL_NEVER_CLOUD" },
            cloudPauseProvider: { request in
                await coordinator.complete(request)
            },
            cloudPauseGate: { enabled.current },
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            productProfile: .production
        )

        await store.refreshNow()
        let response = await host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        ).stamped(cloudPauseEnabled: host.isCloudPauseEnabled)

        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == "I'll confirm port 8443 with Dana.")
        #expect(response.source == TextFreeCandidateSource.cloudPause.rawValue)
        #expect(response.cloudPauseEnabled == true)
        #expect(acpTransport.launchCount == 1)
        #expect(acpTransport.configuredModels == ["gemini-4-neon"])

        let sentPrompt = try #require(prompts.all.first)
        #expect(sentPrompt.contains("Dana"))
        #expect(sentPrompt.contains("8443"))
        #expect(!sentPrompt.contains("UNIQUE_PERSONAL_HISTORY_SENTINEL_NEVER_CLOUD"))
    }

    @Test("12. Mid-turn backend switch serializes teardown before launching replacement, rejects stale results, and handles A->B->A identity")
    func midTurnBackendSwitchSerializesTeardownAndDiscardsLateResult() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        final class AtomicBackendBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CloudPauseBackendChoice
            init(_ initial: CloudPauseBackendChoice) { self.value = initial }
            var current: CloudPauseBackendChoice {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let backendBox = AtomicBackendBox(.antigravityNeon)
        let ledger = SwitchConcurrencyLedger()

        let clientAEnteredComplete = SwitchAsyncSignal()
        let clientACompleteRelease = SwitchAsyncSignal()
        let clientAEnteredStop = SwitchAsyncSignal()
        let clientAStopRelease = SwitchAsyncSignal()

        final class CreatedClientsBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ControlledSwitchClient] = []
            func append(_ client: ControlledSwitchClient) -> Int {
                lock.withLock {
                    items.append(client)
                    return items.count
                }
            }
            var all: [ControlledSwitchClient] { lock.withLock { items } }
            var count: Int { lock.withLock { items.count } }
        }
        let createdClients = CreatedClientsBox()

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { backendBox.current },
            memoryStore: store,
            clientFactory: { choice in
                let index = createdClients.count + 1
                let client: ControlledSwitchClient
                if index == 1 {
                    client = ControlledSwitchClient(
                        instanceID: index,
                        backend: choice,
                        replyText: "Late stale output from client A.",
                        ledger: ledger,
                        onCompleteEntered: clientAEnteredComplete,
                        completeRelease: clientACompleteRelease,
                        onStopEntered: clientAEnteredStop,
                        stopRelease: clientAStopRelease
                    )
                } else {
                    client = ControlledSwitchClient(
                        instanceID: index,
                        backend: choice,
                        replyText: "Fresh answer from backend \(index).",
                        ledger: ledger
                    )
                }
                _ = createdClients.append(client)
                return client
            }
        )

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Can you confirm the rollout window?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack"
        )
        let request = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // 1. Start turn on Client A (instance #1, .antigravityNeon) and wait until it is mid-turn.
        let turnATask = Task {
            await coordinator.complete(request)
        }
        await clientAEnteredComplete.wait()
        #expect(createdClients.count == 1)
        #expect(await ledger.liveCount == 1)
        #expect(await ledger.maxConcurrentLiveCount == 1)
        let clientA = try #require(createdClients.all.first)

        // 2. Switch to backend B (.antigravityHydrogen) while Client A is in flight.
        backendBox.current = .antigravityHydrogen
        let switchToBTask = Task {
            await coordinator.handleBackendChanged(.antigravityHydrogen)
        }
        await clientAEnteredStop.wait()

        // While Client A's stop() is still in progress, even a concurrent complete()
        // for backend B MUST wait on retiringTask before calling clientFactory!
        let concurrentBTask = Task {
            await coordinator.complete(request)
        }
        for _ in 0..<25 {
            await Task.yield()
        }
        #expect(createdClients.count == 1)
        #expect(await ledger.maxConcurrentLiveCount == 1)

        // 3. Release Client A's stop(). Now Client B (instance #2) may launch cleanly.
        await clientAStopRelease.signal()
        await switchToBTask.value
        let responseB = await concurrentBTask.value
        #expect(createdClients.count == 2)
        #expect(responseB?.text == "Fresh answer from backend 2.")
        #expect(await ledger.maxConcurrentLiveCount == 1)

        // 4. Release Client A's late complete() result -> MUST be discarded and A stays stopped.
        await clientACompleteRelease.signal()
        let lateResponseA = await turnATask.value
        #expect(lateResponseA == nil)
        #expect(await clientA.isStopped == true)
        #expect(await clientA.isLive == false)
        #expect(await clientA.stopCount >= 1)
        #expect(await ledger.maxConcurrentLiveCount == 1)

        // 5. Verify A -> B -> A exact instance-identity check: suspend Client B (#2),
        // switch B -> A (#3) -> B (#4, brand-new instance of the SAME .antigravityHydrogen choice),
        // then let Client B (#2) return a late completed result -> MUST still be discarded!
        let clientB1 = createdClients.all[1]
        let b1EnteredComplete = SwitchAsyncSignal()
        let b1CompleteRelease = SwitchAsyncSignal()
        await clientB1.armNextComplete(entered: b1EnteredComplete, release: b1CompleteRelease)

        let turnB1Task = Task {
            await coordinator.complete(request)
        }
        await b1EnteredComplete.wait()

        backendBox.current = .antigravityNeon
        await coordinator.handleBackendChanged(.antigravityNeon)
        backendBox.current = .antigravityHydrogen
        await coordinator.handleBackendChanged(.antigravityHydrogen)
        #expect(createdClients.count == 4)
        #expect(createdClients.all[3] !== clientB1)

        await b1CompleteRelease.signal()
        let staleB1Response = await turnB1Task.value
        #expect(staleB1Response == nil)
        #expect(await clientB1.isStopped == true)
        #expect(await clientB1.isLive == false)

        await coordinator.stop()
        #expect(await ledger.liveCount == 0)
        #expect(await ledger.maxConcurrentLiveCount == 1)
    }

    @Test("13. Read-ahead empty-cursor cache hit, duplicate suppression, TTL expiry, and scene-change invalidation")
    func readAheadCacheHitTTLExpiryAndSceneInvalidation() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        let clock = AtomicUInt64Box(1_000_000_000)
        let spyClient = ReadAheadSpyClient(replyText: "Staging Redis moved to port 6380 in us-west. Let's hold until Tuesday.")

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            readAheadTTLNanoseconds: 45_000_000_000,
            nowNanoseconds: { clock.current },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let sceneA = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "Checking the staging config now"),
                ScreenScene.ConversationTurn(speaker: .other, text: "Where did staging Redis move?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra"
        )
        let reqA = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: sceneA,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // 1. Prefetch warms cache using standby scope (scopeKey == nil).
        await coordinator.prefetchEmptyCursorIfNeeded(reqA)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.recordedScopeKeys == [nil])
        #expect(await coordinator.hasCachedReadAheadForTesting)

        // Duplicate prefetch for the exact same unchanged scene within TTL is skipped (0 extra calls).
        await coordinator.prefetchEmptyCursorIfNeeded(reqA)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)

        // 2. Subsequent .emptyCursor complete() hits cache with 0 extra cloud calls!
        let hit = await coordinator.complete(reqA)
        #expect(hit?.text == "Staging Redis moved to port 6380 in us-west. Let's hold until Tuesday.")
        #expect(hit?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 1)
        // The reply stays cached for the same unanswered message, so a blur
        // and refocus re-pops it instantly with zero extra cloud calls.
        #expect(await coordinator.hasCachedReadAheadForTesting)
        let rehit = await coordinator.complete(reqA)
        #expect(rehit?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 1)

        // A capture of the same thread with OCR drift (punctuation, case,
        // extra older turn, no title) still hits the cached reply when the
        // previous turn also matches.
        let driftedA = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [
                    ScreenScene.ConversationTurn(speaker: .other, text: "Older turn from a taller capture"),
                    ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "checking the staging config now."),
                    ScreenScene.ConversationTurn(speaker: .other, text: "where did staging redis move"),
                ],
                referenceSnippets: ["Unrelated reference from another window"],
                windowTitle: nil
            ),
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )
        #expect(await coordinator.complete(driftedA)?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 1)
        await coordinator.clearReadAheadCache()

        // 3. TTL expiry: advance clock past 45 s, re-prefetch, then advance past 45 s again -> cache miss!
        clock.current += 46_000_000_000
        await coordinator.prefetchEmptyCursorIfNeeded(reqA)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 2)
        #expect(await coordinator.hasCachedReadAheadForTesting)

        clock.current += 45_000_000_000
        let afterExpiry = await coordinator.complete(reqA)
        #expect(afterExpiry?.text == "Staging Redis moved to port 6380 in us-west. Let's hold until Tuesday.")
        #expect(await spyClient.completeCount == 3)

        // 4. Scene change invalidates cache: prefetch Scene A, then complete() on Scene B misses cache.
        clock.current += 50_000_000_000
        await coordinator.prefetchEmptyCursorIfNeeded(reqA)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 4)

        let sceneB = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still good for 3pm standup?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #standup"
        )
        let reqB = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: sceneB,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )
        let missB = await coordinator.complete(reqB)
        #expect(missB != nil)
        #expect(await spyClient.completeCount == 5)
    }

    @Test("13b. A live empty-cursor reply is cached so refocusing the same unanswered message re-pops it with zero extra calls")
    func liveEmptyCursorReplyIsCachedForRefocus() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        let spyClient = ReadAheadSpyClient(replyText: "Yes, Thursday at 3 works.")
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }
        let request = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: "Still on for Thursday at 3?")],
                referenceSnippets: [],
                windowTitle: "Messages"
            ),
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID
        )
        let live = await coordinator.complete(request)
        #expect(live?.origin == .live)
        #expect(await spyClient.completeCount == 1)
        #expect(await coordinator.hasCachedReadAheadForTesting)
        let refocus = await coordinator.complete(request)
        #expect(refocus?.text == "Yes, Thursday at 3 works.")
        #expect(refocus?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 1)
        // Pause escalation never populates the empty-cursor cache.
        await coordinator.clearReadAheadCache()
        _ = await coordinator.complete(CloudPauseRequest(
            kind: .pauseEscalation,
            scrubbedContext: "Thursday at",
            register: .chat,
            scrubbedScene: request.scrubbedScene,
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID
        ))
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("14. Concurrent .emptyCursor complete() joins in-flight read-ahead (1 total cloud call) and .pauseEscalation cancels read-ahead")
    func inFlightReadAheadJoinAndPauseEscalationPreemption() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        let entered1 = SwitchAsyncSignal()
        let release1 = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Joined single in-flight reply cleanly.")
        await spyClient.armNextComplete(entered: entered1, release: release1)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Can you share the deployment status?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #release"
        )
        let emptyReq = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // Start read-ahead and wait until it is actively inside client.complete().
        await coordinator.prefetchEmptyCursorIfNeeded(emptyReq)
        await entered1.wait()
        #expect(await coordinator.hasInFlightReadAheadForTesting)
        #expect(await spyClient.completeCount == 1)

        // Concurrent .emptyCursor complete() joins the exact in-flight read-ahead -> 1 total call!
        let joinTask = Task { await coordinator.complete(emptyReq) }
        for _ in 0..<20 { await Task.yield() }
        #expect(await spyClient.completeCount == 1)

        await release1.signal()
        let joinedResponse = await joinTask.value
        #expect(joinedResponse?.text == "Joined single in-flight reply cleanly.")
        #expect(joinedResponse?.origin == .readAheadJoined)
        #expect(await spyClient.completeCount == 1)
        // The joined reply is retained for an instant re-pop on refocus.
        #expect(await coordinator.hasCachedReadAheadForTesting)

        // Now test .pauseEscalation cancelling an in-flight read-ahead immediately.
        let scene2 = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Any update on the QA run?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #qa"
        )
        let emptyReq2 = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene2,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )
        let entered2 = SwitchAsyncSignal()
        let release2 = SwitchAsyncSignal()
        await spyClient.armNextComplete(entered: entered2, release: release2)

        await coordinator.prefetchEmptyCursorIfNeeded(emptyReq2)
        await entered2.wait()
        #expect(await coordinator.hasInFlightReadAheadForTesting)

        let pauseReq = CloudPauseRequest(
            kind: .pauseEscalation,
            scrubbedContext: "We should hold ",
            register: .chat,
            scrubbedScene: scene2,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )
        let pauseResp = await coordinator.complete(pauseReq)
        #expect(pauseResp != nil)
        #expect(await !coordinator.hasInFlightReadAheadForTesting)
        #expect(await spyClient.cancelledCount >= 1)

        await release2.signal()
        for _ in 0..<20 { await Task.yield() }
        // Cancelled read-ahead must NEVER populate cachedReadAhead.
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("15. Read-ahead cache wipes immediately on stop(), toggle-off, backend switch, and deleteAllMemoryIndex()")
    func readAheadCacheClearsOnEveryLifecycleTransition() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        final class AtomicBackendBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: CloudPauseBackendChoice
            init(_ initial: CloudPauseBackendChoice) { self.value = initial }
            var current: CloudPauseBackendChoice {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let backendBox = AtomicBackendBox(.antigravityHydrogen)
        let spyClient = ReadAheadSpyClient(replyText: "Cached answer ready.")

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { backendBox.current },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Can we deploy tomorrow morning?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #deploy"
        )
        let req = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // Transition 1: stop() clears cache.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await coordinator.waitForInFlightReadAhead()
        #expect(await coordinator.hasCachedReadAheadForTesting)
        await coordinator.stop()
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // Transition 2: handleEnabledChanged(false) clears cache.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await coordinator.waitForInFlightReadAhead()
        #expect(await coordinator.hasCachedReadAheadForTesting)
        enabled.current = false
        await coordinator.handleEnabledChanged(false)
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // Transition 3: handleBackendChanged clears cache.
        enabled.current = true
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await coordinator.waitForInFlightReadAhead()
        #expect(await coordinator.hasCachedReadAheadForTesting)
        backendBox.current = .antigravityNeon
        await coordinator.handleBackendChanged(.antigravityNeon)
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // Transition 4: deleteAllMemoryIndex() clears cache.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await coordinator.waitForInFlightReadAhead()
        #expect(await coordinator.hasCachedReadAheadForTesting)
        await coordinator.deleteAllMemoryIndex()
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("16. GhostBrainServerHost serves a complete 2-sentence (22-word) Transcripted-RAG empty-cursor reply without truncating to 10 words")
    func ghostBrainServesFullTwoSentenceEmptyCursorReply() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }
        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-27-redis-release.md",
            content: """
            ---
            date: 2026-11-27
            kind: meeting
            ---
            Staging Redis moved to port 6380 in us-west. Hold the release until Tuesday morning after QA finishes. Dana owns the deploy checklist.
            """
        )

        let enabled = AtomicBoolBox(true)
        let fullTwoSentenceReply = "Staging Redis moved to port 6380 in us-west. Let's hold the release until Tuesday morning after QA finishes—Dana owns the deploy checklist."
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Where did staging Redis move and when are we shipping the release?"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra"
        )

        let stack = makeStack(fixture: fixture, enabled: enabled, scene: scene) { _ in
            fullTwoSentenceReply
        }
        defer { Task { await stack.coordinator.stop() } }

        await stack.store.refreshNow()

        let response = await stack.host.handleCloudPause(
            GhostBrainRequest(
                context: "",
                app: "com.tinyspeck.slackmacgap",
                fieldSessionIdentifier: sessionID,
                requestKind: .emptyCursor
            )
        ).stamped(cloudPauseEnabled: stack.host.isCloudPauseEnabled)

        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == fullTwoSentenceReply)
        #expect((response.suggestion?.split(whereSeparator: \.isWhitespace).count ?? 0) == 22)
        #expect(response.source == TextFreeCandidateSource.cloudPause.rawValue)
    }

    @Test("17. Read-ahead skips while a live user turn is in flight and never aborts or duplicates the live call")
    func readAheadNeverAbortsLiveUserTurn() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        let entered = SwitchAsyncSignal()
        let release = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Live user turn completed intact.")
        await spyClient.armNextComplete(entered: entered, release: release)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let liveScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Can you confirm the Friday rollout time?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #rollout"
        )
        let liveReq = CloudPauseRequest(
            kind: .pauseEscalation,
            scrubbedContext: "We can ship ",
            register: .chat,
            scrubbedScene: liveScene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )
        let readAheadScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Different thread asking about staging Redis?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra"
        )
        let readAheadReq = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: readAheadScene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: nil
        )

        // Start a suspended live complete(...) turn.
        let liveTask = Task { await coordinator.complete(liveReq) }
        await entered.wait()
        #expect(await spyClient.completeCount == 1)

        // Invoke read-ahead while the live turn is actively in flight -> MUST skip without touching client!
        await coordinator.prefetchEmptyCursorIfNeeded(readAheadReq)
        #expect(await !coordinator.hasInFlightReadAheadForTesting)
        #expect(await !coordinator.hasCachedReadAheadForTesting)
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)

        // Release live turn -> completes cleanly with non-nil suggestion and 1 total client call.
        await release.signal()
        let liveResponse = await liveTask.value
        #expect(liveResponse?.text == "Live user turn completed intact.")
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("18. Screen Memory OFF + wipe race prevents caching stale read-ahead and blocks subsequent read-ahead cloud calls")
    func screenMemoryOffAndWipeRacePreventsCachingAndFutureCalls() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        let screenMemoryEnabled = AtomicBoolBox(true)
        let entered1 = SwitchAsyncSignal()
        let release1 = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Should never be cached after Screen Memory OFF.")
        await spyClient.armNextComplete(entered: entered1, release: release1)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            screenMemoryEnabled: { screenMemoryEnabled.current },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Can you share the staging port?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra"
        )
        let req = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // 1. Start read-ahead and suspend it inside client.complete().
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await entered1.wait()
        #expect(await spyClient.completeCount == 1)
        #expect(await coordinator.hasInFlightReadAheadForTesting)

        // 2. Flip Screen Memory OFF and wipe cache while read-ahead is in flight.
        screenMemoryEnabled.current = false
        await coordinator.clearReadAheadCache()
        #expect(await !coordinator.hasInFlightReadAheadForTesting)
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // Release the suspended turn -> MUST NOT populate cachedReadAhead.
        await release1.signal()
        await coordinator.waitForInFlightReadAhead()
        for _ in 0..<20 { await Task.yield() }
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // 3. Subsequent prefetch while Screen Memory is OFF makes ZERO additional cloud calls.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // 4. Epoch race: turn Screen Memory back ON, start a read-ahead, wipe it + toggle OFF->ON
        //    before the pre-wipe call returns -> stale pre-wipe result MUST NOT populate cache!
        screenMemoryEnabled.current = true
        let entered2 = SwitchAsyncSignal()
        let release2 = SwitchAsyncSignal()
        await spyClient.armNextComplete(entered: entered2, release: release2)

        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await entered2.wait()
        #expect(await spyClient.completeCount == 2)

        screenMemoryEnabled.current = false
        await coordinator.clearReadAheadCache()
        screenMemoryEnabled.current = true
        await release2.signal()
        for _ in 0..<20 { await Task.yield() }
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("19. Cancelling a complete(.emptyCursor) joined onto an in-flight read-ahead cancels cleanly and returns nil promptly")
    func cancelledJoinedEmptyCursorReturnsNilPromptly() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let enabled = AtomicBoolBox(true)
        let entered = SwitchAsyncSignal()
        let release = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Cancelled joined reply should never return.")
        await spyClient.armNextComplete(entered: entered, release: release)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { enabled.current },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for the demo?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #demo"
        )
        let req = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // Start read-ahead and wait until it is suspended in client.complete().
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await entered.wait()
        #expect(await spyClient.completeCount == 1)

        // Join from complete(.emptyCursor), then cancel the caller task immediately.
        let joinTask = Task { await coordinator.complete(req) }
        for _ in 0..<20 { await Task.yield() }
        #expect(await spyClient.completeCount == 1)

        joinTask.cancel()
        let result = await joinTask.value
        #expect(result == nil)
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount >= 1)
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("20. Default read-ahead TTL is 180 seconds")
    func defaultReadAheadTTLIs180Seconds() {
        #expect(CloudPauseCoordinator.defaultReadAheadTTLNanoseconds == 180_000_000_000)
    }

    @Test("21. Host post-provider rejection evicts the cached read-ahead hit so the next request makes a fresh cloud call")
    func rejectedCachedHitIsEvictedAndNextRequestMakesFreshCloudCall() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let spyClient = ReadAheadSpyClient(replyText: "Meet Jordan on port 9999")
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "Checking the schedule now"),
                ScreenScene.ConversationTurn(speaker: .other, text: "Can we meet Thursday afternoon?"),
            ],
            referenceSnippets: [],
            windowTitle: "Messages"
        )
        let runtime = LlamaServerProcessHost(port: 19_923, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: StubPersonalHistoryIngester(),
            sceneProvider: { _, _, _, _ in scene },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            cloudPauseProvider: { request in await coordinator.complete(request) },
            cloudPauseRejectionHandler: { request in await coordinator.evictReadAhead(for: request) },
            cloudPauseGate: { true },
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            diagnostics: .disabled,
            productProfile: .production
        )

        // Prefetch caches a reply that will fail host factual grounding (unsupported fact).
        let prefetchReq = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: nil
        )
        await coordinator.prefetchEmptyCursorIfNeeded(prefetchReq)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)
        #expect(await coordinator.hasCachedReadAheadForTesting)

        // First click hits cache, host rejects for unsupportedFact, rejection handler evicts cache.
        let first = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID,
            requestKind: .emptyCursor
        ))
        #expect(first.outcome == .silence)
        #expect(first.reason == SuggestionDecisionReason.unsupportedFact.rawValue)
        #expect(await spyClient.completeCount == 1)
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // Next click must NOT repeat the rejected reply; it makes a fresh cloud call.
        await spyClient.setNextReply("Yes, Thursday afternoon works great for me.")
        let second = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID,
            requestKind: .emptyCursor
        ))
        #expect(second.outcome == .suggestion)
        #expect(second.suggestion == "Yes, Thursday afternoon works great for me.")
        #expect(await spyClient.completeCount == 2)
    }

    @Test("22. Live empty-cursor reply is not cached if readAheadEpoch advances mid-turn")
    func liveEmptyCursorReplyNotCachedWhenEpochChangesMidTurn() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let screenMemoryEnabled = AtomicBoolBox(true)
        let entered = SwitchAsyncSignal()
        let release = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Yes, Thursday afternoon works.")
        await spyClient.armNextComplete(entered: entered, release: release)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            screenMemoryEnabled: { screenMemoryEnabled.current },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let req = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [
                    ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "Let me check"),
                    ScreenScene.ConversationTurn(speaker: .other, text: "Can we meet Thursday afternoon?"),
                ],
                referenceSnippets: [],
                windowTitle: "Messages"
            ),
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID
        )

        let liveTask = Task { await coordinator.complete(req) }
        await entered.wait()

        // Toggle Screen Memory OFF -> wipe cache (advancing readAheadEpoch) -> toggle back ON mid-turn.
        screenMemoryEnabled.current = false
        await coordinator.clearReadAheadCache()
        screenMemoryEnabled.current = true

        await release.signal()
        _ = await liveTask.value
        #expect(await !coordinator.hasCachedReadAheadForTesting)
    }

    @Test("23. Outcome .empty is treated as declined without ever cleaning or serving text")
    func emptyOutcomeTreatedAsDeclinedWithoutServingText() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let logDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tilde-empty-outcome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logDir) }
        let logURL = logDir.appendingPathComponent("diagnostics.log")
        let diagnostics = DiagnosticsLog(logURL: logURL, enabled: true)

        let spyClient = ReadAheadSpyClient(
            replyText: "Text attached to empty outcome must never be served.",
            outcome: .empty
        )
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: diagnostics
        )
        defer { Task { await coordinator.stop() } }

        let req = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [
                    ScreenScene.ConversationTurn(speaker: .other, text: "Can we meet Thursday afternoon?"),
                ],
                referenceSnippets: [],
                windowTitle: "Messages"
            ),
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID
        )

        // Read-ahead drops .empty with reason=declined and never caches its text.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await coordinator.waitForInFlightReadAhead()
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        // Live complete also returns nil without serving the text attached to .empty.
        let live = await coordinator.complete(req)
        #expect(live == nil)
        #expect(await !coordinator.hasCachedReadAheadForTesting)

        diagnostics.flush()
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        let dropped = try #require(logged.split(separator: "\n").first {
            $0.contains("cloud-pause-readahead") && $0.contains("outcome=dropped")
        })
        #expect(dropped.contains("reason=declined"))
    }

    @Test("24. Title-less single-turn Messages scene dedupes duplicate prefetch and serves both completes as readAheadHit with 1 cloud call")
    func titlelessSingleTurnMessagesDedupesPrefetchAndHitsCacheOnBothCompletes() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let logURL = fixture.rootURL.appendingPathComponent("diagnostics.log")
        let diagnostics = DiagnosticsLog(logURL: logURL, enabled: true)

        let entered = SwitchAsyncSignal()
        let release = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Yes, noon works great for lunch.")
        await spyClient.armNextComplete(entered: entered, release: release)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: diagnostics
        )
        defer { Task { await coordinator.stop() } }

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Are you free for lunch today?"),
            ],
            referenceSnippets: [],
            windowTitle: nil
        )
        let req = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scene,
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: sessionID
        )

        // 1. First prefetch starts the single cloud call; hold it in flight.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        await entered.wait()
        #expect(await spyClient.completeCount == 1)
        #expect(await coordinator.hasInFlightReadAheadForTesting)

        // 2. Duplicate prefetch for the identical title-less single-turn scene
        //    must be skipped without cancelling or restarting the in-flight call.
        await coordinator.prefetchEmptyCursorIfNeeded(req)
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)

        await release.signal()
        await coordinator.waitForInFlightReadAhead()
        #expect(await coordinator.hasCachedReadAheadForTesting)
        #expect(await spyClient.completeCount == 1)

        // 3. Two consecutive empty-cursor completes both hit the cached reply
        //    with zero additional cloud calls.
        let first = await coordinator.complete(req)
        #expect(first?.text == "Yes, noon works great for lunch.")
        #expect(first?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 1)

        let second = await coordinator.complete(req)
        #expect(second?.text == "Yes, noon works great for lunch.")
        #expect(second?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)

        diagnostics.flush()
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        let readAheadLines = logged.split(separator: "\n").filter {
            $0.contains("cloud-pause-readahead")
        }
        #expect(readAheadLines.filter { $0.contains("outcome=started") }.count == 1)
        #expect(readAheadLines.filter { $0.contains("outcome=skipped") }.count == 1)
        #expect(readAheadLines.filter { $0.contains("outcome=hit") }.count == 2)
    }

    @Test("25. Alternating captures with and without previous turn do not cancel or restart an in-flight read-ahead prefetch")
    func prefetchDedupesSameThreadWhenPreviousTurnAlternatesInFlight() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let entered = SwitchAsyncSignal()
        let release = SwitchAsyncSignal()
        let spyClient = ReadAheadSpyClient(replyText: "Yes, 2pm works for the walkthrough.")
        await spyClient.armNextComplete(entered: entered, release: release)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let sceneWithPrevious = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "Sent over the checklist."),
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for the Friday walkthrough?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra-deploy"
        )
        let sceneWithoutPrevious = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for the Friday walkthrough?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra-deploy"
        )

        let reqWithPrevious = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: sceneWithPrevious,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: nil
        )
        let reqWithoutPrevious = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: sceneWithoutPrevious,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: nil
        )

        // 1. Start prefetch with the previous turn present and hold it in flight.
        await coordinator.prefetchEmptyCursorIfNeeded(reqWithPrevious)
        await entered.wait()
        #expect(await spyClient.completeCount == 1)
        #expect(await coordinator.hasInFlightReadAheadForTesting)

        // 2. While in flight, a second capture of the same thread omits the
        //    previous turn. Prefetch dedupe must keep the first call running
        //    with zero cancellations and no second cloud call.
        await coordinator.prefetchEmptyCursorIfNeeded(reqWithoutPrevious)
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)
        #expect(await coordinator.hasInFlightReadAheadForTesting)

        await release.signal()
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)
        #expect(await coordinator.hasCachedReadAheadForTesting)

        // 3. An identical prefetch with the previous turn still skips against the cached entry.
        await coordinator.prefetchEmptyCursorIfNeeded(reqWithPrevious)
        #expect(await spyClient.completeCount == 1)
        #expect(await spyClient.cancelledCount == 0)
    }

    @Test("26. Focus complete() without previous turn serves live after previous-turn prefetch, and later identical prefetch is not suppressed for TTL")
    func completeWithoutPreviousTurnServesLiveAndDoesNotSuppressLaterPrefetch() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let clock = AtomicUInt64Box(1_000_000_000)
        let spyClient = ReadAheadSpyClient(replyText: "Yes, 2pm works for the walkthrough.")
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            readAheadTTLNanoseconds: 180_000_000_000,
            nowNanoseconds: { clock.current },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let sceneWithPrevious = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "Sent over the checklist."),
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for the Friday walkthrough?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra-deploy"
        )
        let sceneWithoutPrevious = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for the Friday walkthrough?"),
            ],
            referenceSnippets: [],
            windowTitle: "Slack - #infra-deploy"
        )
        let reqWithPrevious = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: sceneWithPrevious,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: nil
        )
        let reqWithoutPrevious = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: sceneWithoutPrevious,
            appBundleIdentifier: "com.tinyspeck.slackmacgap",
            fieldSessionIdentifier: sessionID
        )

        // 1. Prefetch with previous turn caches the strict previous-turn signature.
        await coordinator.prefetchEmptyCursorIfNeeded(reqWithPrevious)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)
        #expect(await coordinator.hasCachedReadAheadForTesting)

        // 2. Focus complete() arrives without the previous turn: strict matching
        //    misses cache and serves live instead of serving the mismatched entry.
        clock.current += 1_000_000_000
        let liveReply = await coordinator.complete(reqWithoutPrevious)
        #expect(liveReply?.text == "Yes, 2pm works for the walkthrough.")
        #expect(liveReply?.origin == .live)
        #expect(await spyClient.completeCount == 2)

        // 3. Within the same TTL window, a later identical prefetch WITH the
        //    previous turn must NOT be suppressed forever by loose dedupe.
        clock.current += 1_000_000_000
        await coordinator.prefetchEmptyCursorIfNeeded(reqWithPrevious)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 3)

        // And now a focus complete() WITH the previous turn hits that fresh cache entry.
        let cachedHit = await coordinator.complete(reqWithPrevious)
        #expect(cachedHit?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 3)
    }

    @Test("27. Two phone-number threads with identical scrubbed titles never collide in read-ahead cache")
    func phoneNumberThreadsDoNotCollideAfterScrubbing() async throws {
        let fixture = try IntegrationTempFixture()
        defer { fixture.cleanup() }

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil
        )
        let spyClient = ReadAheadSpyClient(replyText: "Yes, 2pm works great.")
        let clock = AtomicUInt64Box(1_000_000_000)
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            screenMemoryEnabled: { true },
            backendProvider: { .antigravityHydrogen },
            memoryStore: store,
            clientFactory: { _ in spyClient },
            readAheadTTLNanoseconds: 180_000_000_000,
            nowNanoseconds: { clock.current },
            diagnostics: .disabled
        )
        defer { Task { await coordinator.stop() } }

        let app = "com.apple.MobileSMS"
        let sharedTurns = [
            ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for 2pm?"),
        ]
        let rawSceneA = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: sharedTurns,
            referenceSnippets: [],
            windowTitle: "+1 (555) 123-4567"
        )
        let rawSceneB = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: sharedTurns,
            referenceSnippets: [],
            windowTitle: "+1 (555) 987-6543"
        )

        let scrubbedSceneA = try #require(CloudPausePolicy.scrubScene(rawSceneA, config: .forPersistence))
        let scrubbedSceneB = try #require(CloudPausePolicy.scrubScene(rawSceneB, config: .forPersistence))
        // Both phone-number window titles scrub to the same redaction marker.
        #expect(scrubbedSceneA.windowTitle == scrubbedSceneB.windowTitle)

        let digestA = try #require(CloudPausePolicy.emptyCursorTitleDigest(
            appBundleIdentifier: app,
            windowTitle: rawSceneA.windowTitle
        ))
        let digestB = try #require(CloudPausePolicy.emptyCursorTitleDigest(
            appBundleIdentifier: app,
            windowTitle: rawSceneB.windowTitle
        ))
        #expect(digestA != digestB)

        let keyA = try #require(CloudPauseCoordinator.makeReadAheadSceneKey(
            appBundleIdentifier: app,
            scene: scrubbedSceneA,
            windowTitleDigest: digestA
        ))
        let keyB = try #require(CloudPauseCoordinator.makeReadAheadSceneKey(
            appBundleIdentifier: app,
            scene: scrubbedSceneB,
            windowTitleDigest: digestB
        ))
        #expect(!keyA.matches(keyB))
        #expect(!keyB.matches(keyA))

        let reqA = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scrubbedSceneA,
            appBundleIdentifier: app,
            fieldSessionIdentifier: UUID().uuidString,
            windowTitleDigest: digestA
        )
        let reqB = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: scrubbedSceneB,
            appBundleIdentifier: app,
            fieldSessionIdentifier: UUID().uuidString,
            windowTitleDigest: digestB
        )

        // Prefetch thread A into the read-ahead cache.
        await coordinator.prefetchEmptyCursorIfNeeded(reqA)
        await coordinator.waitForInFlightReadAhead()
        #expect(await spyClient.completeCount == 1)

        // Focusing thread B (same scrubbed title, different raw phone number)
        // must NOT hit thread A's cache — it must serve a fresh live call.
        clock.current += 1_000_000_000
        let replyB = await coordinator.complete(reqB)
        #expect(replyB?.origin == .live)
        #expect(await spyClient.completeCount == 2)

        // Refocusing thread B hits thread B's cached live reply.
        let replyBHit = await coordinator.complete(reqB)
        #expect(replyBHit?.origin == .readAheadHit)
        #expect(await spyClient.completeCount == 2)

        // Switching back to thread A misses thread B's cache and serves live.
        let replyA = await coordinator.complete(reqA)
        #expect(replyA?.origin == .live)
        #expect(await spyClient.completeCount == 3)
    }
}

private final class AtomicUInt64Box: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64
    init(_ initial: UInt64) { self.value = initial }
    var current: UInt64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private actor ReadAheadSpyClient: CloudPauseCompletionServing {
    private var replyText: String
    private var outcome: CloudPauseOutcome
    private(set) var completeCount = 0
    private let cancelledCounter = AtomicUInt64Box(0)
    private(set) var recordedScopeKeys: [String?] = []
    private var nextEntered: SwitchAsyncSignal?
    private var nextRelease: SwitchAsyncSignal?

    var cancelledCount: UInt64 { cancelledCounter.current }

    init(replyText: String, outcome: CloudPauseOutcome = .completed) {
        self.replyText = replyText
        self.outcome = outcome
    }

    func setNextReply(_ text: String, outcome: CloudPauseOutcome = .completed) {
        self.replyText = text
        self.outcome = outcome
    }

    func armNextComplete(entered: SwitchAsyncSignal, release: SwitchAsyncSignal) {
        nextEntered = entered
        nextRelease = release
    }

    func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult {
        completeCount += 1
        recordedScopeKeys.append(scopeKey)
        let entered = nextEntered
        let release = nextRelease
        nextEntered = nil
        nextRelease = nil
        if let entered {
            await entered.signal()
        }
        if let release {
            let counter = cancelledCounter
            await withTaskCancellationHandler {
                await release.wait()
            } onCancel: {
                counter.current += 1
                Task { await release.signal() }
            }
        }
        if Task.isCancelled {
            return CloudPauseResult(
                text: nil,
                outcome: .cancelled,
                firstTokenMilliseconds: nil,
                totalMilliseconds: 1,
                rotatedThread: false
            )
        }
        return CloudPauseResult(
            text: replyText,
            outcome: outcome,
            firstTokenMilliseconds: 5,
            totalMilliseconds: 10,
            rotatedThread: false
        )
    }

    func prewarm() async {}
    func stop() async {}
    func availabilityStatus() async -> CloudPauseClientStatus { .ready }
}

private actor SwitchAsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !signaled else { return }
        signaled = true
        let list = waiters
        waiters = []
        for waiter in list {
            waiter.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { cont in
            if signaled {
                cont.resume()
            } else {
                waiters.append(cont)
            }
        }
    }
}

private actor SwitchConcurrencyLedger {
    private(set) var liveCount = 0
    private(set) var maxConcurrentLiveCount = 0

    func childStarted() {
        liveCount += 1
        if liveCount > maxConcurrentLiveCount {
            maxConcurrentLiveCount = liveCount
        }
    }

    func childStopped() {
        liveCount = max(0, liveCount - 1)
    }
}

private actor ControlledSwitchClient: CloudPauseCompletionServing {
    let instanceID: Int
    let backend: CloudPauseBackendChoice
    let replyText: String
    private let ledger: SwitchConcurrencyLedger

    private var onCompleteEntered: SwitchAsyncSignal?
    private var completeRelease: SwitchAsyncSignal?
    private var onStopEntered: SwitchAsyncSignal?
    private var stopRelease: SwitchAsyncSignal?
    private var didAwaitFirstStop = false

    private(set) var isLive = false
    private(set) var isStopped = false
    private(set) var stopCount = 0
    private(set) var prewarmCount = 0
    private(set) var completeCount = 0

    init(
        instanceID: Int,
        backend: CloudPauseBackendChoice,
        replyText: String,
        ledger: SwitchConcurrencyLedger,
        onCompleteEntered: SwitchAsyncSignal? = nil,
        completeRelease: SwitchAsyncSignal? = nil,
        onStopEntered: SwitchAsyncSignal? = nil,
        stopRelease: SwitchAsyncSignal? = nil
    ) {
        self.instanceID = instanceID
        self.backend = backend
        self.replyText = replyText
        self.ledger = ledger
        self.onCompleteEntered = onCompleteEntered
        self.completeRelease = completeRelease
        self.onStopEntered = onStopEntered
        self.stopRelease = stopRelease
    }

    func armNextComplete(entered: SwitchAsyncSignal, release: SwitchAsyncSignal) {
        onCompleteEntered = entered
        completeRelease = release
    }

    private func ensureLive() async {
        guard !isLive && !isStopped else { return }
        isLive = true
        await ledger.childStarted()
    }

    func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult {
        completeCount += 1
        await ensureLive()
        let entered = onCompleteEntered
        let release = completeRelease
        onCompleteEntered = nil
        completeRelease = nil
        if let entered {
            await entered.signal()
        }
        if let release {
            await release.wait()
        }
        return CloudPauseResult(
            text: replyText,
            outcome: .completed,
            firstTokenMilliseconds: 5,
            totalMilliseconds: 10,
            rotatedThread: true
        )
    }

    func prewarm() async {
        prewarmCount += 1
        await ensureLive()
    }

    func stop() async {
        stopCount += 1
        if !didAwaitFirstStop {
            didAwaitFirstStop = true
            if let entered = onStopEntered {
                await entered.signal()
            }
            if let release = stopRelease {
                await release.wait()
            }
        }
        isStopped = true
        if isLive {
            isLive = false
            await ledger.childStopped()
        }
    }

    func availabilityStatus() async -> CloudPauseClientStatus {
        isStopped ? .off : .ready
    }
}

private actor SpyCloudPauseClient: CloudPauseCompletionServing {
    let label: String
    private(set) var prewarmCount = 0
    private(set) var stopCount = 0
    private(set) var completeCount = 0

    init(label: String) {
        self.label = label
    }

    func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult {
        completeCount += 1
        return CloudPauseResult(
            text: "from-\(label)",
            outcome: .completed,
            firstTokenMilliseconds: 10,
            totalMilliseconds: 20,
            rotatedThread: true
        )
    }

    func prewarm() async {
        prewarmCount += 1
    }

    func stop() async {
        stopCount += 1
    }

    func availabilityStatus() async -> CloudPauseClientStatus {
        .ready
    }
}

private final class IntegrationMockAntigravitySession: CodexProcessSession, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var _isRunning = true
    private var _sessionCounter = 0
    private var _configuredModels: [String] = []
    private let onPrompt: @Sendable (String) -> String

    var isRunning: Bool { lock.withLock { _isRunning } }
    var configuredModels: [String] { lock.withLock { _configuredModels } }

    init(onPrompt: @escaping @Sendable (String) -> String) {
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.incomingLines = stream
        self.continuation = cont
        self.onPrompt = onPrompt
    }

    func sendLine(_ line: Data) async throws {
        guard isRunning else { throw CodexProcessTransportError.sessionClosed }
        guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let method = msg["method"] as? String else {
            return
        }
        let id = msg["id"]
        switch method {
        case "initialize":
            emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
        case "session/new":
            let num = lock.withLock { () -> Int in
                _sessionCounter += 1
                return _sessionCounter
            }
            emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": "acp-int-\(num)"]])
        case "session/set_config_option":
            if let params = msg["params"] as? [String: Any],
               params["configId"] as? String == "model",
               let val = params["value"] as? String {
                lock.withLock { _configuredModels.append(val) }
            }
            emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
        case "session/prompt":
            let params = msg["params"] as? [String: Any] ?? [:]
            let sid = params["sessionId"] as? String ?? ""
            let prompt = (params["prompt"] as? [[String: Any]])?.first?["text"] as? String ?? ""
            let reply = onPrompt(prompt)
            // Emit a thought chunk that must be ignored before the message chunk.
            emit([
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": [
                    "sessionId": sid,
                    "update": [
                        "sessionUpdate": "agent_thought_chunk",
                        "content": ["type": "text", "text": "hidden thinking"],
                    ],
                ],
            ])
            if !reply.isEmpty {
                emit([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": sid,
                        "update": [
                            "sessionUpdate": "agent_message_chunk",
                            "content": ["type": "text", "text": reply],
                        ],
                    ],
                ])
            }
            emit(["jsonrpc": "2.0", "id": id as Any, "result": ["stopReason": "end_turn"]])
        case "session/close":
            emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
        default:
            break
        }
    }

    func terminate() async {
        lock.withLock { _isRunning = false }
        continuation.finish()
    }

    private func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        continuation.yield(data)
    }
}

private final class IntegrationMockAntigravityTransport: CodexProcessTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sessions: [IntegrationMockAntigravitySession] = []
    private var _launchCount = 0
    private let onPrompt: @Sendable (String) -> String

    init(onPrompt: @escaping @Sendable (String) -> String) {
        self.onPrompt = onPrompt
    }

    var launchCount: Int { lock.withLock { _launchCount } }
    var configuredModels: [String] {
        lock.withLock { _sessions.flatMap(\.configuredModels) }
    }

    func launch(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) async throws -> any CodexProcessSession {
        let session = IntegrationMockAntigravitySession(onPrompt: onPrompt)
        lock.withLock {
            _launchCount += 1
            _sessions.append(session)
        }
        return session
    }
}
