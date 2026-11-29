import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

private struct BenchHistory: PersonalHistoryIngesting {
    func ingest(_ events: [PersonalHistoryEvent]) async -> Bool { true }
}

private final class SceneBox: @unchecked Sendable {
    private let lock = NSLock()
    private var scenes: [String: ScreenScene.Scene] = [:]
    func set(_ scene: ScreenScene.Scene, for field: String) { lock.withLock { scenes[field] = scene } }
    func scene(for field: String?) -> ScreenScene.Scene? { lock.withLock { field.flatMap { scenes[$0] } } }
}

/// Live speed bench for @@ replies through the real handler, coordinator,
/// and Antigravity client (the keyboard is skipped: it adds milliseconds).
/// Off unless TILDE_LIVE_SPEED_BENCH=1. Uses the owner's selected CLI
/// sign-in read-only and only fictional conversations. Results go to the
/// file named by TILDE_LIVE_SPEED_BENCH_OUT (JSON lines).
@Suite("Live @@ speed bench", .serialized)
struct LiveSpeedBench {
    struct Case {
        let name: String
        let other: String
        let draft: String
        let instruction: String
        let spoken: Bool
    }

    static let cases: [Case] = [
        Case(name: "reschedule", other: "Can we move tomorrow's design review to Thursday afternoon?", draft: "", instruction: "say thursday works but not before 2 and ask if she wants the slides", spoken: false),
        Case(name: "decline", other: "Want to join the hiking trip this Saturday? We're leaving at 7.", draft: "Hey! ", instruction: "politely say no, I have my sister's birthday, maybe next time", spoken: false),
        Case(name: "tech", other: "Is the staging deploy still failing on the migration step?", draft: "", instruction: "yes it's the new index on orders, I'm rolling it back and will retry after lunch", spoken: false),
        Case(name: "thanks", other: "Sent over the signed contract, let me know if anything looks off.", draft: "", instruction: "thank him, numbers look right, we'll countersign on monday", spoken: false),
        Case(name: "spoken-correction", other: "What time should we book the table for Friday?", draft: "", instruction: "um so book it for seven, no wait, seven thirty, and tell her I'll bring the wine", spoken: true),
        Case(name: "spoken-ramble", other: "How did the client call go?", draft: "", instruction: "okay so it went pretty well they liked the demo but they want the pricing broken down by seat before they sign so tell her I'll send that tonight", spoken: true),
        Case(name: "short", other: "Are you around for a quick call?", draft: "", instruction: "give me ten minutes", spoken: false),
        Case(name: "email", other: "Following up on the invoice from last month, could you confirm the payment date?", draft: "Hi Dana,\n\n", instruction: "apologize for the delay, payment goes out this friday", spoken: false),
    ]

    @Test("Live @@ speed bench", .enabled(if: ProcessInfo.processInfo.environment["TILDE_LIVE_SPEED_BENCH"] == "1"))
    func bench() async throws {
        let outPath = ProcessInfo.processInfo.environment["TILDE_LIVE_SPEED_BENCH_OUT"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("live-speed-bench.jsonl").path
        FileManager.default.createFile(atPath: outPath, contents: nil)
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        defer { try? out.close() }
        func emit(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            out.write(data)
            out.write(Data("\n".utf8))
            print("BENCH", String(decoding: data, as: UTF8.self))
        }

        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("tilde-speed-bench-\(UUID().uuidString)", isDirectory: true)
        let cwd = root.appendingPathComponent("cwd", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let client = AntigravityCloudPauseClient(
            modelId: AntigravityCloudPauseClient.sonnetModel,
            isEnabledProvider: { true },
            cwdURL: cwd,
            diagnostics: .disabled
        )
        let coordinator = CloudPauseCoordinator(
            isEnabled: { true },
            backendProvider: { .antigravitySonnet },
            memoryStore: LocalTranscriptedMemoryStore(
                capturesDirectory: root.appendingPathComponent("captures", isDirectory: true),
                indexDirectory: root.appendingPathComponent("index", isDirectory: true),
                embeddingClient: nil
            ),
            clientFactory: { _ in client },
            diagnostics: .disabled
        )
        let scenes = SceneBox()
        let on: @Sendable () -> Bool = { true }
        let host = GhostBrainServerHost(
            runtime: LlamaServerProcessHost(port: 19_971, assetResolver: { nil }),
            personalHistory: BenchHistory(),
            sceneProvider: { _, _, field, _ in scenes.scene(for: field) },
            suggestionsGate: on,
            screenMemoryToggleGate: on,
            cloudPauseProvider: { request in await coordinator.complete(request) },
            cloudPauseGate: on,
            excludedAppsProvider: { [] },
            secureEventInputChecker: { false },
            diagnostics: .disabled,
            productProfile: .production
        )

        func request(_ c: Case, field: String, speculative: Bool = false) -> GhostBrainRequest {
            GhostBrainRequest(
                context: c.draft,
                app: "com.apple.MobileSMS",
                fieldSessionIdentifier: field,
                opportunityID: UUID().uuidString,
                requestKind: .instructedReply,
                instruction: c.instruction,
                streamResponses: true,
                instructionIsSpoken: c.spoken ? true : nil,
                speculative: speculative ? true : nil
            )
        }
        func scene(_ c: Case) -> ScreenScene.Scene {
            ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: c.other)],
                referenceSnippets: [],
                windowTitle: "Alex Rivera"
            )
        }
        func ms(_ d: Duration) -> Int { Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000) }

        // Warm the CLI and its standby session the way a running app is warm.
        let warmField = UUID().uuidString
        scenes.set(scene(Self.cases[0]), for: warmField)
        _ = await host.handleInstructedReply(request(Self.cases[0], field: warmField))
        try? await Task.sleep(nanoseconds: 1_500_000_000)

        let modes: [(String, UInt64?)] = [("cold", nil), ("pause-0.5s", 500_000_000), ("pause-2.5s", 2_500_000_000)]
        for (mode, pause) in modes {
            for c in Self.cases {
                let field = UUID().uuidString
                scenes.set(scene(c), for: field)
                if let pause {
                    _ = host.startInstructedReplySpeculation(request(c, field: field, speculative: true))
                    try? await Task.sleep(nanoseconds: pause)
                }
                let clock = ContinuousClock()
                let start = clock.now
                let response = await host.handleInstructedReply(request(c, field: field))
                let landed = ms(clock.now - start)
                var take2: Int?
                var hasTake2 = response.alternates?.isEmpty == false
                if let ticket = response.alternateTicket {
                    let alt = await host.instructedReplyAlternates.take(ticket)
                    take2 = ms(clock.now - start)
                    hasTake2 = alt != nil
                }
                emit([
                    "mode": mode,
                    "case": c.name,
                    "spoken": c.spoken,
                    "outcome": response.outcome.rawValue,
                    "landedMilliseconds": landed,
                    "earlyTakeOne": response.alternateTicket != nil,
                    "take2Milliseconds": take2 as Any,
                    "hasTake2": hasTake2,
                    "chars": response.suggestion?.count ?? 0,
                ])
                // Let the turn and any standby priming settle between cases.
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
        await coordinator.stop()
    }
}
