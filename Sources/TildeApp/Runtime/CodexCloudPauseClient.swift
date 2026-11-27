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

protocol CloudPauseCompletionServing: Sendable {
    func complete(prompt: String, timeoutNanoseconds: UInt64) async -> CloudPauseResult
    func prewarm() async
    func stop() async
    func availabilityStatus() async -> CloudPauseClientStatus
}

extension CloudPauseCompletionServing {
    func complete(prompt: String) async -> CloudPauseResult {
        await complete(prompt: prompt, timeoutNanoseconds: CodexCloudPauseClient.defaultTimeoutNanoseconds)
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
    func launch(executablePath: String, arguments: [String]) async throws -> any CodexProcessSession
}

enum CodexProcessTransportError: Error, Sendable {
    case launchFailed
    case writeFailed
    case sessionClosed
}

/// Real Foundation `Process` stdio transport for `codex app-server`.
/// Uses non-blocking `readabilityHandler` feeding an `AsyncStream<Data>` and
/// sets `F_SETNOSIGPIPE` on stdin so a crashed child can never raise `SIGPIPE`.
final class ProcessCodexTransport: CodexProcessTransport, Sendable {
    init() {}

    func launch(executablePath: String, arguments: [String]) async throws -> any CodexProcessSession {
        try ProcessCodexSession(executablePath: executablePath, arguments: arguments)
    }
}

private final class ProcessCodexSession: CodexProcessSession, @unchecked Sendable {
    let incomingLines: AsyncStream<Data>

    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let ioQueue = DispatchQueue(label: "bar.r3d.tilde.codex-process-io")
    private let stateLock = NSLock()
    private var buffer = Data()
    private var closed = false
    private let continuation: AsyncStream<Data>.Continuation

    var isRunning: Bool {
        stateLock.withLock { !closed } && process.isRunning
    }

    init(executablePath: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/tmp", isDirectory: true)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.incomingLines = stream
        self.continuation = continuation
        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            continuation.finish()
            throw CodexProcessTransportError.launchFailed
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            self.ioQueue.async {
                self.consumeStdoutChunk(chunk)
            }
        }
    }

    func sendLine(_ line: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async { [self] in
                guard stateLock.withLock({ !closed }) else {
                    continuation.resume(throwing: CodexProcessTransportError.sessionClosed)
                    return
                }
                do {
                    var payload = line
                    payload.append(0x0A)
                    try stdinHandle.write(contentsOf: payload)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: CodexProcessTransportError.writeFailed)
                }
            }
        }
    }

    func terminate() async {
        let shouldShutdown = stateLock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldShutdown else { return }

        stdoutHandle.readabilityHandler = nil
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            ioQueue.async { [self] in
                try? stdinHandle.close()
                try? stdoutHandle.close()
                continuation.finish()
                done.resume()
            }
        }

        let child = process
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                LlamaServerProcessHost.shutDownNow(child)
                done.resume()
            }
        }
    }

    private func consumeStdoutChunk(_ chunk: Data) {
        guard stateLock.withLock({ !closed }) else { return }
        if chunk.isEmpty {
            finishFromEOF()
            return
        }
        buffer.append(chunk)
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            var lineSlice = buffer[buffer.startIndex..<newlineIndex]
            if lineSlice.last == 0x0D {
                lineSlice = lineSlice.dropLast()
            }
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if !lineSlice.isEmpty {
                continuation.yield(Data(lineSlice))
            }
        }
    }

    private func finishFromEOF() {
        let didClose = stateLock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard didClose else { return }
        stdoutHandle.readabilityHandler = nil
        try? stdinHandle.close()
        try? stdoutHandle.close()
        continuation.finish()
    }
}

/// Persistent, warm, OFF-by-default `codex app-server` JSON-RPC client for
/// optional cloud pause completions (`gpt-6.2-sol`, `ultrafast`, `low`).
///
/// Key invariants:
/// - Never spawns a child process when `isEnabled()` is `false`.
/// - Reuses one warm ephemeral `thread/start` across turns, rotating after
///   `maxTurnsPerThread` turns or `maxIdleSeconds` idle time.
/// - Single-flight: at most one cloud turn in flight; superseding, timeout, or
///   task cancellation sends best-effort `turn/interrupt` and isolates turn IDs
///   so late output from an earlier turn can never leak into a newer request.
/// - One-shot automatic crash recovery with exponential backoff so a broken CLI
///   never spin-loops.
/// - Privacy-safe diagnostics only (`cloud-pause-timing` with numeric timings,
///   fixed outcome enum, and boolean `rotatedThread` — never prompt or output).
actor CodexCloudPauseClient: CloudPauseCompletionServing {
    static let defaultModel = "gpt-6.2-sol"
    static let defaultReasoningEffort = "low"
    static let defaultServiceTier = "ultrafast"
    static let defaultTimeoutNanoseconds: UInt64 = 3_500_000_000
    static let defaultHandshakeTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let defaultMaxTurnsPerThread = 12
    static let defaultMaxIdleSeconds: TimeInterval = 600
    static let defaultBaseCrashBackoffNanoseconds: UInt64 = 2_000_000_000
    static let defaultMaxCrashBackoffNanoseconds: UInt64 = 60_000_000_000

    static let defaultLaunchArguments: [String] = [
        "app-server",
        "-c", #"model="gpt-6.2-sol""#,
        "-c", #"model_reasoning_effort="low""#,
        "-c", #"service_tier="ultrafast""#,
    ]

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

    private enum ClientError: Error {
        case disabled
        case cliMissing
        case backoffActive
        case rpcError
        case invalidResponse
        case timeout
        case cancelled
        case sessionClosed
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
    private let maxTurnsPerThread: Int
    private let maxIdleNanoseconds: UInt64
    private let handshakeTimeoutNanoseconds: UInt64
    private let baseCrashBackoffNanoseconds: UInt64
    private let maxCrashBackoffNanoseconds: UInt64
    private let nowNanoseconds: @Sendable () -> UInt64
    private let diagnostics: DiagnosticsLog

    private var session: (any CodexProcessSession)?
    private var sessionID: UInt64 = 0
    private var readerTask: Task<Void, Never>?
    private var bootTask: Task<Bool, Never>?
    private var initialized = false
    private var currentThreadId: String?
    private var turnsOnCurrentThread = 0
    private var lastTurnCompletedAtNanos: UInt64?
    private var forceRotateThreadOnNextTurn = false

    private var nextRequestId: Int64 = 1
    private var nextGeneration: UInt64 = 1
    private var latestGeneration: UInt64 = 0
    private var pendingRPCs: [Int64: CheckedContinuation<RPCResponse, Error>] = [:]
    private var activeTurn: ActiveTurn?
    private var earlyTurnOutcomes: [UInt64: TurnOutcome] = [:]
    private var abortedGenerations: Set<UInt64> = []
    private var discardedTurnIds: Set<String> = []
    private var discardedTurnIdOrder: [String] = []

    private var consecutiveCrashFailures = 0
    private var backoffUntilNanos: UInt64 = 0
    private var isBooting = false

    init(
        transport: any CodexProcessTransport = ProcessCodexTransport(),
        executablePathProvider: @escaping @Sendable () -> String? = { CodexCloudPauseClient.resolveExecutablePath() },
        isEnabledProvider: @escaping @Sendable () -> Bool = { TildeSettings().cloudPauseThinkerEnabled },
        maxTurnsPerThread: Int = CodexCloudPauseClient.defaultMaxTurnsPerThread,
        maxIdleSeconds: TimeInterval = CodexCloudPauseClient.defaultMaxIdleSeconds,
        handshakeTimeoutNanoseconds: UInt64 = CodexCloudPauseClient.defaultHandshakeTimeoutNanoseconds,
        baseCrashBackoffNanoseconds: UInt64 = CodexCloudPauseClient.defaultBaseCrashBackoffNanoseconds,
        maxCrashBackoffNanoseconds: UInt64 = CodexCloudPauseClient.defaultMaxCrashBackoffNanoseconds,
        nowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        diagnostics: DiagnosticsLog = .shared
    ) {
        self.transport = transport
        self.executablePathProvider = executablePathProvider
        self.isEnabledProvider = isEnabledProvider
        self.maxTurnsPerThread = max(1, maxTurnsPerThread)
        self.maxIdleNanoseconds = UInt64(max(0, maxIdleSeconds) * 1_000_000_000)
        self.handshakeTimeoutNanoseconds = max(100_000_000, handshakeTimeoutNanoseconds)
        self.baseCrashBackoffNanoseconds = max(1_000_000, baseCrashBackoffNanoseconds)
        self.maxCrashBackoffNanoseconds = max(baseCrashBackoffNanoseconds, maxCrashBackoffNanoseconds)
        self.nowNanoseconds = nowNanoseconds
        self.diagnostics = diagnostics
    }

    func availabilityStatus() async -> CloudPauseClientStatus {
        guard isEnabledProvider() else { return .off }
        if isBooting { return .starting }
        if session != nil, session?.isRunning == true, initialized, currentThreadId != nil {
            return .ready
        }
        guard executablePathProvider() != nil else { return .cliMissing }
        if nowNanoseconds() < backoffUntilNanos { return .unavailable }
        return .ready
    }

    func prewarm() async {
        guard isEnabledProvider() else { return }
        guard executablePathProvider() != nil else { return }
        guard nowNanoseconds() >= backoffUntilNanos else { return }
        _ = await ensureSessionAndThreadReady()
    }

    func stop() async {
        latestGeneration &+= 1
        bootTask?.cancel()
        bootTask = nil
        isBooting = false
        await abortActiveTurn(reason: .stopped)
        await tearDownSession(clearBackoff: true)
    }

    func complete(prompt: String, timeoutNanoseconds: UInt64) async -> CloudPauseResult {
        let startedAtNanos = nowNanoseconds()
        guard isEnabledProvider() else {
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

        let generation = nextGeneration
        nextGeneration &+= 1
        latestGeneration = generation
        trimAbortedGenerations()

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
                return recordAndReturn(
                    text: nil,
                    outcome: .off,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            guard remainingNanoseconds(until: deadlineNanos) > 0 else {
                return recordAndReturn(
                    text: nil,
                    outcome: .timeout,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }

            let ready = await ensureSessionAndThreadReady()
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
            guard ready else {
                let outcome: CloudPauseOutcome = executablePathProvider() == nil ? .cliMissing : .unavailable
                return recordAndReturn(
                    text: nil,
                    outcome: outcome,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }

            let rotationResult = await rotateThreadIfNeeded(deadlineNanos: deadlineNanos)
            switch rotationResult {
            case .ok(let didRotate):
                if didRotate { rotatedThread = true }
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
            case .sessionBroken:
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

            if generation != latestGeneration {
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            guard let threadId = currentThreadId else {
                recordCrashFailure()
                return recordAndReturn(
                    text: nil,
                    outcome: .unavailable,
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
                    deadlineNanos: deadlineNanos
                )
            } onCancel: {
                Task {
                    await self.abortTurnIfMatching(generation: generation, reason: .cancelled)
                }
            }

            switch turnOutcome {
            case let .completed(rawText, firstTokenNanos):
                consecutiveCrashFailures = 0
                backoffUntilNanos = 0
                lastTurnCompletedAtNanos = nowNanoseconds()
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

            case .superseded:
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .interrupted:
                let mapped: CloudPauseOutcome = (generation != latestGeneration) ? .superseded : .cancelled
                return recordAndReturn(
                    text: nil,
                    outcome: mapped,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .rpcError, .failed:
                if !didRetryThreadError, remainingNanoseconds(until: deadlineNanos) > 0 {
                    didRetryThreadError = true
                    forceRotateThreadOnNextTurn = true
                    continue
                }
                return recordAndReturn(
                    text: nil,
                    outcome: .unavailable,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .sessionClosed:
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

    // MARK: - Boot & Handshake

    private func ensureSessionAndThreadReady() async -> Bool {
        guard isEnabledProvider() else { return false }
        if session != nil, session?.isRunning == true, initialized, currentThreadId != nil {
            return true
        }
        if let existingBoot = bootTask {
            return await existingBoot.value
        }

        isBooting = true
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.performBoot()
        }
        bootTask = task
        let ok = await task.value
        if bootTask == task {
            bootTask = nil
            isBooting = false
        }
        return ok
    }

    private func performBoot() async -> Bool {
        guard isEnabledProvider() else { return false }
        guard let executablePath = executablePathProvider() else { return false }
        guard nowNanoseconds() >= backoffUntilNanos else { return false }

        await tearDownSession(clearBackoff: false)

        let launched: any CodexProcessSession
        do {
            launched = try await transport.launch(
                executablePath: executablePath,
                arguments: Self.defaultLaunchArguments
            )
        } catch {
            recordCrashFailure()
            return false
        }

        sessionID &+= 1
        let activeSessionID = sessionID
        session = launched
        initialized = false
        currentThreadId = nil
        turnsOnCurrentThread = 0
        lastTurnCompletedAtNanos = nil
        forceRotateThreadOnNextTurn = false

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

            try await sendNotification(method: "initialized")
            initialized = true

            let threadId = try await startFreshThread(timeoutNanoseconds: handshakeTimeoutNanoseconds)
            currentThreadId = threadId
            turnsOnCurrentThread = 0
            lastTurnCompletedAtNanos = nil
            forceRotateThreadOnNextTurn = false
            consecutiveCrashFailures = 0
            backoffUntilNanos = 0
            return true
        } catch {
            await tearDownSession(clearBackoff: false)
            recordCrashFailure()
            return false
        }
    }

    private enum ThreadRotationResult {
        case ok(rotated: Bool)
        case timeout
        case cancelled
        case sessionBroken
    }

    private func rotateThreadIfNeeded(deadlineNanos: UInt64) async -> ThreadRotationResult {
        let now = nowNanoseconds()
        let idleExpired: Bool
        if let lastTurnCompletedAtNanos {
            idleExpired = now >= lastTurnCompletedAtNanos
                && (now - lastTurnCompletedAtNanos) >= maxIdleNanoseconds
        } else {
            idleExpired = false
        }

        let needsRotation = currentThreadId == nil
            || forceRotateThreadOnNextTurn
            || turnsOnCurrentThread >= maxTurnsPerThread
            || idleExpired

        guard needsRotation else { return .ok(rotated: false) }
        let hadExistingThread = currentThreadId != nil

        let remaining = remainingNanoseconds(until: deadlineNanos)
        guard remaining > 0 else { return .timeout }

        do {
            let newThreadId = try await startFreshThread(timeoutNanoseconds: remaining)
            currentThreadId = newThreadId
            turnsOnCurrentThread = 0
            lastTurnCompletedAtNanos = nil
            forceRotateThreadOnNextTurn = false
            return .ok(rotated: hadExistingThread)
        } catch ClientError.timeout {
            return .timeout
        } catch ClientError.cancelled {
            return .cancelled
        } catch {
            return .sessionBroken
        }
    }

    private func startFreshThread(timeoutNanoseconds: UInt64) async throws -> String {
        let response = try await sendRPCRequest(
            method: "thread/start",
            params: [
                "model": Self.defaultModel,
                "cwd": "/tmp",
                "approvalPolicy": "never",
                "sandbox": "read-only",
                "ephemeral": true,
            ],
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard !response.hasError,
              let result = response.result,
              let thread = result["thread"] as? [String: Any],
              let threadId = thread["id"] as? String,
              !threadId.isEmpty else {
            throw ClientError.invalidResponse
        }
        return threadId
    }

    // MARK: - Single-Flight Turn Execution

    private func runSingleTurn(
        generation: UInt64,
        threadId: String,
        prompt: String,
        deadlineNanos: UInt64
    ) async -> TurnOutcome {
        if Task.isCancelled || abortedGenerations.contains(generation) {
            return .cancelled
        }
        if generation != latestGeneration {
            return .superseded
        }
        guard let activeSession = session, activeSession.isRunning, initialized else {
            return .sessionClosed
        }
        let remaining = remainingNanoseconds(until: deadlineNanos)
        guard remaining > 0 else { return .timeout }

        let requestId = allocateRequestId()
        turnsOnCurrentThread += 1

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
                return early
            }
            let finished = clearActiveTurn(ifMatching: generation)
            finished?.timeoutTask?.cancel()
            return .sessionClosed
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<TurnOutcome, Never>) in
            if let early = earlyTurnOutcomes.removeValue(forKey: generation) {
                continuation.resume(returning: early)
                return
            }
            if Task.isCancelled || abortedGenerations.contains(generation) {
                let stale = clearActiveTurn(ifMatching: generation)
                stale?.timeoutTask?.cancel()
                if let stale {
                    markTurnAborted(stale)
                }
                continuation.resume(returning: .cancelled)
                return
            }
            if generation != latestGeneration {
                let stale = clearActiveTurn(ifMatching: generation)
                stale?.timeoutTask?.cancel()
                if let stale {
                    markTurnAborted(stale)
                }
                continuation.resume(returning: .superseded)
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

    private func finishActiveTurn(_ turn: ActiveTurn, with outcome: TurnOutcome) {
        activeTurn = nil
        turn.timeoutTask?.cancel()
        if let continuation = turn.continuation {
            continuation.resume(returning: outcome)
        } else {
            earlyTurnOutcomes[turn.generation] = outcome
        }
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

        if reason != .stopped {
            await sendBestEffortTurnInterrupt(threadId: turn.threadId, turnId: turn.turnId)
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
            // If a turn aborted before its turnId was known, force a fresh
            // thread on the next request so un-keyed late notifications from
            // this thread can never leak into a newer turn.
            forceRotateThreadOnNextTurn = true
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

    // MARK: - JSON-RPC Framing & Incoming Dispatch

    private func sendRPCRequest(
        method: String,
        params: [String: Any],
        timeoutNanoseconds: UInt64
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
        guard let continuation = pendingRPCs.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func handleIncomingLine(_ line: Data, sessionID incomingSessionID: UInt64) {
        guard incomingSessionID == sessionID else { return }
        guard let json = try? JSONSerialization.jsonObject(with: line, options: []) as? [String: Any] else {
            return
        }

        let method = json["method"] as? String
        if let responseId = extractRequestId(json["id"]), method == nil {
            handleRPCResponse(id: responseId, json: json)
            return
        }

        guard let method else { return }
        let params = json["params"] as? [String: Any] ?? [:]
        handleNotification(method: method, params: params)
    }

    private func handleRPCResponse(id: Int64, json: [String: Any]) {
        let hasError = json["error"] != nil && !(json["error"] is NSNull)
        let result = json["result"] as? [String: Any]

        if let continuation = pendingRPCs.removeValue(forKey: id) {
            continuation.resume(returning: RPCResponse(result: result, hasError: hasError))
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

    private func handleSessionEnded(sessionID endedSessionID: UInt64) {
        guard endedSessionID == sessionID else { return }
        session = nil
        readerTask = nil
        initialized = false
        currentThreadId = nil
        turnsOnCurrentThread = 0
        lastTurnCompletedAtNanos = nil
        forceRotateThreadOnNextTurn = false

        let rpcs = pendingRPCs
        pendingRPCs = [:]
        for (_, continuation) in rpcs {
            continuation.resume(throwing: ClientError.sessionClosed)
        }

        if let turn = activeTurn {
            finishActiveTurn(turn, with: .sessionClosed)
        }
    }

    private func tearDownSession(clearBackoff: Bool) async {
        let oldSession = session
        let oldReader = readerTask
        sessionID &+= 1
        session = nil
        readerTask = nil
        initialized = false
        currentThreadId = nil
        turnsOnCurrentThread = 0
        lastTurnCompletedAtNanos = nil
        forceRotateThreadOnNextTurn = false
        discardedTurnIds.removeAll()
        discardedTurnIdOrder.removeAll()

        if clearBackoff {
            consecutiveCrashFailures = 0
            backoffUntilNanos = 0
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
        if let int64 = value as? Int64 { return int64 }
        if let int = value as? Int { return Int64(int) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.int64Value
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
