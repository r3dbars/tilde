import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

private struct ReplyLabStubIngester: PersonalHistoryIngesting {
    func ingest(_ events: [PersonalHistoryEvent]) async -> Bool { true }
}

private final class ServedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ReplyLabServedRecord] = []
    func append(_ record: ReplyLabServedRecord) { lock.withLock { records.append(record) } }
    var all: [ReplyLabServedRecord] { lock.withLock { records } }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    var current: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@Suite("Reply Lab answer key")
struct ReplyLabStoreTests {
    private func temporaryRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tilde-reply-lab-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func lines(at url: URL) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    private func servedRecord(replyID: String = UUID().uuidString) -> ReplyLabServedRecord {
        ReplyLabServedRecord(
            replyID: replyID,
            app: "com.apple.MobileSMS",
            kind: .emptyCursor,
            origin: .readAheadHit,
            generatorMilliseconds: 12,
            scene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [
                    ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "what time works"),
                    ScreenScene.ConversationTurn(speaker: .other, text: "maybe 10? also bring the rope"),
                ],
                referenceSnippets: [],
                windowTitle: "Messages"
            ),
            context: "",
            reply: "10 works, i'll bring the rope"
        )
    }

    @Test("Writes served and outcome lines to an owner-only file only while enabled, and scrubs sent text")
    func writesOnlyWhileEnabledAndScrubs() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let enabled = FlagBox(false)
        let store = ReplyLabStore(fileURL: url, isEnabled: { enabled.current })
        let replyID = UUID().uuidString

        // OFF: nothing is written, not even the directory's file.
        await store.recordServed(servedRecord(replyID: replyID))
        await store.recordOutcome(ReplyOutcomeEvent(replyID: replyID, kind: .acceptedAll, acceptedCharacters: 28))
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // ON: served + outcomes are appended, joined by reply id.
        enabled.current = true
        await store.recordServed(servedRecord(replyID: replyID))
        await store.recordOutcome(ReplyOutcomeEvent(replyID: replyID, kind: .acceptedAll, acceptedCharacters: 28))
        await store.recordOutcome(ReplyOutcomeEvent(
            replyID: replyID,
            kind: .sent,
            sentText: "10 works, i'll bring the rope. mail me at casey.rivers@example.com"
        ))
        let written = try lines(at: url)
        #expect(written.count == 3)
        #expect(written[0]["type"] as? String == "served")
        #expect(written[0]["replyID"] as? String == replyID)
        #expect(written[0]["reply"] as? String == "10 works, i'll bring the rope")
        let scene = try #require(written[0]["scene"] as? [String: Any])
        #expect((scene["turns"] as? [[String: String]])?.last?["speaker"] == "other")
        #expect(written[1]["outcome"] as? String == "accepted-all")
        #expect(written[1]["acceptedCharacters"] as? Int == 28)
        #expect(written[2]["outcome"] as? String == "sent")
        let sent = try #require(written[2]["sentText"] as? String)
        #expect(sent.hasPrefix("10 works, i'll bring the rope."))
        #expect(!sent.contains("casey.rivers@example.com"))
        #expect(written.allSatisfy { $0["ts"] is String })

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        // Disabled again mid-stream: later events are dropped.
        enabled.current = false
        await store.recordOutcome(ReplyOutcomeEvent(replyID: replyID, kind: .dismissed))
        #expect(try lines(at: url).count == 3)
    }

    @Test("Delete Learning Data removes the answer key")
    func deleteAllRemovesAnswerKey() async throws {
        let home = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = ReplyLabStore.fileURL(homeDirectory: home, profile: .production)
        let store = ReplyLabStore(fileURL: url, isEnabled: { true })
        await store.recordServed(servedRecord())
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(ReplyLabStore.approximateBytes(homeDirectory: home, profile: .production) > 0)
        #expect(TildeLocalOutcomeStores.deleteAll(homeDirectory: home, profile: .production))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // Deleting again, or when nothing was ever written, is a no-op success.
        #expect(ReplyLabStore.deleteAll(homeDirectory: home, profile: .production))
    }

    @Test("Reply outcome events validate their shape and round-trip on the wire")
    func replyOutcomeWire() throws {
        let replyID = UUID().uuidString
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .acceptedWord, acceptedCharacters: 4).isValid)
        #expect(!ReplyOutcomeEvent(replyID: "not-a-uuid", kind: .dismissed).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .acceptedWord, acceptedCharacters: -1).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .dismissed, sentText: "hi").isValid)
        let long = String(repeating: "a", count: ReplyOutcomeEvent.maximumSentCharacters + 50)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .sent, sentText: long).sentText?.count
            == ReplyOutcomeEvent.maximumSentCharacters)

        let request = GhostBrainRequest(replyOutcomeEvent: ReplyOutcomeEvent(replyID: replyID, kind: .typedPast))
        let decoded = try JSONDecoder().decode(GhostBrainRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.replyOutcomeEvent?.kind == .typedPast)
        #expect(decoded.context.isEmpty && decoded.app == nil && decoded.requestKind == nil)
        // A pre-Reply-Lab completion payload still decodes with no event.
        let legacy = #"{"v":1,"context":"hello ","app":"com.apple.MobileSMS"}"#
        let legacyDecoded = try JSONDecoder().decode(GhostBrainRequest.self, from: Data(legacy.utf8))
        #expect(legacyDecoded.replyOutcomeEvent == nil)
    }

    @Test("A served empty-cursor cloud reply is recorded with its scrubbed scene only when the request carried a reply id")
    func serverRecordsServedReply() async throws {
        let box = ServedBox()
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Can we meet Thursday afternoon? my email is jordan.lee@example.com"
                ),
            ],
            referenceSnippets: [],
            windowTitle: "Messages"
        )
        let runtime = LlamaServerProcessHost(port: 19_914, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            sceneProvider: { _, _, _, _ in scene },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            cloudPauseProvider: { _ in CloudPauseProviderResponse(text: "Thursday afternoon works for me.") },
            replyLabServedRecorder: { box.append($0) },
            cloudPauseGate: { true },
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            diagnostics: .disabled,
            productProfile: .production
        )
        let replyID = UUID().uuidString
        let served = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            opportunityID: replyID,
            requestKind: .emptyCursor
        ))
        #expect(served.outcome == .suggestion)
        #expect(served.opportunityID == replyID)
        for _ in 0..<50 where box.all.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let record = try #require(box.all.first)
        #expect(record.replyID == replyID)
        #expect(record.reply == "Thursday afternoon works for me.")
        #expect(record.kind == .emptyCursor)
        #expect(record.origin == .live)
        let recordedTurn = try #require(record.scene?.conversationTurns.last?.text)
        #expect(recordedTurn.hasPrefix("Can we meet Thursday afternoon?"))
        #expect(!recordedTurn.contains("jordan.lee@example.com"))

        // No reply id on the request: nothing is recorded.
        _ = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            requestKind: .emptyCursor
        ))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(box.all.count == 1)
    }

    @Test("Personal voice examples reach the cloud prompt only through the opt-in provider, scrubbed")
    func voiceExamplesOnlyViaOptIn() async throws {
        final class PromptSpy: CloudPauseCompletionServing, @unchecked Sendable {
            private let lock = NSLock()
            private var prompts: [String] = []
            var recorded: [String] { lock.withLock { prompts } }
            func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult {
                lock.withLock { prompts.append(prompt) }
                return CloudPauseResult(text: "sounds good, see you at 10", outcome: .completed, firstTokenMilliseconds: 5, totalMilliseconds: 6, rotatedThread: false)
            }
            func prewarm() async {}
            func stop() async {}
            func availabilityStatus() async -> CloudPauseClientStatus { .ready }
        }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = CloudPauseRequest(
            kind: .emptyCursor,
            scrubbedContext: "",
            register: .chat,
            scrubbedScene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: "10 still good?")],
                referenceSnippets: [],
                windowTitle: "Messages"
            ),
            appBundleIdentifier: "com.apple.MobileSMS",
            fieldSessionIdentifier: UUID().uuidString
        )
        func run(voice: (@Sendable (ContinuationRegister, String?) -> String?)?) async -> String? {
            let spy = PromptSpy()
            let store = LocalTranscriptedMemoryStore(
                capturesDirectory: root.appendingPathComponent("captures-\(UUID().uuidString)", isDirectory: true),
                indexDirectory: root.appendingPathComponent("index-\(UUID().uuidString)", isDirectory: true),
                embeddingClient: nil
            )
            let coordinator = CloudPauseCoordinator(
                isEnabled: { true },
                backendProvider: { .antigravityHydrogen },
                memoryStore: store,
                clientFactory: { _ in spy },
                voiceScaffoldProvider: voice,
                diagnostics: .disabled
            )
            _ = await coordinator.complete(request)
            await coordinator.stop()
            return spy.recorded.first
        }
        let without = try #require(await run(voice: nil))
        #expect(!without.contains("VoiceExamples (style only"))

        let with = try #require(await run(voice: { register, app in
            #expect(register == .chat)
            #expect(app == "com.apple.MobileSMS")
            return "yeah totally, see you then\nping me at morgan.ash@example.com"
        }))
        #expect(with.contains("VoiceExamples (style only"))
        #expect(with.contains("yeah totally, see you then"))
        #expect(!with.contains("morgan.ash@example.com"))
    }
}
