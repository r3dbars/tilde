import Darwin
import Foundation
import TildeCore

enum CloudPauseClientStatus: String, Equatable, Sendable {
    case off
    case ready
    case starting
    case cliMissing
    case unavailable
}

enum CloudPauseOutcome: String, Equatable, Sendable {
    case completed
    case empty
    case timeout
    case cancelled
    case superseded
    case cliMissing = "cli-missing"
    case unavailable
    case off
}

struct CloudPauseResult: Equatable, Sendable {
    let text: String?
    let outcome: CloudPauseOutcome
    let firstTokenMilliseconds: Int?
    let totalMilliseconds: Int
    let rotatedThread: Bool
}

protocol CloudPauseCompletionServing: AnyObject, Sendable {
    func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult
    /// The same turn, also handing `onText` the whole streamed text so far
    /// each time a chunk arrives (clients that cannot stream ignore it).
    func complete(
        prompt: String,
        timeoutNanoseconds: UInt64,
        scopeKey: String?,
        onText: (@Sendable (String) -> Void)?
    ) async -> CloudPauseResult
    func prewarm() async
    func stop() async
    func availabilityStatus() async -> CloudPauseClientStatus
}

extension CloudPauseCompletionServing {
    func complete(
        prompt: String,
        timeoutNanoseconds: UInt64,
        scopeKey: String?,
        onText: (@Sendable (String) -> Void)?
    ) async -> CloudPauseResult {
        await complete(prompt: prompt, timeoutNanoseconds: timeoutNanoseconds, scopeKey: scopeKey)
    }

    func complete(prompt: String, timeoutNanoseconds: UInt64) async -> CloudPauseResult {
        await complete(prompt: prompt, timeoutNanoseconds: timeoutNanoseconds, scopeKey: nil)
    }

    func complete(prompt: String, scopeKey: String? = nil) async -> CloudPauseResult {
        await complete(
            prompt: prompt,
            timeoutNanoseconds: CodexCloudPauseClient.defaultTimeoutNanoseconds,
            scopeKey: scopeKey
        )
    }
}

/// One live newline-delimited JSON-RPC stdio session with `codex app-server`.
protocol CodexProcessSession: Sendable {
    var incomingLines: AsyncStream<Data> { get }
    var isRunning: Bool { get }
    func sendLine(_ line: Data) async throws
    func terminate() async
}

/// Factory abstraction for spawning `codex app-server`. Production uses
/// `ProcessCodexTransport`; unit tests inject deterministic mock sessions.
protocol CodexProcessTransport: Sendable {
    func launch(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) async throws -> any CodexProcessSession
}

enum CodexProcessTransportError: Error, Sendable {
    case launchFailed
    case writeFailed
    case sessionClosed
}

/// Byte-level JSONL line framer safe across arbitrary chunk boundaries,
/// including split multi-byte UTF-8 sequences and CRLF endings.
struct JSONLineFramer: Sendable {
    private var buffer = Data()

    init() {}

    mutating func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var lines: [Data] = []
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            var lineSlice = buffer[buffer.startIndex..<newlineIndex]
            if lineSlice.last == 0x0D {
                lineSlice = lineSlice.dropLast()
            }
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if !lineSlice.isEmpty {
                lines.append(Data(lineSlice))
            }
        }
        return lines
    }
}

/// Real Foundation `Process` stdio transport for `codex app-server`.
/// Owns `dup`'d non-blocking POSIX file descriptors with `DispatchSourceRead`
/// + `read(2)` so teardown never triggers Obj-C `NSFileHandleOperationException`
/// or serializes `terminate()` behind a blocked stdin write.
final class ProcessCodexTransport: CodexProcessTransport, Sendable {
    init() {}

    func launch(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) async throws -> any CodexProcessSession {
        try ProcessCodexSession(
            executablePath: executablePath,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment
        )
    }
}

private final class ProcessCodexSession: CodexProcessSession, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>

    private let process: Process
    private let readQueue = DispatchQueue(label: "bar.r3d.tilde.codex-process-read")
    private let writeQueue = DispatchQueue(label: "bar.r3d.tilde.codex-process-write")
    private let stateLock = NSLock()

    private var stdinFd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var ioClosed = false
    private var shutdownTask: Task<Void, Never>?
    private var framer = JSONLineFramer()
    private let continuation: AsyncStream<Data>.Continuation

    private static let writeRetrySleepMicros: useconds_t = 5_000
    private static let maxWriteRetryAttempts = 400 // ~2s total before treating pipe as wedged

    var isRunning: Bool {
        stateLock.withLock { !ioClosed } && process.isRunning
    }

    init(
        executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL,
        environment: [String: String]
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        process.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()

        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.incomingLines = stream
        self.continuation = continuation
        self.process = process

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            continuation.finish()
            throw CodexProcessTransportError.launchFailed
        }

        // Duplicate parent ends atomically with FD_CLOEXEC so we hold exclusive
        // POSIX ownership of both file descriptors without an exec race window,
        // then immediately close the Foundation Pipe handles so FileHandle can
        // never double-close or raise NSFileHandleOperationException.
        let dupStdin = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        let dupStdout = fcntl(stdoutPipe.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        try? stdinPipe.fileHandleForReading.close()
        try? stdinPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()

        guard dupStdin >= 0, dupStdout >= 0 else {
            if dupStdin >= 0 { _ = Darwin.close(dupStdin) }
            if dupStdout >= 0 { _ = Darwin.close(dupStdout) }
            LlamaServerProcessHost.shutDownNow(process)
            continuation.finish()
            throw CodexProcessTransportError.launchFailed
        }

        _ = fcntl(dupStdin, F_SETNOSIGPIPE, 1)
        _ = Self.setNonBlocking(dupStdin)
        _ = Self.setNonBlocking(dupStdout)

        self.stdinFd = dupStdin

        let source = DispatchSource.makeReadSource(fileDescriptor: dupStdout, queue: readQueue)
        source.setEventHandler { [weak self] in
            self?.drainStdout(fd: dupStdout)
        }
        source.setCancelHandler {
            _ = Darwin.close(dupStdout)
        }
        self.readSource = source
        source.resume()
    }

    deinit {
        closeIOIfNeeded()
    }

    func sendLine(_ line: Data) async throws {
        let payload: Data = {
            var data = line
            data.append(0x0A)
            return data
        }()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async { [self] in
                var offset = 0
                var eagainRetries = 0

                while offset < payload.count {
                    enum WriteStep {
                        case wrote(Int)
                        case retryImmediate
                        case retryAfterBackoff
                        case closed
                        case failed
                    }

                    let step: WriteStep = stateLock.withLock {
                        guard !ioClosed, stdinFd >= 0 else { return .closed }
                        let fd = stdinFd
                        let remaining = payload.count - offset
                        let n: Int = payload.withUnsafeBytes { rawBuffer in
                            guard let base = rawBuffer.baseAddress else { return 0 }
                            return Darwin.write(fd, base.advanced(by: offset), remaining)
                        }
                        if n > 0 {
                            return .wrote(n)
                        }
                        if n == 0 {
                            return .failed
                        }
                        let err = errno
                        if err == EINTR {
                            return .retryImmediate
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            return .retryAfterBackoff
                        }
                        return .failed
                    }

                    switch step {
                    case .wrote(let count):
                        offset += count
                        eagainRetries = 0
                    case .retryImmediate:
                        continue
                    case .retryAfterBackoff:
                        eagainRetries += 1
                        if eagainRetries > Self.maxWriteRetryAttempts {
                            if offset > 0 {
                                closeIOIfNeeded()
                            }
                            continuation.resume(throwing: CodexProcessTransportError.writeFailed)
                            return
                        }
                        usleep(Self.writeRetrySleepMicros)
                    case .closed:
                        continuation.resume(throwing: CodexProcessTransportError.sessionClosed)
                        return
                    case .failed:
                        if offset > 0 {
                            closeIOIfNeeded()
                        }
                        continuation.resume(throwing: CodexProcessTransportError.writeFailed)
                        return
                    }
                }

                continuation.resume(returning: ())
            }
        }
    }

    func terminate() async {
        closeIOIfNeeded()
        let task = startOrJoinProcessShutdown()
        await task.value
    }

    private func drainStdout(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            guard stateLock.withLock({ !ioClosed }) else { return }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                let lines = framer.append(chunk)
                for line in lines {
                    continuation.yield(line)
                }
            } else if n == 0 {
                finishFromEOF()
                return
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                finishFromEOF()
                return
            }
        }
    }

    private func finishFromEOF() {
        closeIOIfNeeded()
        _ = startOrJoinProcessShutdown()
    }

    private func closeIOIfNeeded() {
        let resources: (stdinFd: Int32, readSource: DispatchSourceRead?)? = stateLock.withLock {
            if ioClosed { return nil }
            ioClosed = true
            let fd = stdinFd
            stdinFd = -1
            let source = readSource
            readSource = nil
            return (fd, source)
        }
        guard let resources else { return }
        if resources.stdinFd >= 0 {
            _ = Darwin.close(resources.stdinFd)
        }
        resources.readSource?.cancel()
        continuation.finish()
    }

    private func startOrJoinProcessShutdown() -> Task<Void, Never> {
        stateLock.withLock {
            if let existing = shutdownTask {
                return existing
            }
            let child = process
            let task = Task.detached(priority: .utility) {
                LlamaServerProcessHost.shutDownNow(child)
            }
            shutdownTask = task
            return task
        }
    }

    private static func setNonBlocking(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
    }
}

/// Persistent, warm, OFF-by-default `codex app-server` JSON-RPC client for
/// optional cloud pause completions (`gpt-6.2-sol`, `ultrafast`, `low`).
///
/// Key invariants:
/// - Never spawns a child process when `isEnabled()` is `false`, and immediately
///   stops any warm child when `isEnabled()` transitions to `false`.
/// - Launches `codex app-server` inside an isolated owner-only (`0700`)
///   `CODEX_HOME` and private (`0700`) `cwd` with an owner-only (`0600`)
///   `config.toml` that disables history persistence, MCP servers, and
///   interactive/agentic tools and features, plus a symlinked `auth.json`
///   (never reading or logging auth contents).
/// - Rejects every JSON-RPC server request (`id` + `method`) immediately with
///   `-32601` so approvals, elicitations, and tool callbacks can never run.
/// - Maintains one same-scope warm thread (`activeWarmThread`, capped at
///   `warmThreadMaxTurns` = 8 total turns including any standby prime turn and
///   `warmThreadIdleTimeoutNanoseconds` = 300 s) plus one clean, zero-user-data
///   pre-primed standby thread (`standbyPrimedThreadId`, primed with static
///   `"Session warmup. Output only: <ready>"`).
///   Any scope change, `scopeKey == nil`, turn/idle expiry, or abort immediately
///   unsubscribes the old thread and promotes the clean standby thread (or
///   starts a fresh ephemeral thread) to prevent cross-app bleed and turn
///   steering. Recycles the child process after `maxThreadsPerSession` threads
///   as a memory backstop.
/// - Single-flight: at most one cloud turn in flight; superseding, timeout, or
///   task cancellation sends best-effort `turn/interrupt` followed by
///   `thread/unsubscribe` (even if `turn/start` responds late after abort) and
///   isolates turn IDs via `discardedTurnIds`.
/// - Exponential crash backoff that resets ONLY when a turn finishes without
///   crashing (never inside `performBoot()`), restarts a wedged child after
///   consecutive `thread/start` timeouts, and never penalizes intentional `stop()`.
/// - Privacy-safe diagnostics only (`cloud-pause-timing` with numeric timings,
///   fixed outcome enum, and boolean `rotatedThread` — never prompt or output).
actor CodexCloudPauseClient: CloudPauseCompletionServing {
    static let defaultModel = "gpt-6.2-sol"
    static let defaultReasoningEffort = "low"
    static let defaultServiceTier = "ultrafast"
    static let defaultTimeoutNanoseconds: UInt64 = 3_500_000_000
    static let defaultHandshakeTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let defaultBaseCrashBackoffNanoseconds: UInt64 = 2_000_000_000
    static let defaultMaxCrashBackoffNanoseconds: UInt64 = 60_000_000_000
    static let defaultMaxThreadsPerSession = 256
    static let defaultMaxConsecutiveThreadStartTimeouts = 3
    static let defaultWarmThreadMaxTurns = 8
    static let defaultWarmThreadIdleTimeoutNanoseconds: UInt64 = 300_000_000_000
    static let defaultStandbyPrimeTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let defaultStandbyPrimeFailureCooldownNanoseconds: UInt64 = 30_000_000_000
    /// Static zero-user-data prompt used to pre-prime a clean standby thread.
    static let standbyPrimePrompt = "Session warmup. Output only: <ready>"

    static let defaultBaseInstructions =
        "You are an inline text autocomplete engine. Output ONLY the exact raw continuation text with no commentary, markdown, or tool calls. Never execute commands, read files, browse, or call tools."

    static let isolatedConfigTOML = """
    model = "gpt-6.2-sol"
    service_tier = "ultrafast"
    model_reasoning_effort = "low"
    project_doc_max_bytes = 0
    web_search = "disabled"

    [history]
    persistence = "none"

    [tools]
    web_search = false
    view_image = false

    [features]
    shell_tool = false
    unified_exec = false
    apps = false
    computer_use = false
    browser_use = false
    in_app_browser = false
    memories = false
    hooks = false
    view_image = false
    image_generation = false
    sleep_tool = false
    skill_search = false
    tool_suggest = false
    shell_snapshot = false
    multi_agent = false
    plugins = false
    remote_plugin = false
    goals = false
    skill_mcp_dependency_install = false
    daemon_auto_start = false
    """

    static let defaultLaunchArguments: [String] = [
        "app-server",
        "-c", #"model="gpt-6.2-sol""#,
        "-c", #"model_reasoning_effort="low""#,
        "-c", #"service_tier="ultrafast""#,
    ]

    static var defaultCodexHomeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(TildeProductProfile.current.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("codex-home", isDirectory: true)
    }

    static var defaultCodexCwdURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(TildeProductProfile.current.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("codex-cwd", isDirectory: true)
    }

    static var defaultAuthSourceURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("auth.json", isDirectory: false)
    }

    static func resolveExecutablePath(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        var candidates: [String] = [
            fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/bin/codex")
                .path,
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ]
        if let pathEnv = environment["PATH"] {
            for entry in pathEnv.split(separator: ":") where !entry.isEmpty {
                candidates.append(URL(fileURLWithPath: String(entry)).appendingPathComponent("codex").path)
            }
        }
        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private enum ClientError: Error, Equatable {
        case disabled
        case cliMissing
        case authMissing
        case environmentSetupFailed
        case backoffActive
        case rpcError
        case invalidResponse
        case timeout
        case cancelled
        case superseded
        case sessionClosed
    }

    private enum SessionReadyOutcome {
        case ready
        case unavailable
        case timeout
        case cancelled
    }

    private struct PendingThreadStart {
        let generation: UInt64
        let requestId: Int64
        let isStandbyPrime: Bool
    }

    private struct ActiveWarmThread {
        let threadId: String
        let scopeKey: String
        var turnsUsed: Int
        var lastUsedNanos: UInt64
    }

    private enum TurnAbortReason {
        case timeout
        case cancelled
        case superseded
        case stopped
    }

    private enum TurnOutcome {
        case completed(text: String, firstTokenNanos: UInt64?)
        case failed
        case interrupted
        case timeout
        case cancelled
        case superseded
        case rpcError
        case sessionClosed
    }

    private struct RPCResponse: @unchecked Sendable {
        let result: [String: Any]?
        let hasError: Bool
    }

    private struct ActiveTurn {
        let generation: UInt64
        let threadId: String
        let startRequestId: Int64
        var turnId: String?
        var firstTokenAtNanos: UInt64?
        var streamedDeltaText = ""
        var completedItemText: String?
        var continuation: CheckedContinuation<TurnOutcome, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private let transport: any CodexProcessTransport
    private let executablePathProvider: @Sendable () -> String?
    private let isEnabledProvider: @Sendable () -> Bool
    private let codexHomeURL: URL
    private let codexCwdURL: URL
    private let authSourceURL: URL
    private let handshakeTimeoutNanoseconds: UInt64
    private let baseCrashBackoffNanoseconds: UInt64
    private let maxCrashBackoffNanoseconds: UInt64
    private let maxThreadsPerSession: Int
    private let warmThreadMaxTurns: Int
    private let warmThreadIdleTimeoutNanoseconds: UInt64
    private let enableStandbyPriming: Bool
    private let standbyPrimeTimeoutNanoseconds: UInt64
    private let standbyPrimeFailureCooldownNanoseconds: UInt64
    private let nowNanoseconds: @Sendable () -> UInt64
    private let diagnostics: DiagnosticsLog

    private var session: (any CodexProcessSession)?
    private var sessionID: UInt64 = 0
    private var lifecycleEpoch: UInt64 = 0
    private var readerTask: Task<Void, Never>?
    private var bootTask: Task<Bool, Never>?
    private var bootTaskID: UInt64 = 0
    private var initialized = false
    private var threadsStartedOnSession = 0
    private var consecutiveThreadStartTimeouts = 0

    private var activeWarmThread: ActiveWarmThread?
    private var standbyPrimedThreadId: String?
    private var standbyPrimeTask: Task<Void, Never>?
    private var standbyPrimeID: UInt64 = 0
    private var standbyPrimeCooldownUntilNanos: UInt64 = 0
    private var activeUserCompletions = 0

    private var nextRequestId: Int64 = 1
    private var nextGeneration: UInt64 = 1
    private var latestGeneration: UInt64 = 0
    private var pendingRPCs: [Int64: CheckedContinuation<RPCResponse, Error>] = [:]
    private var pendingThreadStart: PendingThreadStart?
    private var activeTurn: ActiveTurn?
    private var earlyTurnOutcomes: [UInt64: TurnOutcome] = [:]
    private var abortedGenerations: Set<UInt64> = []
    private var discardedTurnIds: Set<String> = []
    private var discardedTurnIdOrder: [String] = []
    private var abortedPendingTurnStarts: [Int64: String] = [:]
    private var abortedPendingTurnStartOrder: [Int64] = []
    private var abortedPendingThreadStarts: Set<Int64> = []
    private var abortedPendingThreadStartOrder: [Int64] = []

    private var consecutiveCrashFailures = 0
    private var backoffUntilNanos: UInt64 = 0
    private var isBooting = false

    init(
        transport: any CodexProcessTransport = ProcessCodexTransport(),
        executablePathProvider: @escaping @Sendable () -> String? = { CodexCloudPauseClient.resolveExecutablePath() },
        isEnabledProvider: @escaping @Sendable () -> Bool = { TildeSettings().cloudPauseThinkerEnabled },
        codexHomeURL: URL = CodexCloudPauseClient.defaultCodexHomeURL,
        codexCwdURL: URL = CodexCloudPauseClient.defaultCodexCwdURL,
        authSourceURL: URL = CodexCloudPauseClient.defaultAuthSourceURL,
        handshakeTimeoutNanoseconds: UInt64 = CodexCloudPauseClient.defaultHandshakeTimeoutNanoseconds,
        baseCrashBackoffNanoseconds: UInt64 = CodexCloudPauseClient.defaultBaseCrashBackoffNanoseconds,
        maxCrashBackoffNanoseconds: UInt64 = CodexCloudPauseClient.defaultMaxCrashBackoffNanoseconds,
        maxThreadsPerSession: Int = CodexCloudPauseClient.defaultMaxThreadsPerSession,
        warmThreadMaxTurns: Int = CodexCloudPauseClient.defaultWarmThreadMaxTurns,
        warmThreadIdleTimeoutNanoseconds: UInt64 = CodexCloudPauseClient.defaultWarmThreadIdleTimeoutNanoseconds,
        enableStandbyPriming: Bool = true,
        standbyPrimeTimeoutNanoseconds: UInt64 = CodexCloudPauseClient.defaultStandbyPrimeTimeoutNanoseconds,
        standbyPrimeFailureCooldownNanoseconds: UInt64 = CodexCloudPauseClient.defaultStandbyPrimeFailureCooldownNanoseconds,
        nowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        diagnostics: DiagnosticsLog = .shared
    ) {
        self.transport = transport
        self.executablePathProvider = executablePathProvider
        self.isEnabledProvider = isEnabledProvider
        self.codexHomeURL = codexHomeURL
        self.codexCwdURL = codexCwdURL
        self.authSourceURL = authSourceURL
        self.handshakeTimeoutNanoseconds = max(100_000_000, handshakeTimeoutNanoseconds)
        self.baseCrashBackoffNanoseconds = max(1_000_000, baseCrashBackoffNanoseconds)
        self.maxCrashBackoffNanoseconds = max(baseCrashBackoffNanoseconds, maxCrashBackoffNanoseconds)
        self.maxThreadsPerSession = max(1, maxThreadsPerSession)
        self.warmThreadMaxTurns = max(1, warmThreadMaxTurns)
        self.warmThreadIdleTimeoutNanoseconds = max(1_000_000, warmThreadIdleTimeoutNanoseconds)
        self.enableStandbyPriming = enableStandbyPriming
        self.standbyPrimeTimeoutNanoseconds = max(10_000_000, standbyPrimeTimeoutNanoseconds)
        self.standbyPrimeFailureCooldownNanoseconds = standbyPrimeFailureCooldownNanoseconds
        self.nowNanoseconds = nowNanoseconds
        self.diagnostics = diagnostics
    }

    func availabilityStatus() async -> CloudPauseClientStatus {
        guard isEnabledProvider() else { return .off }
        if isBooting { return .starting }
        if session != nil, session?.isRunning == true, initialized {
            return .ready
        }
        guard executablePathProvider() != nil else { return .cliMissing }
        guard authSourceExists() else { return .unavailable }
        if nowNanoseconds() < backoffUntilNanos { return .unavailable }
        return .ready
    }

    func prewarm() async {
        guard isEnabledProvider() else {
            await stop()
            return
        }
        guard executablePathProvider() != nil else { return }
        guard authSourceExists() else { return }
        guard nowNanoseconds() >= backoffUntilNanos else { return }
        let outcome = await ensureSessionReady(maxWaitNanoseconds: nil)
        if outcome == .ready {
            scheduleStandbyPrimeIfNeeded()
        }
    }

    /// Awaits any currently scheduled background standby prime task (used by
    /// unit tests for deterministic synchronization without wall-clock sleeps).
    func waitForStandbyPrime() async {
        let task = standbyPrimeTask
        await task?.value
    }

    func stop() async {
        lifecycleEpoch &+= 1
        latestGeneration &+= 1
        bootTaskID &+= 1
        bootTask?.cancel()
        bootTask = nil
        isBooting = false
        cancelStandbyPrime()
        abortPendingThreadStart(reason: .stopped)
        await abortActiveTurn(reason: .stopped)
        await unsubscribeWarmAndStandbyThreads()
        await tearDownSession(clearBackoff: true)
    }

    func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult {
        let startedAtNanos = nowNanoseconds()
        guard isEnabledProvider() else {
            await stop()
            return recordAndReturn(
                text: nil,
                outcome: .off,
                startedAtNanos: startedAtNanos,
                firstTokenAtNanos: nil,
                rotatedThread: false
            )
        }
        guard executablePathProvider() != nil else {
            return recordAndReturn(
                text: nil,
                outcome: .cliMissing,
                startedAtNanos: startedAtNanos,
                firstTokenAtNanos: nil,
                rotatedThread: false
            )
        }
        guard authSourceExists() else {
            return recordAndReturn(
                text: nil,
                outcome: .unavailable,
                startedAtNanos: startedAtNanos,
                firstTokenAtNanos: nil,
                rotatedThread: false
            )
        }
        if Task.isCancelled {
            return recordAndReturn(
                text: nil,
                outcome: .cancelled,
                startedAtNanos: startedAtNanos,
                firstTokenAtNanos: nil,
                rotatedThread: false
            )
        }
        if nowNanoseconds() < backoffUntilNanos {
            return recordAndReturn(
                text: nil,
                outcome: .unavailable,
                startedAtNanos: startedAtNanos,
                firstTokenAtNanos: nil,
                rotatedThread: false
            )
        }

        activeUserCompletions += 1
        var shouldPrimeStandbyOnExit = false
        defer {
            activeUserCompletions = max(0, activeUserCompletions - 1)
            if shouldPrimeStandbyOnExit {
                scheduleStandbyPrimeIfNeeded()
            }
        }

        let generation = nextGeneration
        nextGeneration &+= 1
        latestGeneration = generation
        trimAbortedGenerations()

        // User completions always take immediate priority over any in-flight
        // background standby prime or earlier user turn.
        cancelStandbyPrime()
        abortPendingThreadStart(reason: .superseded)
        await abortActiveTurn(reason: .superseded)

        let deadlineNanos = startedAtNanos &+ max(1_000_000, timeoutNanoseconds)
        var didRetryCrash = false
        var didRetryThreadError = false
        var rotatedThread = false

        while true {
            if Task.isCancelled || abortedGenerations.contains(generation) {
                return recordAndReturn(
                    text: nil,
                    outcome: .cancelled,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            if generation != latestGeneration {
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            guard isEnabledProvider() else {
                await stop()
                return recordAndReturn(
                    text: nil,
                    outcome: .off,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            let remainingForBoot = remainingNanoseconds(until: deadlineNanos)
            guard remainingForBoot > 0 else {
                return recordAndReturn(
                    text: nil,
                    outcome: .timeout,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }

            let readyOutcome = await ensureSessionReady(maxWaitNanoseconds: remainingForBoot)
            if Task.isCancelled || abortedGenerations.contains(generation) {
                return recordAndReturn(
                    text: nil,
                    outcome: .cancelled,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            if generation != latestGeneration {
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            guard isEnabledProvider() else {
                await stop()
                return recordAndReturn(
                    text: nil,
                    outcome: .off,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            switch readyOutcome {
            case .ready:
                break
            case .timeout:
                return recordAndReturn(
                    text: nil,
                    outcome: .timeout,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            case .cancelled:
                return recordAndReturn(
                    text: nil,
                    outcome: .cancelled,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            case .unavailable:
                let outcome: CloudPauseOutcome = executablePathProvider() == nil ? .cliMissing : .unavailable
                return recordAndReturn(
                    text: nil,
                    outcome: outcome,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }

            let threadId: String
            let priorTurnsOnThread: Int
            if let reusable = takeReusableWarmThread(for: scopeKey) {
                threadId = reusable.threadId
                priorTurnsOnThread = reusable.turnsUsed
                rotatedThread = false
            } else {
                if let oldWarm = activeWarmThread {
                    activeWarmThread = nil
                    await sendBestEffortThreadUnsubscribe(threadId: oldWarm.threadId)
                    if Task.isCancelled || abortedGenerations.contains(generation) {
                        return recordAndReturn(
                            text: nil,
                            outcome: .cancelled,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    }
                    if generation != latestGeneration {
                        return recordAndReturn(
                            text: nil,
                            outcome: .superseded,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    }
                    guard isEnabledProvider() else {
                        await stop()
                        return recordAndReturn(
                            text: nil,
                            outcome: .off,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    }
                    guard session?.isRunning == true, initialized else {
                        continue
                    }
                }

                if let promotedStandby = standbyPrimedThreadId {
                    standbyPrimedThreadId = nil
                    threadId = promotedStandby
                    // Count the standby prime turn already run on this thread so
                    // total thread turns never exceed `warmThreadMaxTurns` (8).
                    priorTurnsOnThread = 1
                    rotatedThread = true
                } else {
                    if threadsStartedOnSession >= maxThreadsPerSession {
                        await unsubscribeWarmAndStandbyThreads()
                        await tearDownSession(clearBackoff: false)
                        continue
                    }
                    let remainingForThread = remainingNanoseconds(until: deadlineNanos)
                    guard remainingForThread > 0 else {
                        return recordAndReturn(
                            text: nil,
                            outcome: .timeout,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    }
                    do {
                        threadId = try await startFreshThread(
                            generation: generation,
                            timeoutNanoseconds: remainingForThread,
                            isStandbyPrime: false
                        )
                        priorTurnsOnThread = 0
                        rotatedThread = true
                    } catch ClientError.timeout {
                        consecutiveThreadStartTimeouts += 1
                        if consecutiveThreadStartTimeouts >= Self.defaultMaxConsecutiveThreadStartTimeouts {
                            consecutiveThreadStartTimeouts = 0
                            await unsubscribeWarmAndStandbyThreads()
                            await tearDownSession(clearBackoff: false)
                            recordCrashFailure()
                        }
                        return recordAndReturn(
                            text: nil,
                            outcome: .timeout,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    } catch ClientError.cancelled {
                        return recordAndReturn(
                            text: nil,
                            outcome: .cancelled,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    } catch ClientError.superseded {
                        return recordAndReturn(
                            text: nil,
                            outcome: .superseded,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    } catch ClientError.rpcError, ClientError.invalidResponse {
                        if generation != latestGeneration {
                            return recordAndReturn(
                                text: nil,
                                outcome: .superseded,
                                startedAtNanos: startedAtNanos,
                                firstTokenAtNanos: nil,
                                rotatedThread: rotatedThread
                            )
                        }
                        if !didRetryThreadError, remainingNanoseconds(until: deadlineNanos) > 0 {
                            didRetryThreadError = true
                            continue
                        }
                        return recordAndReturn(
                            text: nil,
                            outcome: .unavailable,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    } catch {
                        if !isEnabledProvider() {
                            await stop()
                            return recordAndReturn(
                                text: nil,
                                outcome: .off,
                                startedAtNanos: startedAtNanos,
                                firstTokenAtNanos: nil,
                                rotatedThread: rotatedThread
                            )
                        }
                        if generation != latestGeneration {
                            return recordAndReturn(
                                text: nil,
                                outcome: .superseded,
                                startedAtNanos: startedAtNanos,
                                firstTokenAtNanos: nil,
                                rotatedThread: rotatedThread
                            )
                        }
                        await tearDownSession(clearBackoff: false)
                        if !didRetryCrash, remainingNanoseconds(until: deadlineNanos) > 0 {
                            didRetryCrash = true
                            continue
                        }
                        recordCrashFailure()
                        return recordAndReturn(
                            text: nil,
                            outcome: .unavailable,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    }
                }
            }

            if Task.isCancelled || abortedGenerations.contains(generation) {
                await sendBestEffortThreadUnsubscribe(threadId: threadId)
                await recycleSessionIfThreadLimitReached()
                return recordAndReturn(
                    text: nil,
                    outcome: .cancelled,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            if generation != latestGeneration {
                await sendBestEffortThreadUnsubscribe(threadId: threadId)
                await recycleSessionIfThreadLimitReached()
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            guard isEnabledProvider() else {
                await sendBestEffortThreadUnsubscribe(threadId: threadId)
                await stop()
                return recordAndReturn(
                    text: nil,
                    outcome: .off,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }

            let turnOutcome = await withTaskCancellationHandler {
                await self.runSingleTurn(
                    generation: generation,
                    threadId: threadId,
                    prompt: prompt,
                    deadlineNanos: deadlineNanos,
                    expectedStandbyPrimeID: nil
                )
            } onCancel: {
                Task {
                    await self.abortTurnIfMatching(generation: generation, reason: .cancelled)
                }
            }

            switch turnOutcome {
            case let .completed(rawText, firstTokenNanos):
                // Reset exponential crash backoff ONLY when a turn actually
                // finishes without crashing.
                consecutiveCrashFailures = 0
                backoffUntilNanos = 0
                if !isEnabledProvider() {
                    await sendBestEffortThreadUnsubscribe(threadId: threadId)
                    await stop()
                    return recordAndReturn(
                        text: nil,
                        outcome: .off,
                        startedAtNanos: startedAtNanos,
                        firstTokenAtNanos: firstTokenNanos,
                        rotatedThread: rotatedThread
                    )
                }
                if let scopeKey,
                   generation == latestGeneration,
                   session?.isRunning == true,
                   initialized {
                    activeWarmThread = ActiveWarmThread(
                        threadId: threadId,
                        scopeKey: scopeKey,
                        turnsUsed: priorTurnsOnThread + 1,
                        lastUsedNanos: nowNanoseconds()
                    )
                } else {
                    await sendBestEffortThreadUnsubscribe(threadId: threadId)
                }
                await recycleSessionIfThreadLimitReached()
                if session?.isRunning == true, initialized, isEnabledProvider() {
                    shouldPrimeStandbyOnExit = true
                }
                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    return recordAndReturn(
                        text: nil,
                        outcome: .empty,
                        startedAtNanos: startedAtNanos,
                        firstTokenAtNanos: firstTokenNanos,
                        rotatedThread: rotatedThread
                    )
                }
                return recordAndReturn(
                    text: rawText,
                    outcome: .completed,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: firstTokenNanos,
                    rotatedThread: rotatedThread
                )

            case .timeout:
                await recycleSessionIfThreadLimitReached()
                if session?.isRunning == true, initialized, isEnabledProvider() {
                    shouldPrimeStandbyOnExit = true
                }
                return recordAndReturn(
                    text: nil,
                    outcome: .timeout,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .cancelled:
                await recycleSessionIfThreadLimitReached()
                if session?.isRunning == true, initialized, isEnabledProvider() {
                    shouldPrimeStandbyOnExit = true
                }
                return recordAndReturn(
                    text: nil,
                    outcome: .cancelled,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .superseded:
                await recycleSessionIfThreadLimitReached()
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .interrupted:
                await recycleSessionIfThreadLimitReached()
                let mapped: CloudPauseOutcome = (generation != latestGeneration) ? .superseded : .cancelled
                if mapped == .cancelled, session?.isRunning == true, initialized, isEnabledProvider() {
                    shouldPrimeStandbyOnExit = true
                }
                return recordAndReturn(
                    text: nil,
                    outcome: mapped,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .rpcError, .failed:
                await recycleSessionIfThreadLimitReached()
                if !didRetryThreadError, remainingNanoseconds(until: deadlineNanos) > 0 {
                    didRetryThreadError = true
                    continue
                }
                if session?.isRunning == true, initialized, isEnabledProvider() {
                    shouldPrimeStandbyOnExit = true
                }
                return recordAndReturn(
                    text: nil,
                    outcome: .unavailable,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .sessionClosed:
                if !isEnabledProvider() {
                    await stop()
                    return recordAndReturn(
                        text: nil,
                        outcome: .off,
                        startedAtNanos: startedAtNanos,
                        firstTokenAtNanos: nil,
                        rotatedThread: rotatedThread
                    )
                }
                await tearDownSession(clearBackoff: false)
                if !didRetryCrash, remainingNanoseconds(until: deadlineNanos) > 0 {
                    didRetryCrash = true
                    continue
                }
                recordCrashFailure()
                return recordAndReturn(
                    text: nil,
                    outcome: .unavailable,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
        }
    }

    // MARK: - Isolated CODEX_HOME & Boot Handshake

    private func authSourceExists() -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: authSourceURL.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }

    private func prepareIsolatedEnvironment() throws -> [String: String] {
        guard authSourceExists() else {
            throw ClientError.authMissing
        }

        let fileManager = FileManager.default
        do {
            try ensureOwnerOnlyDirectory(at: codexHomeURL, fileManager: fileManager)
            try ensureOwnerOnlyDirectory(at: codexCwdURL, fileManager: fileManager)
            try ensureAuthSymlink(fileManager: fileManager)
            try writeLockedDownConfigTOML()
        } catch {
            throw ClientError.environmentSetupFailed
        }

        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHomeURL.path
        return environment
    }

    private func ensureOwnerOnlyDirectory(at url: URL, fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard Darwin.chmod(url.path, 0o700) == 0 else {
            throw ClientError.environmentSetupFailed
        }
    }

    private func ensureAuthSymlink(fileManager: FileManager) throws {
        let authLinkURL = codexHomeURL.appendingPathComponent("auth.json", isDirectory: false)
        if let existingDestination = try? fileManager.destinationOfSymbolicLink(atPath: authLinkURL.path),
           existingDestination == authSourceURL.path {
            return
        }
        var statBuf = stat()
        if Darwin.lstat(authLinkURL.path, &statBuf) == 0 {
            try fileManager.removeItem(at: authLinkURL)
        }
        try fileManager.createSymbolicLink(
            atPath: authLinkURL.path,
            withDestinationPath: authSourceURL.path
        )
    }

    private func writeLockedDownConfigTOML() throws {
        let configURL = codexHomeURL.appendingPathComponent("config.toml", isDirectory: false)
        let tempURL = codexHomeURL.appendingPathComponent(".config.toml.tmp.\(UUID().uuidString)", isDirectory: false)
        let configData = Data(Self.isolatedConfigTOML.utf8)

        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw ClientError.environmentSetupFailed
        }

        var writeOK = Darwin.fchmod(fd, 0o600) == 0
        if writeOK {
            var writtenTotal = 0
            configData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                while writtenTotal < configData.count {
                    let n = Darwin.write(fd, base.advanced(by: writtenTotal), configData.count - writtenTotal)
                    if n > 0 {
                        writtenTotal += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        writeOK = false
                        break
                    }
                }
            }
        }
        let closed = Darwin.close(fd) == 0
        guard writeOK, closed else {
            _ = Darwin.unlink(tempURL.path)
            throw ClientError.environmentSetupFailed
        }
        guard Darwin.rename(tempURL.path, configURL.path) == 0 else {
            _ = Darwin.unlink(tempURL.path)
            throw ClientError.environmentSetupFailed
        }
    }

    private func ensureSessionReady(maxWaitNanoseconds: UInt64?) async -> SessionReadyOutcome {
        guard isEnabledProvider() else { return .unavailable }
        if session != nil, session?.isRunning == true, initialized {
            if threadsStartedOnSession >= maxThreadsPerSession,
               activeWarmThread == nil,
               standbyPrimedThreadId == nil,
               activeTurn == nil,
               pendingThreadStart == nil {
                await tearDownSession(clearBackoff: false)
            } else {
                return .ready
            }
        }
        let task = startOrGetBootTask()
        return await awaitBootTask(task, maxWaitNanoseconds: maxWaitNanoseconds)
    }

    private func startOrGetBootTask() -> Task<Bool, Never> {
        if let existingBoot = bootTask {
            return existingBoot
        }
        bootTaskID &+= 1
        let currentBootID = bootTaskID
        isBooting = true
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            let ok = await self.performBoot()
            await self.finishBootTask(id: currentBootID)
            return ok
        }
        bootTask = task
        return task
    }

    private func finishBootTask(id: UInt64) {
        guard bootTaskID == id else { return }
        bootTask = nil
        isBooting = false
    }

    private nonisolated func awaitBootTask(
        _ task: Task<Bool, Never>,
        maxWaitNanoseconds: UInt64?
    ) async -> SessionReadyOutcome {
        guard let maxWaitNanoseconds else {
            let ok = await task.value
            return ok ? .ready : .unavailable
        }
        if Task.isCancelled { return .cancelled }
        if maxWaitNanoseconds == 0 { return .timeout }

        final class WaiterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<SessionReadyOutcome, Never>?
            private var pendingResult: SessionReadyOutcome?
            private var finished = false

            func install(_ cont: CheckedContinuation<SessionReadyOutcome, Never>) {
                let immediate: SessionReadyOutcome? = lock.withLock {
                    if finished { return nil }
                    if let pending = pendingResult {
                        finished = true
                        pendingResult = nil
                        return pending
                    }
                    continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }

            func resolve(_ outcome: SessionReadyOutcome) {
                let cont: CheckedContinuation<SessionReadyOutcome, Never>? = lock.withLock {
                    guard !finished else { return nil }
                    if let c = continuation {
                        finished = true
                        continuation = nil
                        return c
                    }
                    if pendingResult == nil {
                        pendingResult = outcome
                    }
                    return nil
                }
                cont?.resume(returning: outcome)
            }
        }

        let box = WaiterBox()
        let bootWatcher = Task {
            let ok = await task.value
            box.resolve(ok ? .ready : .unavailable)
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: maxWaitNanoseconds)
            guard !Task.isCancelled else { return }
            box.resolve(.timeout)
        }
        defer {
            bootWatcher.cancel()
            timer.cancel()
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    box.resolve(.cancelled)
                }
                box.install(continuation)
            }
        } onCancel: {
            box.resolve(.cancelled)
        }
    }

    private func performBoot() async -> Bool {
        let bootEpoch = lifecycleEpoch
        guard isEnabledProvider() else { return false }
        guard let executablePath = executablePathProvider() else { return false }
        guard authSourceExists() else { return false }
        guard nowNanoseconds() >= backoffUntilNanos else { return false }

        await tearDownSession(clearBackoff: false)

        guard lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() else {
            return false
        }

        let environment: [String: String]
        do {
            environment = try prepareIsolatedEnvironment()
        } catch ClientError.authMissing {
            return false
        } catch {
            if lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() {
                recordCrashFailure()
            }
            return false
        }

        guard lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() else {
            return false
        }

        let launched: any CodexProcessSession
        do {
            launched = try await transport.launch(
                executablePath: executablePath,
                arguments: Self.defaultLaunchArguments,
                currentDirectoryURL: codexCwdURL,
                environment: environment
            )
        } catch {
            if lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() {
                recordCrashFailure()
            }
            return false
        }

        // Guard against boot/stop orphan races and duplicate concurrent sessions.
        if lifecycleEpoch != bootEpoch || self.session != nil || Task.isCancelled || !isEnabledProvider() {
            await launched.terminate()
            return false
        }

        sessionID &+= 1
        let activeSessionID = sessionID
        session = launched
        initialized = false
        threadsStartedOnSession = 0
        consecutiveThreadStartTimeouts = 0
        pendingThreadStart = nil
        abortedPendingTurnStarts.removeAll()
        abortedPendingTurnStartOrder.removeAll()
        abortedPendingThreadStarts.removeAll()
        abortedPendingThreadStartOrder.removeAll()

        readerTask = Task { [weak self] in
            for await line in launched.incomingLines {
                guard let self else { break }
                await self.handleIncomingLine(line, sessionID: activeSessionID)
            }
            await self?.handleSessionEnded(sessionID: activeSessionID)
        }

        do {
            let initResponse = try await sendRPCRequest(
                method: "initialize",
                params: [
                    "clientInfo": [
                        "name": "tilde",
                        "version": "0.1.0",
                    ],
                ],
                timeoutNanoseconds: handshakeTimeoutNanoseconds
            )
            guard !initResponse.hasError else {
                throw ClientError.rpcError
            }

            guard lifecycleEpoch == bootEpoch, sessionID == activeSessionID, !Task.isCancelled, isEnabledProvider() else {
                if sessionID == activeSessionID {
                    await tearDownSession(clearBackoff: false)
                }
                return false
            }

            try await sendNotification(method: "initialized")

            guard lifecycleEpoch == bootEpoch, sessionID == activeSessionID, !Task.isCancelled, isEnabledProvider() else {
                if sessionID == activeSessionID {
                    await tearDownSession(clearBackoff: false)
                }
                return false
            }

            initialized = true
            return true
        } catch {
            if sessionID == activeSessionID {
                await tearDownSession(clearBackoff: false)
            }
            if lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() {
                recordCrashFailure()
            }
            return false
        }
    }

    private func startFreshThread(
        generation: UInt64,
        timeoutNanoseconds: UInt64,
        isStandbyPrime: Bool = false
    ) async throws -> String {
        let response = try await sendRPCRequest(
            method: "thread/start",
            params: [
                "model": Self.defaultModel,
                "serviceTier": Self.defaultServiceTier,
                "cwd": codexCwdURL.path,
                "approvalPolicy": "on-request",
                "sandbox": "read-only",
                "ephemeral": true,
                "baseInstructions": Self.defaultBaseInstructions,
            ],
            timeoutNanoseconds: timeoutNanoseconds,
            threadStartGeneration: generation,
            isStandbyPrimeThreadStart: isStandbyPrime
        )
        guard !response.hasError else {
            throw ClientError.rpcError
        }
        guard let result = response.result,
              let thread = result["thread"] as? [String: Any],
              let threadId = thread["id"] as? String,
              !threadId.isEmpty else {
            throw ClientError.invalidResponse
        }
        consecutiveThreadStartTimeouts = 0
        threadsStartedOnSession += 1
        return threadId
    }

    // MARK: - Warm Thread Reuse & Background Standby Priming

    private func takeReusableWarmThread(for scopeKey: String?) -> ActiveWarmThread? {
        guard let scopeKey,
              let warm = activeWarmThread,
              warm.scopeKey == scopeKey,
              warm.turnsUsed < warmThreadMaxTurns else {
            return nil
        }
        let now = nowNanoseconds()
        let idleNanos = now >= warm.lastUsedNanos ? (now - warm.lastUsedNanos) : 0
        guard idleNanos < warmThreadIdleTimeoutNanoseconds else {
            return nil
        }
        // Remove immediately before starting the turn so any abort, timeout,
        // cancellation, supersede, or RPC error can NEVER leave a tainted
        // warm thread behind for reuse.
        activeWarmThread = nil
        return warm
    }

    private func cancelStandbyPrime() {
        standbyPrimeID &+= 1
        standbyPrimeTask?.cancel()
        standbyPrimeTask = nil
    }

    private func unsubscribeWarmAndStandbyThreads() async {
        let warmId = activeWarmThread?.threadId
        let standbyId = standbyPrimedThreadId
        activeWarmThread = nil
        standbyPrimedThreadId = nil
        if let warmId {
            await sendBestEffortThreadUnsubscribe(threadId: warmId)
        }
        if let standbyId, standbyId != warmId {
            await sendBestEffortThreadUnsubscribe(threadId: standbyId)
        }
    }

    private func scheduleStandbyPrimeIfNeeded() {
        guard enableStandbyPriming,
              isEnabledProvider(),
              nowNanoseconds() >= standbyPrimeCooldownUntilNanos,
              standbyPrimedThreadId == nil,
              standbyPrimeTask == nil,
              activeUserCompletions == 0,
              activeTurn == nil,
              pendingThreadStart == nil,
              let activeSession = session,
              activeSession.isRunning,
              initialized,
              threadsStartedOnSession < maxThreadsPerSession else {
            return
        }
        standbyPrimeID &+= 1
        let primeID = standbyPrimeID
        let expectedSessionID = sessionID
        let expectedEpoch = lifecycleEpoch
        standbyPrimeTask = Task { [weak self] in
            await self?.performStandbyPrime(
                primeID: primeID,
                expectedSessionID: expectedSessionID,
                expectedEpoch: expectedEpoch
            )
        }
    }

    private func performStandbyPrime(
        primeID: UInt64,
        expectedSessionID: UInt64,
        expectedEpoch: UInt64
    ) async {
        defer {
            if standbyPrimeID == primeID {
                standbyPrimeTask = nil
            }
        }
        guard standbyPrimeID == primeID,
              sessionID == expectedSessionID,
              lifecycleEpoch == expectedEpoch,
              !Task.isCancelled,
              isEnabledProvider(),
              nowNanoseconds() >= standbyPrimeCooldownUntilNanos,
              standbyPrimedThreadId == nil,
              activeUserCompletions == 0,
              activeTurn == nil,
              pendingThreadStart == nil,
              let activeSession = session,
              activeSession.isRunning,
              initialized,
              threadsStartedOnSession < maxThreadsPerSession else {
            return
        }

        let primeGeneration = nextGeneration
        nextGeneration &+= 1
        let deadlineNanos = nowNanoseconds() &+ max(1_000_000, standbyPrimeTimeoutNanoseconds)

        let threadId: String
        do {
            threadId = try await startFreshThread(
                generation: primeGeneration,
                timeoutNanoseconds: standbyPrimeTimeoutNanoseconds,
                isStandbyPrime: true
            )
        } catch ClientError.cancelled, ClientError.superseded {
            return
        } catch {
            if lifecycleEpoch == expectedEpoch,
               isEnabledProvider(),
               activeUserCompletions == 0 {
                standbyPrimeCooldownUntilNanos = nowNanoseconds() &+ standbyPrimeFailureCooldownNanoseconds
            }
            return
        }

        guard standbyPrimeID == primeID,
              sessionID == expectedSessionID,
              lifecycleEpoch == expectedEpoch,
              !Task.isCancelled,
              isEnabledProvider(),
              standbyPrimedThreadId == nil,
              activeUserCompletions == 0 else {
            if sessionID == expectedSessionID {
                await sendBestEffortThreadUnsubscribe(threadId: threadId)
            }
            return
        }

        let outcome = await runSingleTurn(
            generation: primeGeneration,
            threadId: threadId,
            prompt: Self.standbyPrimePrompt,
            deadlineNanos: deadlineNanos,
            expectedStandbyPrimeID: primeID
        )

        switch outcome {
        case .completed:
            standbyPrimeCooldownUntilNanos = 0
            if standbyPrimeID == primeID,
               sessionID == expectedSessionID,
               lifecycleEpoch == expectedEpoch,
               !Task.isCancelled,
               isEnabledProvider(),
               standbyPrimedThreadId == nil,
               activeUserCompletions == 0 {
                standbyPrimedThreadId = threadId
            } else if sessionID == expectedSessionID {
                await sendBestEffortThreadUnsubscribe(threadId: threadId)
            }
        case .failed, .rpcError, .timeout, .sessionClosed:
            if lifecycleEpoch == expectedEpoch,
               isEnabledProvider(),
               activeUserCompletions == 0 {
                standbyPrimeCooldownUntilNanos = nowNanoseconds() &+ standbyPrimeFailureCooldownNanoseconds
            }
        case .interrupted, .cancelled, .superseded:
            break
        }
    }

    // MARK: - Single-Flight Turn Execution

    private func runSingleTurn(
        generation: UInt64,
        threadId: String,
        prompt: String,
        deadlineNanos: UInt64,
        expectedStandbyPrimeID: UInt64?
    ) async -> TurnOutcome {
        let isSuperseded: () -> Bool = {
            if let expectedStandbyPrimeID {
                return self.standbyPrimeID != expectedStandbyPrimeID || self.activeUserCompletions > 0
            }
            return generation != self.latestGeneration
        }
        if Task.isCancelled || abortedGenerations.contains(generation) {
            await sendBestEffortThreadUnsubscribe(threadId: threadId)
            return .cancelled
        }
        if isSuperseded() {
            await sendBestEffortThreadUnsubscribe(threadId: threadId)
            return .superseded
        }
        guard let activeSession = session, activeSession.isRunning, initialized else {
            return .sessionClosed
        }
        let remaining = remainingNanoseconds(until: deadlineNanos)
        guard remaining > 0 else {
            await sendBestEffortThreadUnsubscribe(threadId: threadId)
            return .timeout
        }

        let requestId = allocateRequestId()

        var turn = ActiveTurn(
            generation: generation,
            threadId: threadId,
            startRequestId: requestId
        )

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestId,
            "method": "turn/start",
            "params": [
                "threadId": threadId,
                "input": [
                    ["type": "text", "text": prompt],
                ],
                "effort": Self.defaultReasoningEffort,
            ],
        ]

        guard let encoded = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            await sendBestEffortThreadUnsubscribe(threadId: threadId)
            return .rpcError
        }

        turn.timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: remaining)
            guard !Task.isCancelled else { return }
            await self?.abortTurnIfMatching(generation: generation, reason: .timeout)
        }
        activeTurn = turn

        do {
            try await activeSession.sendLine(encoded)
        } catch {
            if let early = earlyTurnOutcomes.removeValue(forKey: generation) {
                await finalizeTurnUnsubscribeIfNeeded(outcome: early, threadId: threadId)
                return early
            }
            let finished = clearActiveTurn(ifMatching: generation)
            finished?.timeoutTask?.cancel()
            return .sessionClosed
        }

        let outcome: TurnOutcome
        if let early = earlyTurnOutcomes.removeValue(forKey: generation) {
            outcome = early
        } else if Task.isCancelled || abortedGenerations.contains(generation) {
            await abortTurnIfMatching(generation: generation, reason: .cancelled)
            outcome = earlyTurnOutcomes.removeValue(forKey: generation) ?? .cancelled
        } else if isSuperseded() {
            await abortTurnIfMatching(generation: generation, reason: .superseded)
            outcome = earlyTurnOutcomes.removeValue(forKey: generation) ?? .superseded
        } else {
            outcome = await withCheckedContinuation { (continuation: CheckedContinuation<TurnOutcome, Never>) in
                if let early = earlyTurnOutcomes.removeValue(forKey: generation) {
                    continuation.resume(returning: early)
                    return
                }
                guard var current = activeTurn, current.generation == generation else {
                    continuation.resume(returning: .sessionClosed)
                    return
                }
                current.continuation = continuation
                activeTurn = current
            }
        }

        await finalizeTurnUnsubscribeIfNeeded(outcome: outcome, threadId: threadId)
        return outcome
    }

    private func finalizeTurnUnsubscribeIfNeeded(outcome: TurnOutcome, threadId: String) async {
        switch outcome {
        case .completed:
            // Caller retains the clean thread (`activeWarmThread` / `standbyPrimedThreadId`)
            // or unsubscribes it immediately when `scopeKey == nil`.
            break
        case .failed, .interrupted, .rpcError:
            await sendBestEffortThreadUnsubscribe(threadId: threadId)
        case .timeout, .cancelled, .superseded, .sessionClosed:
            // Client-initiated aborts send `turn/interrupt` -> `thread/unsubscribe`
            // directly in `abortActiveTurn` (or in `handleRPCResponse` once a late
            // `turn/start` response reveals `turnId`). Closed sessions cannot send.
            break
        }
    }

    private func finishActiveTurn(_ turn: ActiveTurn, with outcome: TurnOutcome) {
        activeTurn = nil
        turn.timeoutTask?.cancel()
        if let continuation = turn.continuation {
            continuation.resume(returning: outcome)
        } else {
            earlyTurnOutcomes[turn.generation] = outcome
        }
    }

    private func abortPendingThreadStart(reason: TurnAbortReason) {
        guard let pending = pendingThreadStart else { return }
        let error: ClientError = (reason == .superseded) ? .superseded : .cancelled
        failPendingRPC(id: pending.requestId, error: error)
    }

    private func abortTurnIfMatching(generation: UInt64, reason: TurnAbortReason) async {
        if reason == .cancelled {
            abortedGenerations.insert(generation)
        }
        guard activeTurn?.generation == generation else { return }
        await abortActiveTurn(reason: reason)
    }

    private func abortActiveTurn(reason: TurnAbortReason) async {
        guard let turn = activeTurn else { return }
        activeTurn = nil
        turn.timeoutTask?.cancel()
        markTurnAborted(turn)

        if let turnId = turn.turnId, !turnId.isEmpty {
            await sendBestEffortTurnInterrupt(threadId: turn.threadId, turnId: turnId)
            await sendBestEffortThreadUnsubscribe(threadId: turn.threadId)
        } else if reason == .stopped {
            await sendBestEffortThreadUnsubscribe(threadId: turn.threadId)
        }

        let outcome: TurnOutcome
        switch reason {
        case .timeout: outcome = .timeout
        case .cancelled: outcome = .cancelled
        case .superseded: outcome = .superseded
        case .stopped: outcome = .cancelled
        }
        if let continuation = turn.continuation {
            continuation.resume(returning: outcome)
        } else {
            earlyTurnOutcomes[turn.generation] = outcome
        }
    }

    private func markTurnAborted(_ turn: ActiveTurn) {
        if let turnId = turn.turnId {
            recordDiscardedTurnId(turnId)
        } else {
            recordAbortedPendingTurnStart(requestId: turn.startRequestId, threadId: turn.threadId)
        }
    }

    private func sendBestEffortTurnInterrupt(threadId: String, turnId: String?) async {
        guard let turnId, !turnId.isEmpty, let activeSession = session, activeSession.isRunning else {
            return
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": allocateRequestId(),
            "method": "turn/interrupt",
            "params": [
                "threadId": threadId,
                "turnId": turnId,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        try? await activeSession.sendLine(data)
    }

    private func sendBestEffortThreadUnsubscribe(threadId: String) async {
        guard !threadId.isEmpty, let activeSession = session, activeSession.isRunning else {
            return
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": allocateRequestId(),
            "method": "thread/unsubscribe",
            "params": [
                "threadId": threadId,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        try? await activeSession.sendLine(data)
    }

    private func recycleSessionIfThreadLimitReached() async {
        guard threadsStartedOnSession >= maxThreadsPerSession,
              activeTurn == nil,
              pendingThreadStart == nil else {
            return
        }
        cancelStandbyPrime()
        await unsubscribeWarmAndStandbyThreads()
        await tearDownSession(clearBackoff: false)
    }

    private func sendServerRequestRejection(id: Any) async {
        guard let activeSession = session, activeSession.isRunning else { return }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": -32601,
                "message": "Server requests are disabled",
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        try? await activeSession.sendLine(data)
    }

    // MARK: - JSON-RPC Framing & Incoming Dispatch

    private func sendRPCRequest(
        method: String,
        params: [String: Any],
        timeoutNanoseconds: UInt64,
        threadStartGeneration: UInt64? = nil,
        isStandbyPrimeThreadStart: Bool = false
    ) async throws -> RPCResponse {
        guard let activeSession = session, activeSession.isRunning else {
            throw ClientError.sessionClosed
        }
        let requestId = allocateRequestId()
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestId,
            "method": method,
            "params": params,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            throw ClientError.invalidResponse
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.failPendingRPC(id: requestId, error: ClientError.timeout)
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RPCResponse, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: ClientError.cancelled)
                    return
                }
                if let threadStartGeneration {
                    pendingThreadStart = PendingThreadStart(
                        generation: threadStartGeneration,
                        requestId: requestId,
                        isStandbyPrime: isStandbyPrimeThreadStart
                    )
                }
                pendingRPCs[requestId] = continuation
                Task { [weak self] in
                    do {
                        try await activeSession.sendLine(data)
                    } catch {
                        await self?.failPendingRPC(id: requestId, error: ClientError.sessionClosed)
                    }
                }
            }
        } onCancel: {
            Task {
                await self.failPendingRPC(id: requestId, error: ClientError.cancelled)
            }
        }
    }

    private func sendNotification(method: String) async throws {
        guard let activeSession = session, activeSession.isRunning else {
            throw ClientError.sessionClosed
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            throw ClientError.invalidResponse
        }
        do {
            try await activeSession.sendLine(data)
        } catch {
            throw ClientError.sessionClosed
        }
    }

    private func failPendingRPC(id: Int64, error: Error) {
        if pendingThreadStart?.requestId == id {
            pendingThreadStart = nil
            if let clientError = error as? ClientError,
               clientError == .timeout || clientError == .cancelled || clientError == .superseded {
                recordAbortedPendingThreadStart(requestId: id)
            }
        }
        guard let continuation = pendingRPCs.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func handleIncomingLine(_ line: Data, sessionID incomingSessionID: UInt64) async {
        guard incomingSessionID == sessionID else { return }
        guard let json = try? JSONSerialization.jsonObject(with: line, options: []) as? [String: Any] else {
            return
        }

        let method = json["method"] as? String
        let rawId = json["id"]

        // JSON-RPC server request (has BOTH id and method): immediately reject
        // with -32601 preserving numeric vs string id; never route to handleNotification.
        if method != nil, let serverRequestId = extractServerRequestId(rawId) {
            await sendServerRequestRejection(id: serverRequestId)
            return
        }

        if let responseId = extractRequestId(rawId), method == nil {
            await handleRPCResponse(id: responseId, json: json)
            return
        }

        guard let method else { return }
        let params = json["params"] as? [String: Any] ?? [:]
        handleNotification(method: method, params: params)
    }

    private func handleRPCResponse(id: Int64, json: [String: Any]) async {
        let hasError = json["error"] != nil && !(json["error"] is NSNull)
        let result = json["result"] as? [String: Any]

        if let continuation = pendingRPCs.removeValue(forKey: id) {
            if pendingThreadStart?.requestId == id {
                pendingThreadStart = nil
            }
            continuation.resume(returning: RPCResponse(result: result, hasError: hasError))
            return
        }

        // Late `thread/start` response for a request that already timed out,
        // was cancelled, or was superseded: immediately unsubscribe the thread.
        if abortedPendingThreadStarts.remove(id) != nil {
            if !hasError,
               let thread = result?["thread"] as? [String: Any],
               let threadId = thread["id"] as? String,
               !threadId.isEmpty {
                threadsStartedOnSession += 1
                await sendBestEffortThreadUnsubscribe(threadId: threadId)
                await recycleSessionIfThreadLimitReached()
            }
            return
        }

        // Late `turn/start` response for a turn that was already superseded,
        // cancelled, or timed out before its `turnId` was known: discard the
        // returned turnId, immediately interrupt it on the server, and then
        // unsubscribe the thread.
        if let abortedThreadId = abortedPendingTurnStarts.removeValue(forKey: id) {
            if !hasError,
               let turnObj = result?["turn"] as? [String: Any],
               let turnId = turnObj["id"] as? String,
               !turnId.isEmpty {
                recordDiscardedTurnId(turnId)
                await sendBestEffortTurnInterrupt(threadId: abortedThreadId, turnId: turnId)
            }
            await sendBestEffortThreadUnsubscribe(threadId: abortedThreadId)
            return
        }

        if var turn = activeTurn, turn.startRequestId == id {
            if hasError {
                finishActiveTurn(turn, with: .rpcError)
                return
            }
            if let turnObj = result?["turn"] as? [String: Any],
               let turnId = turnObj["id"] as? String,
               !turnId.isEmpty {
                if discardedTurnIds.contains(turnId) {
                    finishActiveTurn(turn, with: .rpcError)
                    return
                }
                turn.turnId = turnId
                activeTurn = turn
            }
        }
    }

    private func handleNotification(method: String, params: [String: Any]) {
        guard var turn = activeTurn else { return }

        let notifThreadId = params["threadId"] as? String
        if let notifThreadId, notifThreadId != turn.threadId {
            return
        }

        switch method {
        case "turn/started":
            let notifTurnId = (params["turn"] as? [String: Any])?["id"] as? String
            guard matchesActiveTurn(notifTurnId, turn: turn) else { return }
            if turn.turnId == nil, let notifTurnId, !notifTurnId.isEmpty {
                turn.turnId = notifTurnId
                activeTurn = turn
            }

        case "item/agentMessage/delta":
            let notifTurnId = params["turnId"] as? String
            guard matchesActiveTurn(notifTurnId, turn: turn) else { return }
            if turn.turnId == nil, let notifTurnId, !notifTurnId.isEmpty {
                turn.turnId = notifTurnId
            }
            if let delta = params["delta"] as? String, !delta.isEmpty {
                if turn.firstTokenAtNanos == nil {
                    turn.firstTokenAtNanos = nowNanoseconds()
                }
                turn.streamedDeltaText += delta
            }
            activeTurn = turn

        case "item/completed":
            let notifTurnId = params["turnId"] as? String
            guard matchesActiveTurn(notifTurnId, turn: turn) else { return }
            if turn.turnId == nil, let notifTurnId, !notifTurnId.isEmpty {
                turn.turnId = notifTurnId
            }
            if let item = params["item"] as? [String: Any],
               item["type"] as? String == "agentMessage",
               let text = item["text"] as? String {
                if !text.isEmpty, turn.firstTokenAtNanos == nil {
                    turn.firstTokenAtNanos = nowNanoseconds()
                }
                turn.completedItemText = text
                activeTurn = turn
            }

        case "turn/completed":
            let turnObj = params["turn"] as? [String: Any]
            let notifTurnId = (turnObj?["id"] as? String) ?? (params["turnId"] as? String)
            guard matchesActiveTurn(notifTurnId, turn: turn) else { return }

            let status = turnObj?["status"] as? String
            if status == "failed" {
                finishActiveTurn(turn, with: .failed)
            } else if status == "interrupted" {
                finishActiveTurn(turn, with: .interrupted)
            } else {
                let finalText = turn.completedItemText ?? turn.streamedDeltaText
                finishActiveTurn(
                    turn,
                    with: .completed(text: finalText, firstTokenNanos: turn.firstTokenAtNanos)
                )
            }

        default:
            break
        }
    }

    private func matchesActiveTurn(_ notifTurnId: String?, turn: ActiveTurn) -> Bool {
        if let notifTurnId {
            if discardedTurnIds.contains(notifTurnId) {
                return false
            }
            if let expectedTurnId = turn.turnId, expectedTurnId != notifTurnId {
                return false
            }
        }
        return true
    }

    private func handleSessionEnded(sessionID endedSessionID: UInt64) async {
        guard endedSessionID == sessionID else { return }
        let endedSession = session
        readerTask = nil
        initialized = false
        threadsStartedOnSession = 0
        consecutiveThreadStartTimeouts = 0
        pendingThreadStart = nil
        cancelStandbyPrime()
        activeWarmThread = nil
        standbyPrimedThreadId = nil
        abortedPendingTurnStarts.removeAll()
        abortedPendingTurnStartOrder.removeAll()
        abortedPendingThreadStarts.removeAll()
        abortedPendingThreadStartOrder.removeAll()

        let rpcs = pendingRPCs
        pendingRPCs = [:]
        for (_, continuation) in rpcs {
            continuation.resume(throwing: ClientError.sessionClosed)
        }

        if let turn = activeTurn {
            finishActiveTurn(turn, with: .sessionClosed)
        }

        // Terminate the child BEFORE clearing `session = nil` so a child that
        // closes stdout without exiting can never be orphaned.
        if let endedSession {
            await endedSession.terminate()
        }
        if sessionID == endedSessionID {
            session = nil
        }
    }

    private func tearDownSession(clearBackoff: Bool) async {
        let oldSession = session
        let oldReader = readerTask
        sessionID &+= 1
        session = nil
        readerTask = nil
        initialized = false
        threadsStartedOnSession = 0
        consecutiveThreadStartTimeouts = 0
        pendingThreadStart = nil
        cancelStandbyPrime()
        activeWarmThread = nil
        standbyPrimedThreadId = nil
        discardedTurnIds.removeAll()
        discardedTurnIdOrder.removeAll()
        abortedPendingTurnStarts.removeAll()
        abortedPendingTurnStartOrder.removeAll()
        abortedPendingThreadStarts.removeAll()
        abortedPendingThreadStartOrder.removeAll()

        if clearBackoff {
            consecutiveCrashFailures = 0
            backoffUntilNanos = 0
            standbyPrimeCooldownUntilNanos = 0
        }

        let rpcs = pendingRPCs
        pendingRPCs = [:]
        for (_, continuation) in rpcs {
            continuation.resume(throwing: ClientError.sessionClosed)
        }

        if let turn = activeTurn {
            finishActiveTurn(turn, with: .sessionClosed)
        }

        oldReader?.cancel()
        if let oldSession {
            await oldSession.terminate()
        }
    }

    // MARK: - Helpers & Diagnostics

    private func allocateRequestId() -> Int64 {
        let id = nextRequestId
        nextRequestId += 1
        return id
    }

    private func clearActiveTurn(ifMatching generation: UInt64) -> ActiveTurn? {
        guard let current = activeTurn, current.generation == generation else { return nil }
        activeTurn = nil
        return current
    }

    private func recordDiscardedTurnId(_ turnId: String) {
        guard discardedTurnIds.insert(turnId).inserted else { return }
        discardedTurnIdOrder.append(turnId)
        if discardedTurnIdOrder.count > 64 {
            let evicted = discardedTurnIdOrder.removeFirst()
            discardedTurnIds.remove(evicted)
        }
    }

    private func recordAbortedPendingTurnStart(requestId: Int64, threadId: String) {
        if abortedPendingTurnStarts[requestId] == nil {
            abortedPendingTurnStartOrder.append(requestId)
        }
        abortedPendingTurnStarts[requestId] = threadId
        if abortedPendingTurnStartOrder.count > 64 {
            let evicted = abortedPendingTurnStartOrder.removeFirst()
            abortedPendingTurnStarts.removeValue(forKey: evicted)
        }
    }

    private func recordAbortedPendingThreadStart(requestId: Int64) {
        guard abortedPendingThreadStarts.insert(requestId).inserted else { return }
        abortedPendingThreadStartOrder.append(requestId)
        if abortedPendingThreadStartOrder.count > 64 {
            let evicted = abortedPendingThreadStartOrder.removeFirst()
            abortedPendingThreadStarts.remove(evicted)
        }
    }

    private func trimAbortedGenerations() {
        let floor = latestGeneration.saturatingSubtract(32)
        if abortedGenerations.count > 64 {
            abortedGenerations = abortedGenerations.filter { $0 >= floor }
        }
        if earlyTurnOutcomes.count > 64 {
            earlyTurnOutcomes = earlyTurnOutcomes.filter { $0.key >= floor }
        }
    }

    private func recordCrashFailure() {
        consecutiveCrashFailures += 1
        let shift = min(consecutiveCrashFailures - 1, 10)
        let multiplier = UInt64(1) << shift
        let (product, overflow) = baseCrashBackoffNanoseconds.multipliedReportingOverflow(by: multiplier)
        let delay = overflow ? maxCrashBackoffNanoseconds : min(maxCrashBackoffNanoseconds, product)
        let clampedDelay = min(maxCrashBackoffNanoseconds, max(baseCrashBackoffNanoseconds, delay))
        backoffUntilNanos = nowNanoseconds() &+ clampedDelay
    }

    private func remainingNanoseconds(until deadlineNanos: UInt64) -> UInt64 {
        let now = nowNanoseconds()
        return deadlineNanos > now ? (deadlineNanos - now) : 0
    }

    private func extractRequestId(_ value: Any?) -> Int64? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.int64Value
        }
        if let int64 = value as? Int64 { return int64 }
        if let int = value as? Int { return Int64(int) }
        return nil
    }

    private func extractServerRequestId(_ value: Any?) -> Any? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number
        }
        return nil
    }

    private func recordAndReturn(
        text: String?,
        outcome: CloudPauseOutcome,
        startedAtNanos: UInt64,
        firstTokenAtNanos: UInt64?,
        rotatedThread: Bool
    ) -> CloudPauseResult {
        let endedAtNanos = nowNanoseconds()
        let totalMs = Int((endedAtNanos >= startedAtNanos ? (endedAtNanos - startedAtNanos) : 0) / 1_000_000)
        let firstTokenMs: Int?
        if let firstTokenAtNanos {
            let delta = firstTokenAtNanos >= startedAtNanos ? (firstTokenAtNanos - startedAtNanos) : 0
            firstTokenMs = Int(delta / 1_000_000)
        } else {
            firstTokenMs = nil
        }

        // Privacy-safe diagnostics only: numeric timings, fixed outcome enum,
        // and boolean thread rotation flag. Never log prompts or completions.
        diagnostics.record(
            "cloud-pause-timing",
            metadata: [
                "firstTokenMilliseconds": firstTokenMs.map(String.init) ?? "none",
                "totalMilliseconds": String(totalMs),
                "outcome": outcome.rawValue,
                "rotatedThread": rotatedThread ? "true" : "false",
            ]
        )

        return CloudPauseResult(
            text: text,
            outcome: outcome,
            firstTokenMilliseconds: firstTokenMs,
            totalMilliseconds: totalMs,
            rotatedThread: rotatedThread
        )
    }
}

private extension UInt64 {
    func saturatingSubtract(_ rhs: UInt64) -> UInt64 {
        self > rhs ? self - rhs : 0
    }
}
