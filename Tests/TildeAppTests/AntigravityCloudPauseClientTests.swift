import Darwin
import Foundation
import Testing
@testable import TildeApp
import TildeCore

@Suite("Antigravity ACP cloud pause client")
struct AntigravityCloudPauseClientTests {
    @Test("OFF by default performs zero launches, returns .off, and toggle-off stops active child")
    func offByDefaultAndToggleOffStopsChild() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let enabled = AntigravityAtomicBool(false)

        let transport = MockAntigravityTransport { session, _ in
            Self.attachStandardACPHandler(to: session)
        }

        let client = AntigravityCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { enabled.current },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        #expect(await client.availabilityStatus() == .off)
        await client.prewarm()
        let offResult = await client.complete(prompt: "hello")
        #expect(offResult.outcome == .off)
        #expect(offResult.text == nil)
        #expect(transport.launches.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: env.cwdURL.path))

        // Turn ON and run one completion.
        enabled.current = true
        let okResult = await client.complete(prompt: "hi", scopeKey: "scope-a")
        #expect(okResult.outcome == .completed)
        #expect(okResult.text == "reply: hi")
        #expect(transport.launches.count == 1)
        let session = try #require(transport.sessions.first)
        #expect(session.isRunning)

        // Toggle OFF -> next complete() or prewarm() immediately stops the child and returns .off.
        enabled.current = false
        let afterOff = await client.complete(prompt: "blocked")
        #expect(afterOff.outcome == .off)
        #expect(afterOff.text == nil)
        #expect(session.terminated)
        #expect(transport.launches.count == 1)
    }

    @Test("A reply that ends with its end marker finishes at once, without waiting for the CLI's turn-done, and its session is never reused")
    func endMarkerFinishesTurnEarly() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let clock = AntigravityControlledClock(initialNanos: 1_000_000_000)
        let sessionCounter = AntigravityCounter()
        let transport = MockAntigravityTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                case "session/new":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": "acp-sess-\(sessionCounter.next())"]])
                case "session/set_config_option", "session/close", "session/cancel":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "session/prompt":
                    let sid = (msg["params"] as? [String: Any])?["sessionId"] as? String ?? ""
                    clock.advance(milliseconds: 80)
                    for chunk in ["Thursday works for me.\n===\nThursday's good", " with me.\n<e", "nd>\n"] {
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": sid,
                                "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": chunk]],
                            ],
                        ])
                    }
                    // The CLI's own "turn done" never comes in time.
                default:
                    break
                }
            }
        }
        let client = AntigravityCloudPauseClient(
            modelId: AntigravityCloudPauseClient.sonnetModel,
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { true },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            enableStandbyPriming: false,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )
        let result = await client.complete(prompt: "write it", timeoutNanoseconds: 5_000_000_000, scopeKey: "field-1")
        #expect(result.outcome == .completed)
        #expect(result.text == "Thursday works for me.\n===\nThursday's good with me.")
        // The finished session is cancelled and closed, never kept warm.
        let session = try #require(transport.sessions.first)
        for _ in 0..<100 where session.sentMessages(forMethod: "session/close").isEmpty {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!session.sentMessages(forMethod: "session/cancel").isEmpty)
        #expect(!session.sentMessages(forMethod: "session/close").isEmpty)
        await client.stop()
    }

    @Test("The end marker counts only on its own line, and every cleaner strips it")
    func endMarkerParsing() {
        #expect(AntigravityCloudPauseClient.bodyBeforeReplyEndMarker("A\n===\nB\n<end>\n") == "A\n===\nB")
        #expect(AntigravityCloudPauseClient.bodyBeforeReplyEndMarker("<end>") == "")
        #expect(AntigravityCloudPauseClient.bodyBeforeReplyEndMarker("see you <end>") == nil)
        #expect(AntigravityCloudPauseClient.bodyBeforeReplyEndMarker("A\n<en") == nil)
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes("A one.\n===\nB two.\n<end>\nstray") == ["A one.", "B two."])
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "Sounds good, see you then.\n<end>") == "Sounds good, see you then.")
    }

    @Test("Full ACP handshake, sandboxed launch args, 0700 empty cwd, model config, and ignores agent_thought_chunk")
    func fullACPHandshakeAndThoughtFiltering() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let clock = AntigravityControlledClock(initialNanos: 1_000_000_000)
        let sessionCounter = AntigravityCounter()

        let transport = MockAntigravityTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                case "session/new":
                    let sid = "acp-sess-\(sessionCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": sid]])
                case "session/set_config_option":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "session/prompt":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let sid = params["sessionId"] as? String ?? ""
                    let promptText = (params["prompt"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    if promptText == "thought-only" {
                        clock.advance(milliseconds: 50)
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": sid,
                                "update": [
                                    "sessionUpdate": "agent_thought_chunk",
                                    "content": ["type": "text", "text": "only hidden reasoning"],
                                ],
                            ],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": id as Any,
                            "result": ["stopReason": "end_turn"],
                        ])
                        return
                    }
                    // Emit reasoning/thought chunk first — MUST be ignored!
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sid,
                            "update": [
                                "sessionUpdate": "agent_thought_chunk",
                                "content": ["type": "text", "text": "internal chain of thought"],
                            ],
                        ],
                    ])
                    // Advance clock once before emitting message chunks so readerTask observes 120ms.
                    clock.advance(milliseconds: 120)
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sid,
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "clean: "],
                            ],
                        ],
                    ])
                    // Interleave another thought chunk and an unrelated session's chunk.
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sid,
                            "update": [
                                "sessionUpdate": "agent_thought_chunk",
                                "content": ["type": "text", "text": "more hidden reasoning"],
                            ],
                        ],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": "other-session-id",
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "CROSS_SESSION_LEAK"],
                            ],
                        ],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sid,
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": promptText],
                            ],
                        ],
                    ])
                    session.emit([
                        "jsonrpc": "2.0",
                        "id": id as Any,
                        "result": ["stopReason": "end_turn"],
                    ])
                case "session/close":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                default:
                    break
                }
            }
        }

        let client = AntigravityCloudPauseClient(
            modelId: AntigravityCloudPauseClient.hydrogenModel,
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { true },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            enableStandbyPriming: false,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        await client.prewarm()
        #expect(transport.launches.count == 1)
        let launch = try #require(transport.launches.first)
        #expect(launch.executablePath == "/mock/bin/agy")
        #expect(launch.arguments == [
            "acp",
            "--stdio",
            "--disable-telemetry",
            "--include-default-customizations=false",
            "--sandbox",
            "--gemini-dir", env.geminiDirURL.path,
            "--app-data-dir", "antigravity",
        ])
        #expect(launch.currentDirectoryURL == env.cwdURL)

        // Verify 0700 empty private cwd.
        let cwdAttrs = try FileManager.default.attributesOfItem(atPath: env.cwdURL.path)
        #expect((cwdAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let cwdContents = try FileManager.default.contentsOfDirectory(atPath: env.cwdURL.path)
        #expect(cwdContents.isEmpty)

        let session = try #require(transport.sessions.first)
        #expect(session.sentMethods() == ["initialize"])
        let initMsg = try #require(session.sentMessages(forMethod: "initialize").first)
        let initParams = initMsg["params"] as? [String: Any]
        #expect(initParams?["protocolVersion"] as? Int == 1)
        let caps = initParams?["clientCapabilities"] as? [String: Any]
        #expect(caps?.isEmpty == true)

        let result = await client.complete(prompt: "hello world")
        #expect(result.outcome == .completed)
        #expect(result.text == "clean: hello world")
        #expect(result.firstTokenMilliseconds == 120)
        #expect(result.totalMilliseconds == 120)
        #expect(result.rotatedThread)

        // Thought-only response must produce .empty with nil firstTokenMilliseconds.
        let thoughtOnly = await client.complete(prompt: "thought-only")
        #expect(thoughtOnly.outcome == .empty)
        #expect(thoughtOnly.text == nil)
        #expect(thoughtOnly.firstTokenMilliseconds == nil)

        // Verify exact wire order including config calls and session/close (since scopeKey == nil).
        #expect(session.sentMethods().prefix(7) == [
            "initialize",
            "session/new",
            "session/set_config_option",
            "session/set_config_option",
            "session/set_config_option",
            "session/prompt",
            "session/close",
        ])

        let newParams = try #require(session.sentMessages(forMethod: "session/new").first?["params"] as? [String: Any])
        #expect(newParams["cwd"] as? String == env.cwdURL.path)
        #expect((newParams["mcpServers"] as? [Any])?.isEmpty == true)

        let configMsgs = session.sentMessages(forMethod: "session/set_config_option")
        #expect(configMsgs.count == 6)
        let configs = configMsgs.prefix(3).compactMap { msg -> (String, String, String)? in
            guard let p = msg["params"] as? [String: Any],
                  let sid = p["sessionId"] as? String,
                  let cid = p["configId"] as? String,
                  let val = p["value"] as? String else { return nil }
            return (sid, cid, val)
        }
        #expect(configs.count == 3)
        #expect(configs[0] == ("acp-sess-1", "mode", "default"))
        #expect(configs[1] == ("acp-sess-1", "model", "gemini-4-hydrogen"))
        #expect(configs[2] == ("acp-sess-1", "thought_level", "low"))

        let closeParams = try #require(session.sentMessages(forMethod: "session/close").first?["params"] as? [String: Any])
        #expect(closeParams["sessionId"] as? String == "acp-sess-1")

        await client.stop()
        #expect(session.terminated)
    }

    @Test("Rejects JSON-RPC server requests (id + method) immediately with -32601 preserving numeric vs string id")
    func rejectsServerRequestsImmediately() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let numericRejectionReceived = AntigravitySignal()
        let stringRejectionReceived = AntigravitySignal()

        let transport = MockAntigravityTransport { session, _ in
            final class PromptState: @unchecked Sendable {
                let lock = NSLock()
                var promptId: Int?
                var sid = ""
            }
            let promptState = PromptState()
            session.onMessage = { session, msg in
                if let method = msg["method"] as? String {
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                    case "session/new":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": "acp-1"]])
                    case "session/set_config_option", "session/close":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "session/prompt":
                        let sid = (msg["params"] as? [String: Any])?["sessionId"] as? String ?? ""
                        promptState.lock.withLock {
                            promptState.promptId = id as? Int
                            promptState.sid = sid
                        }
                        // Server sends TWO requests (numeric + string id) mid-turn.
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": 42,
                            "method": "session/request_permission",
                            "params": ["sessionId": sid, "tool": "run_command"],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": "perm-str-9",
                            "method": "fs/read_text_file",
                            "params": ["path": "/etc/passwd"],
                        ])
                    default:
                        break
                    }
                } else if let err = msg["error"] as? [String: Any], (err["code"] as? Int) == -32601 {
                    if let numId = msg["id"] as? Int, numId == 42 {
                        numericRejectionReceived.fire()
                    } else if let strId = msg["id"] as? String, strId == "perm-str-9" {
                        stringRejectionReceived.fire()
                        let (sid, promptId) = promptState.lock.withLock {
                            (promptState.sid, promptState.promptId)
                        }
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": sid,
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": "safe continuation"],
                                ],
                            ],
                        ])
                        session.emit([
                            "jsonrpc": "2.0",
                            "id": promptId as Any,
                            "result": ["stopReason": "end_turn"],
                        ])
                    }
                }
            }
        }

        let client = AntigravityCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { true },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        let result = await client.complete(prompt: "check tools")
        #expect(result.outcome == .completed)
        #expect(result.text == "safe continuation")
        #expect(numericRejectionReceived.isFired)
        #expect(stringRejectionReceived.isFired)

        await client.stop()
    }

    @Test("Pre-primed standby session promoted on first turn, counted toward 8-turn cap, 30s failure cooldown, preemption sends cancel+close, stop leaves backoff unset")
    func standbyPrimePromotionCapCooldownPreemptionAndStop() async throws {
        // Part A: promotion + 8-turn cap (1 prime turn + 7 user turns = 8, 8th user turn rotates).
        do {
            let env = try AntigravityIsolatedTestEnv()
            let sessionCounter = AntigravityCounter()
            let transport = MockAntigravityTransport { session, _ in
                Self.attachStandardACPHandler(to: session, sessionCounter: sessionCounter)
            }

            let client = AntigravityCloudPauseClient(
                transport: transport,
                executablePathProvider: { "/mock/bin/agy" },
                isEnabledProvider: { true },
                cwdURL: env.cwdURL,
                geminiDirURL: env.geminiDirURL,
                warmSessionMaxTurns: 8,
                enableStandbyPriming: true,
                diagnostics: .disabled
            )

            await client.prewarm()
            await client.waitForStandbyPrime()

            let session = try #require(transport.sessions.first)
            let primePrompts = session.sentMessages(forMethod: "session/prompt")
            #expect(primePrompts.count == 1)
            let primeText = ((primePrompts[0]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])?.first?["text"] as? String
            #expect(primeText == AntigravityCloudPauseClient.standbyPrimePrompt)

            // User turn 1 promotes standby session ("acp-1") -> total turns on acp-1 = 2.
            // User turns 2..7 reuse acp-1 -> total turns = 3..8.
            // User turn 8 MUST rotate away from acp-1 (closing acp-1).
            var usedSessionIds: [String] = []
            for idx in 1...8 {
                let res = await client.complete(prompt: "turn-\(idx)", scopeKey: "scope-same")
                #expect(res.outcome == .completed)
                if idx == 1 || idx == 8 {
                    #expect(res.rotatedThread)
                } else {
                    #expect(!res.rotatedThread)
                }
                let promptCalls = session.sentMessages(forMethod: "session/prompt")
                let lastSid = (promptCalls.last?["params"] as? [String: Any])?["sessionId"] as? String ?? ""
                usedSessionIds.append(lastSid)
                await client.waitForStandbyPrime()
            }

            // Turns 1..7 all ran on acp-1; turn 8 rotated to a different session.
            #expect(Set(usedSessionIds.prefix(7)) == ["acp-1"])
            #expect(usedSessionIds[7] != "acp-1")

            let closedIds = session.sentMessages(forMethod: "session/close")
                .compactMap { ($0["params"] as? [String: Any])?["sessionId"] as? String }
            #expect(closedIds.contains("acp-1"))

            await client.stop()
        }

        // Part B: 30s failure cooldown on standby prime failure.
        do {
            let env = try AntigravityIsolatedTestEnv()
            let clock = AntigravityControlledClock(initialNanos: 1_000_000_000)
            let failPrime = AntigravityAtomicBool(true)
            let primeAttemptCount = AntigravityCounter()

            let transport = MockAntigravityTransport { session, _ in
                session.onMessage = { session, msg in
                    guard let method = msg["method"] as? String else { return }
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                    case "session/new":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": "acp-cd-\(primeAttemptCount.next())"]])
                    case "session/set_config_option", "session/close":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "session/prompt":
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let sid = params["sessionId"] as? String ?? ""
                        let text = (params["prompt"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                        if text == AntigravityCloudPauseClient.standbyPrimePrompt && failPrime.current {
                            session.emit(["jsonrpc": "2.0", "id": id as Any, "error": ["code": -32000, "message": "prime failed"]])
                        } else {
                            session.emit([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": sid,
                                    "update": [
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": ["type": "text", "text": "ok"],
                                    ],
                                ],
                            ])
                            session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["stopReason": "end_turn"]])
                        }
                    default:
                        break
                    }
                }
            }

            let client = AntigravityCloudPauseClient(
                transport: transport,
                executablePathProvider: { "/mock/bin/agy" },
                isEnabledProvider: { true },
                cwdURL: env.cwdURL,
                geminiDirURL: env.geminiDirURL,
                enableStandbyPriming: true,
                standbyPrimeFailureCooldownNanoseconds: 30_000_000_000,
                nowNanoseconds: { clock.now },
                diagnostics: .disabled
            )

            await client.prewarm()
            await client.waitForStandbyPrime()
            let session = try #require(transport.sessions.first)
            let promptsAfterFirstFail = session.sentMessages(forMethod: "session/prompt").count
            #expect(promptsAfterFirstFail == 1)

            // 10s later: still within 30s cooldown -> prewarm must NOT retry standby prime.
            clock.advance(milliseconds: 10_000)
            await client.prewarm()
            await client.waitForStandbyPrime()
            #expect(session.sentMessages(forMethod: "session/prompt").count == 1)

            // 25s later (35s total > 30s cooldown): standby prime runs again and succeeds.
            failPrime.current = false
            clock.advance(milliseconds: 25_000)
            await client.prewarm()
            await client.waitForStandbyPrime()
            #expect(session.sentMessages(forMethod: "session/prompt").count == 2)

            await client.stop()
        }

        // Part C: preemption sends session/cancel + session/close; stop() during in-flight prime leaves backoff unset.
        do {
            let env = try AntigravityIsolatedTestEnv()
            let primeStarted = AntigravitySignal()
            let sessionCounter = AntigravityCounter()
            let holdPrime = AntigravityAtomicBool(true)

            let transport = MockAntigravityTransport { session, _ in
                session.onMessage = { session, msg in
                    guard let method = msg["method"] as? String else { return }
                    let id = msg["id"]
                    switch method {
                    case "initialize":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                    case "session/new":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": "acp-p-\(sessionCounter.next())"]])
                    case "session/set_config_option", "session/close":
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                    case "session/prompt":
                        let params = msg["params"] as? [String: Any] ?? [:]
                        let sid = params["sessionId"] as? String ?? ""
                        let text = (params["prompt"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                        if text == AntigravityCloudPauseClient.standbyPrimePrompt && holdPrime.current {
                            primeStarted.fire()
                            // Hold open without replying until preempted or stopped.
                            return
                        }
                        session.emit([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": sid,
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": "user-reply"],
                                ],
                            ],
                        ])
                        session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["stopReason": "end_turn"]])
                    default:
                        break
                    }
                }
            }

            let client = AntigravityCloudPauseClient(
                transport: transport,
                executablePathProvider: { "/mock/bin/agy" },
                isEnabledProvider: { true },
                cwdURL: env.cwdURL,
                geminiDirURL: env.geminiDirURL,
                enableStandbyPriming: true,
                diagnostics: .disabled
            )

            await client.prewarm()
            #expect(await primeStarted.wait(timeoutNanoseconds: 2_000_000_000))

            // User turn preempts the hanging standby prime cleanly.
            let userResult = await client.complete(prompt: "urgent user turn")
            #expect(userResult.outcome == .completed)
            #expect(userResult.text == "user-reply")

            let session = try #require(transport.sessions.first)
            let cancels = session.sentMessages(forMethod: "session/cancel")
            #expect(cancels.contains { msg in
                msg["id"] == nil && ((msg["params"] as? [String: Any])?["sessionId"] as? String == "acp-p-1")
            })
            let closes = session.sentMessages(forMethod: "session/close")
            #expect(closes.contains { msg in
                (msg["params"] as? [String: Any])?["sessionId"] as? String == "acp-p-1"
            })

            // Wait for the next standby prime to be in flight, then call stop() -> backoff stays unset (.ready).
            await client.stop()
            #expect(await client.availabilityStatus() == .ready)
        }
    }

    @Test("Same-scopeKey reuses warm session while different scopeKey, nil scopeKey, or idle expiry closes old session")
    func scopeKeyReuseAndRotation() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let clock = AntigravityControlledClock(initialNanos: 1_000_000_000)
        let sessionCounter = AntigravityCounter()
        let transport = MockAntigravityTransport { session, _ in
            Self.attachStandardACPHandler(to: session, sessionCounter: sessionCounter)
        }

        let client = AntigravityCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { true },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            warmSessionIdleTimeoutNanoseconds: 300_000_000_000,
            enableStandbyPriming: false,
            nowNanoseconds: { clock.now },
            diagnostics: .disabled
        )

        let r1 = await client.complete(prompt: "m1", scopeKey: "slack-dm-1")
        let r2 = await client.complete(prompt: "m2", scopeKey: "slack-dm-1")
        #expect(r1.outcome == .completed && r1.rotatedThread)
        #expect(r2.outcome == .completed && !r2.rotatedThread)

        // Different scopeKey -> closes acp-1 and opens acp-2.
        let r3 = await client.complete(prompt: "m3", scopeKey: "slack-general")
        #expect(r3.outcome == .completed && r3.rotatedThread)

        // Idle >= 300s on same scope -> closes acp-2 and opens acp-3.
        clock.advance(milliseconds: 301_000)
        let r4 = await client.complete(prompt: "m4", scopeKey: "slack-general")
        #expect(r4.outcome == .completed && r4.rotatedThread)

        // nil scopeKey -> closes acp-3, opens acp-4, and closes acp-4 immediately after completion.
        let r5 = await client.complete(prompt: "m5", scopeKey: nil)
        #expect(r5.outcome == .completed && r5.rotatedThread)

        let session = try #require(transport.sessions.first)
        let promptSids = session.sentMessages(forMethod: "session/prompt")
            .compactMap { ($0["params"] as? [String: Any])?["sessionId"] as? String }
        #expect(promptSids == ["acp-1", "acp-1", "acp-2", "acp-3", "acp-4"])

        let closedSids = session.sentMessages(forMethod: "session/close")
            .compactMap { ($0["params"] as? [String: Any])?["sessionId"] as? String }
        #expect(closedSids == ["acp-1", "acp-2", "acp-3", "acp-4"])

        await client.stop()
    }

    @Test("Timeout, cancellation, and superseding send session/cancel + session/close and never reuse aborted session")
    func timeoutCancelAndSupersedeCloseAndDoNotReuse() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let sessionCounter = AntigravityCounter()
        let hungPromptStarted = AntigravitySignal()
        let cancelPromptStarted = AntigravitySignal()
        let supersedePromptStarted = AntigravitySignal()

        let transport = MockAntigravityTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                case "session/new":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": "acp-ab-\(sessionCounter.next())"]])
                case "session/set_config_option", "session/close":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "session/prompt":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let sid = params["sessionId"] as? String ?? ""
                    let text = (params["prompt"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                    if text == "hang-timeout" {
                        hungPromptStarted.fire()
                        return
                    }
                    if text == "hang-cancel" {
                        cancelPromptStarted.fire()
                        return
                    }
                    if text == "hang-supersede" {
                        supersedePromptStarted.fire()
                        return
                    }
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sid,
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "fresh-\(text)"],
                            ],
                        ],
                    ])
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["stopReason": "end_turn"]])
                default:
                    break
                }
            }
        }

        let client = AntigravityCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { true },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )

        // Prewarm first so step 1 reliably reaches session/prompt before timing out under load.
        await client.prewarm()

        // 1. Timeout on scope-x
        let timeoutRes = await client.complete(
            prompt: "hang-timeout",
            timeoutNanoseconds: 150_000_000,
            scopeKey: "scope-x"
        )
        #expect(hungPromptStarted.isFired)
        #expect(timeoutRes.outcome == .timeout)

        // 2. Cancellation on scope-x (must NOT reuse acp-ab-1!)
        let cancelTask = Task {
            await client.complete(prompt: "hang-cancel", timeoutNanoseconds: 2_000_000_000, scopeKey: "scope-x")
        }
        #expect(await cancelPromptStarted.wait(timeoutNanoseconds: 2_000_000_000))
        cancelTask.cancel()
        let cancelRes = await cancelTask.value
        #expect(cancelRes.outcome == .cancelled)

        // 3. Supersede on scope-x (must NOT reuse acp-ab-2!)
        let firstTask = Task {
            await client.complete(prompt: "hang-supersede", timeoutNanoseconds: 2_000_000_000, scopeKey: "scope-x")
        }
        #expect(await supersedePromptStarted.wait(timeoutNanoseconds: 2_000_000_000))
        let secondRes = await client.complete(prompt: "winner", timeoutNanoseconds: 2_000_000_000, scopeKey: "scope-x")
        let firstRes = await firstTask.value

        #expect(firstRes.outcome == .superseded)
        #expect(secondRes.outcome == .completed)
        #expect(secondRes.text == "fresh-winner")
        #expect(secondRes.rotatedThread)

        let session = try #require(transport.sessions.first)
        let cancels = session.sentMessages(forMethod: "session/cancel")
            .compactMap { ($0["params"] as? [String: Any])?["sessionId"] as? String }
        let closes = session.sentMessages(forMethod: "session/close")
            .compactMap { ($0["params"] as? [String: Any])?["sessionId"] as? String }

        for abortedSid in ["acp-ab-1", "acp-ab-2", "acp-ab-3"] {
            #expect(cancels.contains(abortedSid))
            #expect(closes.contains(abortedSid))
        }
        // Every cancel frame must be a notification (no id).
        for cancelMsg in session.sentMessages(forMethod: "session/cancel") {
            #expect(cancelMsg["id"] == nil)
        }

        let promptSids = session.sentMessages(forMethod: "session/prompt")
            .compactMap { ($0["params"] as? [String: Any])?["sessionId"] as? String }
        #expect(promptSids == ["acp-ab-1", "acp-ab-2", "acp-ab-3", "acp-ab-4"])

        await client.stop()
    }

    @Test("Exponential crash backoff resets only on clean completion and maxSessionsPerProcess recycles child")
    func crashBackoffAndMaxSessionsRecycle() async throws {
        // Part A: exponential crash backoff
        do {
            let env = try AntigravityIsolatedTestEnv()
            let clock = AntigravityControlledClock(initialNanos: 10_000_000_000)
            let shouldFailLaunch = AntigravityAtomicBool(true)

            let transport = MockAntigravityTransport { session, _ in
                Self.attachStandardACPHandler(to: session)
            }
            transport.launchErrorProvider = {
                shouldFailLaunch.current ? CodexProcessTransportError.launchFailed : nil
            }

            let client = AntigravityCloudPauseClient(
                transport: transport,
                executablePathProvider: { "/mock/bin/agy" },
                isEnabledProvider: { true },
                cwdURL: env.cwdURL,
                geminiDirURL: env.geminiDirURL,
                baseCrashBackoffNanoseconds: 2_000_000_000,
                maxCrashBackoffNanoseconds: 8_000_000_000,
                enableStandbyPriming: false,
                nowNanoseconds: { clock.now },
                diagnostics: .disabled
            )

            // Crash 1 -> 2s backoff.
            let c1 = await client.complete(prompt: "p1")
            #expect(c1.outcome == .unavailable)
            #expect(await client.availabilityStatus() == .unavailable)

            // 1s later -> still in backoff, zero new launches.
            let launchesAfterC1 = transport.launches.count
            clock.advance(milliseconds: 1_000)
            let blocked1 = await client.complete(prompt: "p-blocked")
            #expect(blocked1.outcome == .unavailable)
            #expect(transport.launches.count == launchesAfterC1)

            // +1.5s (2.5s total > 2s) -> crash 2 -> 4s backoff.
            clock.advance(milliseconds: 1_500)
            let c2 = await client.complete(prompt: "p2")
            #expect(c2.outcome == .unavailable)
            let launchesAfterC2 = transport.launches.count
            #expect(launchesAfterC2 > launchesAfterC1)

            // +3s (< 4s) -> still backed off.
            clock.advance(milliseconds: 3_000)
            let blocked2 = await client.complete(prompt: "p-blocked2")
            #expect(blocked2.outcome == .unavailable)
            #expect(transport.launches.count == launchesAfterC2)

            // +2s (5s > 4s) and healthy -> clean completion resets backoff to 0!
            shouldFailLaunch.current = false
            clock.advance(milliseconds: 2_000)
            let ok = await client.complete(prompt: "p3")
            #expect(ok.outcome == .completed)
            #expect(await client.availabilityStatus() == .ready)

            await client.stop()
        }

        // Part B: maxSessionsPerProcess child recycling
        do {
            let env = try AntigravityIsolatedTestEnv()
            let transport = MockAntigravityTransport { session, _ in
                Self.attachStandardACPHandler(to: session)
            }

            let client = AntigravityCloudPauseClient(
                transport: transport,
                executablePathProvider: { "/mock/bin/agy" },
                isEnabledProvider: { true },
                cwdURL: env.cwdURL,
                geminiDirURL: env.geminiDirURL,
                maxSessionsPerProcess: 2,
                enableStandbyPriming: false,
                diagnostics: .disabled
            )

            let r1 = await client.complete(prompt: "one")
            let r2 = await client.complete(prompt: "two")
            #expect(r1.outcome == .completed)
            #expect(r2.outcome == .completed)
            // After 2nd session, child 1 should have been recycled!
            #expect(transport.launches.count == 1)
            #expect(transport.sessions[0].terminated)

            let r3 = await client.complete(prompt: "three")
            #expect(r3.outcome == .completed)
            #expect(transport.launches.count == 2)
            #expect(transport.sessions[1].isRunning)

            await client.stop()
        }
    }

    @Test("Binary discovery order and missing ~/.gemini/antigravity fails closed with .unavailable and zero launches")
    func binaryDiscoveryAndMissingAntigravityDirGate() async throws {
        // Part A: missing <geminiDir>/antigravity -> .unavailable, zero launches.
        do {
            let env = try AntigravityIsolatedTestEnv(createAntigravityDir: false)
            let transport = MockAntigravityTransport { session, _ in
                Self.attachStandardACPHandler(to: session)
            }
            let client = AntigravityCloudPauseClient(
                transport: transport,
                executablePathProvider: { "/mock/bin/agy" },
                isEnabledProvider: { true },
                cwdURL: env.cwdURL,
                geminiDirURL: env.geminiDirURL,
                enableStandbyPriming: false,
                diagnostics: .disabled
            )

            #expect(await client.availabilityStatus() == .unavailable)
            await client.prewarm()
            let res = await client.complete(prompt: "blocked")
            #expect(res.outcome == .unavailable)
            #expect(transport.launches.isEmpty)
        }

        // Part B: binary discovery priority order + t3 versions fallback ignoring symlinks/non-executables.
        do {
            let fm = FileManager.default
            let rawTempPath = fm.temporaryDirectory.path
            let resolvedTempPath: String
            if let cPath = realpath(rawTempPath, nil) {
                resolvedTempPath = String(cString: cPath)
                free(cPath)
            } else {
                resolvedTempPath = rawTempPath
            }
            let homeRoot = URL(fileURLWithPath: resolvedTempPath, isDirectory: true)
                .appendingPathComponent("tilde-agy-disc-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: homeRoot, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: homeRoot) }

            let versionsRoot = homeRoot
                .appendingPathComponent(".t3/tools/antigravity-acp/darwin-arm64/versions", isDirectory: true)
            try fm.createDirectory(at: versionsRoot, withIntermediateDirectories: true)

            func makeFile(at url: URL, executable: Bool, mtime: Date) throws {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
                try fm.setAttributes(
                    [.posixPermissions: executable ? 0o755 : 0o644, .modificationDate: mtime],
                    ofItemAtPath: url.path
                )
            }

            // Empty home & PATH -> nil
            #expect(AntigravityCloudPauseClient.resolveExecutablePath(
                fileManager: fm,
                environment: ["PATH": ""],
                homeDirectoryURL: homeRoot,
                searchStandardBinPaths: false
            ) == nil)

            // Create t3-managed versions:
            // - 1.5.10 executable (older)
            // - 1.5.17 executable (newer)
            // - 1.5.99 non-executable (even newer — MUST be ignored)
            // - 1.6.0 symlink to 1.5.10 (even newer — MUST be ignored)
            let vOld = versionsRoot.appendingPathComponent("1.5.10/antigravity")
            let vNew = versionsRoot.appendingPathComponent("1.5.17/antigravity")
            let vNonExec = versionsRoot.appendingPathComponent("1.5.99/antigravity")
            let vSymlinkDir = versionsRoot.appendingPathComponent("1.6.0", isDirectory: true)
            let vSymlink = vSymlinkDir.appendingPathComponent("antigravity")

            try makeFile(at: vOld, executable: true, mtime: Date(timeIntervalSince1970: 1_700_000_000))
            try makeFile(at: vNew, executable: true, mtime: Date(timeIntervalSince1970: 1_700_001_000))
            try makeFile(at: vNonExec, executable: false, mtime: Date(timeIntervalSince1970: 1_700_002_000))
            try fm.createDirectory(at: vSymlinkDir, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: vSymlink.path, withDestinationPath: vOld.path)

            // Step 5 selects 1.5.17 (newest regular executable, ignoring symlink & non-executable).
            #expect(AntigravityCloudPauseClient.resolveExecutablePath(
                fileManager: fm,
                environment: ["PATH": ""],
                homeDirectoryURL: homeRoot,
                searchStandardBinPaths: false
            ) == vNew.path)

            // Step 4 (`agy` on PATH) overrides step 5.
            let pathBinDir = homeRoot.appendingPathComponent("custom-bin", isDirectory: true)
            let pathAgy = pathBinDir.appendingPathComponent("agy")
            try makeFile(at: pathAgy, executable: true, mtime: Date(timeIntervalSince1970: 1_700_000_500))
            #expect(AntigravityCloudPauseClient.resolveExecutablePath(
                fileManager: fm,
                environment: ["PATH": pathBinDir.path],
                homeDirectoryURL: homeRoot,
                searchStandardBinPaths: false
            ) == pathAgy.path)

            // Relative PATH entries must be ignored (never matched against cwd).
            #expect(AntigravityCloudPauseClient.resolveExecutablePath(
                fileManager: fm,
                environment: ["PATH": ".:relative/bin:\(pathBinDir.path)"],
                homeDirectoryURL: homeRoot,
                searchStandardBinPaths: false
            ) == pathAgy.path)
            #expect(AntigravityCloudPauseClient.resolveExecutablePath(
                fileManager: fm,
                environment: ["PATH": ".:relative/bin"],
                homeDirectoryURL: homeRoot,
                searchStandardBinPaths: false
            ) == vNew.path)

            // Step 1 (`~/.local/bin/agy`) overrides PATH.
            let localBinAgy = homeRoot.appendingPathComponent(".local/bin/agy")
            try makeFile(at: localBinAgy, executable: true, mtime: Date(timeIntervalSince1970: 1_700_000_100))
            #expect(AntigravityCloudPauseClient.resolveExecutablePath(
                fileManager: fm,
                environment: ["PATH": pathBinDir.path],
                homeDirectoryURL: homeRoot,
                searchStandardBinPaths: false
            ) == localBinAgy.path)
        }
    }

    @Test("Boolean JSON-RPC response id: true is rejected instead of coerced to numeric request id 1")
    func booleanResponseIdIsNotCoercedToNumericRequestId() async throws {
        let env = try AntigravityIsolatedTestEnv()
        let sessionCounter = AntigravityCounter()
        let transport = MockAntigravityTransport { session, _ in
            session.onMessage = { session, msg in
                guard let method = msg["method"] as? String else { return }
                let id = msg["id"]
                switch method {
                case "initialize":
                    // Emit a bogus response with boolean `id: true` BEFORE the real `id: 1` response.
                    // If `true` were coerced to Int(1), initialize would fail with that bogus error!
                    session.emit([
                        "jsonrpc": "2.0",
                        "id": true,
                        "error": ["code": -32000, "message": "boolean id trap"],
                    ])
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
                case "session/new":
                    let sid = "acp-bool-\(sessionCounter.next())"
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": sid]])
                case "session/set_config_option", "session/close":
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
                case "session/prompt":
                    let params = msg["params"] as? [String: Any] ?? [:]
                    let sid = params["sessionId"] as? String ?? ""
                    session.emit([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sid,
                            "update": [
                                "sessionUpdate": "agent_message_chunk",
                                "content": ["type": "text", "text": "clean response"],
                            ],
                        ],
                    ])
                    session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["stopReason": "end_turn"]])
                default:
                    break
                }
            }
        }

        let client = AntigravityCloudPauseClient(
            transport: transport,
            executablePathProvider: { "/mock/bin/agy" },
            isEnabledProvider: { true },
            cwdURL: env.cwdURL,
            geminiDirURL: env.geminiDirURL,
            enableStandbyPriming: false,
            diagnostics: .disabled
        )
        let result = await client.complete(prompt: "hello", timeoutNanoseconds: 2_000_000_000)
        #expect(result.outcome == .completed)
        #expect(result.text == "clean response")
        await client.stop()
    }

    // MARK: - Helpers

    private static func attachStandardACPHandler(
        to session: MockAntigravitySession,
        sessionCounter: AntigravityCounter = AntigravityCounter()
    ) {
        session.onMessage = { session, msg in
            guard let method = msg["method"] as? String else { return }
            let id = msg["id"]
            switch method {
            case "initialize":
                session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["protocolVersion": 1]])
            case "session/new":
                let sid = "acp-\(sessionCounter.next())"
                session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["sessionId": sid]])
            case "session/set_config_option", "session/close":
                session.emit(["jsonrpc": "2.0", "id": id as Any, "result": [:]])
            case "session/prompt":
                let params = msg["params"] as? [String: Any] ?? [:]
                let sid = params["sessionId"] as? String ?? ""
                let text = (params["prompt"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                let reply = (text == AntigravityCloudPauseClient.standbyPrimePrompt) ? "<ready>" : "reply: \(text)"
                session.emit([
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
                session.emit(["jsonrpc": "2.0", "id": id as Any, "result": ["stopReason": "end_turn"]])
            default:
                break
            }
        }
    }
}

// MARK: - Test Doubles

private final class AntigravityIsolatedTestEnv {
    let rootURL: URL
    let cwdURL: URL
    let geminiDirURL: URL

    init(createAntigravityDir: Bool = true) throws {
        let fm = FileManager.default
        rootURL = fm.temporaryDirectory
            .appendingPathComponent("tilde-agy-test-\(UUID().uuidString)", isDirectory: true)
        cwdURL = rootURL.appendingPathComponent("antigravity-cwd", isDirectory: true)
        geminiDirURL = rootURL.appendingPathComponent(".gemini", isDirectory: true)
        try fm.createDirectory(at: geminiDirURL, withIntermediateDirectories: true)
        if createAntigravityDir {
            try fm.createDirectory(
                at: geminiDirURL.appendingPathComponent("antigravity", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private struct AntigravityLaunchRecord: @unchecked Sendable {
    let executablePath: String
    let arguments: [String]
    let currentDirectoryURL: URL
    let environment: [String: String]
}

private final class MockAntigravitySession: CodexProcessSession, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var _isRunning = true
    private var _terminated = false
    private var _sentRaw: [Data] = []

    var onMessage: (@Sendable (MockAntigravitySession, [String: Any]) -> Void)?

    var isRunning: Bool { lock.withLock { _isRunning } }
    var terminated: Bool { lock.withLock { _terminated } }

    init() {
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.incomingLines = stream
        self.continuation = cont
    }

    func sendLine(_ line: Data) async throws {
        let handler: (@Sendable (MockAntigravitySession, [String: Any]) -> Void)? = try lock.withLock {
            guard _isRunning else { throw CodexProcessTransportError.sessionClosed }
            _sentRaw.append(line)
            return onMessage
        }
        if let json = try? JSONSerialization.jsonObject(with: line, options: []) as? [String: Any] {
            handler?(self, json)
        }
    }

    func terminate() async {
        lock.withLock {
            _isRunning = false
            _terminated = true
        }
        continuation.finish()
    }

    func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        continuation.yield(data)
    }

    func sentMessages() -> [[String: Any]] {
        let raw = lock.withLock { _sentRaw }
        return raw.compactMap { try? JSONSerialization.jsonObject(with: $0, options: []) as? [String: Any] }
    }

    func sentMethods() -> [String] {
        sentMessages().compactMap { $0["method"] as? String }
    }

    func sentMessages(forMethod method: String) -> [[String: Any]] {
        sentMessages().filter { ($0["method"] as? String) == method }
    }
}

private final class MockAntigravityTransport: CodexProcessTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _launches: [AntigravityLaunchRecord] = []
    private var _sessions: [MockAntigravitySession] = []
    private let configure: @Sendable (MockAntigravitySession, AntigravityLaunchRecord) -> Void
    var launchErrorProvider: (@Sendable () -> Error?)?

    var launches: [AntigravityLaunchRecord] { lock.withLock { _launches } }
    var sessions: [MockAntigravitySession] { lock.withLock { _sessions } }

    init(configure: @escaping @Sendable (MockAntigravitySession, AntigravityLaunchRecord) -> Void) {
        self.configure = configure
    }

    func launch(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) async throws -> any CodexProcessSession {
        let record = AntigravityLaunchRecord(
            executablePath: executablePath,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
        lock.withLock { _launches.append(record) }
        if let err = launchErrorProvider?() {
            throw err
        }
        let session = MockAntigravitySession()
        configure(session, record)
        lock.withLock { _sessions.append(session) }
        return session
    }
}

private final class AntigravityAtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    var current: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class AntigravityCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private final class AntigravityControlledClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64
    init(initialNanos: UInt64) { self.current = initialNanos }
    var now: UInt64 { lock.withLock { current } }
    func advance(milliseconds: UInt64) {
        lock.withLock { current &+= milliseconds * 1_000_000 }
    }
}

private final class AntigravitySignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    var isFired: Bool { lock.withLock { fired } }

    func fire() {
        let toResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
            guard !fired else { return [] }
            fired = true
            let list = waiters
            waiters = []
            return list
        }
        for waiter in toResume {
            waiter.resume(returning: true)
        }
    }

    func wait(timeoutNanoseconds: UInt64) async -> Bool {
        if isFired { return true }
        return await withCheckedContinuation { cont in
            let alreadyFired = lock.withLock { () -> Bool in
                if fired { return true }
                waiters.append(cont)
                return false
            }
            if alreadyFired {
                cont.resume(returning: true)
                return
            }
            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                let timedOutWaiter: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                    guard !self.fired, !self.waiters.isEmpty else { return nil }
                    return self.waiters.removeFirst()
                }
                timedOutWaiter?.resume(returning: false)
            }
        }
    }
}
