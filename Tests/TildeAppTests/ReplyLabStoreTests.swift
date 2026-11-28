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
        // Delete Learning Data removes the answer key and updates approximateBytes.
        #expect(TildeLocalOutcomeStores.approximateBytes(homeDirectory: home, profile: .production)
            >= ReplyLabStore.approximateBytes(homeDirectory: home, profile: .production))
        #expect(TildeLocalOutcomeStores.deleteAll(homeDirectory: home, profile: .production))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(TildeLocalOutcomeStores.approximateBytes(homeDirectory: home, profile: .production) == 0)
        // Deleting again, or when nothing was ever written, is a no-op success.
        #expect(ReplyLabStore.deleteAll(homeDirectory: home, profile: .production))
    }

    @Test("Reply outcome events validate their shape and round-trip on the wire")
    func replyOutcomeWire() throws {
        let replyID = UUID().uuidString
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .shown).isValid)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .acceptedWord, acceptedCharacters: 4).isValid)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .acceptedAll, acceptedCharacters: 0).isValid)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .acceptedAll, acceptedCharacters: 2_000).isValid)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .dismissed).isValid)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .typedPast).isValid)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .sent, sentText: "see you at 10").isValid)

        // Invalid shapes: bad UUID, acceptedCharacters outside 0...2000 or on non-accept kinds,
        // missing/empty sentText on .sent, or sentText on non-.sent kinds.
        #expect(!ReplyOutcomeEvent(replyID: "not-a-uuid", kind: .dismissed).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .acceptedWord, acceptedCharacters: -1).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .acceptedAll, acceptedCharacters: 2_001).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .shown, acceptedCharacters: 4).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .dismissed, acceptedCharacters: 4).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .typedPast, acceptedCharacters: 4).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .sent, acceptedCharacters: 4, sentText: "ok").isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .sent, sentText: nil).isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .sent, sentText: "").isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .sent, sentText: "  \n ").isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .dismissed, sentText: "hi").isValid)
        #expect(!ReplyOutcomeEvent(replyID: replyID, kind: .shown, sentText: "hi").isValid)
        let long = String(repeating: "a", count: ReplyOutcomeEvent.maximumSentCharacters + 50)
        #expect(ReplyOutcomeEvent(replyID: replyID, kind: .sent, sentText: long).sentText?.count
            == ReplyOutcomeEvent.maximumSentCharacters)

        let request = GhostBrainRequest(replyOutcomeEvent: ReplyOutcomeEvent(replyID: replyID, kind: .shown))
        let decoded = try JSONDecoder().decode(GhostBrainRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded.replyOutcomeEvent?.kind == .shown)
        #expect(decoded.context.isEmpty && decoded.app == nil && decoded.requestKind == nil)
        // A pre-Reply-Lab completion payload still decodes with no event.
        let legacy = #"{"v":1,"context":"hello ","app":"com.apple.MobileSMS"}"#
        let legacyDecoded = try JSONDecoder().decode(GhostBrainRequest.self, from: Data(legacy.utf8))
        #expect(legacyDecoded.replyOutcomeEvent == nil)
    }

    @Test("Server parseRequest routes valid reply outcomes and rejects mixed wire fields")
    func serverParseRequestStrictnessAndRouting() async throws {
        final class OutcomeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ReplyOutcomeEvent] = []
            func append(_ event: ReplyOutcomeEvent) { lock.withLock { items.append(event) } }
            var all: [ReplyOutcomeEvent] { lock.withLock { items } }
        }
        let outcomes = OutcomeBox()
        let runtime = LlamaServerProcessHost(port: 19_915, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            cloudPauseProvider: { _ in nil },
            replyLabOutcomeRecorder: { event, _ in outcomes.append(event) },
            replyLabGate: { true },
            cloudPauseGate: { true },
            diagnostics: .disabled,
            productProfile: .production
        )

        let replyID = UUID().uuidString
        let validEvent = ReplyOutcomeEvent(replyID: replyID, kind: .shown)
        let validData = try JSONEncoder().encode(GhostBrainRequest(replyOutcomeEvent: validEvent))
        #expect(GhostBrainServerHost.parseWireRequest(validData) == .replyOutcome(validEvent))

        let routed = await host.handleReplyOutcomeWireData(validData)
        #expect(routed.outcome == .recorded)
        #expect(routed.cloudPauseEnabled == true)
        #expect(routed.replyLabEnabled == true)
        #expect(outcomes.all == [validEvent])

        // Mixed fields must all fail parseRequest.
        let sessionID = UUID().uuidString
        let mixedPayloads: [String] = [
            // Personal History + replyOutcomeEvent
            #"{"v":1,"context":"","personalHistoryEvents":[{"text":"hi","source":"typed","appBundleIdentifier":"com.apple.MobileSMS","sessionIdentifier":"\#(sessionID)","occurredAt":0}],"replyOutcomeEvent":{"replyID":"\#(replyID)","kind":"shown"}}"#,
            // Personal History + opportunityID
            #"{"v":1,"context":"","opportunityID":"\#(replyID)","personalHistoryEvents":[{"text":"hi","source":"typed","appBundleIdentifier":"com.apple.MobileSMS","sessionIdentifier":"\#(sessionID)","occurredAt":0}]}"#,
            // Personal History + streamResponses
            #"{"v":1,"context":"","streamResponses":true,"personalHistoryEvents":[{"text":"hi","source":"typed","appBundleIdentifier":"com.apple.MobileSMS","sessionIdentifier":"\#(sessionID)","occurredAt":0}]}"#,
            // Screen Memory + replyOutcomeEvent
            #"{"v":1,"context":"","screenMemoryEvent":{"kind":"textFieldFocused","sessionIdentifier":"\#(sessionID)"},"replyOutcomeEvent":{"replyID":"\#(replyID)","kind":"shown"}}"#,
            // Screen Memory + opportunityID
            #"{"v":1,"context":"","opportunityID":"\#(replyID)","screenMemoryEvent":{"kind":"textFieldFocused","sessionIdentifier":"\#(sessionID)"}}"#,
            // Screen Memory + streamResponses
            #"{"v":1,"context":"","streamResponses":true,"screenMemoryEvent":{"kind":"textFieldFocused","sessionIdentifier":"\#(sessionID)"}}"#,
            // replyOutcomeEvent + opportunityID
            #"{"v":1,"context":"","opportunityID":"\#(replyID)","replyOutcomeEvent":{"replyID":"\#(replyID)","kind":"shown"}}"#,
            // replyOutcomeEvent + streamResponses
            #"{"v":1,"context":"","streamResponses":true,"replyOutcomeEvent":{"replyID":"\#(replyID)","kind":"shown"}}"#,
            // replyOutcomeEvent + app
            #"{"v":1,"context":"","app":"com.apple.MobileSMS","replyOutcomeEvent":{"replyID":"\#(replyID)","kind":"shown"}}"#,
            // replyOutcomeEvent + invalid .sent (empty sentText)
            #"{"v":1,"context":"","replyOutcomeEvent":{"replyID":"\#(replyID)","kind":"sent","sentText":""}}"#,
        ]
        for json in mixedPayloads {
            let data = Data(json.utf8)
            #expect(GhostBrainServerHost.parseWireRequest(data) == nil, "Expected mixed payload rejection: \(json)")
            let resp = await host.handleReplyOutcomeWireData(data)
            #expect(resp.outcome == .invalidRequest)
        }
        #expect(outcomes.all.count == 1)
    }

    @Test("Delete generation prevents an in-flight write from recreating the file after Delete Learning Data")
    func deleteGenerationPreventsStaleWriteRecreation() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let store = ReplyLabStore(fileURL: url, isEnabled: { true })

        let preDeleteGeneration = store.currentGeneration
        #expect(preDeleteGeneration == ReplyLabStore.currentGeneration(for: url))
        let preDeleteReplyID = UUID().uuidString
        await store.recordServed(servedRecord(replyID: preDeleteReplyID), expectedGeneration: preDeleteGeneration)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // Delete through the actor (bumps generation, clears served IDs, and removes file).
        #expect(await store.deleteAll())
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // A late write carrying the pre-delete generation is dropped and does not recreate the file.
        await store.recordServed(servedRecord(), expectedGeneration: preDeleteGeneration)
        await store.recordOutcome(
            ReplyOutcomeEvent(replyID: preDeleteReplyID, kind: .shown),
            expectedGeneration: preDeleteGeneration
        )
        // Even with the post-delete generation, an outcome for a pre-delete reply ID
        // (held by the IME during its 10-minute window) is dropped and never recreates the file.
        let postDeleteGeneration = store.currentGeneration
        #expect(postDeleteGeneration != preDeleteGeneration)
        await store.recordOutcome(
            ReplyOutcomeEvent(replyID: preDeleteReplyID, kind: .sent, sentText: "see you at 10"),
            expectedGeneration: postDeleteGeneration
        )
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // Fresh writes after deletion still work normally.
        let freshReplyID = UUID().uuidString
        await store.recordServed(servedRecord(replyID: freshReplyID), expectedGeneration: postDeleteGeneration)
        await store.recordOutcome(
            ReplyOutcomeEvent(replyID: freshReplyID, kind: .shown),
            expectedGeneration: postDeleteGeneration
        )
        #expect(try lines(at: url).count == 2)
    }

    @Test("Outcome allowlist drops unknown/disabled-capture reply IDs, clears on static delete, and evicts oldest past cap")
    func outcomeAllowlistDropsUnservedClearedAndEvictedIDs() async throws {
        let home = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = ReplyLabStore.fileURL(homeDirectory: home, profile: .production)
        let enabled = FlagBox(false)
        let store = ReplyLabStore(
            fileURL: url,
            isEnabled: { enabled.current },
            maximumTrackedReplyIDs: 3
        )

        // Reply served while capture was OFF is not tracked; turning capture ON
        // later must still drop its outcomes.
        let servedWhileOff = UUID().uuidString
        await store.recordServed(servedRecord(replyID: servedWhileOff))
        enabled.current = true
        await store.recordOutcome(ReplyOutcomeEvent(replyID: servedWhileOff, kind: .shown))
        await store.recordOutcome(ReplyOutcomeEvent(replyID: UUID().uuidString, kind: .dismissed))
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // Serving 4 replies with cap 3 evicts the oldest (r1) while keeping r2, r3, r4.
        let r1 = UUID().uuidString
        let r2 = UUID().uuidString
        let r3 = UUID().uuidString
        let r4 = UUID().uuidString
        for id in [r1, r2, r3, r4] {
            await store.recordServed(servedRecord(replyID: id), expectedGeneration: store.currentGeneration)
        }
        #expect(try lines(at: url).count == 4)

        await store.recordOutcome(ReplyOutcomeEvent(replyID: r1, kind: .shown), expectedGeneration: store.currentGeneration)
        #expect(try lines(at: url).count == 4)

        await store.recordOutcome(ReplyOutcomeEvent(replyID: r2, kind: .shown), expectedGeneration: store.currentGeneration)
        await store.recordOutcome(ReplyOutcomeEvent(replyID: r4, kind: .sent, sentText: "sounds good"), expectedGeneration: store.currentGeneration)
        #expect(try lines(at: url).count == 6)

        // Static Delete Learning Data (`TildeLocalOutcomeStores.deleteAll`) clears
        // the allowlist and bumps the store generation synchronously.
        let genBeforeStaticDelete = store.currentGeneration
        #expect(TildeLocalOutcomeStores.deleteAll(homeDirectory: home, profile: .production))
        #expect(store.currentGeneration != genBeforeStaticDelete)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        await store.recordOutcome(ReplyOutcomeEvent(replyID: r4, kind: .dismissed), expectedGeneration: store.currentGeneration)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("handleCloudPause returns without awaiting disk write and drops stale write if deleted in flight")
    func serverDoesNotAwaitDiskWriteAndRespectsGenerationAfterDelete() async throws {
        final class AsyncLatch: @unchecked Sendable {
            private let lock = NSLock()
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                await withCheckedContinuation { cont in
                    let alreadyOpen = lock.withLock { () -> Bool in
                        if opened { return true }
                        waiters.append(cont)
                        return false
                    }
                    if alreadyOpen { cont.resume() }
                }
            }
            func signal() {
                let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    opened = true
                    let current = waiters
                    waiters.removeAll()
                    return current
                }
                for cont in toResume { cont.resume() }
            }
        }

        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let store = ReplyLabStore(fileURL: url, isEnabled: { true })

        let recorderStarted = AsyncLatch()
        let releaseRecorder = AsyncLatch()
        let recorderFinished = AsyncLatch()

        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(speaker: .other, text: "Are we still on for Thursday?"),
            ],
            referenceSnippets: [],
            windowTitle: "Messages"
        )
        let runtime = LlamaServerProcessHost(port: 19_917, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            sceneProvider: { _, _, _, _ in scene },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            cloudPauseProvider: { _ in CloudPauseProviderResponse(text: "Thursday works for me.") },
            replyLabGenerationProvider: { store.currentGeneration },
            replyLabServedRecorder: { record, expectedGeneration in
                recorderStarted.signal()
                await releaseRecorder.wait()
                await store.recordServed(record, expectedGeneration: expectedGeneration)
                recorderFinished.signal()
            },
            replyLabGate: { true },
            cloudPauseGate: { true },
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            diagnostics: .disabled,
            productProfile: .production
        )

        let replyID = UUID().uuidString
        // Must return immediately even though `replyLabServedRecorder` is blocked on `releaseRecorder`.
        let response = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            opportunityID: replyID,
            requestKind: .emptyCursor
        ))
        #expect(response.outcome == .suggestion)
        #expect(response.opportunityID == replyID)

        await recorderStarted.wait()
        // Delete Learning Data fires before the detached utility write completes.
        #expect(await store.deleteAll())
        releaseRecorder.signal()
        await recorderFinished.wait()

        // The stale write was dropped and did not recreate the file.
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Reply Lab file stops appending once the byte cap is reached and preserves existing data")
    func fileCapStopsAppendingAndPreservesExistingData() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let firstID = UUID().uuidString
        let secondID = UUID().uuidString
        let store = ReplyLabStore(fileURL: url, isEnabled: { true }, maximumFileBytes: 600)

        await store.recordServed(servedRecord(replyID: firstID))
        let afterFirst = try lines(at: url)
        #expect(afterFirst.count == 1)
        let sizeAfterFirst = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(sizeAfterFirst > 0 && sizeAfterFirst <= 600)

        // Second served record would push past the 600-byte cap -> dropped, existing data kept.
        await store.recordServed(servedRecord(replyID: secondID))
        let afterSecond = try lines(at: url)
        #expect(afterSecond.count == 1)
        #expect(afterSecond[0]["replyID"] as? String == firstID)
        let sizeAfterSecond = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(sizeAfterSecond == sizeAfterFirst)
    }

    @Test("Voice-provider gate requires all three settings and the Reply Lab gate follows only its own toggle")
    func voiceProviderAndReplyLabGatesWithInjectableSettings() async throws {
        let keyboardSuite = "tilde.tests.voice-gate.kb.\(UUID().uuidString)"
        let appSuite = "tilde.tests.voice-gate.app.\(UUID().uuidString)"
        let keyboard = UserDefaults(suiteName: keyboardSuite)!
        let app = UserDefaults(suiteName: appSuite)!
        keyboard.removePersistentDomain(forName: keyboardSuite)
        app.removePersistentDomain(forName: appSuite)
        defer {
            keyboard.removePersistentDomain(forName: keyboardSuite)
            app.removePersistentDomain(forName: appSuite)
        }
        let settings = TildeSettings(keyboard: keyboard, app: app)

        // Exhaustively verify all 8 combinations for the personal-voice cloud gate.
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var current: Int { lock.withLock { value } }
        }
        let invocations = CounterBox()
        let gatedProvider = AppDelegate.makeCloudPauseVoiceScaffoldProvider(
            settingsProvider: {
                TildeSettings(
                    keyboard: UserDefaults(suiteName: keyboardSuite),
                    app: UserDefaults(suiteName: appSuite)!
                )
            },
            scaffold: { _, _ in
                invocations.increment()
                return "sounds good, see you then"
            }
        )
        for sendVoice in [false, true] {
            for cloudPause in [false, true] {
                for personalHistory in [false, true] {
                    settings.cloudPauseSendsPersonalVoice = sendVoice
                    settings.cloudPauseThinkerEnabled = cloudPause
                    settings.personalHistoryEnabled = personalHistory
                    let result = gatedProvider(.chat, "com.apple.MobileSMS")
                    if sendVoice && cloudPause && personalHistory {
                        #expect(result == "sounds good, see you then")
                    } else {
                        #expect(result == nil)
                    }
                }
            }
        }
        #expect(invocations.current == 1)

        // Verify Reply Lab enable gate across all 4 combinations, especially Reply Lab ON + Cloud Pause OFF.
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let store = ReplyLabStore(
            fileURL: url,
            isEnabled: {
                AppDelegate.isReplyLabCaptureEnabled(
                    settings: TildeSettings(
                        keyboard: UserDefaults(suiteName: keyboardSuite),
                        app: UserDefaults(suiteName: appSuite)!
                    )
                )
            }
        )

        settings.replyLabCaptureEnabled = false
        settings.cloudPauseThinkerEnabled = true
        #expect(!AppDelegate.isReplyLabCaptureEnabled(settings: settings))
        await store.recordServed(servedRecord())
        #expect(!FileManager.default.fileExists(atPath: url.path))

        settings.replyLabCaptureEnabled = true
        settings.cloudPauseThinkerEnabled = true
        #expect(AppDelegate.isReplyLabCaptureEnabled(settings: settings))
        await store.recordServed(servedRecord())
        #expect(try lines(at: url).count == 1)

        // Reply Lab v2 records local suggestions and sent messages too, so its
        // own toggle is enough: Cloud Pause may be off.
        settings.cloudPauseThinkerEnabled = false
        #expect(AppDelegate.isReplyLabCaptureEnabled(settings: settings))
        await store.recordServed(servedRecord())
        #expect(try lines(at: url).count == 2)
        let runtime = LlamaServerProcessHost(port: 19_916, assetResolver: { nil })
        let hostCloudOff = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            cloudPauseProvider: { _ in nil },
            replyLabGate: { true },
            cloudPauseGate: { false },
            diagnostics: .disabled,
            productProfile: .production
        )
        #expect(hostCloudOff.isReplyLabEnabled)
        let hostReplyLabOff = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            cloudPauseProvider: { _ in nil },
            replyLabGate: { false },
            cloudPauseGate: { true },
            diagnostics: .disabled,
            productProfile: .production
        )
        #expect(!hostReplyLabOff.isReplyLabEnabled)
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
            replyLabServedRecorder: { record, _ in box.append(record) },
            replyLabGate: { true },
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

    // MARK: Reply Lab v2

    @Test("v2 writes attempts and messages without a served allowlist entry, scrubbed, and a delete blocks stale writes")
    func attemptsAndMessages() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let store = ReplyLabStore(fileURL: url, isEnabled: { true })

        var attempt = ReplyLabAttemptRecord(
            attemptID: UUID().uuidString,
            app: "com.apple.MobileSMS",
            kind: .emptyCursor,
            stage: "provider-empty",
            origin: "live",
            requestMilliseconds: 2_400
        )
        attempt.model = "antigravity-hydrogen"
        attempt.prompt = "System rules\nReply to riley.park@example.com"
        attempt.rawOutput = "NO_SUGGESTION"
        await store.recordAttempt(attempt)

        let messageID = UUID().uuidString
        let linked = UUID().uuidString
        await store.recordMessage(
            ReplyOutcomeEvent(
                replyID: messageID,
                kind: .message,
                sentText: "sure, email me at riley.park@example.com",
                latencyMilliseconds: 9_000,
                app: "com.apple.MobileSMS",
                linkedReplyIDs: [linked]
            ),
            scene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: "send me the notes?")],
                referenceSnippets: [],
                windowTitle: "Riley"
            )
        )
        // A non-message event is never written by recordMessage, and
        // recordOutcome never writes a message.
        await store.recordMessage(ReplyOutcomeEvent(replyID: UUID().uuidString, kind: .shown), scene: nil)
        await store.recordOutcome(ReplyOutcomeEvent(
            replyID: UUID().uuidString,
            kind: .message,
            sentText: "hi",
            app: "com.apple.MobileSMS"
        ))

        let written = try lines(at: url)
        #expect(written.count == 2)
        let attemptLine = try #require(written.first)
        #expect(attemptLine["type"] as? String == "attempt")
        #expect(attemptLine["stage"] as? String == "provider-empty")
        #expect(attemptLine["model"] as? String == "antigravity-hydrogen")
        #expect((attemptLine["prompt"] as? String)?.contains("riley.park@example.com") == false)
        let messageLine = try #require(written.last)
        #expect(messageLine["type"] as? String == "message")
        #expect(messageLine["messageID"] as? String == messageID)
        #expect(messageLine["linkedReplyIDs"] as? [String] == [linked])
        #expect(messageLine["composeMilliseconds"] as? Int == 9_000)
        #expect((messageLine["sentText"] as? String)?.hasPrefix("sure, email me at") == true)
        #expect((messageLine["sentText"] as? String)?.contains("riley.park@example.com") == false)
        #expect((messageLine["scene"] as? [String: Any])?["title"] as? String == "Riley")

        let staleGeneration = await store.currentGeneration
        _ = await store.deleteAll()
        await store.recordAttempt(attempt, expectedGeneration: staleGeneration)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("v2 served lines carry source, model, prompt, raw output, and timings, with prompt and raw output re-scrubbed")
    func servedV2Fields() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ReplyLab/reply-lab.jsonl")
        let store = ReplyLabStore(fileURL: url, isEnabled: { true })
        var record = servedRecord()
        record.source = "cloud"
        record.model = "antigravity-sonnet"
        record.prompt = "VoiceExamples ... call 415-555-0134"
        record.rawOutput = "sure! my number is 415-555-0134"
        record.requestMilliseconds = 3_100
        record.sceneWaitMilliseconds = 400
        record.register = "chat"
        await store.recordServed(record)
        let line = try #require(try lines(at: url).first)
        #expect(line["source"] as? String == "cloud")
        #expect(line["model"] as? String == "antigravity-sonnet")
        #expect(line["requestMilliseconds"] as? Int == 3_100)
        #expect(line["sceneWaitMilliseconds"] as? Int == 400)
        #expect(line["register"] as? String == "chat")
        #expect((line["prompt"] as? String)?.contains("415-555-0134") == false)
        #expect((line["rawOutput"] as? String)?.contains("415-555-0134") == false)
    }

    @Test("Message outcomes are recorded with the app's scrubbed scene, never for excluded apps, Secure Input, sensitive scenes, or with Reply Lab off")
    func hostRoutesMessages() async throws {
        final class MessageBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(ReplyOutcomeEvent, ScreenScene.Scene?)] = []
            func append(_ event: ReplyOutcomeEvent, _ scene: ScreenScene.Scene?) {
                lock.withLock { items.append((event, scene)) }
            }
            var all: [(ReplyOutcomeEvent, ScreenScene.Scene?)] { lock.withLock { items } }
        }
        let box = MessageBox()
        let secure = FlagBox(false)
        let replyLab = FlagBox(true)
        let sensitive = FlagBox(false)
        let runtime = LlamaServerProcessHost(port: 19_917, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            sceneProvider: { _, _, _, _ in
                ScreenScene.Scene(
                    mode: .replying,
                    conversationTurns: [ScreenScene.ConversationTurn(
                        speaker: .other,
                        text: sensitive.current ? "my dad passed away this morning" : "lunch at noon? ping quinn@example.com"
                    )],
                    referenceSnippets: [],
                    windowTitle: "Quinn"
                )
            },
            replyLabMessageRecorder: { event, scene, _ in box.append(event, scene) },
            replyLabGate: { replyLab.current },
            excludedAppsProvider: { ["com.example.vault"] },
            secureEventInputChecker: { secure.current },
            diagnostics: .disabled,
            productProfile: .production
        )
        func message(app: String) -> ReplyOutcomeEvent {
            ReplyOutcomeEvent(replyID: UUID().uuidString, kind: .message, sentText: "noon works", app: app)
        }
        await host.recordReplyOutcome(message(app: "com.apple.MobileSMS"))
        #expect(box.all.count == 1)
        let turn = try #require(box.all.first?.1?.conversationTurns.first?.text)
        #expect(turn.hasPrefix("lunch at noon?"))
        #expect(!turn.contains("quinn@example.com"))

        await host.recordReplyOutcome(message(app: "com.example.vault"))
        secure.current = true
        await host.recordReplyOutcome(message(app: "com.apple.MobileSMS"))
        secure.current = false
        sensitive.current = true
        await host.recordReplyOutcome(message(app: "com.apple.MobileSMS"))
        sensitive.current = false
        replyLab.current = false
        await host.recordReplyOutcome(message(app: "com.apple.MobileSMS"))
        #expect(box.all.count == 1)
    }

    @Test("A cloud attempt that showed nothing is recorded with the prompt it sent, and text-free before the scene gates pass")
    func hostRecordsCloudAttempts() async throws {
        final class AttemptBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ReplyLabAttemptRecord] = []
            func append(_ record: ReplyLabAttemptRecord) { lock.withLock { items.append(record) } }
            var all: [ReplyLabAttemptRecord] { lock.withLock { items } }
        }
        let box = AttemptBox()
        let hasScene = FlagBox(true)
        let runtime = LlamaServerProcessHost(port: 19_918, assetResolver: { nil })
        let host = GhostBrainServerHost(
            runtime: runtime,
            personalHistory: ReplyLabStubIngester(),
            sceneProvider: { _, _, _, _ in
                hasScene.current
                    ? ScreenScene.Scene(
                        mode: .replying,
                        conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: "are you coming tonight?")],
                        referenceSnippets: [],
                        windowTitle: "Sam"
                    )
                    : nil
            },
            suggestionsGate: { true },
            screenMemoryToggleGate: { true },
            cloudPauseProvider: { _ in
                CloudPauseAttemptSink.current?.record(CloudPauseTurnTrace(
                    model: "antigravity-hydrogen",
                    prompt: "prompt text",
                    rawOutput: "NO_SUGGESTION"
                ))
                return nil
            },
            replyLabAttemptRecorder: { record, _ in box.append(record) },
            replyLabGate: { true },
            cloudPauseGate: { true },
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            diagnostics: .disabled,
            productProfile: .production
        )
        let attemptID = UUID().uuidString
        let response = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            opportunityID: attemptID,
            requestKind: .emptyCursor
        ))
        #expect(response.outcome != .suggestion)
        for _ in 0..<50 where box.all.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let record = try #require(box.all.first)
        #expect(record.attemptID == attemptID)
        #expect(record.stage == "provider-empty")
        #expect(record.model == "antigravity-hydrogen")
        #expect(record.prompt == "prompt text")
        #expect(record.rawOutput == "NO_SUGGESTION")
        #expect(record.scene?.windowTitle == "Sam")

        // No scene: recorded text-free (stage only).
        hasScene.current = false
        _ = await host.handleCloudPause(GhostBrainRequest(
            context: "",
            app: "com.apple.MobileSMS",
            opportunityID: UUID().uuidString,
            requestKind: .emptyCursor
        ))
        for _ in 0..<100 where box.all.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        let textFree = try #require(box.all.last)
        #expect(textFree.stage == "scene-missing")
        #expect(textFree.context == nil && textFree.scene == nil && textFree.prompt == nil)
    }

    @Test("Message events need an app and sent text; app, links, and latency are refused where they do not belong")
    func messageEventValidity() {
        let id = UUID().uuidString
        let app = "com.apple.MobileSMS"
        #expect(ReplyOutcomeEvent(replyID: id, kind: .message, sentText: "ok", app: app).isValid)
        #expect(ReplyOutcomeEvent(
            replyID: id, kind: .message, sentText: "ok", latencyMilliseconds: 50, app: app,
            linkedReplyIDs: [UUID().uuidString]
        ).isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .message, sentText: "ok").isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .message, app: app).isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .message, sentText: "  ", app: app).isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .message, sentText: "ok", app: "not a bundle!").isValid)
        #expect(!ReplyOutcomeEvent(
            replyID: id, kind: .message, sentText: "ok", app: app, linkedReplyIDs: ["nope"]
        ).isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .dismissed, app: app).isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .dismissed, linkedReplyIDs: []).isValid)
        #expect(!ReplyOutcomeEvent(replyID: id, kind: .shown, latencyMilliseconds: 10).isValid)
        #expect(ReplyOutcomeEvent(replyID: id, kind: .dismissed, latencyMilliseconds: 10).isValid)
        // Out-of-range latency is clamped by the initializer.
        #expect(ReplyOutcomeEvent(replyID: id, kind: .typedPast, latencyMilliseconds: -5).latencyMilliseconds == 0)
        let many = (0..<40).map { _ in UUID().uuidString }
        #expect(ReplyOutcomeEvent(
            replyID: id, kind: .message, sentText: "ok", app: app, linkedReplyIDs: many
        ).linkedReplyIDs?.count == ReplyOutcomeEvent.maximumLinkedReplyIDs)
    }
}
