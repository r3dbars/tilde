import Foundation
import Testing
@testable import TildeApp

@Suite("Codex cloud pause client")
struct CodexCloudPauseClientTests {
    @Test("Handshakes once and reuses warm thread across multiple turns")
    func handshakeAndWarmThreadReuse() async throws {
        let clock = ControlledClock(initialNanos: 1_000_000_000)
        let transport = MockCodexTransport { session, launchIndex in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["serverInfo": ["name": "codex"]]])
                case "thread/start":
                    session.emit([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": ["thread": ["id": "thr-warm-\(launchIndex)"]],
                    ])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    clock.advance(milliseconds: 120)
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "item-1", "delta": "reply: "],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "item-1", "delta": input],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/completed",
                        "params": [
                            "threadId": threadId,
                            "turnId": turnId,
                            "item": ["type": "agentMessage", "text": "reply: \(input)"],
                        ],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
                    ])
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        let first = await client.complete(prompt: "first prompt")
        let second = await client.complete(prompt: "second prompt")
        let third = await client.complete(prompt: "third prompt")

        #expect(first.outcome == .completed)
        #expect(first.text == "reply: first prompt")
        #expect(first.firstTokenMilliseconds == 120)
        #expect(first.totalMilliseconds == 120)
        #expect(!first.rotatedThread)

        #expect(second.outcome == .completed)
        #expect(second.text == "reply: second prompt")
        #expect(!second.rotatedThread)

        #expect(third.outcome == .completed)
        #expect(third.text == "reply: third prompt")
        #expect(!third.rotatedThread)

        // Exactly one process launch with the pinned gpt-6.2-sol ultrafast/low flags.
        #expect(transport.launches.count == 1)
        let launch = try #require(transport.launches.first)
        #expect(launch.executablePath == "/mock/bin/codex")
        #expect(launch.arguments == CodexCloudPauseClient.defaultLaunchArguments)

        let session = try #require(transport.sessions.first)
        let methods = session.sentMethods()
        #expect(methods == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "turn/start",
            "turn/start",
        ])

        // Verify initialize clientInfo, thread/start params, and reused threadId across all 3 turns.
        let initMsg = try #require(session.sentMessages(forMethod: "initialize").first)
        let clientInfo = (initMsg["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        #expect(clientInfo?["name"] as? String == "tilde")
        #expect(clientInfo?["version"] as? String == "0.1.0")

        let initializedMsg = try #require(session.sentMessages(forMethod: "initialized").first)
        #expect(initializedMsg["id"] == nil)

        let threadStartMsg = try #require(session.sentMessages(forMethod: "thread/start").first)
        let threadParams = threadStartMsg["params"] as? [String: Any]
        #expect(threadParams?["model"] as? String == "gpt-6.2-sol")
        #expect(threadParams?["cwd"] as? String == "/tmp")
        #expect(threadParams?["approvalPolicy"] as? String == "never")
        #expect(threadParams?["sandbox"] as? String == "read-only")
        #expect(threadParams?["ephemeral"] as? Bool == true)

        let turnMsgs = session.sentMessages(forMethod: "turn/start")
        #expect(turnMsgs.count == 3)
        for msg in turnMsgs {
            let params = msg["params"] as? [String: Any]
            #expect(params?["threadId"] as? String == "thr-warm-1")
            #expect(params?["effort"] as? String == "low")
        }

        await client.stop()
        #expect(session.terminated)
    }

    @Test("Rotates to a fresh thread after maxTurnsPerThread and after maxIdleSeconds")
    func threadRotationByTurnCountAndIdle() async throws {
        let clock = ControlledClock(initialNanos: 1_000_000_000)
        let counter = ThreadCounter()
        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(counter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": "ok:\(threadId)"],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
                    ])
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            maxTurnsPerThread: 2,
            maxIdleSeconds: 600,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        let r1 = await client.complete(prompt: "p1")
        let r2 = await client.complete(prompt: "p2")
        // Third turn exceeds maxTurnsPerThread (2) -> rotates to thr-2.
        let r3 = await client.complete(prompt: "p3")
        // Advance clock 601 seconds -> idle rotation to thr-3.
        clock.advance(seconds: 601)
        let r4 = await client.complete(prompt: "p4")

        #expect(r1.text == "ok:thr-1")
        #expect(!r1.rotatedThread)
        #expect(r2.text == "ok:thr-1")
        #expect(!r2.rotatedThread)
        #expect(r3.text == "ok:thr-2")
        #expect(r3.rotatedThread)
        #expect(r4.text == "ok:thr-3")
        #expect(r4.rotatedThread)

        let session = try #require(transport.sessions.first)
        #expect(session.sentMessages(forMethod: "thread/start").count == 3)
        #expect(transport.launches.count == 1)

        await client.stop()
    }

    @Test("Timeout sends turn/interrupt and prevents late stale output from leaking into the next turn")
    func timeoutInterruptsAndIsolatesStaleOutput() async throws {
        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-1"]]])
                case "turn/start":
                    let turnNumber = session.turnStartCount
                    let turnId = "turn-\(turnNumber)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    if turnNumber == 1 {
                        // Stall Turn 1 so it times out; do NOT emit turn/completed yet.
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-1", "turnId": turnId, "itemId": "i1", "delta": "STALE_PARTIAL"],
                        ])
                    } else {
                        // Emit late stale notifications from turn-1 right before turn-2's real output!
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-1", "turnId": "turn-1", "itemId": "i1", "delta": "STALE_LEAK"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/completed",
                            "params": [
                                "threadId": "thr-1",
                                "turnId": "turn-1",
                                "item": ["type": "agentMessage", "text": "STALE_ITEM"],
                            ],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": "thr-1", "turn": ["id": "turn-1", "status": "completed"]],
                        ])
                        // Now emit turn-2's real output.
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-1", "turnId": turnId, "itemId": "i2", "delta": "fresh reply"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": "thr-1", "turn": ["id": turnId, "status": "completed"]],
                        ])
                    }
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            diagnostics: .disabled
        )

        await client.prewarm()
        let timedOut = await client.complete(prompt: "slow", timeoutNanoseconds: 80_000_000)
        #expect(timedOut.outcome == .timeout)
        #expect(timedOut.text == nil)

        let session = try #require(transport.sessions.first)
        let interrupts = session.sentMessages(forMethod: "turn/interrupt")
        #expect(interrupts.count == 1)
        let interruptParams = interrupts.first?["params"] as? [String: Any]
        #expect(interruptParams?["threadId"] as? String == "thr-1")
        #expect(interruptParams?["turnId"] as? String == "turn-1")

        let next = await client.complete(prompt: "fast", timeoutNanoseconds: 1_000_000_000)
        #expect(next.outcome == .completed)
        #expect(next.text == "fresh reply")

        await client.stop()
    }

    @Test("Task cancellation and superseding send turn/interrupt and isolate outputs")
    func cancellationAndSuperseding() async throws {
        let turn1Started = Signal()
        let turn2Started = Signal()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-1"]]])
                case "turn/start":
                    let turnNumber = session.turnStartCount
                    let turnId = "turn-\(turnNumber)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    if turnNumber == 1 {
                        turn1Started.fire()
                    } else if turnNumber == 2 {
                        turn2Started.fire()
                    } else if turnNumber == 3 {
                        // Emit stale turn-2 output followed by turn-3 real output.
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-1", "turnId": "turn-2", "itemId": "i2", "delta": "OLD_TURN_2"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-1", "turnId": turnId, "itemId": "i3", "delta": "winner turn 3"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": "thr-1", "turn": ["id": turnId, "status": "completed"]],
                        ])
                    }
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            diagnostics: .disabled
        )

        // 1. External task cancellation on Turn 1.
        let cancelledTask = Task {
            await client.complete(prompt: "cancel me", timeoutNanoseconds: 5_000_000_000)
        }
        await turn1Started.wait()
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult.outcome == .cancelled)
        #expect(cancelledResult.text == nil)

        // 2. Supersede Turn 2 with Turn 3.
        let supersededTask = Task {
            await client.complete(prompt: "old request", timeoutNanoseconds: 5_000_000_000)
        }
        await turn2Started.wait()
        let winnerResult = await client.complete(prompt: "new request", timeoutNanoseconds: 2_000_000_000)
        let supersededResult = await supersededTask.value

        #expect(supersededResult.outcome == .superseded)
        #expect(supersededResult.text == nil)
        #expect(winnerResult.outcome == .completed)
        #expect(winnerResult.text == "winner turn 3")

        let session = try #require(transport.sessions.first)
        let interruptedTurnIds = session.sentMessages(forMethod: "turn/interrupt")
            .compactMap { ($0["params"] as? [String: Any])?["turnId"] as? String }
        #expect(interruptedTurnIds.contains("turn-1"))
        #expect(interruptedTurnIds.contains("turn-2"))

        await client.stop()
    }

    @Test("Recovers from a single process crash, applies backoff on repeated crashes, and stops cleanly")
    func crashRecoveryBackoffAndStop() async throws {
        let clock = ControlledClock(initialNanos: 10_000_000_000)
        let transport = MockCodexTransport { session, launchIndex in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-\(launchIndex)"]]])
                case "turn/start":
                    if launchIndex == 1 {
                        // Crash mid-turn on first launch!
                        session.simulateCrash()
                    } else if launchIndex == 2 {
                        // Second launch recovers cleanly.
                        let turnId = "turn-recovered"
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-2", "turnId": turnId, "itemId": "i1", "delta": "recovered!"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": "thr-2", "turn": ["id": turnId, "status": "completed"]],
                        ])
                    } else {
                        // Subsequent launches always crash -> should trip backoff.
                        session.simulateCrash()
                    }
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            baseCrashBackoffNanoseconds: 5_000_000_000,
            maxCrashBackoffNanoseconds: 60_000_000_000,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        // First call crashes on launch 1, auto-recovers on launch 2!
        let recovered = await client.complete(prompt: "hello")
        #expect(recovered.outcome == .completed)
        #expect(recovered.text == "recovered!")
        #expect(transport.launches.count == 2)
        #expect(await client.availabilityStatus() == .ready)

        // Tear down healthy launch 2 so launch 3+ always crash.
        await client.stop()
        #expect(transport.sessions[1].terminated)

        // Now launch 3 crashes, one-shot recovery on launch 4 also crashes -> enters backoff.
        let failed = await client.complete(prompt: "boom")
        #expect(failed.outcome == .unavailable)
        #expect(failed.text == nil)
        #expect(transport.launches.count == 4)
        #expect(await client.availabilityStatus() == .unavailable)

        // While inside backoff window, repeated calls do NOT spawn new processes (no spin-loop!).
        let backedOff = await client.complete(prompt: "still backed off")
        #expect(backedOff.outcome == .unavailable)
        #expect(transport.launches.count == 4)
    }

    @Test("Never spawns when OFF and fails closed as cliMissing when binary is absent")
    func zeroProcessWhenOffAndCliMissing() async {
        let enabledFlag = ToggleFlag(false)
        let transport = MockCodexTransport { _, _ in }

        let disabledClient = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { enabledFlag.value },
            diagnostics: .disabled
        )

        #expect(await disabledClient.availabilityStatus() == .off)
        await disabledClient.prewarm()
        let offResult = await disabledClient.complete(prompt: "should not launch")
        #expect(offResult.outcome == .off)
        #expect(offResult.text == nil)
        #expect(transport.launches.isEmpty)

        let missingCLIClient = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { nil },
            isEnabledProvider: { true },
            diagnostics: .disabled
        )

        #expect(await missingCLIClient.availabilityStatus() == .cliMissing)
        await missingCLIClient.prewarm()
        let missingResult = await missingCLIClient.complete(prompt: "no cli")
        #expect(missingResult.outcome == .cliMissing)
        #expect(missingResult.text == nil)
        #expect(transport.launches.isEmpty)
    }

    @Test("Diagnostics log records cloud-pause-timing without leaking prompt or completion text")
    func diagnosticsArePrivacySafe() async throws {
        let tempDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tilde-codex-diag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logURL = tempDir.appendingPathComponent("diagnostics.log")
        let diagnostics = DiagnosticsLog(logURL: logURL, enabled: true)

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-1"]]])
                case "turn/start":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "t1"]]])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": "thr-1", "turnId": "t1", "itemId": "i1", "delta": "SECRET_REPLY_CANARY_999"],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": ["threadId": "thr-1", "turn": ["id": "t1", "status": "completed"]],
                    ])
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            diagnostics: diagnostics
        )

        let result = await client.complete(prompt: "SECRET_PROMPT_CANARY_777")
        #expect(result.text == "SECRET_REPLY_CANARY_999")
        diagnostics.flush()

        let logged = try String(contentsOf: logURL, encoding: .utf8)
        #expect(logged.contains("cloud-pause-timing"))
        #expect(logged.contains("outcome=completed"))
        #expect(logged.contains("rotatedThread=false"))
        #expect(logged.contains("firstTokenMilliseconds="))
        #expect(logged.contains("totalMilliseconds="))
        #expect(!logged.contains("SECRET_PROMPT_CANARY_777"))
        #expect(!logged.contains("SECRET_REPLY_CANARY_999"))
        #expect(!logged.contains("thr-1"))

        await client.stop()
    }
}

// MARK: - Deterministic Test Doubles

private final class ControlledClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentNanos: UInt64

    init(initialNanos: UInt64) {
        self.currentNanos = initialNanos
    }

    var now: UInt64 {
        lock.withLock { currentNanos }
    }

    func advance(milliseconds: UInt64) {
        lock.withLock { currentNanos &+= milliseconds * 1_000_000 }
    }

    func advance(seconds: UInt64) {
        lock.withLock { currentNanos &+= seconds * 1_000_000_000 }
    }
}

private final class ThreadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class ToggleFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool

    init(_ initial: Bool) { self.flag = initial }

    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

private final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            fired = true
            let w = waiters
            waiters.removeAll()
            return w
        }
        toResume.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyFired: Bool = lock.withLock {
                if fired { return true }
                waiters.append(continuation)
                return false
            }
            if alreadyFired {
                continuation.resume()
            }
        }
    }
}

private final class MockCodexTransport: CodexProcessTransport, @unchecked Sendable {
    struct LaunchRecord: Sendable {
        let executablePath: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var _launches: [LaunchRecord] = []
    private var _sessions: [MockCodexSession] = []
    private let configure: @Sendable (MockCodexSession, Int) -> Void

    init(configure: @escaping @Sendable (MockCodexSession, Int) -> Void) {
        self.configure = configure
    }

    var launches: [LaunchRecord] { lock.withLock { _launches } }
    var sessions: [MockCodexSession] { lock.withLock { _sessions } }

    func launch(executablePath: String, arguments: [String]) async throws -> any CodexProcessSession {
        let (session, index): (MockCodexSession, Int) = lock.withLock {
            let idx = _launches.count + 1
            _launches.append(LaunchRecord(executablePath: executablePath, arguments: arguments))
            let s = MockCodexSession()
            _sessions.append(s)
            return (s, idx)
        }
        configure(session, index)
        return session
    }
}

private final class MockCodexSession: CodexProcessSession, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var _running = true
    private var _terminated = false
    private var _sent: [[String: Any]] = []
    private var _turnStarts = 0
    private var _onMessage: (@Sendable (MockCodexSession, [String: Any]) -> Void)?

    var onMessage: (@Sendable (MockCodexSession, [String: Any]) -> Void)? {
        get { lock.withLock { _onMessage } }
        set { lock.withLock { _onMessage = newValue } }
    }

    var isRunning: Bool { lock.withLock { _running } }
    var terminated: Bool { lock.withLock { _terminated } }
    var turnStartCount: Int { lock.withLock { _turnStarts } }

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.incomingLines = stream
        self.continuation = continuation
    }

    func sendLine(_ line: Data) async throws {
        let handler: (@Sendable (MockCodexSession, [String: Any]) -> Void)?
        let parsed: [String: Any]
        guard let object = try? JSONSerialization.jsonObject(with: line, options: []) as? [String: Any] else {
            throw CodexProcessTransportError.writeFailed
        }
        parsed = object

        let canSend: Bool = lock.withLock {
            guard _running else { return false }
            _sent.append(parsed)
            if parsed["method"] as? String == "turn/start" {
                _turnStarts += 1
            }
            return true
        }
        guard canSend else {
            throw CodexProcessTransportError.sessionClosed
        }
        handler = lock.withLock { _onMessage }
        handler?(self, parsed)
    }

    func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        continuation.yield(data)
    }

    func simulateCrash() {
        lock.withLock { _running = false }
        continuation.finish()
    }

    func terminate() async {
        lock.withLock {
            _running = false
            _terminated = true
        }
        continuation.finish()
    }

    func sentMethods() -> [String] {
        lock.withLock { _sent.compactMap { $0["method"] as? String } }
    }

    func sentMessages(forMethod method: String) -> [[String: Any]] {
        lock.withLock { _sent.filter { ($0["method"] as? String) == method } }
    }
}
