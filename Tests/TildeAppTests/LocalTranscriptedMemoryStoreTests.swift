import Foundation
import Testing
@testable import TildeApp
@testable import TildeCore

/// Deterministic in-memory mock embedding provider for unit tests.
/// Faithfully models `stop()` / `resume()`, configurable model identity, dimension, and latency.
private actor MockEmbeddingProvider: LocalEmbeddingProviding {
    nonisolated let embeddingModelIdentifier: String
    private var shouldFail: Bool
    private var isStopped = false
    private var delay: Duration
    private var vectorDimension: Int
    private(set) var singleCallCount = 0
    private(set) var batchCallCount = 0
    private(set) var embeddedTextCount = 0
    private(set) var stopCallCount = 0
    private(set) var resumeCallCount = 0

    init(
        modelIdentifier: String = "embeddinggemma-2-Q8_0.gguf",
        shouldFail: Bool = false,
        delay: Duration = .zero,
        vectorDimension: Int = 4
    ) {
        self.embeddingModelIdentifier = modelIdentifier
        self.shouldFail = shouldFail
        self.delay = delay
        self.vectorDimension = max(4, vectorDimension)
    }

    func setShouldFail(_ fail: Bool) {
        shouldFail = fail
    }

    func setDelay(_ newDelay: Duration) {
        delay = newDelay
    }

    func setVectorDimension(_ newDimension: Int) {
        vectorDimension = max(4, newDimension)
    }

    func embed(_ text: String, timeout: Duration) async -> [Float]? {
        singleCallCount += 1
        guard !isStopped else { return nil }
        if delay > .zero {
            if delay > timeout {
                try? await Task.sleep(for: timeout)
                return nil
            }
            try? await Task.sleep(for: delay)
        }
        guard !shouldFail, !isStopped else { return nil }
        embeddedTextCount += 1
        return Self.syntheticVector(for: text, dimension: vectorDimension)
    }

    func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?] {
        batchCallCount += 1
        guard !isStopped else {
            return Array(repeating: nil, count: texts.count)
        }
        if delay > .zero {
            try? await Task.sleep(for: delay)
        }
        if shouldFail || isStopped {
            return Array(repeating: nil, count: texts.count)
        }
        var output: [[Float]?] = []
        output.reserveCapacity(texts.count)
        for text in texts {
            embeddedTextCount += 1
            output.append(Self.syntheticVector(for: text, dimension: vectorDimension))
        }
        return output
    }

    func stop() async {
        stopCallCount += 1
        isStopped = true
    }

    func resume() async {
        resumeCallCount += 1
        isStopped = false
    }

    /// Maps topic buckets onto orthogonal unit vectors so semantic ranking is deterministic.
    static func syntheticVector(for text: String, dimension: Int = 4) -> [Float] {
        let lower = text.lowercased()
        var vec = Array(repeating: Float(0.05), count: max(4, dimension))
        if lower.contains("kubernetes") || lower.contains("deployment") || lower.contains("staging") {
            vec[0] += 1.0
        }
        if lower.contains("austin") || lower.contains("flight") || lower.contains("conference") {
            vec[1] += 1.0
        }
        if lower.contains("podcast") || lower.contains("microphone") || lower.contains("recording") {
            vec[2] += 1.0
        }
        if lower.contains("sourdough") || lower.contains("coffee") || lower.contains("grocery") {
            vec[3] += 1.0
        }
        return SemanticMemoryRanker.l2Normalize(vec) ?? Array(repeating: Float(1), count: max(4, dimension))
    }
}

private struct TempMemoryFixture {
    let rootURL: URL
    let capturesURL: URL
    let indexURL: URL

    init() throws {
        // Foundation's `resolvingSymlinksInPath()` strips `/private` on macOS,
        // leaving `/var` (a symlink) which `SecureLocalStorage`'s `O_NOFOLLOW`
        // traversal intentionally rejects. Resolve the temp root via POSIX `realpath`.
        let rawTempPath = FileManager.default.temporaryDirectory.path
        let resolvedTempPath: String
        if let cPath = realpath(rawTempPath, nil) {
            resolvedTempPath = String(cString: cPath)
            free(cPath)
        } else {
            resolvedTempPath = rawTempPath
        }
        let base = URL(fileURLWithPath: resolvedTempPath, isDirectory: true)
        rootURL = base.appendingPathComponent("tilde-memory-test-\(UUID().uuidString)", isDirectory: true)
        capturesURL = rootURL.appendingPathComponent("captures", isDirectory: true)
        indexURL = rootURL.appendingPathComponent("TranscriptedMemory", isDirectory: true)

        let fm = FileManager.default
        for lane in ["meetings", "dictations", "writing"] {
            try fm.createDirectory(
                at: capturesURL.appendingPathComponent(lane, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
    }

    @discardableResult
    func writeCapture(lane: String, name: String, content: String) throws -> URL {
        let url = capturesURL
            .appendingPathComponent(lane, isDirectory: true)
            .appendingPathComponent(name)
        try Data(content.utf8).write(to: url, options: .atomic)
        return url
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

@Suite("Local Transcripted semantic memory store and embedding client", .serialized)
struct LocalTranscriptedMemoryStoreTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_795_737_600) // 2026-11-27 UTC

    @Test("Incremental refresh indexes fixtures, skips unchanged files, enforces 0700/0600 permissions, and scrubs persisted bytes")
    func incrementalIndexingPermissionsAndScrubbing() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-25-deploy.md",
            content: """
            ---
            date: 2026-11-25
            channel: Zoom
            ---

            ## Transcript
            [00:00:10] Alex: We will run the Kubernetes staging deployment Thursday afternoon after the load test completes.
            [00:00:35] Sam: Sounds great, never paste AKIAIOSFODNN7EXAMPLE or ops@example.com into the rollout notes.
            """
        )
        try fixture.writeCapture(
            lane: "dictations",
            name: "2026-11-26-travel.md",
            content: """
            ---
            date: 2026-11-26
            ---

            ## 09:00 — Austin trip
            Confirm the Austin conference flight itinerary and call 415-555-2671 if the shuttle changes.
            """
        )
        try fixture.writeCapture(
            lane: "writing",
            name: "2026-11-24-podcast.md",
            content: """
            ---
            date: 2026-11-24
            ---

            Testing the dynamic podcast microphone gain staging before recording the engineering interview.
            """
        )

        let mockEmbedder = MockEmbeddingProvider()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: mockEmbedder,
            nowProvider: { Self.fixedNow }
        )

        // First refresh: parses & embeds all 3 files.
        let firstStats = await store.refreshNow()
        #expect(firstStats.scannedFiles == 3)
        #expect(firstStats.reparsedFiles == 3)
        #expect(firstStats.skippedUnchangedFiles == 0)
        #expect(firstStats.totalChunks >= 3)
        #expect(firstStats.embeddedChunks == firstStats.totalChunks)

        let embeddedAfterFirst = await mockEmbedder.embeddedTextCount
        #expect(embeddedAfterFirst == firstStats.totalChunks)

        // Verify strict owner-only permissions: 0700 directory, 0600 index file.
        var dirStat = stat()
        #expect(lstat(fixture.indexURL.path, &dirStat) == 0)
        #expect(dirStat.st_mode & 0o7777 == 0o700)

        let indexFile = await store.indexFileURL
        var fileStat = stat()
        #expect(lstat(indexFile.path, &fileStat) == 0)
        #expect(fileStat.st_mode & 0o7777 == 0o600)

        // Verify zero raw secrets or PII were persisted on disk.
        let persistedBytes = try Data(contentsOf: indexFile)
        let persistedText = String(decoding: persistedBytes, as: UTF8.self)
        #expect(!persistedText.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!persistedText.contains("ops@example.com"))
        #expect(!persistedText.contains("415-555-2671"))

        // Second refresh with unchanged files: skips all 3 files and performs 0 new embeddings!
        let secondStats = await store.refreshNow()
        #expect(secondStats.scannedFiles == 3)
        #expect(secondStats.reparsedFiles == 0)
        #expect(secondStats.skippedUnchangedFiles == 3)
        #expect(await mockEmbedder.embeddedTextCount == embeddedAfterFirst)

        // Retrieve semantic match and verify results are scrubbed.
        let results = await store.retrieve(query: "kubernetes staging rollout", limit: 2)
        #expect(!results.isEmpty)
        #expect(results[0].sourceKind == .meeting)
        #expect(results[0].text.contains("Kubernetes"))
        #expect(!results[0].text.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!results[0].text.contains("ops@example.com"))

        // Modify 1 file: only that single file is re-parsed and re-embedded.
        let travelURL = try fixture.writeCapture(
            lane: "dictations",
            name: "2026-11-26-travel.md",
            content: """
            ---
            date: 2026-11-26
            ---

            ## 09:00 — Austin trip updated
            Moved the Austin conference flight to Friday morning with a direct connection and airport lounge pass.
            """
        )
        // Touch mtime forward by 2 seconds so filesystems with coarse mtime definitely register change.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(2)],
            ofItemAtPath: travelURL.path
        )

        let thirdStats = await store.refreshNow()
        #expect(thirdStats.reparsedFiles == 1)
        #expect(thirdStats.skippedUnchangedFiles == 2)

        // Cold-relaunch reload: a brand-new store instance reads persisted index.bin directly.
        let relaunchedStore = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: mockEmbedder,
            nowProvider: { Self.fixedNow }
        )
        let relaunchedResults = await relaunchedStore.retrieve(query: "austin conference flight", limit: 2)
        #expect(!relaunchedResults.isEmpty)
        #expect(relaunchedResults[0].text.contains("Friday morning"))

        // Deleting a capture prunes its chunks on next refresh.
        try FileManager.default.removeItem(at: travelURL)
        let fourthStats = await store.refreshNow()
        #expect(fourthStats.removedFiles == 1)
        #expect(fourthStats.scannedFiles == 2)
    }

    @Test("Embedding failure falls back seamlessly to fast BM25 lexical ranking")
    func embeddingFailureFallsBackToLexicalRanking() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "writing",
            name: "2026-11-26-compiler.md",
            content: "Swift actor reentrancy guards prevent stale background tasks from writing after a privacy wipe."
        )
        try fixture.writeCapture(
            lane: "dictations",
            name: "2026-11-26-groceries.md",
            content: "Buy sourdough bread, olive oil, roasted almonds, and espresso beans on the way home."
        )

        let failingEmbedder = MockEmbeddingProvider(shouldFail: true)
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: failingEmbedder,
            nowProvider: { Self.fixedNow }
        )

        let stats = await store.refreshNow()
        #expect(stats.totalChunks == 2)
        #expect(stats.embeddedChunks == 0)

        let results = await store.retrieve(query: "actor reentrancy privacy wipe", limit: 2)
        #expect(results.count == 1)
        #expect(results[0].text.contains("actor reentrancy"))
    }

    @Test("stopAndClearMemoryCache and deleteIndex wipe memory, stop helper, and delete persisted files")
    func stopAndDeleteIndexPrivacyWipe() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "writing",
            name: "2026-11-26-plan.md",
            content: "Drafting the quarterly security audit plan and local encryption verification steps."
        )

        let mockEmbedder = MockEmbeddingProvider()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: mockEmbedder,
            nowProvider: { Self.fixedNow }
        )

        _ = await store.refreshNow()
        let indexFile = await store.indexFileURL
        #expect(FileManager.default.fileExists(atPath: indexFile.path))
        #expect(await store.indexedChunkCount == 1)

        // stopAndClearMemoryCache wipes memory & stops embedder, while keeping disk file.
        await store.stopAndClearMemoryCache()
        #expect(await store.indexedChunkCount == 0)
        #expect(await mockEmbedder.stopCallCount == 1)
        #expect(await store.retrieve(query: "security audit").isEmpty)
        #expect(FileManager.default.fileExists(atPath: indexFile.path))

        // deleteIndex removes persisted index.bin from disk.
        await store.deleteIndex()
        #expect(await mockEmbedder.stopCallCount == 2)
        #expect(!FileManager.default.fileExists(atPath: indexFile.path))
    }

    @Test("Ignores symlinked markdown files inside captures directory")
    func ignoresSymlinkedCaptureFiles() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        let outsideFile = fixture.rootURL.appendingPathComponent("outside-secret.md")
        try Data("This external file outside captures must never be indexed by symlink traversal.".utf8)
            .write(to: outsideFile)
        let symlinkURL = fixture.capturesURL
            .appendingPathComponent("writing", isDirectory: true)
            .appendingPathComponent("sneaky.md")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            nowProvider: { Self.fixedNow }
        )
        let stats = await store.refreshNow()
        #expect(stats.scannedFiles == 0)
        #expect(stats.totalChunks == 0)
    }

    // MARK: - LocalLlamaEmbeddingClient

    @Test("LocalLlamaEmbeddingClient never puts API key in argv, stays loopback-only, and parses llama.cpp shapes")
    func embeddingClientSecurityAndParsing() async throws {
        let args = LocalLlamaEmbeddingClient.helperArguments(modelPath: "/tmp/model.gguf", port: 17_879)
        #expect(args.contains("--embedding"))
        #expect(args.contains("--pooling"))
        if let poolingIndex = args.firstIndex(of: "--pooling"), poolingIndex + 1 < args.count {
            #expect(args[poolingIndex + 1] == "mean")
        } else {
            Issue.record("Expected --pooling mean in helperArguments")
        }
        #expect(args.contains("--no-webui"))
        #expect(args.contains("127.0.0.1"))
        #expect(args.contains("17879"))
        #expect(!args.contains(where: { $0.lowercased().contains("api-key") || $0.contains("LLAMA_API_KEY") }))

        // Disabled client never invokes network executor.
        actor CallRecorder {
            var count = 0
            func record() { count += 1 }
        }
        let disabledRecorder = CallRecorder()
        let disabledClient = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(enabled: false, manageSubprocess: false),
            requestExecutor: { _ in
                await disabledRecorder.record()
                throw URLError(.cancelled)
            }
        )
        let disabledResult = await disabledClient.embed("hello world", timeout: .milliseconds(100))
        #expect(disabledResult == nil)
        #expect(await disabledRecorder.count == 0)

        // Enabled client sends Bearer header to loopback `/embedding` and normalizes returned vector.
        actor RequestInspector {
            var lastURL: URL?
            var lastAuthHeader: String?
            func capture(_ request: URLRequest) {
                lastURL = request.url
                lastAuthHeader = request.value(forHTTPHeaderField: "Authorization")
            }
        }
        let inspector = RequestInspector()
        let enabledClient = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(
                enabled: true,
                manageSubprocess: false,
                port: 17_879,
                apiKey: "test-bearer-secret"
            ),
            requestExecutor: { request in
                await inspector.capture(request)
                let body = Data(#"[{"index":0,"embedding":[[3.0,4.0]]}]"#.utf8)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (body, response)
            }
        )

        let vector = await enabledClient.embed("test query", timeout: .milliseconds(150))
        #expect(await inspector.lastURL?.absoluteString == "http://127.0.0.1:17879/embedding")
        #expect(await inspector.lastAuthHeader == "Bearer test-bearer-secret")
        let unwrapped = try #require(vector)
        #expect(unwrapped.count == 2)
        #expect(abs(unwrapped[0] - 0.6) < 1e-5)
        #expect(abs(unwrapped[1] - 0.8) < 1e-5)

        // Parses alternative llama.cpp & OpenAI-shaped responses cleanly.
        #expect(
            LocalLlamaEmbeddingClient.parseSingleEmbedding(
                from: Data(#"{"embedding":[1.0,2.0,3.0]}"#.utf8)
            ) == [1.0, 2.0, 3.0]
        )
        #expect(
            LocalLlamaEmbeddingClient.parseSingleEmbedding(
                from: Data(#"{"data":[{"index":0,"embedding":[0.5,-0.5]}]}"#.utf8)
            ) == [0.5, -0.5]
        )

        // Strict timeout returns nil promptly when executor stalls.
        let slowClient = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(enabled: true, manageSubprocess: false),
            requestExecutor: { _ in
                try await Task.sleep(for: .seconds(5))
                throw URLError(.timedOut)
            }
        )
        let start = ContinuousClock.now
        let timedOut = await slowClient.embed("slow query", timeout: .milliseconds(60))
        let elapsed = ContinuousClock.now - start
        #expect(timedOut == nil)
        #expect(elapsed < .milliseconds(500))
    }

    @Test("Real LocalLlamaEmbeddingClient stop() disables embedding and resume() restores it")
    func realEmbeddingClientStopResumeLifecycle() async throws {
        let client = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(
                enabled: true,
                manageSubprocess: false,
                port: 17_879
            ),
            requestExecutor: { request in
                let body = Data(#"[{"index":0,"embedding":[[0.6,0.8]]}]"#.utf8)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (body, response)
            }
        )

        // Works initially.
        let initial = await client.embed("kubernetes deployment", timeout: .milliseconds(200))
        #expect(initial != nil)

        // After stop(), embed returns nil cleanly.
        await client.stop()
        let whileStopped = await client.embed("kubernetes deployment", timeout: .milliseconds(200))
        #expect(whileStopped == nil)

        // After resume(), embed works again!
        await client.resume()
        let afterResume = await client.embed("kubernetes deployment", timeout: .milliseconds(200))
        let unwrapped = try #require(afterResume)
        #expect(unwrapped.count == 2)
        #expect(abs(unwrapped[0] - 0.6) < 1e-5)
    }

    @Test("Malformed embedding JSON and HTTP 500 fail open to nil (BM25 fallback)")
    func malformedEmbeddingJSONAndHTTP500FailOpen() async throws {
        let malformedClient = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(enabled: true, manageSubprocess: false),
            requestExecutor: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data("{not valid json".utf8), response)
            }
        )
        #expect(await malformedClient.embed("hello", timeout: .milliseconds(150)) == nil)

        let wrongShapeClient = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(enabled: true, manageSubprocess: false),
            requestExecutor: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"embedding":"not-a-vector"}"#.utf8), response)
            }
        )
        #expect(await wrongShapeClient.embed("hello", timeout: .milliseconds(150)) == nil)

        let http500Client = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(enabled: true, manageSubprocess: false),
            requestExecutor: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"error":"internal server error"}"#.utf8), response)
            }
        )
        #expect(await http500Client.embed("hello", timeout: .milliseconds(150)) == nil)
    }

    @Test("Toggle off then setEnabled(true) resumes embedder and restores semantic retrieval")
    func storeToggleOffAndReEnableResumesEmbedder() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-26-k8s.md",
            content: "Kubernetes staging deployment rollout window confirmed for Thursday afternoon."
        )

        let mockEmbedder = MockEmbeddingProvider()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: mockEmbedder,
            nowProvider: { Self.fixedNow }
        )

        let first = await store.refreshNow()
        #expect(first.embeddedChunks == 1)

        // Toggle OFF: clears RAM, stops embedder, and causes refreshNow/retrieve to no-op.
        await store.stopAndClearMemoryCache()
        #expect(await store.isEnabled == false)
        #expect(await store.retrieve(query: "kubernetes staging").isEmpty)
        let disabledRefresh = await store.refreshNow()
        #expect(disabledRefresh.totalChunks == 0)

        // Toggle ON: resumes embedder and allows reload + retrieval with live embeddings.
        await store.setEnabled(true)
        #expect(await store.isEnabled == true)
        #expect(await mockEmbedder.resumeCallCount == 1)

        let afterReEnable = await store.retrieve(query: "kubernetes staging", limit: 2)
        #expect(afterReEnable.count == 1)
        #expect(afterReEnable[0].text.contains("Kubernetes"))
    }

    @Test("Concurrent deleteIndex racing in-flight refresh and retrieve wipes index.bin and returns empty")
    func concurrentDeleteIndexRacesRefreshAndRetrieve() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-26-deploy.md",
            content: "Kubernetes staging deployment rollout checklist with load test verification."
        )

        // 1. Race deleteIndex() against an in-flight slow refresh.
        let slowEmbedder = MockEmbeddingProvider(delay: .milliseconds(120))
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: slowEmbedder,
            liveQueryEmbedTimeout: .milliseconds(500),
            indexingEmbedTimeout: .seconds(2),
            nowProvider: { Self.fixedNow }
        )

        let refreshTask = Task { await store.refreshNow() }
        try? await Task.sleep(for: .milliseconds(25))
        await store.deleteIndex()
        _ = await refreshTask.value

        let indexFile = await store.indexFileURL
        #expect(!FileManager.default.fileExists(atPath: indexFile.path))
        #expect(await store.indexedChunkCount == 0)
        #expect(await store.isEnabled == false)

        // 2. Re-enable, populate index, then race deleteIndex() against an in-flight retrieve().
        await store.setEnabled(true)
        await slowEmbedder.setDelay(.zero)
        let populated = await store.refreshNow()
        #expect(populated.embeddedChunks == 1)
        #expect(FileManager.default.fileExists(atPath: indexFile.path))

        // Deliberately drift index.bin mode to 0644 to verify deleteIndex fallback still removes it.
        #expect(chmod(indexFile.path, 0o644) == 0)

        await slowEmbedder.setDelay(.milliseconds(120))
        let retrieveTask = Task {
            await store.retrieve(query: "kubernetes staging rollout", limit: 2)
        }
        try? await Task.sleep(for: .milliseconds(25))
        await store.deleteIndex()
        let racedResults = await retrieveTask.value

        #expect(racedResults.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: indexFile.path))
        #expect(await store.indexedChunkCount == 0)
    }

    @Test("Corrupt/truncated index.bin and model-fingerprint mismatch recover cleanly without crashing")
    func corruptIndexAndModelFingerprintMismatchRecovery() async throws {
        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-26-k8s.md",
            content: "Kubernetes staging deployment verification runs every Thursday afternoon."
        )

        // 1. Corrupt/truncated index.bin on disk is discarded and rebuilt cleanly.
        try FileManager.default.createDirectory(at: fixture.indexURL, withIntermediateDirectories: true)
        #expect(chmod(fixture.indexURL.path, 0o700) == 0)
        let indexFile = fixture.indexURL.appendingPathComponent("index.bin")
        try Data("TLDM\u{01}\u{00}\u{00}\u{00}corrupt-truncated".utf8).write(to: indexFile)
        #expect(chmod(indexFile.path, 0o600) == 0)

        let modelV1 = MockEmbeddingProvider(modelIdentifier: "embeddinggemma-v1", vectorDimension: 4)
        let storeV1 = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: modelV1,
            nowProvider: { Self.fixedNow }
        )

        // Retrieving before refresh sees corrupt file, discards cleanly, returns empty without crashing.
        #expect(await storeV1.retrieve(query: "kubernetes staging").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: indexFile.path))

        // Refresh rebuilds valid v2 index.bin with modelV1 fingerprint and 4-D vectors.
        let v1Stats = await storeV1.refreshNow()
        #expect(v1Stats.embeddedChunks == 1)
        #expect(FileManager.default.fileExists(atPath: indexFile.path))

        // 2. Relaunch with a DIFFERENT embedding model (different fingerprint + 6-D vectors).
        let modelV2 = MockEmbeddingProvider(modelIdentifier: "embeddinggemma-v2", vectorDimension: 6)
        let storeV2 = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: modelV2,
            nowProvider: { Self.fixedNow }
        )

        // Before refresh, retrieve loads chunks with invalidated vectors (BM25 fallback, never mixes v1 vectors).
        let fallbackResults = await storeV2.retrieve(query: "kubernetes staging deployment", limit: 2)
        #expect(fallbackResults.count == 1)
        #expect(await modelV2.singleCallCount == 0)

        // Refresh backfills fresh v2 vectors without reparsing unchanged markdown file.
        let v2Stats = await storeV2.refreshNow()
        #expect(v2Stats.skippedUnchangedFiles == 1)
        #expect(v2Stats.embeddedChunks == 1)
        #expect(await modelV2.embeddedTextCount == 1)

        // Subsequent semantic retrieval now uses modelV2 embeddings.
        let v2Results = await storeV2.retrieve(query: "kubernetes staging", limit: 2)
        #expect(v2Results.count == 1)
        #expect(await modelV2.singleCallCount == 1)
    }

    @Test("setEnabled(true) during an in-flight refresh does not deadlock or freeze subsequent refreshes")
    func setEnabledTrueDuringInFlightRefreshDoesNotFreezeIndexing() async throws {
        actor GatedEmbedder: LocalEmbeddingProviding {
            nonisolated let embeddingModelIdentifier = "embeddinggemma-2-Q8_0.gguf"
            private var gateEnabled = true
            private var enteredBatch = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            private(set) var resumeCount = 0

            func waitUntilBatchEntered() async {
                if enteredBatch { return }
                await withCheckedContinuation { continuation in
                    enteredWaiter = continuation
                }
            }

            func releaseGate() {
                gateEnabled = false
                if let waiter = releaseWaiter {
                    releaseWaiter = nil
                    waiter.resume()
                }
            }

            func embed(_ text: String, timeout: Duration) async -> [Float]? {
                MockEmbeddingProvider.syntheticVector(for: text)
            }

            func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?] {
                if gateEnabled {
                    enteredBatch = true
                    if let waiter = enteredWaiter {
                        enteredWaiter = nil
                        waiter.resume()
                    }
                    await withCheckedContinuation { continuation in
                        releaseWaiter = continuation
                    }
                }
                return texts.map { MockEmbeddingProvider.syntheticVector(for: $0) }
            }

            func resume() async {
                resumeCount += 1
            }
        }

        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-26-first.md",
            content: "Kubernetes staging deployment checklist confirmed for Thursday afternoon."
        )

        let embedder = GatedEmbedder()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: embedder,
            nowProvider: { Self.fixedNow }
        )

        // Start a gated refresh and wait until it is mid-flight inside embedBatch.
        let firstRefreshTask = Task { await store.refreshNow() }
        await embedder.waitUntilBatchEntered()

        // Calling setEnabled(true) while already enabled must NOT bump mutationEpoch or orphan activeRefreshTask.
        await store.setEnabled(true)
        #expect(await embedder.resumeCount == 1)

        // Release the gate and confirm the in-flight refresh completes with real stats.
        await embedder.releaseGate()
        let firstStats = await firstRefreshTask.value
        #expect(firstStats.scannedFiles == 1)
        #expect(firstStats.reparsedFiles == 1)
        #expect(firstStats.totalChunks == 1)
        #expect(firstStats.embeddedChunks == 1)

        // Write a brand-new capture and verify a subsequent refreshNow() runs and indexes it cleanly.
        try fixture.writeCapture(
            lane: "dictations",
            name: "2026-11-27-second.md",
            content: "Confirm the Austin conference flight itinerary and airport lounge pass for Friday morning."
        )
        let secondStats = await store.refreshNow()
        #expect(secondStats.scannedFiles == 2)
        #expect(secondStats.reparsedFiles == 1)
        #expect(secondStats.skippedUnchangedFiles == 1)
        #expect(secondStats.totalChunks == 2)
        #expect(secondStats.embeddedChunks == 2)
    }

    @Test("deleteIndex removes mode-drifted regular index.bin and temps safely without following symlinks or recursing")
    func deleteIndexModeDriftAndSymlinkSafety() async throws {
        // 1. Mode-drifted owner-owned indexDirectory (0755), index.bin (0644), and stale .index.bin.tmp.* are removed cleanly.
        do {
            let fixture = try TempMemoryFixture()
            defer { fixture.remove() }

            try fixture.writeCapture(
                lane: "writing",
                name: "2026-11-26-mode-drift.md",
                content: "Drafting the quarterly local encryption verification checklist for release."
            )

            let store = LocalTranscriptedMemoryStore(
                capturesDirectory: fixture.capturesURL,
                indexDirectory: fixture.indexURL,
                nowProvider: { Self.fixedNow }
            )
            let stats = await store.refreshNow()
            #expect(stats.totalChunks == 1)

            let indexFile = await store.indexFileURL
            let staleTemp = fixture.indexURL.appendingPathComponent(".index.bin.tmp.stale-test")
            try Data("temp".utf8).write(to: staleTemp)
            #expect(chmod(fixture.indexURL.path, 0o755) == 0)
            #expect(chmod(indexFile.path, 0o644) == 0)
            #expect(chmod(staleTemp.path, 0o644) == 0)

            await store.deleteIndex()
            #expect(!FileManager.default.fileExists(atPath: indexFile.path))
            #expect(!FileManager.default.fileExists(atPath: staleTemp.path))
            #expect(!FileManager.default.fileExists(atPath: fixture.indexURL.path))
        }

        // 2. Symlinked index.bin inside indexDirectory must NOT traverse or delete an outside target file.
        do {
            let fixture = try TempMemoryFixture()
            defer { fixture.remove() }

            let outsideTarget = fixture.rootURL.appendingPathComponent("outside-precious.txt")
            try Data("must-survive".utf8).write(to: outsideTarget)

            try FileManager.default.createDirectory(at: fixture.indexURL, withIntermediateDirectories: true)
            #expect(chmod(fixture.indexURL.path, 0o700) == 0)
            let symlinkIndex = fixture.indexURL.appendingPathComponent("index.bin")
            try FileManager.default.createSymbolicLink(at: symlinkIndex, withDestinationURL: outsideTarget)

            let store = LocalTranscriptedMemoryStore(
                capturesDirectory: fixture.capturesURL,
                indexDirectory: fixture.indexURL,
                nowProvider: { Self.fixedNow }
            )
            await store.deleteIndex()
            #expect(FileManager.default.fileExists(atPath: outsideTarget.path))
            #expect((try? String(contentsOf: outsideTarget, encoding: .utf8)) == "must-survive")
        }

        // 3. Symlinked indexDirectory must NOT traverse or delete files inside the target directory.
        do {
            let fixture = try TempMemoryFixture()
            defer { fixture.remove() }

            let outsideDir = fixture.rootURL.appendingPathComponent("outside-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            let outsideIndex = outsideDir.appendingPathComponent("index.bin")
            try Data("must-survive-dir".utf8).write(to: outsideIndex)

            try FileManager.default.createSymbolicLink(at: fixture.indexURL, withDestinationURL: outsideDir)

            let store = LocalTranscriptedMemoryStore(
                capturesDirectory: fixture.capturesURL,
                indexDirectory: fixture.indexURL,
                nowProvider: { Self.fixedNow }
            )
            await store.deleteIndex()
            #expect(FileManager.default.fileExists(atPath: outsideIndex.path))
            #expect((try? String(contentsOf: outsideIndex, encoding: .utf8)) == "must-survive-dir")
        }

        // 4. Directory at index.bin path must NEVER be recursively deleted.
        do {
            let fixture = try TempMemoryFixture()
            defer { fixture.remove() }

            let nestedDir = fixture.indexURL.appendingPathComponent("index.bin", isDirectory: true)
            try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
            let innerFile = nestedDir.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: innerFile)

            let store = LocalTranscriptedMemoryStore(
                capturesDirectory: fixture.capturesURL,
                indexDirectory: fixture.indexURL,
                nowProvider: { Self.fixedNow }
            )
            await store.deleteIndex()
            #expect(FileManager.default.fileExists(atPath: innerFile.path))
        }
    }

    @Test("Default embeddingModelIdentifier aligns with GGUF filename and nil embedder preserves loaded modelFingerprint")
    func consistentModelIdentifierAndFingerprintPreservation() async throws {
        let defaultClient = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(enabled: false, manageSubprocess: false)
        )
        #expect(defaultClient.embeddingModelIdentifier == "embeddinggemma-2-Q8_0.gguf")

        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        try fixture.writeCapture(
            lane: "meetings",
            name: "2026-11-26-k8s.md",
            content: "Kubernetes staging deployment verification runs every Thursday afternoon."
        )

        // Persist index with a custom model identifier.
        let customModel = MockEmbeddingProvider(modelIdentifier: "custom-embed-v9.gguf", vectorDimension: 4)
        let writerStore = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: customModel,
            nowProvider: { Self.fixedNow }
        )
        let firstStats = await writerStore.refreshNow()
        #expect(firstStats.embeddedChunks == 1)

        // Add a second file and refresh with embeddingClient == nil (forces a re-persist without an embedder).
        try fixture.writeCapture(
            lane: "dictations",
            name: "2026-11-27-travel.md",
            content: "Confirm the Austin conference flight itinerary before Thursday evening."
        )
        let nilEmbedderStore = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: nil,
            nowProvider: { Self.fixedNow }
        )
        let nilStats = await nilEmbedderStore.refreshNow()
        #expect(nilStats.scannedFiles == 2)
        #expect(nilStats.skippedUnchangedFiles == 1)
        #expect(nilStats.reparsedFiles == 1)
        #expect(nilStats.embeddedChunks == 1)

        // Relaunch with the original customModel: its preserved fingerprint must keep the first chunk's vector
        // intact and only backfill the newly added second chunk!
        let customModelAgain = MockEmbeddingProvider(modelIdentifier: "custom-embed-v9.gguf", vectorDimension: 4)
        let reloadedStore = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: customModelAgain,
            nowProvider: { Self.fixedNow }
        )
        let backfillStats = await reloadedStore.refreshNow()
        #expect(backfillStats.skippedUnchangedFiles == 2)
        #expect(backfillStats.embeddedChunks == 2)
        #expect(await customModelAgain.embeddedTextCount == 1)
    }

    @Test("LocalLlamaEmbeddingClient stop/resume launch-token guard prevents cancelled launch from clobbering new launch")
    func embeddingClientStopResumeLaunchTokenGuard() async throws {
        actor HealthGate {
            private var healthCallCount = 0
            private var firstHealthEntered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var firstHealthRelease: CheckedContinuation<Void, Never>?

            func waitForFirstHealth() async {
                if firstHealthEntered { return }
                await withCheckedContinuation { continuation in
                    enteredWaiter = continuation
                }
            }

            func releaseFirstHealth() {
                if let release = firstHealthRelease {
                    firstHealthRelease = nil
                    release.resume()
                }
            }

            func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
                let url = request.url!
                if url.path == "/health" {
                    healthCallCount += 1
                    let callNumber = healthCallCount
                    if callNumber == 1 {
                        firstHealthEntered = true
                        if let waiter = enteredWaiter {
                            enteredWaiter = nil
                            waiter.resume()
                        }
                        await withCheckedContinuation { continuation in
                            firstHealthRelease = continuation
                        }
                        let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!
                        return (Data("loading".utf8), response)
                    }
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data("{\"status\":\"ok\"}".utf8), response)
                }

                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"[{"index":0,"embedding":[[0.6,0.8]]}]"#.utf8), response)
            }
        }

        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        let fakeBinary = fixture.rootURL.appendingPathComponent("fake-llama-server.sh")
        try Data("#!/bin/sh\nsleep 10\n".utf8).write(to: fakeBinary)
        #expect(chmod(fakeBinary.path, 0o700) == 0)

        let fakeModel = fixture.rootURL.appendingPathComponent("embeddinggemma-2-Q8_0.gguf")
        try Data("gguf".utf8).write(to: fakeModel)

        let gate = HealthGate()
        let client = LocalLlamaEmbeddingClient(
            configuration: LocalLlamaEmbeddingConfiguration(
                enabled: true,
                manageSubprocess: true,
                port: 17_881,
                binaryURL: fakeBinary,
                modelURL: fakeModel
            ),
            requestExecutor: { request in
                try await gate.handle(request)
            }
        )

        // Start launch #1, wait until it is suspended in its first /health probe.
        let launch1Task = Task {
            await client.embed("first attempt", timeout: .seconds(2))
        }
        await gate.waitForFirstHealth()

        // Stop and resume, then run launch #2 which immediately becomes healthy and embeds.
        await client.stop()
        await client.resume()
        let launch2Vector = await client.embed("second attempt", timeout: .seconds(2))
        #expect(launch2Vector != nil)

        // Now release launch #1's stale /health probe so its teardown/defer runs.
        await gate.releaseFirstHealth()
        _ = await launch1Task.value

        // Launch #1's cancellation cleanup must NOT have clobbered launch #2's ready state or child process.
        let followUpVector = await client.embed("third attempt", timeout: .milliseconds(200))
        let unwrapped = try #require(followUpVector)
        #expect(unwrapped.count == 2)
        #expect(abs(unwrapped[0] - 0.6) < 1e-5)

        await client.stop()
    }

    @Test("Fast on->off->on toggle race in setEnabled(true) does not stop the newly re-enabled embedder")
    func setEnabledFastOnOffOnToggleRaceDoesNotStopReenabledEmbedder() async throws {
        actor GatedResumeEmbedder: LocalEmbeddingProviding {
            let embeddingModelIdentifier = "gated-resume-v1"
            private(set) var resumeCalls = 0
            private(set) var stopCalls = 0
            private var firstResumeEntered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var firstResumeRelease: CheckedContinuation<Void, Never>?

            func waitForFirstResumeEntry() async {
                if firstResumeEntered { return }
                await withCheckedContinuation { continuation in
                    enteredWaiter = continuation
                }
            }

            func releaseFirstResume() {
                if let release = firstResumeRelease {
                    firstResumeRelease = nil
                    release.resume()
                }
            }

            func embed(_ text: String, timeout: Duration) async -> [Float]? {
                [1.0, 0.0]
            }

            func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?] {
                texts.map { _ in [1.0, 0.0] }
            }

            func stop() async {
                stopCalls += 1
            }

            func resume() async {
                resumeCalls += 1
                if resumeCalls == 1 {
                    firstResumeEntered = true
                    if let waiter = enteredWaiter {
                        enteredWaiter = nil
                        waiter.resume()
                    }
                    await withCheckedContinuation { continuation in
                        firstResumeRelease = continuation
                    }
                }
            }
        }

        let fixture = try TempMemoryFixture()
        defer { fixture.remove() }

        let embedder = GatedResumeEmbedder()
        let store = LocalTranscriptedMemoryStore(
            capturesDirectory: fixture.capturesURL,
            indexDirectory: fixture.indexURL,
            embeddingClient: embedder,
            nowProvider: { Self.fixedNow }
        )

        // Start disabled so the first setEnabled(true) takes the off->on transition path.
        await store.setEnabled(false)
        #expect(await embedder.stopCalls == 1)

        // 1. Start first setEnabled(true) and suspend inside embedder.resume().
        let firstEnableTask = Task { await store.setEnabled(true) }
        await embedder.waitForFirstResumeEntry()

        // 2. While first setEnabled(true) is suspended, perform fast off -> on (bumps mutationEpoch, ends enabled).
        await store.setEnabled(false)
        #expect(await embedder.stopCalls == 2)
        await store.setEnabled(true)
        #expect(await store.isEnabled == true)
        #expect(await embedder.resumeCalls == 2)

        // 3. Let the first setEnabled(true) resume; because store.isEnabled is true, it must NOT call stop().
        await embedder.releaseFirstResume()
        await firstEnableTask.value

        #expect(await store.isEnabled == true)
        #expect(await embedder.stopCalls == 2)
    }
}
