import Darwin
import Foundation
import Testing
@testable import TildeApp

@Suite("Codex cloud pause client")
struct CodexCloudPauseClientTests {
    @Test("Prewarms once and creates a fresh ephemeral thread per completion turn with locked-down params")
    func prewarmAndFreshThreadPerTurn() async throws {
        let env = try IsolatedTestEnv()
        let clock = ControlledClock(initialNanos: 1_000_000_000)
        let threadCounter = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["serverInfo": ["name": "codex"]]])
                case "thread/start":
                    let tid = "thr-fresh-\(threadCounter.next())"
                    session.emit([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": ["thread": ["id": tid]],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            enableStandbyPriming: false,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        // Prewarm boots and completes initialize/initialized handshake without starting a thread.
        await client.prewarm()
        #expect(transport.launches.count == 1)
        let session = try #require(transport.sessions.first)
        #expect(session.sentMethods() == ["initialize", "initialized"])

        // Two consecutive turns reuse the warm process but each gets its own distinct ephemeral threadId.
        let first = await client.complete(prompt: "first prompt")
        let second = await client.complete(prompt: "second prompt")

        #expect(first.outcome == .completed)
        #expect(first.text == "reply: first prompt")
        #expect(first.firstTokenMilliseconds == 120)
        #expect(first.totalMilliseconds == 120)
        #expect(first.rotatedThread)

        #expect(second.outcome == .completed)
        #expect(second.text == "reply: second prompt")
        #expect(second.rotatedThread)

        #expect(transport.launches.count == 1)
        let launch = try #require(transport.launches.first)
        #expect(launch.executablePath == "/mock/bin/codex")
        #expect(launch.arguments == CodexCloudPauseClient.defaultLaunchArguments)
        #expect(launch.currentDirectoryURL == env.codexCwdURL)
        #expect(launch.environment["CODEX_HOME"] == env.codexHomeURL.path)

        #expect(session.sentMethods() == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "thread/unsubscribe",
            "thread/start",
            "turn/start",
            "thread/unsubscribe",
        ])

        let unsubscribes = session.sentMessages(forMethod: "thread/unsubscribe")
        #expect(unsubscribes.count == 2)
        #expect((unsubscribes[0]["params"] as? [String: Any])?["threadId"] as? String == "thr-fresh-1")
        #expect((unsubscribes[1]["params"] as? [String: Any])?["threadId"] as? String == "thr-fresh-2")

        let initMsg = try #require(session.sentMessages(forMethod: "initialize").first)
        let clientInfo = (initMsg["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        #expect(clientInfo?["name"] as? String == "tilde")
        #expect(clientInfo?["version"] as? String == "0.1.0")

        let initializedMsg = try #require(session.sentMessages(forMethod: "initialized").first)
        #expect(initializedMsg["id"] == nil)

        // Verify locked-down thread/start parameters.
        let threadStarts = session.sentMessages(forMethod: "thread/start")
        #expect(threadStarts.count == 2)
        for threadStartMsg in threadStarts {
            let params = threadStartMsg["params"] as? [String: Any]
            #expect(params?["model"] as? String == "gpt-6.2-sol")
            #expect(params?["serviceTier"] as? String == "ultrafast")
            #expect(params?["cwd"] as? String == env.codexCwdURL.path)
            #expect(params?["approvalPolicy"] as? String == "on-request")
            #expect(params?["sandbox"] as? String == "read-only")
            #expect(params?["ephemeral"] as? Bool == true)
            #expect(params?["baseInstructions"] as? String == CodexCloudPauseClient.defaultBaseInstructions)
        }

        // Verify distinct thread IDs across the two consecutive turns (zero cross-app bleed).
        let turnMsgs = session.sentMessages(forMethod: "turn/start")
        #expect(turnMsgs.count == 2)
        let turn1Thread = (turnMsgs[0]["params"] as? [String: Any])?["threadId"] as? String
        let turn2Thread = (turnMsgs[1]["params"] as? [String: Any])?["threadId"] as? String
        #expect(turn1Thread == "thr-fresh-1")
        #expect(turn2Thread == "thr-fresh-2")
        #expect(turn1Thread != turn2Thread)
        #expect((turnMsgs[0]["params"] as? [String: Any])?["effort"] as? String == "low")

        await client.stop()
        #expect(session.terminated)
    }

    @Test("Prepares isolated 0700 CODEX_HOME/cwd, 0600 locked-down config.toml, auth symlink, and fails closed without auth.json")
    func isolatedCodexHomeConfigAndAuthGate() async throws {
        let env = try IsolatedTestEnv(createAuthFile: false)
        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                if method == "initialize" {
                    session.emit(["jsonrpc": "2.0", "id": msg["id"] as Any, "result": [:]])
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        // Missing auth.json -> fails gracefully with .unavailable and NEVER launches codex.
        #expect(await client.availabilityStatus() == .unavailable)
        let noAuth = await client.complete(prompt: "hello")
        #expect(noAuth.outcome == .unavailable)
        #expect(transport.launches.isEmpty)

        // Create auth.json (never read/logged) and prewarm -> creates isolated 0700 dirs + 0600 config + symlink.
        try env.createAuthFile()
        #expect(await client.availabilityStatus() == .ready)
        await client.prewarm()
        #expect(transport.launches.count == 1)

        let launch = try #require(transport.launches.first)
        #expect(launch.environment["CODEX_HOME"] == env.codexHomeURL.path)
        #expect(launch.currentDirectoryURL == env.codexCwdURL)

        let homeAttrs = try FileManager.default.attributesOfItem(atPath: env.codexHomeURL.path)
        let cwdAttrs = try FileManager.default.attributesOfItem(atPath: env.codexCwdURL.path)
        #expect((homeAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((cwdAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        let authLinkPath = env.codexHomeURL.appendingPathComponent("auth.json").path
        let symlinkDest = try FileManager.default.destinationOfSymbolicLink(atPath: authLinkPath)
        #expect(symlinkDest == env.authSourceURL.path)

        let configURL = env.codexHomeURL.appendingPathComponent("config.toml")
        let configAttrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        #expect((configAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let configText = try String(contentsOf: configURL, encoding: .utf8)
        #expect(!configText.contains("mcp_servers"))
        #expect(configText.contains(#"model = "gpt-6.2-sol""#))
        #expect(configText.contains(#"service_tier = "ultrafast""#))
        #expect(configText.contains(#"model_reasoning_effort = "low""#))
        #expect(configText.contains("project_doc_max_bytes = 0"))
        #expect(configText.contains(#"web_search = "disabled""#))
        #expect(configText.contains("[history]"))
        #expect(configText.contains(#"persistence = "none""#))
        #expect(configText.contains("[tools]"))
        #expect(configText.contains("[features]"))
        #expect(configText.contains("shell_tool = false"))
        #expect(configText.contains("unified_exec = false"))
        #expect(configText.contains("apps = false"))
        #expect(configText.contains("computer_use = false"))
        #expect(configText.contains("browser_use = false"))
        #expect(configText.contains("memories = false"))
        #expect(configText.contains("hooks = false"))
        #expect(configText.contains("shell_snapshot = false"))
        #expect(configText.contains("multi_agent = false"))
        #expect(configText.contains("plugins = false"))
        #expect(configText.contains("remote_plugin = false"))
        #expect(configText.contains("goals = false"))
        #expect(configText.contains("skill_mcp_dependency_install = false"))
        #expect(configText.contains("daemon_auto_start = false"))

        await client.stop()
    }

    @Test("Rejects JSON-RPC server requests (id + method) immediately with -32601 preserving numeric vs string id")
    func rejectsServerRequestsImmediately() async throws {
        let env = try IsolatedTestEnv()
        let numericRejectionReceived = Signal()
        let stringRejectionReceived = Signal()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                if let method = msg["method"] as? String {
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "thread/start":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-1"]]])
                    case "turn/start":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "turn-1"]]])
                        // Server sends TWO requests (numeric id and string id) mid-turn:
                        // approval prompt + elicitation. Both MUST be rejected with -32601
                        // and the turn must still finish once the server gets both rejections.
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": 77,
                            "method": "item/commandExecution/requestApproval",
                            "params": ["command": "rm -rf /"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": "req-elicitation-9",
                            "method": "item/tool/requestUserInput",
                            "params": ["prompt": "enter password"],
                        ])
                    default:
                        break
                    }
                } else if let err = msg["error"] as? [String: Any], (err["code"] as? Int) == -32601 {
                    if let numId = msg["id"] as? Int, numId == 77 {
                        numericRejectionReceived.fire()
                    } else if let strId = msg["id"] as? String, strId == "req-elicitation-9" {
                        stringRejectionReceived.fire()
                        // Once both rejections arrive, finish the turn cleanly.
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": "thr-1", "turnId": "turn-1", "itemId": "i1", "delta": "safe text"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": "thr-1", "turn": ["id": "turn-1", "status": "completed"]],
                        ])
                    }
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        let result = await client.complete(prompt: "hello", timeoutNanoseconds: 2_000_000_000)
        await numericRejectionReceived.wait()
        await stringRejectionReceived.wait()

        #expect(result.outcome == .completed)
        #expect(result.text == "safe text")

        let session = try #require(transport.sessions.first)
        let rawErrorResponses = session.sentRawMessages().filter { $0["error"] != nil }
        #expect(rawErrorResponses.count == 2)

        let numericResp = try #require(rawErrorResponses.first { ($0["id"] as? Int) == 77 })
        let numericErr = numericResp["error"] as? [String: Any]
        #expect(numericErr?["code"] as? Int == -32601)
        #expect(numericErr?["message"] as? String == "Server requests are disabled")

        let stringResp = try #require(rawErrorResponses.first { ($0["id"] as? String) == "req-elicitation-9" })
        let stringErr = stringResp["error"] as? [String: Any]
        #expect(stringErr?["code"] as? Int == -32601)
        #expect(stringErr?["message"] as? String == "Server requests are disabled")

        await client.stop()
    }

    @Test("Late turn/start response after abort immediately sends turn/interrupt then thread/unsubscribe")
    func lateTurnStartResponseAfterAbortSendsInterrupt() async throws {
        let env = try IsolatedTestEnv()
        let heldTurnStartId = ValueBox<Int64?>(nil)
        let lateInterruptReceived = Signal()
        let lateUnsubscribeReceived = Signal()
        let threadCounter = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    if session.turnStartCount == 1 {
                        // Hold back the turn/start response so Turn 1 times out with turnId == nil!
                        if let intId = id as? Int {
                            heldTurnStartId.value = Int64(intId)
                        } else if let int64Id = id as? Int64 {
                            heldTurnStartId.value = int64Id
                        }
                    } else {
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let threadId = params["threadId"] as? String ?? ""
                        let turnId = "turn-fresh-2"
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": turnId, "itemId": "i2", "delta": "clean"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
                        ])
                    }
                case "turn/interrupt":
                    let params = msg["params"] as? [String: Any]
                    if params?["turnId"] as? String == "turn-late-1" {
                        lateInterruptReceived.fire()
                    }
                case "thread/unsubscribe":
                    let params = msg["params"] as? [String: Any]
                    if params?["threadId"] as? String == "thr-1" {
                        lateUnsubscribeReceived.fire()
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        await client.prewarm()
        let timedOut = await client.complete(prompt: "slow", timeoutNanoseconds: 60_000_000)
        #expect(timedOut.outcome == .timeout)

        let session = try #require(transport.sessions.first)
        // Before the late response arrives, no turn/interrupt or thread/unsubscribe could be sent yet because turnId was unknown.
        #expect(session.sentMessages(forMethod: "turn/interrupt").isEmpty)
        #expect(session.sentMessages(forMethod: "thread/unsubscribe").isEmpty)

        // Now deliver the late turn/start response for Turn 1!
        let reqId = try #require(heldTurnStartId.value)
        session.emit([
            "jsonrpc": "2.0",
            "id": reqId,
            "result": ["turn": ["id": "turn-late-1"]],
        ])

        await lateInterruptReceived.wait()
        await lateUnsubscribeReceived.wait()
        let interrupts = session.sentMessages(forMethod: "turn/interrupt")
        #expect(interrupts.count == 1)
        let interruptParams = interrupts.first?["params"] as? [String: Any]
        #expect(interruptParams?["threadId"] as? String == "thr-1")
        #expect(interruptParams?["turnId"] as? String == "turn-late-1")

        #expect(session.sentMethods() == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "turn/interrupt",
            "thread/unsubscribe",
        ])

        // Subsequent turn still succeeds cleanly and unsubscribes thr-2.
        let next = await client.complete(prompt: "fast", timeoutNanoseconds: 2_000_000_000)
        #expect(next.outcome == .completed)
        #expect(next.text == "clean")
        #expect(session.sentMethods() == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "turn/interrupt",
            "thread/unsubscribe",
            "thread/start",
            "turn/start",
            "thread/unsubscribe",
        ])

        await client.stop()
    }

    @Test("Timeout sends turn/interrupt and prevents late stale output from leaking into the next turn")
    func timeoutInterruptsAndIsolatesStaleOutput() async throws {
        let env = try IsolatedTestEnv()
        let threadCounter = Counter()
        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": ["thread": ["id": "thr-\(threadCounter.next())"]],
                    ])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let turnNumber = session.turnStartCount
                    let turnId = "turn-\(turnNumber)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    if turnNumber == 1 {
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": "STALE_PARTIAL"],
                        ])
                    } else {
                        // Emit late stale notifications from turn-1 right before turn-2's real output.
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": "turn-1", "itemId": "i1", "delta": "STALE_LEAK"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/completed",
                            "params": [
                                "threadId": threadId,
                                "turnId": "turn-1",
                                "item": ["type": "agentMessage", "text": "STALE_ITEM"],
                            ],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": "turn-1", "status": "completed"]],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": turnId, "itemId": "i2", "delta": "fresh reply"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            enableStandbyPriming: false,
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

        #expect(session.sentMethods() == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "turn/interrupt",
            "thread/unsubscribe",
            "thread/start",
            "turn/start",
            "thread/unsubscribe",
        ])
        let unsubscribedThreadIds = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubscribedThreadIds == ["thr-1", "thr-2"])

        await client.stop()
    }

    @Test("Task cancellation and superseding send turn/interrupt and isolate outputs")
    func cancellationAndSuperseding() async throws {
        let env = try IsolatedTestEnv()
        let turn1Started = Signal()
        let turn2Started = Signal()
        let threadCounter = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": ["thread": ["id": "thr-\(threadCounter.next())"]],
                    ])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let turnNumber = session.turnStartCount
                    let turnId = "turn-\(turnNumber)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    if turnNumber == 1 {
                        turn1Started.fire()
                    } else if turnNumber == 2 {
                        turn2Started.fire()
                    } else if turnNumber == 3 {
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": "turn-2", "itemId": "i2", "delta": "OLD_TURN_2"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": turnId, "itemId": "i3", "delta": "winner turn 3"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        let cancelledTask = Task {
            await client.complete(prompt: "cancel me", timeoutNanoseconds: 5_000_000_000)
        }
        await turn1Started.wait()
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult.outcome == .cancelled)
        #expect(cancelledResult.text == nil)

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
        #expect(interruptedTurnIds == ["turn-1", "turn-2"])

        #expect(session.sentMethods() == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "turn/interrupt",
            "thread/unsubscribe",
            "thread/start",
            "turn/start",
            "turn/interrupt",
            "thread/unsubscribe",
            "thread/start",
            "turn/start",
            "thread/unsubscribe",
        ])
        let unsubscribedThreadIds = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubscribedThreadIds == ["thr-1", "thr-2", "thr-3"])

        await client.stop()
    }

    @Test("Repeated boot-succeeds-then-turn-crashes grows backoff exponentially (1x -> 2x -> 4x) and resets only on healthy turn")
    func exponentialCrashBackoffAcrossBootSuccessAndTurnCrash() async throws {
        let env = try IsolatedTestEnv()
        let clock = ControlledClock(initialNanos: 10_000_000_000)
        let allowSuccess = ToggleFlag(false)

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
                    if allowSuccess.value {
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let threadId = params["threadId"] as? String ?? ""
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "turn-ok"]]])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": "turn-ok", "itemId": "i1", "delta": "healthy"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": "turn-ok", "status": "completed"]],
                        ])
                    } else {
                        // Boot and thread/start succeeded, then the child crashes mid-turn!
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            baseCrashBackoffNanoseconds: 2_000_000_000, // 2s base
            maxCrashBackoffNanoseconds: 60_000_000_000,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        // Failure 1 (launches 1 & 2 crash mid-turn) -> 1x base = 2s backoff.
        let fail1 = await client.complete(prompt: "p1")
        #expect(fail1.outcome == .unavailable)
        #expect(transport.launches.count == 2)
        #expect(transport.sessions[0].terminated)
        #expect(transport.sessions[1].terminated)

        clock.advance(milliseconds: 1_900)
        #expect((await client.complete(prompt: "still in 2s")).outcome == .unavailable)
        #expect(transport.launches.count == 2)

        // Advance past 2s -> Failure 2 (launches 3 & 4 boot cleanly, then crash mid-turn) -> 2x base = 4s backoff!
        clock.advance(milliseconds: 200)
        let fail2 = await client.complete(prompt: "p2")
        #expect(fail2.outcome == .unavailable)
        #expect(transport.launches.count == 4)

        // At +2.5s (would have expired if performBoot had reset backoff to 2s!), must STILL be backed off.
        clock.advance(milliseconds: 2_500)
        #expect((await client.complete(prompt: "still in 4s")).outcome == .unavailable)
        #expect(transport.launches.count == 4)

        // At +3.9s, still backed off.
        clock.advance(milliseconds: 1_400)
        #expect((await client.complete(prompt: "still in 4s late")).outcome == .unavailable)
        #expect(transport.launches.count == 4)

        // Advance past 4s -> Failure 3 (launches 5 & 6 boot cleanly, then crash mid-turn) -> 4x base = 8s backoff!
        clock.advance(milliseconds: 200)
        let fail3 = await client.complete(prompt: "p3")
        #expect(fail3.outcome == .unavailable)
        #expect(transport.launches.count == 6)

        // At +4.5s (would have expired if stuck at 4s!), must STILL be backed off.
        clock.advance(milliseconds: 4_500)
        #expect((await client.complete(prompt: "still in 8s")).outcome == .unavailable)
        #expect(transport.launches.count == 6)

        // Advance past 8s and allow turn to complete -> resets backoff counter back to 0!
        clock.advance(milliseconds: 3_600)
        allowSuccess.value = true
        let ok = await client.complete(prompt: "p4")
        #expect(ok.outcome == .completed)
        #expect(ok.text == "healthy")
        #expect(transport.launches.count == 7)

        await client.stop()
    }

    @Test("Intentional stop() during in-flight launch terminates orphan session and does not record crash backoff")
    func bootStopOrphanRaceAndNoBackoffPenalty() async throws {
        let env = try IsolatedTestEnv()
        let launchEntered = Signal()
        let releaseLaunch = Signal()
        let clock = ControlledClock(initialNanos: 1_000_000_000)

        let transport = MockCodexTransport(
            onLaunchSuspend: { launchIndex in
                if launchIndex == 1 {
                    launchEntered.fire()
                    await releaseLaunch.wait()
                }
            },
            configure: { session, launchIndex in
                session.onMessage = { session, msg in
                    guard let method = msg["method"] as? String else { return }
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "thread/start":
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": id as Any,
                            "result": ["thread": ["id": "thr-after-stop-\(launchIndex)"]],
                        ])
                    case "turn/start":
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let threadId = params["threadId"] as? String ?? ""
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "turn-ok"]]])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": "turn-ok", "itemId": "i1", "delta": "recovered"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": "turn-ok", "status": "completed"]],
                        ])
                    default:
                        break
                    }
                }
            }
        )

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            baseCrashBackoffNanoseconds: 10_000_000_000,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        let prewarmTask = Task {
            await client.prewarm()
        }
        await launchEntered.wait()

        // Call stop() while transport.launch is still suspended in flight!
        await client.stop()

        // Now let the in-flight launch return its session -> MUST be terminated immediately (no orphan).
        releaseLaunch.fire()
        await prewarmTask.value

        #expect(transport.launches.count == 1)
        #expect(transport.sessions.count == 1)
        #expect(transport.sessions[0].terminated)

        // Intentional stop must NOT have triggered crash backoff: without advancing
        // the clock (despite a 10s base backoff), the next completion must launch
        // and complete immediately.
        #expect(await client.availabilityStatus() == .ready)
        let next = await client.complete(prompt: "after stop")
        #expect(next.outcome == .completed)
        #expect(next.text == "recovered")
        #expect(transport.launches.count == 2)
        #expect(transport.sessions.count == 2)
        #expect(!transport.sessions[1].terminated)

        await client.stop()
    }

    @Test("Toggling isEnabledProvider() off immediately stops warm child on complete() and prewarm()")
    func toggleOffImmediatelyStopsWarmChild() async throws {
        let env = try IsolatedTestEnv()
        let enabled = ToggleFlag(true)
        let threadCounter = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-\(threadCounter.next())"]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "t1"]]])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": "t1", "itemId": "i1", "delta": "hi"],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": ["threadId": threadId, "turn": ["id": "t1", "status": "completed"]],
                    ])
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { enabled.value },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        // 1. Complete while enabled -> warm child is alive.
        let first = await client.complete(prompt: "hello")
        #expect(first.outcome == .completed)
        let session1 = try #require(transport.sessions.first)
        #expect(!session1.terminated)

        // Flip OFF -> complete() must immediately stop the warm child before returning .off.
        enabled.value = false
        let offResult = await client.complete(prompt: "should stop child")
        #expect(offResult.outcome == .off)
        #expect(session1.terminated)

        // 2. Re-enable, prewarm -> warm child 2 is alive; flip OFF -> prewarm() must stop it too.
        enabled.value = true
        await client.prewarm()
        #expect(transport.sessions.count == 2)
        let session2 = transport.sessions[1]
        #expect(!session2.terminated)

        enabled.value = false
        await client.prewarm()
        #expect(session2.terminated)
    }

    @Test("Never spawns when OFF and fails closed as cliMissing when binary is absent")
    func zeroProcessWhenOffAndCliMissing() async throws {
        let env = try IsolatedTestEnv()
        let enabledFlag = ToggleFlag(false)
        let transport = MockCodexTransport { _, _ in }

        let disabledClient = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { enabledFlag.value },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        #expect(await missingCLIClient.availabilityStatus() == .cliMissing)
        await missingCLIClient.prewarm()
        let missingResult = await missingCLIClient.complete(prompt: "no cli")
        #expect(missingResult.outcome == .cliMissing)
        #expect(missingResult.text == nil)
        #expect(transport.launches.isEmpty)
    }

    @Test("JSONL framer and real POSIX ProcessCodexTransport reassemble split multi-byte UTF-8 lines and terminate on EOF")
    func chunkedUTF8FramingAndRealProcessEOF() async throws {
        // 1. Pure byte-by-byte split across multi-byte UTF-8 (emoji + CJK + accented) and CRLF/LF.
        var framer = JSONLineFramer()
        let line1 = #"{"text":"café 🚀 日本語"}"#
        let line2 = #"{"text":"second line"}"#
        let combined = Data((line1 + "\r\n\n" + line2 + "\n").utf8)

        var collected: [Data] = []
        // Feed 1 byte at a time so every multi-byte UTF-8 sequence is split across calls.
        for byte in combined {
            collected.append(contentsOf: framer.append(Data([byte])))
        }
        #expect(collected.count == 2)
        #expect(String(data: collected[0], encoding: .utf8) == line1)
        #expect(String(data: collected[1], encoding: .utf8) == line2)

        // 2. Real ProcessCodexTransport + DispatchSourceRead + POSIX read(2) with split UTF-8 writes
        //    and a child that closes stdout without exiting (must be terminated cleanly, not orphaned).
        let env = try IsolatedTestEnv()
        try FileManager.default.createDirectory(at: env.codexCwdURL, withIntermediateDirectories: true)
        let realTransport = ProcessCodexTransport()
        // Emit the UTF-8 rocket emoji (\xf0\x9f\x9a\x80) split across two separate stdout writes,
        // then close stdout and sleep so we verify EOF-triggered child termination.
        let script = """
        printf '{"emoji":"\\360\\237'
        sleep 0.05
        printf '\\232\\200"}\\n'
        exec 1>&-
        sleep 30
        """
        let session = try await realTransport.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", script],
            currentDirectoryURL: env.codexCwdURL,
            environment: ["PATH": "/usr/bin:/bin"]
        )

        var received: [String] = []
        for await lineData in session.incomingLines {
            if let text = String(data: lineData, encoding: .utf8) {
                received.append(text)
            }
        }
        #expect(received == [#"{"emoji":"🚀"}"#])
        await session.terminate()
        #expect(!session.isRunning)
    }

    @Test("Diagnostics log records cloud-pause-timing without leaking prompt or completion text")
    func diagnosticsArePrivacySafe() async throws {
        let env = try IsolatedTestEnv()
        let logURL = env.rootURL.appendingPathComponent("diagnostics.log")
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: diagnostics
        )

        let result = await client.complete(prompt: "SECRET_PROMPT_CANARY_777")
        #expect(result.text == "SECRET_REPLY_CANARY_999")
        diagnostics.flush()

        let logged = try String(contentsOf: logURL, encoding: .utf8)
        #expect(logged.contains("cloud-pause-timing"))
        #expect(logged.contains("outcome=completed"))
        #expect(logged.contains("rotatedThread=true"))
        #expect(logged.contains("firstTokenMilliseconds="))
        #expect(logged.contains("totalMilliseconds="))
        #expect(!logged.contains("SECRET_PROMPT_CANARY_777"))
        #expect(!logged.contains("SECRET_REPLY_CANARY_999"))
        #expect(!logged.contains("thr-1"))

        await client.stop()
    }

    @Test("Late thread/start response after abort and threads cancelled/disabled before turn/start both send thread/unsubscribe")
    func lateThreadStartAfterAbortAndPreTurnDisabledUnsubscribe() async throws {
        let env = try IsolatedTestEnv()
        let enabled = ToggleFlag(true)
        let heldThreadStartId = ValueBox<Int64?>(nil)
        let lateUnsubscribeReceived = Signal()
        let threadStartCalls = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let callIndex = threadStartCalls.next()
                    if callIndex == 1 {
                        // Hold back the first thread/start response so it times out.
                        if let intId = id as? Int {
                            heldThreadStartId.value = Int64(intId)
                        } else if let int64Id = id as? Int64 {
                            heldThreadStartId.value = int64Id
                        }
                    } else if callIndex == 2 {
                        // Disable the client right as thread/start responds, before turn/start can be sent!
                        enabled.value = false
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": id as Any,
                            "result": ["thread": ["id": "thr-disabled-before-turn"]],
                        ])
                    }
                case "thread/unsubscribe":
                    let params = msg["params"] as? [String: Any]
                    if params?["threadId"] as? String == "thr-late-after-abort" {
                        lateUnsubscribeReceived.fire()
                    }
                default:
                    break
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { enabled.value },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        // 1. First thread/start times out before responding.
        await client.prewarm()
        let timedOut = await client.complete(prompt: "slow thread start", timeoutNanoseconds: 60_000_000)
        #expect(timedOut.outcome == .timeout)

        let session = try #require(transport.sessions.first)
        #expect(session.sentMessages(forMethod: "thread/unsubscribe").isEmpty)

        // Deliver late thread/start response -> client must immediately send thread/unsubscribe.
        let lateReqId = try #require(heldThreadStartId.value)
        session.emit([
            "jsonrpc": "2.0",
            "id": lateReqId,
            "result": ["thread": ["id": "thr-late-after-abort"]],
        ])
        await lateUnsubscribeReceived.wait()

        // 2. Second thread/start succeeds, but client is disabled before turn/start -> must unsubscribe and never send turn/start.
        let disabledResult = await client.complete(prompt: "disabled mid-flight", timeoutNanoseconds: 2_000_000_000)
        #expect(disabledResult.outcome == .off)
        #expect(session.sentMessages(forMethod: "turn/start").isEmpty)
        let unsubscribedIds = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubscribedIds == ["thr-late-after-abort", "thr-disabled-before-turn"])
        #expect(session.terminated)
    }

    @Test("Reaching maxThreadsPerSession cleanly recycles the child process on the next turn without backoff")
    func maxThreadsPerSessionRecyclesChildProcess() async throws {
        let env = try IsolatedTestEnv()
        let clock = ControlledClock(initialNanos: 1_000_000_000)
        let threadCounter = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": "ok-\(threadId)"],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            baseCrashBackoffNanoseconds: 10_000_000_000,
            maxThreadsPerSession: 3,
            enableStandbyPriming: false,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        let r1 = await client.complete(prompt: "p1")
        let r2 = await client.complete(prompt: "p2")
        #expect(r1.outcome == .completed)
        #expect(r2.outcome == .completed)
        #expect(transport.launches.count == 1)
        let session1 = try #require(transport.sessions.first)
        #expect(!session1.terminated)

        // Turn 3 reaches maxThreadsPerSession (3): unsubscribes thr-3 and cleanly tears down session 1.
        let r3 = await client.complete(prompt: "p3")
        #expect(r3.outcome == .completed)
        #expect(r3.text == "ok-thr-3")
        #expect(transport.launches.count == 1)
        #expect(session1.terminated)
        let session1Unsubscribed = session1.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(session1Unsubscribed == ["thr-1", "thr-2", "thr-3"])

        // Turn 4 immediately boots a fresh child process at the same clock timestamp (no crash backoff).
        let r4 = await client.complete(prompt: "p4")
        #expect(r4.outcome == .completed)
        #expect(r4.text == "ok-thr-4")
        #expect(transport.launches.count == 2)
        #expect(transport.sessions.count == 2)
        let session2 = transport.sessions[1]
        #expect(!session2.terminated)
        #expect(session2.sentMethods() == [
            "initialize",
            "initialized",
            "thread/start",
            "turn/start",
            "thread/unsubscribe",
        ])

        await client.stop()
    }

    @Test("Three consecutive thread/start timeouts tear down wedged child and apply crash backoff before recovery")
    func consecutiveThreadStartTimeoutsRestartWedgedChild() async throws {
        let env = try IsolatedTestEnv()
        let clock = ControlledClock(initialNanos: 1_000_000_000)

        let transport = MockCodexTransport { session, launchIndex in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    if launchIndex == 1 {
                        // Wedged child: never replies to thread/start.
                        return
                    }
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-healthy"]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "turn-ok"]]])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": "turn-ok", "itemId": "i1", "delta": "recovered"],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "turn/completed",
                        "params": ["threadId": threadId, "turn": ["id": "turn-ok", "status": "completed"]],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            baseCrashBackoffNanoseconds: 2_000_000_000,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        // Timeouts 1 & 2 keep the warm session alive.
        #expect((await client.complete(prompt: "t1", timeoutNanoseconds: 40_000_000)).outcome == .timeout)
        let session1 = try #require(transport.sessions.first)
        #expect(!session1.terminated)

        #expect((await client.complete(prompt: "t2", timeoutNanoseconds: 40_000_000)).outcome == .timeout)
        #expect(!session1.terminated)

        // Timeout 3 tears down the wedged session and triggers crash backoff.
        #expect((await client.complete(prompt: "t3", timeoutNanoseconds: 40_000_000)).outcome == .timeout)
        #expect(session1.terminated)
        #expect(transport.launches.count == 1)

        // During backoff, complete returns .unavailable without relaunching.
        #expect((await client.complete(prompt: "backed off")).outcome == .unavailable)
        #expect(transport.launches.count == 1)

        // Once backoff expires, next complete boots fresh session 2 and succeeds.
        clock.advance(milliseconds: 2_100)
        let ok = await client.complete(prompt: "recovered")
        #expect(ok.outcome == .completed)
        #expect(ok.text == "recovered")
        #expect(transport.launches.count == 2)

        await client.stop()
    }

    @Test("ensureSessionReady respects completion deadline while letting in-flight boot finish in the background")
    func ensureSessionReadyRespectsDeadlineWhileBootCompletesInBackground() async throws {
        let env = try IsolatedTestEnv()
        let launchEntered = Signal()
        let releaseLaunch = Signal()

        let transport = MockCodexTransport(
            onLaunchSuspend: { launchIndex in
                if launchIndex == 1 {
                    launchEntered.fire()
                    await releaseLaunch.wait()
                }
            },
            configure: { session, _ in
                session.onMessage = { session, msg in
                    guard let method = msg["method"] as? String else { return }
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "thread/start":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": "thr-warm"]]])
                    case "turn/start":
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let threadId = params["threadId"] as? String ?? ""
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": "turn-1"]]])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": "turn-1", "itemId": "i1", "delta": "warm hit"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": "turn-1", "status": "completed"]],
                        ])
                    default:
                        break
                    }
                }
            }
        )

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        let prewarmTask = Task {
            await client.prewarm()
        }
        await launchEntered.wait()

        // Completion with a tight 50ms budget must time out promptly while boot stays in flight.
        let timedOut = await client.complete(prompt: "impatient", timeoutNanoseconds: 50_000_000)
        #expect(timedOut.outcome == .timeout)
        #expect(transport.launches.count == 1)
        #expect(!transport.sessions[0].terminated)

        // Let the background boot finish cleanly, then verify the next completion reuses that warm session.
        releaseLaunch.fire()
        await prewarmTask.value
        #expect(await client.availabilityStatus() == .ready)

        let ok = await client.complete(prompt: "reuses warm boot", timeoutNanoseconds: 2_000_000_000)
        #expect(ok.outcome == .completed)
        #expect(ok.text == "warm hit")
        #expect(transport.launches.count == 1)

        await client.stop()
    }

    // MARK: - Pre-Primed Standby Thread & Same-Scope Warm Reuse

    @Test("Prewarm primes a zero-data standby thread, first real turn promotes it without extra thread/start, and background replenishes standby")
    func prewarmStandbyPromotedOnFirstTurnAndReplenished() async throws {
        let env = try IsolatedTestEnv()
        let threadCounter = Counter()
        let clock = ControlledClock(initialNanos: 1_000_000_000)

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "OK" : "ans(\(threadId)):\(input)"
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        await client.prewarm()
        await client.waitForStandbyPrime()

        let session = try #require(transport.sessions.first)
        // Standby prime used thr-1 with exact static zero-user-data prompt.
        let threadStartsAfterPrewarm = session.sentMessages(forMethod: "thread/start")
        #expect(threadStartsAfterPrewarm.count == 1)
        let turnsAfterPrewarm = session.sentMessages(forMethod: "turn/start")
        #expect(turnsAfterPrewarm.count == 1)
        let primeInput = ((turnsAfterPrewarm[0]["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"] as? String
        #expect(primeInput == "Session warmup. Output only: <ready>")

        // First real turn promotes thr-1 immediately (ZERO thread/start on critical path!).
        let first = await client.complete(prompt: "user pause 1", scopeKey: "scope-slack-general")
        #expect(first.outcome == .completed)
        #expect(first.rotatedThread)
        #expect(first.text == "ans(thr-1):user pause 1")

        // Background replenishes a fresh standby thread (thr-2).
        await client.waitForStandbyPrime()
        #expect(session.sentMessages(forMethod: "thread/start").count == 2)
        let allTurns = session.sentMessages(forMethod: "turn/start")
        #expect(allTurns.count == 3)
        let replenishedPrompt = ((allTurns[2]["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"] as? String
        let replenishedThread = (allTurns[2]["params"] as? [String: Any])?["threadId"] as? String
        #expect(replenishedPrompt == "Session warmup. Output only: <ready>")
        #expect(replenishedThread == "thr-2")

        await client.stop()
    }

    @Test("Same scopeKey reuses warm thread up to turn limit 8 and rotates after limit or 300s idle")
    func sameScopeReusesWarmThreadUntilTurnLimitOrIdleExpiry() async throws {
        let env = try IsolatedTestEnv()
        let threadCounter = Counter()
        let clock = ControlledClock(initialNanos: 1_000_000_000)

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "OK" : "\(threadId):\(input)"
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        await client.prewarm()
        await client.waitForStandbyPrime()

        // Turn 1 promotes thr-1 (rotatedThread == true; standby prime counts as turn 1 of 8).
        let t1 = await client.complete(prompt: "p1", scopeKey: "scope-A")
        #expect(t1.outcome == .completed)
        #expect(t1.rotatedThread)
        #expect(t1.text == "thr-1:p1")
        await client.waitForStandbyPrime() // standby thr-2 is now ready

        // User turns 2..7 reuse thr-1 (rotatedThread == false, same threadId, zero unsubscribes),
        // bringing total turns on thr-1 to 8 (1 standby prime + 7 real user turns).
        for turnIndex in 2...7 {
            clock.advance(seconds: 10)
            let res = await client.complete(prompt: "p\(turnIndex)", scopeKey: "scope-A")
            #expect(res.outcome == .completed)
            #expect(!res.rotatedThread, "Expected warm reuse on turn \(turnIndex)")
            #expect(res.text == "thr-1:p\(turnIndex)")
        }
        let session = try #require(transport.sessions.first)
        #expect(session.sentMessages(forMethod: "thread/unsubscribe").isEmpty)
        let thr1TurnsBeforeRotation = session.sentMessages(forMethod: "turn/start")
            .filter { ($0["params"] as? [String: Any])?["threadId"] as? String == "thr-1" }
        #expect(thr1TurnsBeforeRotation.count == 8)

        // User turn 8 hits the 8 total turns cap: unsubscribes thr-1 and rotates to standby thr-2!
        let t8 = await client.complete(prompt: "p8", scopeKey: "scope-A")
        #expect(t8.outcome == .completed)
        #expect(t8.rotatedThread)
        #expect(t8.text == "thr-2:p8")
        await client.waitForStandbyPrime() // standby thr-3 is now ready
        let unsubsAfterTurn8 = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubsAfterTurn8 == ["thr-1"])

        // Idle >= 300s expires thr-2, unsubscribes it, and rotates to standby thr-3!
        clock.advance(seconds: 300)
        let afterIdle = await client.complete(prompt: "p9", scopeKey: "scope-A")
        #expect(afterIdle.outcome == .completed)
        #expect(afterIdle.rotatedThread)
        #expect(afterIdle.text == "thr-3:p9")
        let unsubsAfterIdle = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubsAfterIdle == ["thr-1", "thr-2"])

        await client.stop()
    }

    @Test("Different scopeKey and nil scopeKey ALWAYS unsubscribe old thread and rotate with zero cross-app bleed")
    func differentScopeAndNilScopeAlwaysRotate() async throws {
        let env = try IsolatedTestEnv()
        let threadCounter = Counter()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "OK" : "\(threadId):\(input)"
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        await client.prewarm()
        await client.waitForStandbyPrime()

        // App A (Slack #eng)
        let appA = await client.complete(prompt: "slack msg", scopeKey: "hash-slack-eng")
        #expect(appA.outcome == .completed)
        #expect(appA.rotatedThread)
        #expect(appA.text == "thr-1:slack msg")
        await client.waitForStandbyPrime() // thr-2 primed

        // Channel switch within Slack (#eng -> #random): MUST unsubscribe thr-1 and promote thr-2
        let channelB = await client.complete(prompt: "random msg", scopeKey: "hash-slack-random")
        #expect(channelB.outcome == .completed)
        #expect(channelB.rotatedThread)
        #expect(channelB.text == "thr-2:random msg")
        await client.waitForStandbyPrime() // thr-3 primed

        // App switch (Slack -> Mail): MUST unsubscribe thr-2 and promote thr-3
        let appB = await client.complete(prompt: "mail msg", scopeKey: "hash-mail-inbox")
        #expect(appB.outcome == .completed)
        #expect(appB.rotatedThread)
        #expect(appB.text == "thr-3:mail msg")
        await client.waitForStandbyPrime() // thr-4 primed

        // nil scopeKey: MUST unsubscribe thr-3, promote thr-4, and immediately unsubscribe thr-4 after turn
        let nilScope1 = await client.complete(prompt: "unscoped 1", scopeKey: nil)
        #expect(nilScope1.outcome == .completed)
        #expect(nilScope1.rotatedThread)
        #expect(nilScope1.text == "thr-4:unscoped 1")
        await client.waitForStandbyPrime() // thr-5 primed

        let nilScope2 = await client.complete(prompt: "unscoped 2", scopeKey: nil)
        #expect(nilScope2.outcome == .completed)
        #expect(nilScope2.rotatedThread)
        #expect(nilScope2.text == "thr-5:unscoped 2")

        let session = try #require(transport.sessions.first)
        let unsubscribed = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubscribed == ["thr-1", "thr-2", "thr-3", "thr-4", "thr-5"])

        await client.stop()
    }

    @Test("Abort, timeout, and supersede ALWAYS unsubscribe and clear activeWarmThread so it is never reused")
    func abortTimeoutSupersedeNeverReusesWarmThread() async throws {
        let env = try IsolatedTestEnv()
        let threadCounter = Counter()
        let stallNextUserTurn = ToggleFlag(false)
        let stalledTurnStarted = Signal()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    if input != CodexCloudPauseClient.standbyPrimePrompt && stallNextUserTurn.value {
                        stalledTurnStarted.fire()
                        return
                    }
                    let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "OK" : "\(threadId):\(input)"
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        await client.prewarm()
        await client.waitForStandbyPrime()

        // Turn 1 establishes activeWarmThread = thr-1 for scope-A.
        let ok1 = await client.complete(prompt: "first", scopeKey: "scope-A")
        #expect(ok1.outcome == .completed)
        #expect(ok1.text == "thr-1:first")
        await client.waitForStandbyPrime() // thr-2 primed

        // Turn 2 reuses thr-1, then times out -> MUST interrupt & unsubscribe thr-1 and clear activeWarmThread!
        stallNextUserTurn.value = true
        let timedOut = await client.complete(prompt: "hang", timeoutNanoseconds: 60_000_000, scopeKey: "scope-A")
        #expect(timedOut.outcome == .timeout)

        // Turn 3 with the EXACT SAME scope-A MUST NOT reuse thr-1; it must rotate to thr-2!
        stallNextUserTurn.value = false
        let afterTimeout = await client.complete(prompt: "recover", scopeKey: "scope-A")
        #expect(afterTimeout.outcome == .completed)
        #expect(afterTimeout.rotatedThread)
        #expect(afterTimeout.text == "thr-2:recover")
        await client.waitForStandbyPrime() // thr-3 primed

        // Turn 4 reuses thr-2 and gets superseded by Turn 5 (same scope-A) -> MUST interrupt & unsubscribe thr-2, Turn 5 promotes thr-3!
        let session = try #require(transport.sessions.first)
        stallNextUserTurn.value = true
        let turn4Task = Task {
            await client.complete(prompt: "slow4", timeoutNanoseconds: 5_000_000_000, scopeKey: "scope-A")
        }
        // Wait for thr-2 turn/start to arrive.
        while session.sentMessages(forMethod: "turn/start").last.flatMap({
            (($0["params"] as? [String: Any])?["input"] as? [[String: Any]])?.first?["text"] as? String
        }) != "slow4" {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        stallNextUserTurn.value = false
        let turn5 = await client.complete(prompt: "fast5", scopeKey: "scope-A")
        let turn4 = await turn4Task.value

        #expect(turn4.outcome == .superseded)
        #expect(turn5.outcome == .completed)
        #expect(turn5.rotatedThread)
        #expect(turn5.text == "thr-3:fast5")

        let unsubscribed = session.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(unsubscribed.contains("thr-1"))
        #expect(unsubscribed.contains("thr-2"))

        await client.stop()
    }

    @Test("stop() cancels in-flight standby priming and unsubscribes both activeWarmThread and standbyPrimedThreadId")
    func stopCancelsStandbyAndUnsubscribesActiveAndStandbyThreads() async throws {
        let env = try IsolatedTestEnv()
        let threadCounter = Counter()
        let standbyInFlight = Signal()

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "OK" : "\(threadId):\(input)"
                    if threadId == "thr-3" && input == CodexCloudPauseClient.standbyPrimePrompt {
                        // Hold thr-3 standby prime in flight so we also test stop() cancelling an in-flight standby prime.
                        standbyInFlight.fire()
                        return
                    }
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            diagnostics: .disabled
        )

        // Part 1: Both activeWarmThread (thr-1) and standbyPrimedThreadId (thr-2) exist when stop() is called.
        await client.prewarm()
        await client.waitForStandbyPrime() // thr-1 standby
        let res = await client.complete(prompt: "hello", scopeKey: "scope-A")
        #expect(res.outcome == .completed)
        #expect(res.text == "thr-1:hello")
        await client.waitForStandbyPrime() // thr-2 standby ready

        let session1 = try #require(transport.sessions.first)
        await client.stop()
        #expect(session1.terminated)
        let unsubscribed1 = Set(
            session1.sentMessages(forMethod: "thread/unsubscribe")
                .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        )
        #expect(unsubscribed1 == Set(["thr-1", "thr-2"]))

        // Part 2: User turn arrives while standby prime (thr-3) is in flight -> user turn takes priority cleanly!
        await client.prewarm()
        await standbyInFlight.wait()
        let preemptResult = await client.complete(prompt: "priority user turn", scopeKey: "scope-B")
        #expect(preemptResult.outcome == .completed)
        #expect(preemptResult.text == "thr-4:priority user turn")

        let session2 = transport.sessions[1]
        let session2Interrupted = session2.sentMessages(forMethod: "turn/interrupt")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(session2Interrupted.contains("thr-3"))
        let session2Unsubscribed = session2.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(session2Unsubscribed.contains("thr-3"))

        await client.stop()
        #expect(session2.terminated)
    }

    @Test("stop() while a standby prime is genuinely suspended in flight interrupts/unsubscribes cleanly and leaves crash backoff unset")
    func stopWhileStandbyPrimeInFlightCancelsUnsubscribesAndLeavesBackoffUnset() async throws {
        let env = try IsolatedTestEnv()
        let clock = ControlledClock(initialNanos: 1_000_000_000)
        let threadCounter = Counter()
        let primeTurnObservedByClient = Signal()

        let transport = MockCodexTransport { session, launchIndex in
            session.onMessage = { session, msg in
                if let method = msg["method"] as? String {
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "thread/start":
                        let tid = "thr-\(threadCounter.next())"
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                    case "turn/start":
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let threadId = params["threadId"] as? String ?? ""
                        let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                        let turnId = "turn-\(launchIndex)-\(session.turnStartCount)"
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                        if launchIndex == 1 && input == CodexCloudPauseClient.standbyPrimePrompt {
                            // Emit a FIFO server-request barrier after the turn/start result so we know
                            // deterministically that readerTask recorded `turnId` and the prime is suspended.
                            session.emit([
                                "jsonrpc": "2.0",
                                "id": "sync-standby-in-flight",
                                "method": "item/tool/requestUserInput",
                                "params": [:],
                            ])
                            return
                        }
                        let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "<ready>" : "after-stop:\(input)"
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "item/agentMessage/delta",
                            "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": turnId, "status": "completed"]],
                        ])
                    default:
                        break
                    }
                } else if (msg["id"] as? String) == "sync-standby-in-flight" {
                    primeTurnObservedByClient.fire()
                }
            }
        }

        let client = CodexCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/codex" },
            isEnabledProvider: { true },
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            baseCrashBackoffNanoseconds: 10_000_000_000,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        await client.prewarm()
        // Wait until the standby prime turn is genuinely suspended in flight inside the client.
        await primeTurnObservedByClient.wait()

        // Call stop() while the standby prime is suspended in flight.
        await client.stop()
        await client.waitForStandbyPrime()

        let session1 = try #require(transport.sessions.first)
        #expect(session1.terminated)
        let interruptedThreads = session1.sentMessages(forMethod: "turn/interrupt")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        let unsubscribedThreads = session1.sentMessages(forMethod: "thread/unsubscribe")
            .compactMap { ($0["params"] as? [String: Any])?["threadId"] as? String }
        #expect(interruptedThreads == ["thr-1"])
        #expect(unsubscribedThreads == ["thr-1"])

        // Crash backoff MUST remain unset: without advancing the clock despite a 10s base backoff,
        // availability is .ready and the next completion immediately boots session 2 and succeeds.
        #expect(await client.availabilityStatus() == .ready)
        let recovered = await client.complete(prompt: "hello", scopeKey: "scope-after-stop")
        #expect(recovered.outcome == .completed)
        #expect(recovered.text == "after-stop:hello")
        #expect(transport.launches.count == 2)

        await client.stop()
    }

    @Test("Failed standby prime applies 30s cooldown before retrying so broken auth/network never loops primes")
    func standbyPrimeFailureAppliesCooldownBeforeRetrying() async throws {
        let env = try IsolatedTestEnv()
        let clock = ControlledClock(initialNanos: 1_000_000_000)
        let threadCounter = Counter()
        let failStandbyPrime = ToggleFlag(true)

        let transport = MockCodexTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "thread/start":
                    let tid = "thr-\(threadCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["thread": ["id": tid]]])
                case "turn/start":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let threadId = params["threadId"] as? String ?? ""
                    let input = (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    let turnId = "turn-\(session.turnStartCount)"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["turn": ["id": turnId]]])
                    if input == CodexCloudPauseClient.standbyPrimePrompt && failStandbyPrime.value {
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "turn/completed",
                            "params": ["threadId": threadId, "turn": ["id": turnId, "status": "failed"]],
                        ])
                        return
                    }
                    let reply = (input == CodexCloudPauseClient.standbyPrimePrompt) ? "<ready>" : "ok:\(threadId)"
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "item/agentMessage/delta",
                        "params": ["threadId": threadId, "turnId": turnId, "itemId": "i1", "delta": reply],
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
            codexHomeURL: env.codexHomeURL,
            codexCwdURL: env.codexCwdURL,
            authSourceURL: env.authSourceURL,
            standbyPrimeFailureCooldownNanoseconds: 30_000_000_000,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        // First standby prime fails -> enters 30s cooldown.
        await client.prewarm()
        await client.waitForStandbyPrime()

        let session = try #require(transport.sessions.first)
        #expect(session.sentMessages(forMethod: "thread/start").count == 1)

        // Within 30s cooldown (e.g. +29s), calling prewarm() again MUST NOT spawn another standby prime.
        clock.advance(seconds: 29)
        await client.prewarm()
        await client.waitForStandbyPrime()
        #expect(session.sentMessages(forMethod: "thread/start").count == 1)

        // Once 30s cooldown expires, standby prime retries and succeeds.
        failStandbyPrime.value = false
        clock.advance(seconds: 2)
        await client.prewarm()
        await client.waitForStandbyPrime()
        #expect(session.sentMessages(forMethod: "thread/start").count == 2)

        // Next user turn immediately promotes that freshly primed standby thr-2!
        let promoted = await client.complete(prompt: "after cooldown", scopeKey: "scope-cooldown")
        #expect(promoted.outcome == .completed)
        #expect(promoted.text == "ok:thr-2")

        await client.stop()
    }
}

// MARK: - Deterministic Test Doubles

private final class IsolatedTestEnv {
    let rootURL: URL
    let codexHomeURL: URL
    let codexCwdURL: URL
    let authSourceURL: URL

    init(createAuthFile: Bool = true) throws {
        self.rootURL = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tilde-codex-test-\(UUID().uuidString)", isDirectory: true)
        self.codexHomeURL = rootURL.appendingPathComponent("codex-home", isDirectory: true)
        self.codexCwdURL = rootURL.appendingPathComponent("codex-cwd", isDirectory: true)
        self.authSourceURL = rootURL.appendingPathComponent("source-auth.json", isDirectory: false)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        if createAuthFile {
            try self.createAuthFile()
        }
    }

    func createAuthFile() throws {
        try Data("{}".utf8).write(to: authSourceURL)
    }

    deinit {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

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

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class ValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ initial: T) { self.stored = initial }

    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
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
        let currentDirectoryURL: URL
        let environment: [String: String]
    }

    private let lock = NSLock()
    private var _launches: [LaunchRecord] = []
    private var _sessions: [MockCodexSession] = []
    private let onLaunchSuspend: (@Sendable (Int) async -> Void)?
    private let configure: @Sendable (MockCodexSession, Int) -> Void

    init(
        onLaunchSuspend: (@Sendable (Int) async -> Void)? = nil,
        configure: @escaping @Sendable (MockCodexSession, Int) -> Void
    ) {
        self.onLaunchSuspend = onLaunchSuspend
        self.configure = configure
    }

    var launches: [LaunchRecord] { lock.withLock { _launches } }
    var sessions: [MockCodexSession] { lock.withLock { _sessions } }

    func launch(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) async throws -> any CodexProcessSession {
        let (session, index): (MockCodexSession, Int) = lock.withLock {
            let idx = _launches.count + 1
            _launches.append(
                LaunchRecord(
                    executablePath: executablePath,
                    arguments: arguments,
                    currentDirectoryURL: currentDirectoryURL,
                    environment: environment
                )
            )
            let s = MockCodexSession()
            _sessions.append(s)
            return (s, idx)
        }
        if let onLaunchSuspend {
            await onLaunchSuspend(index)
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
        guard let parsed = try? JSONSerialization.jsonObject(with: line, options: []) as? [String: Any] else {
            throw CodexProcessTransportError.writeFailed
        }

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

    func sentRawMessages() -> [[String: Any]] {
        lock.withLock { _sent }
    }

    func sentMethods() -> [String] {
        lock.withLock { _sent.compactMap { $0["method"] as? String } }
    }

    func sentMessages(forMethod method: String) -> [[String: Any]] {
        lock.withLock { _sent.filter { ($0["method"] as? String) == method } }
    }
}
