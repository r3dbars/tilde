import TildeCore
import Foundation
import Security

/// One cancellable, newline-delimited streaming request to Tilde's owner-only
/// unix socket. The connection is closed on task cancellation, which also
/// gives the app a concrete disconnect signal to cancel model inference.
enum GhostBrainClient {
    static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(TildeProductProfile.current.supportDirectoryName)
            .appendingPathComponent("ghost.sock")
            .path
    }

    private static let timeoutNanoseconds: UInt64 = 2_000_000_000
    /// Tier-2 cloud pause requests allow a wider socket budget than local
    /// Tier-1 inference so Gemini 4 Neon (2.2-4.2 s) and Codex complete cleanly,
    /// plus the app's up-to-1.2 s empty-cursor focus-settle wait.
    private static let cloudPauseTimeoutNanoseconds: UInt64 = 8_500_000_000
    /// An `@@` instructed reply writes a whole message (the app gives the
    /// cloud turn up to ~18 s); the keyboard restores the command after ~20 s.
    static let instructedReplyTimeoutNanoseconds: UInt64 = 22_000_000_000
    /// Idle budget while the `@@` voice option listens: the app writes a
    /// listening line at least every half second, so ten quiet seconds
    /// (including finishing a long transcript) means it is gone.
    static let voiceListenIdleTimeoutNanoseconds: UInt64 = 10_000_000_000
    private static let worker = DispatchQueue(
        label: "bar.r3d.tilde.ghost-client",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// `onPartial` is invoked on the client's worker queue with each stable
    /// streamed prefix (a non-final line carrying non-empty text, plus the
    /// app's register receipt); callers must hop to their own actor. An
    /// `.instructedReply` that asks for `streamResponses` also receives the
    /// app's text-free progress lines (`instructedReplyProgress != nil`)
    /// through the same callback; no other request kind ever does.
    static func complete(
        context: String,
        app: String?,
        fieldSessionIdentifier: String? = nil,
        experimentArm: String? = nil,
        opportunityID: String? = nil,
        requestKind: GhostBrainRequestKind? = nil,
        instruction: String? = nil,
        refineText: String? = nil,
        streamResponses: Bool? = nil,
        instructionIsSpoken: Bool? = nil,
        onPartial: (@Sendable (GhostBrainResponse) -> Void)? = nil
    ) async -> GhostBrainResponse {
        let timeout = socketTimeoutNanoseconds(for: requestKind)
        let request = GhostBrainRequest(
            context: context,
            app: app,
            fieldSessionIdentifier: fieldSessionIdentifier,
            experimentArm: experimentArm,
            opportunityID: opportunityID,
            requestKind: requestKind,
            instruction: instruction,
            refineText: refineText,
            streamResponses: streamResponses,
            instructionIsSpoken: instructionIsSpoken
        )
        return await send(
            request,
            timeoutNanoseconds: timeout,
            forwardsProgress: Self.forwardsProgress(for: request),
            onPartial: onPartial
        )
    }

    /// Only a streaming `@@` request hears the app's progress lines.
    /// `internal` for tests.
    static func forwardsProgress(for request: GhostBrainRequest) -> Bool {
        request.effectiveKind == .instructedReply && request.supportsStreamingResponses
    }

    /// The `@@` voice option: one streaming connection while the app
    /// listens. `onPartial` receives each live listening line (the
    /// transcript's tail and the elapsed time); the terminal line carries
    /// the whole transcript or a fixed stop reason. Cancelling the calling
    /// task closes the connection, which turns the microphone off.
    static func listenForVoiceInstruction(
        sessionID: String,
        app: String,
        replyDraft: String? = nil,
        fieldSessionIdentifier: String? = nil,
        onPartial: @escaping @Sendable (GhostBrainResponse) -> Void
    ) async -> GhostBrainResponse {
        let request = GhostBrainRequest(
            voiceInstruction: VoiceInstructionCommand(
                action: .listen,
                sessionID: sessionID,
                replyDraft: replyDraft,
                fieldSessionIdentifier: fieldSessionIdentifier
            ),
            app: app
        )
        return await send(
            request,
            timeoutNanoseconds: voiceListenIdleTimeoutNanoseconds,
            forwardsListening: true,
            onPartial: onPartial
        )
    }

    /// The second take of an `@@` reply that landed with its first take,
    /// by ticket; the app holds the request until take 2 is written.
    static func fetchInstructedReplyAlternate(ticket: String) async -> String? {
        let response = await send(
            GhostBrainRequest(alternateTicket: ticket),
            timeoutNanoseconds: 9_000_000_000
        )
        guard response.final, response.outcome == .suggestion,
              let text = response.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// Asks the app to start writing an `@@` reply ahead of the writer's
    /// send (a pause while typing the instruction, or while talking). The
    /// request is built exactly like the real one, so the app can serve the
    /// real request from it when they match; the app answers at once.
    static func speculateInstructedReply(
        context: String,
        app: String,
        fieldSessionIdentifier: String?,
        opportunityID: String,
        instruction: String,
        instructionIsSpoken: Bool
    ) async -> GhostBrainResponse {
        await send(
            GhostBrainRequest(
                context: context,
                app: app,
                fieldSessionIdentifier: fieldSessionIdentifier,
                opportunityID: opportunityID,
                requestKind: .instructedReply,
                instruction: instruction,
                streamResponses: true,
                instructionIsSpoken: instructionIsSpoken ? true : nil,
                speculative: true
            ),
            timeoutNanoseconds: 2_000_000_000
        )
    }

    /// Return while listening: asks the app to stop and send what it heard
    /// on the listen connection.
    static func finishVoiceInstruction(sessionID: String) async -> GhostBrainResponse {
        await send(GhostBrainRequest(
            voiceInstruction: VoiceInstructionCommand(action: .finish, sessionID: sessionID)
        ))
    }

    /// Whether one non-final line reaches `onPartial`: text always, a
    /// progress token only when the request asked for progress, and a live
    /// listening line only on a voice listen connection. `internal` for
    /// tests.
    static func forwardsPartial(
        _ event: GhostBrainResponse,
        forwardsProgress: Bool,
        forwardsListening: Bool = false
    ) -> Bool {
        guard !event.final else { return false }
        if event.voiceListening != nil { return forwardsListening }
        if let text = event.suggestion, !text.isEmpty { return true }
        return forwardsProgress && event.instructedReplyProgress != nil
    }

    /// The socket budget for one request kind. `internal` for tests.
    static func socketTimeoutNanoseconds(for requestKind: GhostBrainRequestKind?) -> UInt64 {
        switch requestKind ?? .standard {
        case .standard: timeoutNanoseconds
        case .emptyCursor, .pauseEscalation: cloudPauseTimeoutNanoseconds
        case .instructedReply: instructedReplyTimeoutNanoseconds
        }
    }

    static func recordPersonalHistory(
        _ events: [PersonalHistoryEvent]
    ) async -> GhostBrainResponse {
        guard PersonalHistoryEvent.validBatch(events) else { return .invalidRequest }
        return await send(GhostBrainRequest(personalHistoryEvents: events))
    }

    /// Owner-approved Reply Lab outcome for a served cloud reply. Local IPC
    /// only; the app drops it unless Reply Lab capture is on.
    static func recordReplyOutcome(_ event: ReplyOutcomeEvent) async -> GhostBrainResponse {
        guard event.isValid else { return .invalidRequest }
        return await send(GhostBrainRequest(replyOutcomeEvent: event))
    }

    /// Text-free `@@` lifecycle pulse for the menu bar (sent, or failed with
    /// a fixed reason). Local IPC only; the app drops it unless Cloud Pause
    /// is on.
    static func recordInstructedReplyEvent(_ event: InstructedReplyEvent) async -> GhostBrainResponse {
        guard event.isValid else { return .invalidRequest }
        return await send(GhostBrainRequest(instructedReplyEvent: event))
    }

    static func notifyScreenMemory(_ event: ScreenMemoryInputEvent) async -> GhostBrainResponse {
        await send(GhostBrainRequest(screenMemoryEvent: event))
    }

    static func personalHistoryPayloadFits(_ events: [PersonalHistoryEvent]) -> Bool {
        PersonalHistoryEvent.validBatch(events)
            && encoded(GhostBrainRequest(personalHistoryEvents: events)) != nil
    }

    private static func send(
        _ request: GhostBrainRequest,
        timeoutNanoseconds: UInt64 = timeoutNanoseconds,
        forwardsProgress: Bool = false,
        forwardsListening: Bool = false,
        onPartial: (@Sendable (GhostBrainResponse) -> Void)? = nil
    ) async -> GhostBrainResponse {
        guard let payload = encoded(request) else { return .invalidRequest }
        guard let connection = Connection(path: socketPath, timeoutNanoseconds: timeoutNanoseconds) else {
            return .unavailable
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                worker.async {
                    continuation.resume(returning: connection.run(
                        payload: payload,
                        forwardsProgress: forwardsProgress,
                        forwardsListening: forwardsListening,
                        onPartial: onPartial
                    ))
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func encoded(_ request: GhostBrainRequest) -> Data? {
        guard let payload = try? JSONEncoder().encode(request),
              payload.count + 1 <= GhostBrainRequest.maximumWireBytes else { return nil }
        return payload
    }

    private final class Connection: @unchecked Sendable {
        private let fd: Int32
        private let timeoutNanoseconds: UInt64
        /// Idle deadline: every received line extends it, so a stream that is
        /// still producing stable words is never torn down mid-sentence.
        private var deadline: UInt64
        private let lock = NSLock()
        private var cancelled = false
        private var closed = false
        private var receiveBuffer = Data()

        init?(path: String, timeoutNanoseconds: UInt64 = GhostBrainClient.timeoutNanoseconds) {
            self.timeoutNanoseconds = timeoutNanoseconds
            let directory = (path as NSString).deletingLastPathComponent
            var directoryInfo = stat()
            var info = stat()
            guard lstat(directory, &directoryInfo) == 0,
                  directoryInfo.st_mode & S_IFMT == S_IFDIR,
                  directoryInfo.st_uid == getuid(),
                  directoryInfo.st_mode & 0o777 == 0o700,
                  lstat(path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFSOCK,
                  info.st_uid == getuid(),
                  info.st_mode & 0o777 == 0o600 else { return nil }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                if fd >= 0 { close(fd) }
                return nil
            }
            var noSigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
            deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        }

        func cancel() {
            lock.lock()
            cancelled = true
            if !closed { shutdown(fd, SHUT_RDWR) }
            lock.unlock()
        }

        func run(
            payload: Data,
            forwardsProgress: Bool = false,
            forwardsListening: Bool = false,
            onPartial: (@Sendable (GhostBrainResponse) -> Void)? = nil
        ) -> GhostBrainResponse {
            defer { finish() }
            guard !isCancelled, connect(), !isCancelled, verifyPeer() else { return .unavailable }
            guard write(payload + [0x0A]) else { return timedOut ? .timeout : .unavailable }
            while !timedOut, !isCancelled {
                guard let line = readLine(maximumBytes: 8_192) else {
                    return timedOut ? .timeout : .unavailable
                }
                deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
                let event = GhostBrainResponse.decode(line)
                if !event.final {
                    if GhostBrainClient.forwardsPartial(
                        event,
                        forwardsProgress: forwardsProgress,
                        forwardsListening: forwardsListening
                    ) {
                        onPartial?(event)
                    }
                    continue
                }
                return event
            }
            return timedOut ? .timeout : .unavailable
        }

        private func connect() -> Bool {
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let pathOK = GhostBrainClient.socketPath.withCString { path in
                withUnsafeMutableBytes(of: &address.sun_path) { bytes -> Bool in
                    guard strlen(path) < bytes.count else { return false }
                    bytes.baseAddress!.assumingMemoryBound(to: CChar.self)
                        .update(from: path, count: strlen(path) + 1)
                    return true
                }
            }
            guard pathOK else { return false }
            let size = socklen_t(MemoryLayout<sockaddr_un>.size)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, size)
                }
            }
            if result == 0 { return true }
            guard errno == EINPROGRESS, wait(for: Int16(POLLOUT)) else { return false }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
        }

        private func verifyPeer() -> Bool {
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return false }
#if DEBUG
            if Bundle.main.bundleIdentifier != TildeProductProfile.current.inputMethodBundleIdentifier {
                return ProcessInfo.processInfo.environment["TILDE_ALLOW_UNSIGNED_LOCAL_PEER"] == "1"
            }
#else
            guard Bundle.main.bundleIdentifier == TildeProductProfile.current.inputMethodBundleIdentifier else {
                return false
            }
#endif
            var pid: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return false }
            guard let peer = Self.cachedIdentity(pid: pid),
                  peer.identifier == TildeProductProfile.current.appBundleIdentifier,
                  let own = Self.cachedIdentity(pid: getpid()) else { return false }
#if DEBUG
            if let ownTeam = own.team, let peerTeam = peer.team {
                return ownTeam == peerTeam
            }
            return own.team == nil
                && peer.team == nil
                && ProcessInfo.processInfo.environment["TILDE_ALLOW_UNSIGNED_LOCAL_PEER"] == "1"
#else
            guard let ownTeam = own.team, let peerTeam = peer.team else { return false }
            return ownTeam == peerTeam
#endif
        }

        /// Two Security-framework identity resolutions (the app's and our
        /// own) ran on every completion request — per typed word — and were
        /// the largest fixed cost on the socket. A live process instance
        /// cannot change its code, so the answer is remembered per (pid,
        /// kernel start time); see `ProcessPeerIdentityCache`. When the
        /// start time cannot be read the identity is resolved uncached,
        /// exactly as before.
        private static let identityCache = ProcessPeerIdentityCache<CodeSigningIdentity>()

        private static func cachedIdentity(pid: pid_t) -> CodeSigningIdentity? {
            identityCache.identity(for: processKey(pid: pid)) { identity(pid: pid) }
        }

        private static func processKey(pid: pid_t) -> ProcessIdentityKey? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return ProcessIdentityKey(
                pid: pid,
                startedAtSeconds: Int64(info.pbi_start_tvsec),
                startedAtMicroseconds: Int64(info.pbi_start_tvusec)
            )
        }

        private static func identity(pid: pid_t) -> CodeSigningIdentity? {
            var code: SecCode?
            let attributes = [kSecGuestAttributePid: pid] as CFDictionary
            guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
                  let code,
                  SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
            var staticCode: SecStaticCode?
            guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
                  let staticCode else { return nil }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(
                staticCode,
                SecCSFlags(rawValue: kSecCSSigningInformation),
                &information
            ) == errSecSuccess,
                  let values = information as? [CFString: Any],
                  let identifier = values[kSecCodeInfoIdentifier] as? String else { return nil }
            return CodeSigningIdentity(
                identifier: identifier,
                team: values[kSecCodeInfoTeamIdentifier] as? String
            )
        }

        private func write(_ data: Data) -> Bool {
            var offset = 0
            return data.withUnsafeBytes { bytes in
                while offset < bytes.count {
                    guard wait(for: Int16(POLLOUT)) else { return false }
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    guard count > 0 else {
                        if errno == EINTR || errno == EAGAIN { continue }
                        return false
                    }
                    offset += count
                }
                return true
            }
        }

        private func readLine(maximumBytes: Int) -> Data? {
            var buffer = [UInt8](repeating: 0, count: 2_048)
            while true {
                if let newline = receiveBuffer.firstIndex(of: 0x0A) {
                    let line = receiveBuffer.prefix(upTo: newline)
                    receiveBuffer.removeSubrange(...newline)
                    return Data(line)
                }
                guard receiveBuffer.count < maximumBytes else { return nil }
                guard wait(for: Int16(POLLIN)) else { return nil }
                let count = Darwin.read(
                    fd,
                    &buffer,
                    min(buffer.count, maximumBytes - receiveBuffer.count)
                )
                guard count > 0 else {
                    if count < 0, errno == EINTR || errno == EAGAIN { continue }
                    return nil
                }
                receiveBuffer.append(contentsOf: buffer[0..<count])
            }
        }

        private func wait(for events: Int16) -> Bool {
            while !timedOut {
                if isCancelled { return false }
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { return false }
                let milliseconds = Int32(max(1, (deadline - now) / 1_000_000))
                var descriptor = pollfd(fd: fd, events: events, revents: 0)
                let result = poll(&descriptor, 1, milliseconds)
                if result > 0 {
                    return descriptor.revents & events != 0
                }
                if result < 0, errno == EINTR { continue }
                return false
            }
            return false
        }

        private var timedOut: Bool {
            DispatchTime.now().uptimeNanoseconds >= deadline
        }

        private var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        private func finish() {
            lock.lock()
            if !closed {
                closed = true
                close(fd)
            }
            lock.unlock()
        }
    }
}
