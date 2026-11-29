import Darwin
import Foundation
import TildeCore

/// Persistent, warm, OFF-by-default Google Antigravity ACP JSON-RPC client for
/// optional cloud pause completions (`gemini-4-neon` default, `gemini-4-hydrogen`).
///
/// Key invariants (full safety, privacy, and lifecycle parity with
/// `CodexCloudPauseClient`):
/// - Never spawns a child process when `isEnabledProvider()` is `false`, and
///   immediately stops any warm child when `isEnabledProvider()` transitions to
///   `false`.
/// - Verifies `<geminiDirPath>/antigravity` exists before launching (never
///   reading or logging auth files); returns `.unavailable` with zero process
///   launches when absent.
/// - Launches `agy` / `antigravity` with `["acp", "--stdio", "--disable-telemetry",
///   "--include-default-customizations=false", "--sandbox", "--gemini-dir",
///   <geminiDirPath>, "--app-data-dir", "antigravity"]` inside an empty
///   owner-only (`0700`) private `cwd`, sends empty `clientCapabilities: {}` on
///   `initialize`, passes `mcpServers: []` on `session/new`, configures
///   `mode = "default"`, `model = <modelId>`, `thought_level = "low"`, and
///   immediately rejects every JSON-RPC server request (`id` + `method`) with
///   `-32601` (preserving numeric vs string `id`) so `session/request_permission`
///   and any tool/fs/terminal request can never execute or hang a turn.
/// - Collects ONLY `agent_message_chunk` text from `session/update` notifications
///   (explicitly ignoring `agent_thought_chunk` and all other update types).
/// - Maintains one same-scope warm ACP session (`activeWarmSession`, capped at
///   `warmSessionMaxTurns` = 8 total turns including any standby prime turn and
///   `warmSessionIdleTimeoutNanoseconds` = 300 s) plus one clean, zero-user-data
///   pre-primed standby session (`standbyPrimedSessionId`, primed with static
///   `"Session warmup. Output only: <ready>"`). Any scope change, `scopeKey == nil`,
///   turn/idle expiry, or abort immediately sends `session/cancel` (if active) +
///   `session/close` so no sessions accumulate in RAM and zero cross-conversation
///   bleed occurs. Recycles the child process after `maxSessionsPerProcess` (256)
///   sessions as a memory backstop.
/// - Exponential crash backoff resets on clean completion or intentional
///   `stop()` (never merely on process boot).
/// - Privacy-safe diagnostics only (`cloud-pause-timing` with numeric timings,
///   fixed outcome enum, and boolean `rotatedThread` — never prompt or output).
actor AntigravityCloudPauseClient: CloudPauseCompletionServing {
    static let defaultModel = "gemini-4-neon"
    static let hydrogenModel = "gemini-4-hydrogen"
    static let flashModel = "gemini-3.8-flash"
    static let sonnetModel = "claude-sonnet-5-5"
    static let defaultMode = "default"
    static let defaultThoughtLevel = "low"
    static let defaultTimeoutNanoseconds: UInt64 = 6_000_000_000
    static let defaultHandshakeTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let defaultBaseCrashBackoffNanoseconds: UInt64 = 2_000_000_000
    static let defaultMaxCrashBackoffNanoseconds: UInt64 = 60_000_000_000
    static let defaultMaxSessionsPerProcess = 256
    static let defaultMaxConsecutiveSessionStartTimeouts = 3
    static let defaultWarmSessionMaxTurns = 8
    static let defaultWarmSessionIdleTimeoutNanoseconds: UInt64 = 300_000_000_000
    static let defaultStandbyPrimeTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let defaultStandbyPrimeFailureCooldownNanoseconds: UInt64 = 30_000_000_000
    /// Static zero-user-data prompt used to pre-prime a clean standby session.
    static let standbyPrimePrompt = "Session warmup. Output only: <ready>"

    static var defaultCwdURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(TildeProductProfile.current.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("antigravity-cwd", isDirectory: true)
    }

    static var defaultGeminiDirURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini", isDirectory: true)
    }

    static func launchArguments(geminiDirPath: String) -> [String] {
        [
            "acp",
            "--stdio",
            "--disable-telemetry",
            "--include-default-customizations=false",
            "--sandbox",
            "--gemini-dir",
            geminiDirPath,
            "--app-data-dir",
            "antigravity",
        ]
    }

    /// Discovers the Antigravity CLI executable in priority order:
    /// 1. `~/.local/bin/agy`
    /// 2. `/opt/homebrew/bin/agy`
    /// 3. `/usr/local/bin/agy`
    /// 4. `agy` on `PATH`
    /// 5. Newest regular executable matching
    ///    `~/.t3/tools/antigravity-acp/darwin-arm64/versions/*/antigravity`
    ///    (sorted by modification date descending, then version name descending;
    ///    ignores symlinks and non-executables).
    static func resolveExecutablePath(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL? = nil,
        searchStandardBinPaths: Bool = true
    ) -> String? {
        let home = homeDirectoryURL ?? fileManager.homeDirectoryForCurrentUser
        var candidates: [String] = [
            home.appendingPathComponent(".local/bin/agy").path,
        ]
        if searchStandardBinPaths {
            candidates.append("/opt/homebrew/bin/agy")
            candidates.append("/usr/local/bin/agy")
        }
        if let pathEnv = environment["PATH"] {
            for entry in pathEnv.split(separator: ":") {
                let dir = String(entry)
                guard dir.hasPrefix("/") else { continue }
                candidates.append(URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("agy").path)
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

        return resolveNewestT3ManagedAntigravityBinary(
            homeDirectoryURL: home,
            fileManager: fileManager
        )
    }

    private static func resolveNewestT3ManagedAntigravityBinary(
        homeDirectoryURL: URL,
        fileManager: FileManager
    ) -> String? {
        let versionsDir = homeDirectoryURL
            .appendingPathComponent(".t3/tools/antigravity-acp/darwin-arm64/versions", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: versionsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        struct Candidate {
            let path: String
            let versionName: String
            let mtimeSec: Int
            let mtimeNsec: Int
        }

        var found: [Candidate] = []
        for versionDir in entries {
            var dirStat = stat()
            guard Darwin.lstat(versionDir.path, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let binaryURL = versionDir.appendingPathComponent("antigravity", isDirectory: false)
            var fileStat = stat()
            guard Darwin.lstat(binaryURL.path, &fileStat) == 0,
                  (fileStat.st_mode & S_IFMT) == S_IFREG,
                  fileManager.isExecutableFile(atPath: binaryURL.path) else {
                continue
            }
            found.append(Candidate(
                path: binaryURL.path,
                versionName: versionDir.lastPathComponent,
                mtimeSec: fileStat.st_mtimespec.tv_sec,
                mtimeNsec: fileStat.st_mtimespec.tv_nsec
            ))
        }

        found.sort { lhs, rhs in
            if lhs.mtimeSec != rhs.mtimeSec {
                return lhs.mtimeSec > rhs.mtimeSec
            }
            if lhs.mtimeNsec != rhs.mtimeNsec {
                return lhs.mtimeNsec > rhs.mtimeNsec
            }
            return lhs.versionName.compare(rhs.versionName, options: [.numeric, .literal]) == .orderedDescending
        }
        return found.first?.path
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

    private enum ProcessReadyOutcome {
        case ready
        case unavailable
        case timeout
        case cancelled
    }

    private struct PendingSessionSetup {
        let generation: UInt64
        let requestId: Int64
        let isSessionNew: Bool
        let isStandbyPrime: Bool
    }

    private struct ActiveWarmSession {
        let acpSessionId: String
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
        let acpSessionId: String
        let promptRequestId: Int64
        var firstTokenAtNanos: UInt64?
        var streamedText = ""
        /// Hands the caller the whole streamed text after each chunk.
        var onText: (@Sendable (String) -> Void)?
        var continuation: CheckedContinuation<TurnOutcome, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private let modelId: String
    /// This turn's session: how long getting it took and which kind it was
    /// (`warm` reused, `standby` pre-primed, `fresh` new). Reset per turn;
    /// reported on `cloud-pause-timing` and the `@@` speed scoreboard.
    private var turnSessionMilliseconds: Int?
    private var turnSessionKind: String?
    /// Whether this turn finished on the reply's end marker instead of the
    /// CLI's own (slower) "turn done".
    private var turnEndedAtMarker = false
    /// When this turn's prompt went out and its last chunk arrived, to tell
    /// app-side queueing from CLI and network time.
    private var turnPromptSentNanos: UInt64?
    private var turnLastChunkNanos: UInt64?
    /// Per-turn text observers, by generation, so a superseded turn never
    /// receives a newer turn's observer.
    private var textObservers: [UInt64: @Sendable (String) -> Void] = [:]
    private let transport: any CodexProcessTransport
    private let executablePathProvider: @Sendable () -> String?
    private let isEnabledProvider: @Sendable () -> Bool
    private let cwdURL: URL
    private let geminiDirURL: URL
    private let handshakeTimeoutNanoseconds: UInt64
    private let baseCrashBackoffNanoseconds: UInt64
    private let maxCrashBackoffNanoseconds: UInt64
    private let maxSessionsPerProcess: Int
    private let warmSessionMaxTurns: Int
    private let warmSessionIdleTimeoutNanoseconds: UInt64
    private let enableStandbyPriming: Bool
    private let standbyPrimeTimeoutNanoseconds: UInt64
    private let standbyPrimeFailureCooldownNanoseconds: UInt64
    private let nowNanoseconds: @Sendable () -> UInt64
    private let diagnostics: DiagnosticsLog

    private var processSession: (any CodexProcessSession)?
    private var processSessionID: UInt64 = 0
    private var lifecycleEpoch: UInt64 = 0
    private var readerTask: Task<Void, Never>?
    private var bootTask: Task<Bool, Never>?
    private var bootTaskID: UInt64 = 0
    private var initialized = false
    private var sessionsStartedOnProcess = 0
    private var consecutiveSessionStartTimeouts = 0

    private var activeWarmSession: ActiveWarmSession?
    private var standbyPrimedSessionId: String?
    private var standbyPrimeTask: Task<Void, Never>?
    private var standbyPrimeID: UInt64 = 0
    private var standbyPrimeCooldownUntilNanos: UInt64 = 0
    private var activeUserCompletions = 0

    private var nextRequestId: Int64 = 1
    private var nextGeneration: UInt64 = 1
    private var latestGeneration: UInt64 = 0
    private var pendingRPCs: [Int64: CheckedContinuation<RPCResponse, Error>] = [:]
    private var pendingSessionSetup: PendingSessionSetup?
    private var activeTurn: ActiveTurn?
    private var earlyTurnOutcomes: [UInt64: TurnOutcome] = [:]
    private var abortedGenerations: Set<UInt64> = []
    private var discardedSessionIds: Set<String> = []
    private var discardedSessionIdOrder: [String] = []
    private var abortedPendingSessionStarts: Set<Int64> = []
    private var abortedPendingSessionStartOrder: [Int64] = []

    private var consecutiveCrashFailures = 0
    private var backoffUntilNanos: UInt64 = 0
    private var isBooting = false

    init(
        modelId: String = AntigravityCloudPauseClient.defaultModel,
        transport: any CodexProcessTransport = ProcessCodexTransport(),
        executablePathProvider: @escaping @Sendable () -> String? = { AntigravityCloudPauseClient.resolveExecutablePath() },
        isEnabledProvider: @escaping @Sendable () -> Bool = { TildeSettings().cloudPauseThinkerEnabled },
        cwdURL: URL = AntigravityCloudPauseClient.defaultCwdURL,
        geminiDirURL: URL = AntigravityCloudPauseClient.defaultGeminiDirURL,
        handshakeTimeoutNanoseconds: UInt64 = AntigravityCloudPauseClient.defaultHandshakeTimeoutNanoseconds,
        baseCrashBackoffNanoseconds: UInt64 = AntigravityCloudPauseClient.defaultBaseCrashBackoffNanoseconds,
        maxCrashBackoffNanoseconds: UInt64 = AntigravityCloudPauseClient.defaultMaxCrashBackoffNanoseconds,
        maxSessionsPerProcess: Int = AntigravityCloudPauseClient.defaultMaxSessionsPerProcess,
        warmSessionMaxTurns: Int = AntigravityCloudPauseClient.defaultWarmSessionMaxTurns,
        warmSessionIdleTimeoutNanoseconds: UInt64 = AntigravityCloudPauseClient.defaultWarmSessionIdleTimeoutNanoseconds,
        enableStandbyPriming: Bool = true,
        standbyPrimeTimeoutNanoseconds: UInt64 = AntigravityCloudPauseClient.defaultStandbyPrimeTimeoutNanoseconds,
        standbyPrimeFailureCooldownNanoseconds: UInt64 = AntigravityCloudPauseClient.defaultStandbyPrimeFailureCooldownNanoseconds,
        nowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        diagnostics: DiagnosticsLog = .shared
    ) {
        self.modelId = modelId
        self.transport = transport
        self.executablePathProvider = executablePathProvider
        self.isEnabledProvider = isEnabledProvider
        self.cwdURL = cwdURL
        self.geminiDirURL = geminiDirURL
        self.handshakeTimeoutNanoseconds = max(100_000_000, handshakeTimeoutNanoseconds)
        self.baseCrashBackoffNanoseconds = max(1_000_000, baseCrashBackoffNanoseconds)
        self.maxCrashBackoffNanoseconds = max(baseCrashBackoffNanoseconds, maxCrashBackoffNanoseconds)
        self.maxSessionsPerProcess = max(1, maxSessionsPerProcess)
        self.warmSessionMaxTurns = max(1, warmSessionMaxTurns)
        self.warmSessionIdleTimeoutNanoseconds = max(1_000_000, warmSessionIdleTimeoutNanoseconds)
        self.enableStandbyPriming = enableStandbyPriming
        self.standbyPrimeTimeoutNanoseconds = max(10_000_000, standbyPrimeTimeoutNanoseconds)
        self.standbyPrimeFailureCooldownNanoseconds = standbyPrimeFailureCooldownNanoseconds
        self.nowNanoseconds = nowNanoseconds
        self.diagnostics = diagnostics
    }

    func complete(prompt: String, scopeKey: String? = nil) async -> CloudPauseResult {
        await complete(
            prompt: prompt,
            timeoutNanoseconds: Self.defaultTimeoutNanoseconds,
            scopeKey: scopeKey
        )
    }

    func availabilityStatus() async -> CloudPauseClientStatus {
        guard isEnabledProvider() else { return .off }
        if isBooting { return .starting }
        if processSession != nil, processSession?.isRunning == true, initialized {
            return .ready
        }
        guard executablePathProvider() != nil else { return .cliMissing }
        guard antigravityDirExists() else { return .unavailable }
        if nowNanoseconds() < backoffUntilNanos { return .unavailable }
        return .ready
    }

    func prewarm() async {
        guard isEnabledProvider() else {
            await stop()
            return
        }
        guard executablePathProvider() != nil else { return }
        guard antigravityDirExists() else { return }
        guard nowNanoseconds() >= backoffUntilNanos else { return }
        let outcome = await ensureProcessReady(maxWaitNanoseconds: nil)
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
        abortPendingSessionSetup(reason: .stopped)
        await abortActiveTurn(reason: .stopped)
        await closeWarmAndStandbySessions()
        await tearDownProcess(clearBackoff: true)
    }

    func complete(
        prompt: String,
        timeoutNanoseconds: UInt64,
        scopeKey: String?,
        onText: (@Sendable (String) -> Void)?
    ) async -> CloudPauseResult {
        pendingTextObserver = onText
        return await complete(prompt: prompt, timeoutNanoseconds: timeoutNanoseconds, scopeKey: scopeKey)
    }

    /// Set by the observing `complete` just before it calls through; taken
    /// by the turn's generation the moment it is allocated.
    private var pendingTextObserver: (@Sendable (String) -> Void)?

    func complete(prompt: String, timeoutNanoseconds: UInt64, scopeKey: String?) async -> CloudPauseResult {
        let observer = pendingTextObserver
        pendingTextObserver = nil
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
        guard antigravityDirExists() else {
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
        textObservers = [:]
        if let observer { textObservers[generation] = observer }
        defer { textObservers.removeValue(forKey: generation) }

        // User completions always take immediate priority over any in-flight
        // background standby prime or earlier user turn.
        cancelStandbyPrime()
        abortPendingSessionSetup(reason: .superseded)
        await abortActiveTurn(reason: .superseded)

        let deadlineNanos = startedAtNanos &+ max(1_000_000, timeoutNanoseconds)
        var didRetryCrash = false
        var didRetrySessionError = false
        var rotatedThread = false
        turnSessionMilliseconds = nil
        turnSessionKind = nil
        turnEndedAtMarker = false
        turnPromptSentNanos = nil
        turnLastChunkNanos = nil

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

            let readyOutcome = await ensureProcessReady(maxWaitNanoseconds: remainingForBoot)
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

            let acpSessionId: String
            let priorTurnsOnSession: Int
            if let reusable = takeReusableWarmSession(for: scopeKey) {
                acpSessionId = reusable.acpSessionId
                priorTurnsOnSession = reusable.turnsUsed
                rotatedThread = false
                turnSessionKind = "warm"
            } else {
                if let oldWarm = activeWarmSession {
                    activeWarmSession = nil
                    await sendBestEffortSessionClose(acpSessionId: oldWarm.acpSessionId)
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
                    guard processSession?.isRunning == true, initialized else {
                        continue
                    }
                }

                if let promotedStandby = standbyPrimedSessionId {
                    standbyPrimedSessionId = nil
                    acpSessionId = promotedStandby
                    // Count the standby prime turn already run on this session
                    // so total turns never exceed `warmSessionMaxTurns` (8).
                    priorTurnsOnSession = 1
                    rotatedThread = true
                    turnSessionKind = "standby"
                } else {
                    if sessionsStartedOnProcess >= maxSessionsPerProcess {
                        await closeWarmAndStandbySessions()
                        await tearDownProcess(clearBackoff: false)
                        continue
                    }
                    let remainingForSession = remainingNanoseconds(until: deadlineNanos)
                    guard remainingForSession > 0 else {
                        return recordAndReturn(
                            text: nil,
                            outcome: .timeout,
                            startedAtNanos: startedAtNanos,
                            firstTokenAtNanos: nil,
                            rotatedThread: rotatedThread
                        )
                    }
                    do {
                        acpSessionId = try await startFreshACPSession(
                            generation: generation,
                            deadlineNanos: deadlineNanos,
                            isStandbyPrime: false,
                            expectedStandbyPrimeID: nil
                        )
                        priorTurnsOnSession = 0
                        rotatedThread = true
                        turnSessionKind = "fresh"
                    } catch ClientError.timeout {
                        consecutiveSessionStartTimeouts += 1
                        if consecutiveSessionStartTimeouts >= Self.defaultMaxConsecutiveSessionStartTimeouts {
                            consecutiveSessionStartTimeouts = 0
                            await closeWarmAndStandbySessions()
                            await tearDownProcess(clearBackoff: false)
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
                    } catch ClientError.disabled {
                        await stop()
                        return recordAndReturn(
                            text: nil,
                            outcome: .off,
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
                        if !didRetrySessionError, remainingNanoseconds(until: deadlineNanos) > 0 {
                            didRetrySessionError = true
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
                        await tearDownProcess(clearBackoff: false)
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

            turnSessionMilliseconds = Int((nowNanoseconds() &- startedAtNanos) / 1_000_000)
            if Task.isCancelled || abortedGenerations.contains(generation) {
                await sendBestEffortSessionClose(acpSessionId: acpSessionId)
                await recycleProcessIfSessionLimitReached()
                return recordAndReturn(
                    text: nil,
                    outcome: .cancelled,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            if generation != latestGeneration {
                await sendBestEffortSessionClose(acpSessionId: acpSessionId)
                await recycleProcessIfSessionLimitReached()
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )
            }
            guard isEnabledProvider() else {
                await sendBestEffortSessionClose(acpSessionId: acpSessionId)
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
                    acpSessionId: acpSessionId,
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
                    await sendBestEffortSessionClose(acpSessionId: acpSessionId)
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
                   processSession?.isRunning == true,
                   initialized,
                   !discardedSessionIds.contains(acpSessionId) {
                    activeWarmSession = ActiveWarmSession(
                        acpSessionId: acpSessionId,
                        scopeKey: scopeKey,
                        turnsUsed: priorTurnsOnSession + 1,
                        lastUsedNanos: nowNanoseconds()
                    )
                } else {
                    await sendBestEffortSessionClose(acpSessionId: acpSessionId)
                }
                await recycleProcessIfSessionLimitReached()
                if processSession?.isRunning == true, initialized, isEnabledProvider() {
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
                await recycleProcessIfSessionLimitReached()
                if processSession?.isRunning == true, initialized, isEnabledProvider() {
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
                await recycleProcessIfSessionLimitReached()
                if processSession?.isRunning == true, initialized, isEnabledProvider() {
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
                await recycleProcessIfSessionLimitReached()
                return recordAndReturn(
                    text: nil,
                    outcome: .superseded,
                    startedAtNanos: startedAtNanos,
                    firstTokenAtNanos: nil,
                    rotatedThread: rotatedThread
                )

            case .interrupted:
                await recycleProcessIfSessionLimitReached()
                let mapped: CloudPauseOutcome = (generation != latestGeneration) ? .superseded : .cancelled
                if mapped == .cancelled, processSession?.isRunning == true, initialized, isEnabledProvider() {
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
                await recycleProcessIfSessionLimitReached()
                if !didRetrySessionError, remainingNanoseconds(until: deadlineNanos) > 0 {
                    didRetrySessionError = true
                    continue
                }
                if processSession?.isRunning == true, initialized, isEnabledProvider() {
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
                await tearDownProcess(clearBackoff: false)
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

    // MARK: - Isolated CWD & ACP Boot Handshake

    private func antigravityDirExists() -> Bool {
        var isDirectory: ObjCBool = false
        let path = geminiDirURL.appendingPathComponent("antigravity", isDirectory: true).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private func prepareIsolatedCwd() throws {
        guard antigravityDirExists() else {
            throw ClientError.authMissing
        }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: cwdURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard Darwin.chmod(cwdURL.path, 0o700) == 0 else {
                throw ClientError.environmentSetupFailed
            }
        } catch {
            throw ClientError.environmentSetupFailed
        }
    }

    private func ensureProcessReady(maxWaitNanoseconds: UInt64?) async -> ProcessReadyOutcome {
        guard isEnabledProvider() else { return .unavailable }
        if processSession != nil, processSession?.isRunning == true, initialized {
            if sessionsStartedOnProcess >= maxSessionsPerProcess,
               activeWarmSession == nil,
               standbyPrimedSessionId == nil,
               activeTurn == nil,
               pendingSessionSetup == nil {
                await tearDownProcess(clearBackoff: false)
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
    ) async -> ProcessReadyOutcome {
        guard let maxWaitNanoseconds else {
            let ok = await task.value
            return ok ? .ready : .unavailable
        }
        if Task.isCancelled { return .cancelled }
        if maxWaitNanoseconds == 0 { return .timeout }

        final class WaiterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<ProcessReadyOutcome, Never>?
            private var pendingResult: ProcessReadyOutcome?
            private var finished = false

            func install(_ cont: CheckedContinuation<ProcessReadyOutcome, Never>) {
                let immediate: ProcessReadyOutcome? = lock.withLock {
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

            func resolve(_ outcome: ProcessReadyOutcome) {
                let cont: CheckedContinuation<ProcessReadyOutcome, Never>? = lock.withLock {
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
        guard antigravityDirExists() else { return false }
        guard nowNanoseconds() >= backoffUntilNanos else { return false }

        await tearDownProcess(clearBackoff: false)

        guard lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() else {
            return false
        }

        do {
            try prepareIsolatedCwd()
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
                arguments: Self.launchArguments(geminiDirPath: geminiDirURL.path),
                currentDirectoryURL: cwdURL,
                environment: ProcessInfo.processInfo.environment
            )
        } catch {
            if lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() {
                recordCrashFailure()
            }
            return false
        }

        // Guard against boot/stop orphan races and duplicate concurrent sessions.
        if lifecycleEpoch != bootEpoch || self.processSession != nil || Task.isCancelled || !isEnabledProvider() {
            await launched.terminate()
            return false
        }

        processSessionID &+= 1
        let activeProcessID = processSessionID
        processSession = launched
        initialized = false
        sessionsStartedOnProcess = 0
        consecutiveSessionStartTimeouts = 0
        pendingSessionSetup = nil
        abortedPendingSessionStarts.removeAll()
        abortedPendingSessionStartOrder.removeAll()

        readerTask = Task { [weak self] in
            for await line in launched.incomingLines {
                guard let self else { break }
                await self.handleIncomingLine(line, processSessionID: activeProcessID)
            }
            await self?.handleProcessEnded(processSessionID: activeProcessID)
        }

        do {
            // Empty `clientCapabilities: {}` explicitly disables client fs/terminal capabilities.
            let initResponse = try await sendRPCRequest(
                method: "initialize",
                params: [
                    "protocolVersion": 1,
                    "clientCapabilities": [String: Any](),
                ],
                timeoutNanoseconds: handshakeTimeoutNanoseconds
            )
            guard !initResponse.hasError else {
                throw ClientError.rpcError
            }

            guard lifecycleEpoch == bootEpoch,
                  processSessionID == activeProcessID,
                  !Task.isCancelled,
                  isEnabledProvider() else {
                if processSessionID == activeProcessID {
                    await tearDownProcess(clearBackoff: false)
                }
                return false
            }

            initialized = true
            return true
        } catch {
            if processSessionID == activeProcessID {
                await tearDownProcess(clearBackoff: false)
            }
            if lifecycleEpoch == bootEpoch, !Task.isCancelled, isEnabledProvider() {
                recordCrashFailure()
            }
            return false
        }
    }

    // MARK: - ACP Session Creation & Configuration

    private func startFreshACPSession(
        generation: UInt64,
        deadlineNanos: UInt64,
        isStandbyPrime: Bool,
        expectedStandbyPrimeID: UInt64?
    ) async throws -> String {
        let isSuperseded: () -> Bool = {
            if let expectedStandbyPrimeID {
                return self.standbyPrimeID != expectedStandbyPrimeID || self.activeUserCompletions > 0
            }
            return generation != self.latestGeneration
        }

        let remainingForNew = remainingNanoseconds(until: deadlineNanos)
        guard remainingForNew > 0 else { throw ClientError.timeout }

        let newResponse = try await sendRPCRequest(
            method: "session/new",
            params: [
                "cwd": cwdURL.path,
                "mcpServers": [Any](),
            ],
            timeoutNanoseconds: remainingForNew,
            setupGeneration: generation,
            isSessionNew: true,
            isStandbyPrime: isStandbyPrime
        )
        guard !newResponse.hasError else {
            throw ClientError.rpcError
        }
        guard let result = newResponse.result,
              let acpSessionId = result["sessionId"] as? String,
              !acpSessionId.isEmpty else {
            throw ClientError.invalidResponse
        }
        consecutiveSessionStartTimeouts = 0
        sessionsStartedOnProcess += 1

        let configSteps: [(String, String)] = [
            ("mode", Self.defaultMode),
            ("model", modelId),
            ("thought_level", Self.defaultThoughtLevel),
        ]

        do {
            for (configId, value) in configSteps {
                if Task.isCancelled || abortedGenerations.contains(generation) {
                    throw ClientError.cancelled
                }
                if isSuperseded() {
                    throw ClientError.superseded
                }
                guard isEnabledProvider() else {
                    throw ClientError.disabled
                }
                let remaining = remainingNanoseconds(until: deadlineNanos)
                guard remaining > 0 else {
                    throw ClientError.timeout
                }
                let cfgResponse = try await sendRPCRequest(
                    method: "session/set_config_option",
                    params: [
                        "sessionId": acpSessionId,
                        "configId": configId,
                        "value": value,
                    ],
                    timeoutNanoseconds: remaining,
                    setupGeneration: generation,
                    isSessionNew: false,
                    isStandbyPrime: isStandbyPrime
                )
                guard !cfgResponse.hasError else {
                    throw ClientError.rpcError
                }
            }
            return acpSessionId
        } catch {
            await sendBestEffortSessionClose(acpSessionId: acpSessionId)
            throw error
        }
    }

    // MARK: - Warm Session Reuse & Background Standby Priming

    private func takeReusableWarmSession(for scopeKey: String?) -> ActiveWarmSession? {
        guard let scopeKey,
              let warm = activeWarmSession,
              warm.scopeKey == scopeKey,
              warm.turnsUsed < warmSessionMaxTurns else {
            return nil
        }
        let now = nowNanoseconds()
        let idleNanos = now >= warm.lastUsedNanos ? (now - warm.lastUsedNanos) : 0
        guard idleNanos < warmSessionIdleTimeoutNanoseconds else {
            return nil
        }
        // Remove immediately before starting the turn so any abort, timeout,
        // cancellation, supersede, or RPC error can NEVER leave a tainted
        // warm session behind for reuse.
        activeWarmSession = nil
        return warm
    }

    private func cancelStandbyPrime() {
        standbyPrimeID &+= 1
        standbyPrimeTask?.cancel()
        standbyPrimeTask = nil
    }

    private func closeWarmAndStandbySessions() async {
        let warmId = activeWarmSession?.acpSessionId
        let standbyId = standbyPrimedSessionId
        activeWarmSession = nil
        standbyPrimedSessionId = nil
        if let warmId {
            await sendBestEffortSessionClose(acpSessionId: warmId)
        }
        if let standbyId, standbyId != warmId {
            await sendBestEffortSessionClose(acpSessionId: standbyId)
        }
    }

    private func scheduleStandbyPrimeIfNeeded() {
        guard enableStandbyPriming,
              isEnabledProvider(),
              nowNanoseconds() >= standbyPrimeCooldownUntilNanos,
              standbyPrimedSessionId == nil,
              standbyPrimeTask == nil,
              activeUserCompletions == 0,
              activeTurn == nil,
              pendingSessionSetup == nil,
              let activeProcess = processSession,
              activeProcess.isRunning,
              initialized,
              sessionsStartedOnProcess < maxSessionsPerProcess else {
            return
        }
        standbyPrimeID &+= 1
        let primeID = standbyPrimeID
        let expectedProcessID = processSessionID
        let expectedEpoch = lifecycleEpoch
        standbyPrimeTask = Task { [weak self] in
            await self?.performStandbyPrime(
                primeID: primeID,
                expectedProcessID: expectedProcessID,
                expectedEpoch: expectedEpoch
            )
        }
    }

    private func performStandbyPrime(
        primeID: UInt64,
        expectedProcessID: UInt64,
        expectedEpoch: UInt64
    ) async {
        defer {
            if standbyPrimeID == primeID {
                standbyPrimeTask = nil
            }
        }
        guard standbyPrimeID == primeID,
              processSessionID == expectedProcessID,
              lifecycleEpoch == expectedEpoch,
              !Task.isCancelled,
              isEnabledProvider(),
              nowNanoseconds() >= standbyPrimeCooldownUntilNanos,
              standbyPrimedSessionId == nil,
              activeUserCompletions == 0,
              activeTurn == nil,
              pendingSessionSetup == nil,
              let activeProcess = processSession,
              activeProcess.isRunning,
              initialized,
              sessionsStartedOnProcess < maxSessionsPerProcess else {
            return
        }

        let primeGeneration = nextGeneration
        nextGeneration &+= 1
        let deadlineNanos = nowNanoseconds() &+ max(1_000_000, standbyPrimeTimeoutNanoseconds)

        let acpSessionId: String
        do {
            acpSessionId = try await startFreshACPSession(
                generation: primeGeneration,
                deadlineNanos: deadlineNanos,
                isStandbyPrime: true,
                expectedStandbyPrimeID: primeID
            )
        } catch ClientError.cancelled, ClientError.superseded, ClientError.disabled {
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
              processSessionID == expectedProcessID,
              lifecycleEpoch == expectedEpoch,
              !Task.isCancelled,
              isEnabledProvider(),
              standbyPrimedSessionId == nil,
              activeUserCompletions == 0 else {
            if processSessionID == expectedProcessID {
                await sendBestEffortSessionClose(acpSessionId: acpSessionId)
            }
            return
        }

        let outcome = await runSingleTurn(
            generation: primeGeneration,
            acpSessionId: acpSessionId,
            prompt: Self.standbyPrimePrompt,
            deadlineNanos: deadlineNanos,
            expectedStandbyPrimeID: primeID
        )

        switch outcome {
        case .completed:
            standbyPrimeCooldownUntilNanos = 0
            if standbyPrimeID == primeID,
               processSessionID == expectedProcessID,
               lifecycleEpoch == expectedEpoch,
               !Task.isCancelled,
               isEnabledProvider(),
               standbyPrimedSessionId == nil,
               activeUserCompletions == 0,
               !discardedSessionIds.contains(acpSessionId) {
                standbyPrimedSessionId = acpSessionId
            } else if processSessionID == expectedProcessID {
                await sendBestEffortSessionClose(acpSessionId: acpSessionId)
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

    // MARK: - Single-Flight Prompt Turn Execution

    private func runSingleTurn(
        generation: UInt64,
        acpSessionId: String,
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
            await sendBestEffortSessionClose(acpSessionId: acpSessionId)
            return .cancelled
        }
        if isSuperseded() {
            await sendBestEffortSessionClose(acpSessionId: acpSessionId)
            return .superseded
        }
        guard let activeProcess = processSession, activeProcess.isRunning, initialized else {
            return .sessionClosed
        }
        let remaining = remainingNanoseconds(until: deadlineNanos)
        guard remaining > 0 else {
            await sendBestEffortSessionClose(acpSessionId: acpSessionId)
            return .timeout
        }

        let requestId = allocateRequestId()

        var turn = ActiveTurn(
            generation: generation,
            acpSessionId: acpSessionId,
            promptRequestId: requestId
        )
        turn.onText = textObservers[generation]

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestId,
            "method": "session/prompt",
            "params": [
                "sessionId": acpSessionId,
                "prompt": [
                    ["type": "text", "text": prompt],
                ],
            ],
        ]

        guard let encoded = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            await sendBestEffortSessionClose(acpSessionId: acpSessionId)
            return .rpcError
        }

        turn.timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: remaining)
            guard !Task.isCancelled else { return }
            await self?.abortTurnIfMatching(generation: generation, reason: .timeout)
        }
        activeTurn = turn

        do {
            try await activeProcess.sendLine(encoded)
            turnPromptSentNanos = nowNanoseconds()
        } catch {
            if let early = earlyTurnOutcomes.removeValue(forKey: generation) {
                await finalizeTurnCloseIfNeeded(outcome: early, acpSessionId: acpSessionId)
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

        await finalizeTurnCloseIfNeeded(outcome: outcome, acpSessionId: acpSessionId)
        return outcome
    }

    private func finalizeTurnCloseIfNeeded(outcome: TurnOutcome, acpSessionId: String) async {
        switch outcome {
        case .completed:
            // Caller retains the clean session (`activeWarmSession` / `standbyPrimedSessionId`)
            // or closes it immediately when `scopeKey == nil`.
            break
        case .failed, .interrupted, .rpcError:
            await sendBestEffortSessionClose(acpSessionId: acpSessionId)
        case .timeout, .cancelled, .superseded, .sessionClosed:
            // Client-initiated aborts send `session/cancel` -> `session/close`
            // directly in `abortActiveTurn`. Closed processes cannot send.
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

    private func abortPendingSessionSetup(reason: TurnAbortReason) {
        guard let pending = pendingSessionSetup else { return }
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
        recordDiscardedSessionId(turn.acpSessionId)

        await sendBestEffortSessionCancel(acpSessionId: turn.acpSessionId)
        await sendBestEffortSessionClose(acpSessionId: turn.acpSessionId)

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

    private func sendBestEffortSessionCancel(acpSessionId: String) async {
        guard !acpSessionId.isEmpty, let activeProcess = processSession, activeProcess.isRunning else {
            return
        }
        // ACP `session/cancel` is a JSON-RPC notification (no `id`).
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": [
                "sessionId": acpSessionId,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        try? await activeProcess.sendLine(data)
    }

    private func sendBestEffortSessionClose(acpSessionId: String) async {
        guard !acpSessionId.isEmpty, let activeProcess = processSession, activeProcess.isRunning else {
            return
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": allocateRequestId(),
            "method": "session/close",
            "params": [
                "sessionId": acpSessionId,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        try? await activeProcess.sendLine(data)
    }

    private func recycleProcessIfSessionLimitReached() async {
        guard sessionsStartedOnProcess >= maxSessionsPerProcess,
              activeTurn == nil,
              pendingSessionSetup == nil else {
            return
        }
        cancelStandbyPrime()
        await closeWarmAndStandbySessions()
        await tearDownProcess(clearBackoff: false)
    }

    private func sendServerRequestRejection(id: Any) async {
        guard let activeProcess = processSession, activeProcess.isRunning else { return }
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
        try? await activeProcess.sendLine(data)
    }

    // MARK: - JSON-RPC Framing & Incoming Dispatch

    private func sendRPCRequest(
        method: String,
        params: [String: Any],
        timeoutNanoseconds: UInt64,
        setupGeneration: UInt64? = nil,
        isSessionNew: Bool = false,
        isStandbyPrime: Bool = false
    ) async throws -> RPCResponse {
        guard let activeProcess = processSession, activeProcess.isRunning else {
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
                if let setupGeneration {
                    pendingSessionSetup = PendingSessionSetup(
                        generation: setupGeneration,
                        requestId: requestId,
                        isSessionNew: isSessionNew,
                        isStandbyPrime: isStandbyPrime
                    )
                }
                pendingRPCs[requestId] = continuation
                Task { [weak self] in
                    do {
                        try await activeProcess.sendLine(data)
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

    private func failPendingRPC(id: Int64, error: Error) {
        if let pending = pendingSessionSetup, pending.requestId == id {
            pendingSessionSetup = nil
            if pending.isSessionNew,
               let clientError = error as? ClientError,
               clientError == .timeout || clientError == .cancelled || clientError == .superseded {
                recordAbortedPendingSessionStart(requestId: id)
            }
        }
        guard let continuation = pendingRPCs.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func handleIncomingLine(_ line: Data, processSessionID incomingProcessID: UInt64) async {
        guard incomingProcessID == processSessionID else { return }
        guard let json = try? JSONSerialization.jsonObject(with: line, options: []) as? [String: Any] else {
            return
        }

        let method = json["method"] as? String
        let rawId = json["id"]

        // JSON-RPC server request (has BOTH id and method, e.g. `session/request_permission`):
        // immediately reject with -32601 preserving numeric vs string id.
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
            if pendingSessionSetup?.requestId == id {
                pendingSessionSetup = nil
            }
            continuation.resume(returning: RPCResponse(result: result, hasError: hasError))
            return
        }

        // Late `session/new` response for a request that already timed out,
        // was cancelled, or was superseded: immediately close the session so it
        // cannot accumulate in RAM.
        if abortedPendingSessionStarts.remove(id) != nil {
            if !hasError,
               let acpSessionId = result?["sessionId"] as? String,
               !acpSessionId.isEmpty {
                sessionsStartedOnProcess += 1
                await sendBestEffortSessionClose(acpSessionId: acpSessionId)
                await recycleProcessIfSessionLimitReached()
            }
            return
        }

        // Prompt turn completion response (`session/prompt`).
        if let turn = activeTurn, turn.promptRequestId == id {
            if hasError {
                finishActiveTurn(turn, with: .rpcError)
                return
            }
            if let stopReason = result?["stopReason"] as? String, stopReason == "cancelled" {
                finishActiveTurn(turn, with: .interrupted)
                return
            }
            finishActiveTurn(
                turn,
                with: .completed(text: turn.streamedText, firstTokenNanos: turn.firstTokenAtNanos)
            )
        }
    }

    private func handleNotification(method: String, params: [String: Any]) {
        guard method == "session/update",
              var turn = activeTurn,
              let notifSessionId = params["sessionId"] as? String,
              notifSessionId == turn.acpSessionId,
              !discardedSessionIds.contains(notifSessionId),
              let update = params["update"] as? [String: Any],
              let sessionUpdate = update["sessionUpdate"] as? String else {
            return
        }

        // Explicitly collect ONLY `agent_message_chunk` text; ignore
        // `agent_thought_chunk` / reasoning / tool / plan updates.
        guard sessionUpdate == "agent_message_chunk",
              let content = update["content"] as? [String: Any],
              let text = content["text"] as? String,
              !text.isEmpty else {
            return
        }

        if turn.firstTokenAtNanos == nil {
            turn.firstTokenAtNanos = nowNanoseconds()
        }
        turn.streamedText += text
        activeTurn = turn
        turnLastChunkNanos = nowNanoseconds()
        turn.onText?(turn.streamedText)
        if let body = Self.bodyBeforeReplyEndMarker(turn.streamedText) {
            endTurnAtMarker(turn, body: body)
        }
    }

    /// The reply wrote its end marker: it is complete. Finish now instead of
    /// waiting for the CLI's "turn done" (~0.6 s later on some models). The
    /// CLI is still wrapping that session up, so it is never reused: it is
    /// cancelled and closed in the background, and late updates for it are
    /// ignored.
    private func endTurnAtMarker(_ turn: ActiveTurn, body: String) {
        recordDiscardedSessionId(turn.acpSessionId)
        turnEndedAtMarker = true
        finishActiveTurn(turn, with: .completed(text: body, firstTokenNanos: turn.firstTokenAtNanos))
        let sessionId = turn.acpSessionId
        Task { [weak self] in
            await self?.sendBestEffortSessionCancel(acpSessionId: sessionId)
            await self?.sendBestEffortSessionClose(acpSessionId: sessionId)
        }
    }

    /// The text before a final line that is only the reply end marker, or
    /// `nil` while the marker has not arrived.
    static func bodyBeforeReplyEndMarker(_ streamed: String) -> String? {
        let marker = CloudPausePromptBuilder.replyEndMarker
        let trimmed = streamed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(marker) else { return nil }
        let body = trimmed.dropLast(marker.count)
        guard body.isEmpty || body.last?.isNewline == true else { return nil }
        return String(body).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handleProcessEnded(processSessionID endedProcessID: UInt64) async {
        guard endedProcessID == processSessionID else { return }
        let endedProcess = processSession
        readerTask = nil
        initialized = false
        sessionsStartedOnProcess = 0
        consecutiveSessionStartTimeouts = 0
        pendingSessionSetup = nil
        cancelStandbyPrime()
        activeWarmSession = nil
        standbyPrimedSessionId = nil
        abortedPendingSessionStarts.removeAll()
        abortedPendingSessionStartOrder.removeAll()

        let rpcs = pendingRPCs
        pendingRPCs = [:]
        for (_, continuation) in rpcs {
            continuation.resume(throwing: ClientError.sessionClosed)
        }

        if let turn = activeTurn {
            finishActiveTurn(turn, with: .sessionClosed)
        }

        if let endedProcess {
            await endedProcess.terminate()
        }
        if processSessionID == endedProcessID {
            processSession = nil
        }
    }

    private func tearDownProcess(clearBackoff: Bool) async {
        let oldProcess = processSession
        let oldReader = readerTask
        processSessionID &+= 1
        processSession = nil
        readerTask = nil
        initialized = false
        sessionsStartedOnProcess = 0
        consecutiveSessionStartTimeouts = 0
        pendingSessionSetup = nil
        cancelStandbyPrime()
        activeWarmSession = nil
        standbyPrimedSessionId = nil
        discardedSessionIds.removeAll()
        discardedSessionIdOrder.removeAll()
        abortedPendingSessionStarts.removeAll()
        abortedPendingSessionStartOrder.removeAll()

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
        if let oldProcess {
            await oldProcess.terminate()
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

    private func recordDiscardedSessionId(_ acpSessionId: String) {
        guard discardedSessionIds.insert(acpSessionId).inserted else { return }
        discardedSessionIdOrder.append(acpSessionId)
        if discardedSessionIdOrder.count > 64 {
            let evicted = discardedSessionIdOrder.removeFirst()
            discardedSessionIds.remove(evicted)
        }
    }

    private func recordAbortedPendingSessionStart(requestId: Int64) {
        guard abortedPendingSessionStarts.insert(requestId).inserted else { return }
        abortedPendingSessionStartOrder.append(requestId)
        if abortedPendingSessionStartOrder.count > 64 {
            let evicted = abortedPendingSessionStartOrder.removeFirst()
            abortedPendingSessionStarts.remove(evicted)
        }
    }

    private func trimAbortedGenerations() {
        let floor = latestGeneration > 32 ? (latestGeneration - 32) : 0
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
        var metadata = [
            "firstTokenMilliseconds": firstTokenMs.map(String.init) ?? "none",
            "totalMilliseconds": String(totalMs),
            "outcome": outcome.rawValue,
            "rotatedThread": rotatedThread ? "true" : "false",
        ]
        if let turnSessionMilliseconds {
            metadata["sessionMilliseconds"] = String(turnSessionMilliseconds)
            InstructedReplyTimingTrace.current?.set("sessionMilliseconds", milliseconds: turnSessionMilliseconds)
        }
        metadata["endedAtMarker"] = turnEndedAtMarker ? "true" : "false"
        let sinceStart: (UInt64) -> String = { String(Int(($0 &- startedAtNanos) / 1_000_000)) }
        if let turnPromptSentNanos { metadata["promptSentMilliseconds"] = sinceStart(turnPromptSentNanos) }
        if let turnLastChunkNanos { metadata["lastTokenMilliseconds"] = sinceStart(turnLastChunkNanos) }
        if let turnSessionKind {
            metadata["sessionKind"] = turnSessionKind
            InstructedReplyTimingTrace.current?.set("sessionKind", token: turnSessionKind)
        }
        diagnostics.record("cloud-pause-timing", metadata: metadata)

        return CloudPauseResult(
            text: text,
            outcome: outcome,
            firstTokenMilliseconds: firstTokenMs,
            totalMilliseconds: totalMs,
            rotatedThread: rotatedThread
        )
    }
}
