import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

private struct NoHistory: PersonalHistoryIngesting {
    func ingest(_ events: [PersonalHistoryEvent]) async -> Bool { true }
}

/// Holds the fake cloud turn open until the test releases it.
private final class TurnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var sawSink = false
    private(set) var calls = 0

    func noteCall(sink: InstructedReplyTakeOneSink?) {
        lock.withLock {
            calls += 1
            sawSink = sink != nil
        }
    }

    var hadSink: Bool { lock.withLock { sawSink } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if released { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func release() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

private final class Records: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ReplyLabServedRecord] = []
    func add(_ record: ReplyLabServedRecord) { lock.withLock { items.append(record) } }
    var all: [ReplyLabServedRecord] { lock.withLock { items } }
}

/// A fresh @@ reply lands with its first take the moment that take is
/// complete and passes every serving filter; the second take follows by
/// ticket for ⌥Tab, through the same filters.
@Suite("@@ take 1 lands early", .serialized)
struct InstructedReplyTakeOneTests {
    private let session = UUID().uuidString
    private let app = "com.apple.MobileSMS"

    private func makeHost(
        records: Records = Records(),
        provider: @escaping @Sendable (CloudPauseRequest) async -> CloudPauseProviderResponse?
    ) -> GhostBrainServerHost {
        let on: @Sendable () -> Bool = { true }
        return GhostBrainServerHost(
            runtime: LlamaServerProcessHost(port: 19_961, assetResolver: { nil }),
            personalHistory: NoHistory(),
            sceneProvider: { _, _, _, _ in nil },
            suggestionsGate: on,
            screenMemoryToggleGate: on,
            cloudPauseProvider: provider,
            replyLabServedRecorder: { record, _ in records.add(record) },
            replyLabGate: on,
            cloudPauseGate: on,
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            diagnostics: .disabled,
            productProfile: .production
        )
    }

    private func request(
        _ instruction: String = "tell her thursday works",
        refine: String? = nil,
        speculative: Bool = false,
        opportunityID: String = UUID().uuidString
    ) -> GhostBrainRequest {
        GhostBrainRequest(
            context: "Hey Maya, ",
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: opportunityID,
            requestKind: .instructedReply,
            instruction: instruction,
            refineText: refine,
            streamResponses: true,
            speculative: speculative ? true : nil
        )
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    @Test("Take 1 lands before the turn ends, with a ticket; take 2 follows by that ticket; Reply Lab is written with the whole turn")
    func takeOneLandsEarly() async throws {
        let gate = TurnGate()
        let records = Records()
        let host = makeHost(records: records) { _ in
            let sink = InstructedReplyTakeOneSink.current
            gate.noteCall(sink: sink)
            sink?.setGroundingSnippets([])
            sink?.offer("Thursday works for me.")
            await gate.wait()
            return CloudPauseProviderResponse(text: "Thursday works for me.\n===\nThursday is good with me.")
        }
        let replyID = UUID().uuidString
        let response = await host.handleInstructedReply(request(opportunityID: replyID))
        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == "Thursday works for me.")
        #expect(response.alternates == nil)
        let ticket = try #require(response.alternateTicket)
        #expect(response.opportunityID == replyID)
        #expect(records.all.isEmpty)
        gate.release()
        let alternate = await host.instructedReplyAlternates.take(ticket)
        #expect(alternate == "Thursday is good with me.")
        await settle()
        #expect(records.all.map(\.replyID) == [replyID])
        #expect(records.all.first?.reply == "Thursday works for me.")
        // A ticket is taken once.
        #expect(await host.instructedReplyAlternates.take(ticket) == nil)
    }

    @Test("A take 1 that fails the fact check waits for the whole reply, and take 2 is served instead")
    func rejectedTakeOneWaits() async {
        let host = makeHost { _ in
            InstructedReplyTakeOneSink.current?.offer("Thursday works, and Marisol agrees.")
            try? await Task.sleep(nanoseconds: 30_000_000)
            return CloudPauseProviderResponse(text: "Thursday works, and Marisol agrees.\n===\nThursday works for me.")
        }
        let response = await host.handleInstructedReply(request())
        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == "Thursday works for me.")
        #expect(response.alternateTicket == nil)
    }

    @Test("A refine asks for one take and never lands early")
    func refineNeverEarly() async {
        let gate = TurnGate()
        let host = makeHost { _ in
            gate.noteCall(sink: InstructedReplyTakeOneSink.current)
            return CloudPauseProviderResponse(text: "Thursday works, see you then.")
        }
        let response = await host.handleInstructedReply(request("shorter please", refine: "Thursday works for me, see you then."))
        #expect(!gate.hadSink)
        #expect(response.alternateTicket == nil)
    }

    @Test("A speculation that landed early serves the real request with its ticket; Reply Lab lands under the real ID once the turn ends")
    func speculationLandsEarly() async throws {
        let gate = TurnGate()
        let records = Records()
        let host = makeHost(records: records) { _ in
            InstructedReplyTakeOneSink.current?.offer("Thursday works for me.")
            await gate.wait()
            return CloudPauseProviderResponse(text: "Thursday works for me.\n===\nThursday is good with me.")
        }
        #expect(host.startInstructedReplySpeculation(request(speculative: true)))
        await settle()
        let realID = UUID().uuidString
        let response = await host.handleInstructedReply(request(opportunityID: realID))
        #expect(response.suggestion == "Thursday works for me.")
        #expect(response.opportunityID == realID)
        let ticket = try #require(response.alternateTicket)
        gate.release()
        #expect(await host.instructedReplyAlternates.take(ticket) == "Thursday is good with me.")
        await settle()
        #expect(records.all.map(\.replyID) == [realID])
    }

    @Test("The stream detector finds take 1 only after a whole delimiter line")
    func streamDetector() {
        #expect(CloudPausePromptBuilder.completedFirstTake(inStreamed: "Thursday works.") == nil)
        #expect(CloudPausePromptBuilder.completedFirstTake(inStreamed: "Thursday works.\n==") == nil)
        #expect(CloudPausePromptBuilder.completedFirstTake(inStreamed: "Thursday works.\n===") == nil)
        #expect(CloudPausePromptBuilder.completedFirstTake(inStreamed: "Thursday works.\n===\n") == "Thursday works.")
        #expect(CloudPausePromptBuilder.completedFirstTake(inStreamed: "Thursday\nworks.\n===\nAnother") == "Thursday\nworks.")
        #expect(CloudPausePromptBuilder.completedFirstTake(inStreamed: "\n===\nonly a second") == nil)
    }

    @Test("Wire: a take-2 request is valid only alone; the ticket on a reply is a UUID or nothing")
    func wire() throws {
        let ticket = UUID().uuidString
        let data = try JSONEncoder().encode(GhostBrainRequest(alternateTicket: ticket))
        guard case .alternate(let parsed)? = GhostBrainServerHost.parseWireRequest(data) else {
            Issue.record("not parsed as a take-2 request")
            return
        }
        #expect(parsed == ticket)
        let bad = try JSONEncoder().encode(GhostBrainRequest(alternateTicket: "not-a-uuid"))
        #expect(GhostBrainServerHost.parseWireRequest(bad) == nil)
        let line = GhostBrainResponse.suggestion("Hi", register: .chat, source: .cloudPause, alternates: nil).withAlternateTicket(ticket)
        let decoded = try JSONDecoder().decode(GhostBrainResponse.self, from: JSONEncoder().encode(line))
        #expect(decoded.alternateTicket == ticket)
        let forged = try JSONDecoder().decode(
            GhostBrainResponse.self,
            from: Data(#"{"outcome":"suggestion","suggestion":"Hi","alternateTicket":"rm -rf"}"#.utf8)
        )
        #expect(forged.alternateTicket == nil)
    }
}
