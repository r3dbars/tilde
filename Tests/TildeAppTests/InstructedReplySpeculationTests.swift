import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

private struct StubHistory: PersonalHistoryIngesting {
    func ingest(_ events: [PersonalHistoryEvent]) async -> Bool { true }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var instructions: [String] = []
    func record(_ request: CloudPauseRequest) { lock.withLock { instructions.append(request.instruction ?? "") } }
    var calls: [String] { lock.withLock { instructions } }
}

private final class ServedRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ReplyLabServedRecord] = []
    func record(_ record: ReplyLabServedRecord) { lock.withLock { items.append(record) } }
    var records: [ReplyLabServedRecord] { lock.withLock { items } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}

/// Speculative `@@`: a reply written ahead of the send serves the real
/// request only when it matches exactly, never costs a second cloud call
/// on a hit, and never writes Reply Lab unless it is used.
@Suite("@@ speculation", .serialized)
struct InstructedReplySpeculationTests {
    private let session = UUID().uuidString
    private let app = "com.apple.MobileSMS"

    private func makeHost(counter: Counter, served: ServedRecords, secureInput: Flag = Flag()) -> GhostBrainServerHost {
        let alwaysOn: @Sendable () -> Bool = { true }
        return GhostBrainServerHost(
            runtime: LlamaServerProcessHost(port: 19_951, assetResolver: { nil }),
            personalHistory: StubHistory(),
            sceneProvider: { _, _, _, _ in nil },
            suggestionsGate: alwaysOn,
            screenMemoryToggleGate: alwaysOn,
            cloudPauseProvider: { request in
                counter.record(request)
                return CloudPauseProviderResponse(text: "Thursday works, but I'll be a little late.")
            },
            replyLabServedRecorder: { record, _ in served.record(record) },
            replyLabGate: alwaysOn,
            cloudPauseGate: alwaysOn,
            excludedAppsProvider: { [] },
            secureEventInputChecker: { secureInput.value },
            diagnostics: .disabled,
            productProfile: .production
        )
    }

    private func request(_ instruction: String, speculative: Bool = false, opportunityID: String = UUID().uuidString) -> GhostBrainRequest {
        GhostBrainRequest(
            context: "Hey Maya, ",
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: opportunityID,
            requestKind: .instructedReply,
            instruction: instruction,
            streamResponses: true,
            speculative: speculative ? true : nil
        )
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    @Test("A matching real request is served from the speculation: one cloud call, the real reply ID, one Reply Lab record under it")
    func hitServesWithoutSecondCall() async throws {
        let counter = Counter()
        let served = ServedRecords()
        let host = makeHost(counter: counter, served: served)
        #expect(host.startInstructedReplySpeculation(request("tell her thursday works but I'll be late", speculative: true)))
        await settle()
        let realID = UUID().uuidString
        // The final transcript gained a period; that is the same instruction.
        let response = await host.handleInstructedReply(request("tell her  thursday works but I'll be late.", opportunityID: realID))
        #expect(response.outcome == .suggestion)
        #expect(response.suggestion == "Thursday works, but I'll be a little late.")
        #expect(response.opportunityID == realID)
        #expect(counter.calls.count == 1)
        await settle()
        #expect(served.records.map(\.replyID) == [realID])
    }

    @Test("A different instruction is written fresh, and the unused speculation leaves no Reply Lab record")
    func missWritesFresh() async throws {
        let counter = Counter()
        let served = ServedRecords()
        let host = makeHost(counter: counter, served: served)
        #expect(host.startInstructedReplySpeculation(request("tell her thursday works", speculative: true)))
        await settle()
        let realID = UUID().uuidString
        let response = await host.handleInstructedReply(request("tell her thursday works but I'll be late", opportunityID: realID))
        #expect(response.outcome == .suggestion)
        #expect(counter.calls == ["tell her thursday works", "tell her thursday works but I'll be late"])
        await settle()
        #expect(served.records.map(\.replyID) == [realID])
    }

    @Test("A speculation that is never used writes nothing to Reply Lab")
    func unusedWritesNothing() async {
        let counter = Counter()
        let served = ServedRecords()
        let host = makeHost(counter: counter, served: served)
        #expect(host.startInstructedReplySpeculation(request("tell her thursday works but I'll be late", speculative: true)))
        await settle()
        #expect(counter.calls.count == 1)
        #expect(served.records.isEmpty)
    }

    @Test("Secure Input turning on before the send makes a finished speculation unusable")
    func secureInputBlocksServing() async {
        let counter = Counter()
        let served = ServedRecords()
        let secure = Flag()
        let host = makeHost(counter: counter, served: served, secureInput: secure)
        #expect(host.startInstructedReplySpeculation(request("say yes to the dinner plan", speculative: true)))
        await settle()
        secure.value = true
        let response = await host.handleInstructedReply(request("say yes to the dinner plan"))
        #expect(response.outcome != .suggestion)
        #expect(served.records.isEmpty)
    }

    @Test("At most three speculations between two real requests; a real request resets the count")
    func capPerReply() async {
        let counter = Counter()
        let served = ServedRecords()
        let host = makeHost(counter: counter, served: served)
        for instruction in ["say yes one two", "say yes three four", "say yes five six"] {
            #expect(host.startInstructedReplySpeculation(request(instruction, speculative: true)))
        }
        #expect(!host.startInstructedReplySpeculation(request("say yes seven eight", speculative: true)))
        _ = await host.handleInstructedReply(request("say yes five six"))
        #expect(host.startInstructedReplySpeculation(request("say yes nine ten", speculative: true)))
        await settle()
    }

    @Test("Match keys ignore only whitespace runs and trailing punctuation")
    func keyNormalization() {
        #expect(InstructedReplySpeculations.normalizedInstruction("  tell her   thursday works. ") == "tell her thursday works")
        #expect(InstructedReplySpeculations.normalizedInstruction("say yes!?") == "say yes")
        #expect(InstructedReplySpeculations.normalizedInstruction("say yes, not no") == "say yes, not no")
        let a = InstructedReplySpeculations.key(for: request("tell her thursday works"))
        let b = InstructedReplySpeculations.key(for: request("tell her thursday works.", speculative: true))
        let c = InstructedReplySpeculations.key(for: request("tell him thursday works"))
        #expect(a != nil && a == b)
        #expect(a != c)
    }

    @Test("Wire: speculative is valid only on @@ requests, and never as false")
    func wireValidity() {
        #expect(request("say yes please now", speculative: true).hasValidInstructionForKind)
        let standard = GhostBrainRequest(context: "Hey", app: app, speculative: true)
        #expect(!standard.hasValidInstructionForKind)
        let explicitFalse = GhostBrainRequest(
            context: "", app: app, requestKind: .instructedReply, instruction: "say yes", speculative: false
        )
        #expect(!explicitFalse.hasValidInstructionForKind)
    }
}
