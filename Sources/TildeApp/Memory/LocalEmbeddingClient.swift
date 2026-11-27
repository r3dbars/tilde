import Foundation
import TildeCore

/// Abstraction over a local, loopback-only embedding provider.
/// Implementations must fail open cleanly (`nil`) on timeout, missing model, or
/// disabled state so `LocalTranscriptedMemoryStore` falls back to `<5 ms` BM25 ranking.
protocol LocalEmbeddingProviding: Sendable {
    /// Stable model identifier hashed into `index.bin` so vector spaces are never mixed
    /// across embedding model upgrades or switches.
    var embeddingModelIdentifier: String { get }

    func embed(_ text: String, timeout: Duration) async -> [Float]?
    func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?]
    func stop() async
    func resume() async
}

extension LocalEmbeddingProviding {
    var embeddingModelIdentifier: String { "embeddinggemma-2-Q8_0.gguf" }

    func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?] {
        var results: [[Float]?] = []
        results.reserveCapacity(texts.count)
        for text in texts {
            if Task.isCancelled {
                results.append(nil)
                continue
            }
            results.append(await embed(text, timeout: timeout))
        }
        return results
    }

    func stop() async {}
    func resume() async {}
}

struct LocalLlamaEmbeddingConfiguration: Equatable, Sendable {
    static let defaultPort = 17_879

    var enabled: Bool
    var manageSubprocess: Bool
    var port: Int
    var binaryURL: URL
    var modelURL: URL
    var apiKey: String?
    var liveQueryTimeout: Duration
    var indexingTimeout: Duration
    var launchRetryCooldown: Duration

    init(
        enabled: Bool = true,
        manageSubprocess: Bool = false,
        port: Int = Self.defaultPort,
        binaryURL: URL = Self.defaultBinaryURL(),
        modelURL: URL = Self.defaultModelURL(),
        apiKey: String? = nil,
        liveQueryTimeout: Duration = .milliseconds(150),
        indexingTimeout: Duration = .seconds(5),
        launchRetryCooldown: Duration = .seconds(30)
    ) {
        precondition((1...65_535).contains(port), "Embedding server port must be in 1...65535")
        self.enabled = enabled
        self.manageSubprocess = manageSubprocess
        self.port = port
        self.binaryURL = binaryURL
        self.modelURL = modelURL
        self.apiKey = apiKey
        self.liveQueryTimeout = liveQueryTimeout
        self.indexingTimeout = indexingTimeout
        self.launchRetryCooldown = launchRetryCooldown
    }

    static func defaultBinaryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("write-like-me-lab/bin/llama-b11457/llama-server")
    }

    static func defaultModelURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("write-like-me-lab/models/embeddinggemma-2/embeddinggemma-2-Q8_0.gguf")
    }
}

/// Thread-safe holder ensuring a managed `Process` is terminated even on `deinit`.
private final class ManagedEmbeddingProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    func get() -> Process? {
        lock.lock()
        defer { lock.unlock() }
        return process
    }

    func set(_ newProcess: Process?) {
        lock.lock()
        let previous = process
        process = newProcess
        lock.unlock()
        if let previous, previous !== newProcess {
            LlamaServerProcessHost.shutDownNow(previous)
        }
    }

    func take() -> Process? {
        lock.lock()
        defer { lock.unlock() }
        let current = process
        process = nil
        return current
    }

    func takeIfMatching(_ expected: Process) -> Process? {
        lock.lock()
        defer { lock.unlock() }
        guard process === expected else { return nil }
        process = nil
        return expected
    }

    deinit {
        if let current = take() {
            LlamaServerProcessHost.shutDownNow(current)
        }
    }
}

/// Loopback-only (`127.0.0.1`) client for a local `llama-server --embedding` server.
///
/// Security & privacy invariants:
/// - Connects ONLY to `http://127.0.0.1:<port>/embedding` via `LocalhostURLSession`
///   (ephemeral, no cookies, no proxy, no redirects).
/// - Passes `LLAMA_API_KEY` exclusively via child process environment and `Authorization: Bearer`
///   header — NEVER on the command line (`argv`).
/// - Never launches a subprocess when `configuration.enabled == false` or
///   `configuration.manageSubprocess == false`.
/// - Never logs user text or embedding vectors.
actor LocalLlamaEmbeddingClient: LocalEmbeddingProviding {
    typealias RequestExecutor = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private enum SubprocessState {
        case idle
        case starting
        case ready
        case failed(Date)
    }

    private let configuration: LocalLlamaEmbeddingConfiguration
    private let effectiveAPIKey: String?
    private let requestExecutor: RequestExecutor
    private let processBox = ManagedEmbeddingProcessBox()
    private var subprocessState: SubprocessState = .idle
    private var startupTask: Task<Bool, Never>?
    private var startupToken: UUID?
    private var isStopped = false

    init(
        configuration: LocalLlamaEmbeddingConfiguration = LocalLlamaEmbeddingConfiguration(),
        requestExecutor: RequestExecutor? = nil
    ) {
        self.configuration = configuration
        if let explicit = configuration.apiKey, !explicit.isEmpty {
            self.effectiveAPIKey = explicit
        } else if configuration.manageSubprocess {
            self.effectiveAPIKey = LlamaServerProcessHost.generateAPIKey()
        } else {
            self.effectiveAPIKey = nil
        }
        self.requestExecutor = requestExecutor ?? { request in
            try await LocalhostURLSession.shared.data(for: request)
        }
    }

    nonisolated var embeddingModelIdentifier: String {
        let name = configuration.modelURL.lastPathComponent
        return name.isEmpty ? "embeddinggemma-2-Q8_0.gguf" : name
    }

    /// Loopback-only arguments for a managed `llama-server --embedding` child.
    /// Deliberately excludes `LLAMA_API_KEY` (supplied only via environment).
    static func helperArguments(modelPath: String, port: Int) -> [String] {
        [
            "-m", modelPath,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--embedding",
            "--pooling", "mean",
            "-c", "2048",
            "-b", "2048",
            "-ub", "2048",
            "-np", "1",
            "--no-webui",
        ]
    }

    var embeddingEndpointURL: URL {
        URL(string: "http://127.0.0.1:\(configuration.port)/embedding")!
    }

    var healthEndpointURL: URL {
        URL(string: "http://127.0.0.1:\(configuration.port)/health")!
    }

    func embed(_ text: String, timeout: Duration? = nil) async -> [Float]? {
        await embed(text, timeout: timeout ?? configuration.liveQueryTimeout)
    }

    func embed(_ text: String, timeout: Duration) async -> [Float]? {
        guard configuration.enabled, !isStopped else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if configuration.manageSubprocess {
            let ready = await ensureSubprocessReady(allowWaiting: timeout > .milliseconds(250))
            guard ready else { return nil }
        }

        guard let request = buildEmbeddingRequest(for: trimmed, timeout: timeout) else {
            return nil
        }

        let responseData = await executeWithDeadline(request: request, timeout: timeout)
        guard let data = responseData else { return nil }
        guard let rawVector = Self.parseSingleEmbedding(from: data) else { return nil }
        return SemanticMemoryRanker.l2Normalize(rawVector)
    }

    func embedBatch(_ texts: [String], timeout: Duration) async -> [[Float]?] {
        guard configuration.enabled, !isStopped, !texts.isEmpty else {
            return Array(repeating: nil, count: texts.count)
        }

        if configuration.manageSubprocess {
            let ready = await ensureSubprocessReady(allowWaiting: true)
            guard ready else { return Array(repeating: nil, count: texts.count) }
        }

        // Embed in bounded chunks so a single slow batch cannot starve cancellation.
        var results: [[Float]?] = []
        results.reserveCapacity(texts.count)
        let perItemTimeout = min(timeout, configuration.indexingTimeout)
        for text in texts {
            if Task.isCancelled || isStopped {
                results.append(nil)
                continue
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let request = buildEmbeddingRequest(for: trimmed, timeout: perItemTimeout),
                  let data = await executeWithDeadline(request: request, timeout: perItemTimeout),
                  let vector = Self.parseSingleEmbedding(from: data),
                  let normalized = SemanticMemoryRanker.l2Normalize(vector) else {
                results.append(nil)
                continue
            }
            results.append(normalized)
        }
        return results
    }

    func stop() async {
        isStopped = true
        startupTask?.cancel()
        startupTask = nil
        startupToken = nil
        subprocessState = .idle
        if let child = processBox.take() {
            await Task.detached(priority: .utility) {
                LlamaServerProcessHost.shutDownNow(child)
            }.value
        }
    }

    /// Resets stopped state so the client can be reused after being paused or toggled off/on.
    func resume() async {
        isStopped = false
        if case .failed = subprocessState {
            subprocessState = .idle
        }
    }

    // MARK: - Request Construction & Response Parsing

    func buildEmbeddingRequest(for text: String, timeout: Duration) -> URLRequest? {
        guard let body = try? JSONSerialization.data(withJSONObject: ["content": text]) else {
            return nil
        }
        var request = URLRequest(url: embeddingEndpointURL)
        request.httpMethod = "POST"
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let apiKey = effectiveAPIKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let seconds = durationSeconds(timeout)
        request.timeoutInterval = max(0.05, seconds)
        return request
    }

    /// Parses all llama.cpp `/embedding` response shapes:
    /// - `[{"index": 0, "embedding": [[0.1, 0.2, ...]]}]`
    /// - `[{"index": 0, "embedding": [0.1, 0.2, ...]}]`
    /// - `{"embedding": [0.1, 0.2, ...]}` or `{"embedding": [[0.1, 0.2, ...]]}`
    /// - `{"data": [{"index": 0, "embedding": [0.1, 0.2, ...]}]}`
    static func parseSingleEmbedding(from data: Data) -> [Float]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        if let array = json as? [[String: Any]], let first = array.first {
            return extractFloatVector(from: first["embedding"])
        }
        if let dict = json as? [String: Any] {
            if let vector = extractFloatVector(from: dict["embedding"]) {
                return vector
            }
            if let items = dict["data"] as? [[String: Any]], let first = items.first {
                return extractFloatVector(from: first["embedding"])
            }
        }
        return nil
    }

    private static func extractFloatVector(from raw: Any?) -> [Float]? {
        if let numbers = raw as? [NSNumber], !numbers.isEmpty {
            return numbers.map(\.floatValue)
        }
        if let nested = raw as? [[NSNumber]], let first = nested.first, !first.isEmpty {
            return first.map(\.floatValue)
        }
        return nil
    }

    // MARK: - Strict Deadline Execution

    private func executeWithDeadline(request: URLRequest, timeout: Duration) async -> Data? {
        let executor = requestExecutor
        return await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                do {
                    let (data, response) = try await executor(request)
                    guard let http = response as? HTTPURLResponse,
                          (200...299).contains(http.statusCode) else {
                        return nil
                    }
                    return data
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func durationSeconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + (TimeInterval(attoseconds) / 1e18)
    }

    // MARK: - Lazy Managed Subprocess

    private func ensureSubprocessReady(allowWaiting: Bool) async -> Bool {
        guard configuration.enabled, configuration.manageSubprocess, !isStopped else {
            return false
        }

        if case .ready = subprocessState {
            if let child = processBox.get(), child.isRunning {
                return true
            }
            subprocessState = .idle
        }

        if case let .failed(failedAt) = subprocessState {
            let elapsed = Date().timeIntervalSince(failedAt)
            if elapsed < durationSeconds(configuration.launchRetryCooldown) {
                return false
            }
            subprocessState = .idle
        }

        if let existing = startupTask {
            return allowWaiting ? await existing.value : false
        }

        guard assetsExistOnDisk() else {
            subprocessState = .failed(Date())
            return false
        }

        subprocessState = .starting
        let token = UUID()
        startupToken = token
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.launchAndWaitForHealth(token: token)
        }
        startupTask = task

        // For live `<150 ms` queries, never block waiting for model startup;
        // let the background task warm up while the live query falls back to BM25.
        return allowWaiting ? await task.value : false
    }

    private func assetsExistOnDisk() -> Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: configuration.binaryURL.path)
            && fm.isReadableFile(atPath: configuration.modelURL.path)
    }

    private func launchAndWaitForHealth(token: UUID) async -> Bool {
        defer {
            if startupToken == token {
                startupTask = nil
                startupToken = nil
            }
        }
        guard !isStopped, !Task.isCancelled, startupToken == token else {
            if startupToken == token {
                subprocessState = .idle
            }
            return false
        }

        let child = Process()
        child.executableURL = configuration.binaryURL
        child.arguments = Self.helperArguments(
            modelPath: configuration.modelURL.path,
            port: configuration.port
        )
        var env = ProcessInfo.processInfo.environment
        if let apiKey = effectiveAPIKey, !apiKey.isEmpty {
            env["LLAMA_API_KEY"] = apiKey
        } else {
            env.removeValue(forKey: "LLAMA_API_KEY")
        }
        child.environment = env
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice

        do {
            try child.run()
        } catch {
            if startupToken == token {
                subprocessState = .failed(Date())
            }
            return false
        }

        processBox.set(child)

        // Poll loopback `/health` up to ~4 seconds while checking process liveness.
        let attempts = 20
        for _ in 0..<attempts {
            guard !isStopped, !Task.isCancelled, startupToken == token else {
                if let ownedChild = processBox.takeIfMatching(child) {
                    await Task.detached(priority: .utility) {
                        LlamaServerProcessHost.shutDownNow(ownedChild)
                    }.value
                }
                if startupToken == token {
                    subprocessState = .idle
                }
                return false
            }
            guard child.isRunning else {
                if let ownedChild = processBox.takeIfMatching(child) {
                    await Task.detached(priority: .utility) {
                        LlamaServerProcessHost.shutDownNow(ownedChild)
                    }.value
                }
                if startupToken == token {
                    subprocessState = .failed(Date())
                }
                return false
            }
            if await probeHealth() {
                guard !isStopped, !Task.isCancelled, startupToken == token else {
                    if let ownedChild = processBox.takeIfMatching(child) {
                        await Task.detached(priority: .utility) {
                            LlamaServerProcessHost.shutDownNow(ownedChild)
                        }.value
                    }
                    if startupToken == token {
                        subprocessState = .idle
                    }
                    return false
                }
                subprocessState = .ready
                return true
            }
            try? await Task.sleep(for: .milliseconds(200))
        }

        if let ownedChild = processBox.takeIfMatching(child) {
            await Task.detached(priority: .utility) {
                LlamaServerProcessHost.shutDownNow(ownedChild)
            }.value
        }
        if startupToken == token {
            subprocessState = .failed(Date())
        }
        return false
    }

    private func probeHealth() async -> Bool {
        var request = URLRequest(url: healthEndpointURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.timeoutInterval = 0.5
        guard let data = await executeWithDeadline(request: request, timeout: .milliseconds(500)) else {
            return false
        }
        return String(data: data, encoding: .utf8)?.contains("ok") == true
    }
}
