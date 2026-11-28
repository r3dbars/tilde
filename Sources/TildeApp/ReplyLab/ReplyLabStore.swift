import Foundation
import TildeCore

/// One served reply (Tier-2 cloud or Tier-1 local), as recorded for the Reply
/// Lab answer key. Every text field has already been scrubbed with
/// `SecretRules` on the request path before it reaches this record
/// (`.forPersistence`, or `.forPromptContext` when `richContext` says the cloud
/// prompt used the owner's rich-context opt-in); `prompt` and `rawOutput` are
/// re-scrubbed again on write with that same config.
struct ReplyLabServedRecord: Sendable, Equatable {
    let replyID: String
    let app: String
    let kind: GhostBrainRequestKind
    let origin: CloudPauseProviderResponse.Origin
    let generatorMilliseconds: Int
    let scene: ScreenScene.Scene?
    let context: String
    let reply: String
    /// `cloud`, `local`, `personal`, or `agreed`.
    var source: String = "cloud"
    /// Cloud backend choice or local model identifier that produced it.
    var model: String? = nil
    /// Digest of the effective local configuration (Tier-1 only).
    var configurationDigest: String? = nil
    /// Exact prompt sent to the cloud model (Tier-2 only).
    var prompt: String? = nil
    /// The model's raw answer before Tilde's cleaning (Tier-2 only).
    var rawOutput: String? = nil
    var register: String? = nil
    var requestMilliseconds: Int? = nil
    var sceneWaitMilliseconds: Int? = nil
    var firstStableWordMilliseconds: Int? = nil
    /// True when a streaming Tier-1 reply was cancelled or disconnected after
    /// at least one partial reached the keyboard; `reply` holds the last
    /// streamed prefix actually written.
    var streamCancelled: Bool? = nil
    /// `.instructedReply` only: the writer's scrubbed `@@` instruction.
    var instruction: String? = nil
    /// `true` when the cloud prompt was scrubbed under the owner's
    /// `CloudPauseSendsRichContext` opt-in; this line's prompt and raw output
    /// are then re-scrubbed with the same `.forPromptContext` config so a
    /// replay sees exactly what the cloud saw. `nil` means the default.
    var richContext: Bool? = nil
}

/// One Tier-2 cloud attempt that showed nothing (declined, filtered, stale,
/// unsupported fact, echo, ...). Text fields are present only when the
/// attempt got past every privacy gate; already scrubbed like served records.
struct ReplyLabAttemptRecord: Sendable, Equatable {
    let attemptID: String
    let app: String
    let kind: GhostBrainRequestKind
    let stage: String
    let origin: String
    let requestMilliseconds: Int
    var sceneWaitMilliseconds: Int? = nil
    var generatorMilliseconds: Int? = nil
    var model: String? = nil
    var context: String? = nil
    var scene: ScreenScene.Scene? = nil
    var prompt: String? = nil
    var rawOutput: String? = nil
    var instruction: String? = nil
    var richContext: Bool? = nil
}

/// Owner-approved, local-only Reply Lab answer key (2026-11-27 owner
/// directive): every served cloud reply with the scrubbed conversation it
/// answered, plus what the writer did with it (accepted word/all, dismissed,
/// typed past, and the text actually sent). It exists so faster candidate
/// generators (smaller cloud models, on-device models) can be compared on the
/// owner's real replies.
///
/// - v2 (2026-11-28 owner directive) also records served Tier-1 local
///   suggestions, Tier-2 attempts that showed nothing, and every message the
///   writer sends (with or without help), so the owner's real moments can
///   later replay, race, and train candidate models.
/// - Strictly OFF unless `ReplyLabCaptureEnabled` is on; when off, nothing is
///   written. Excluded apps, Secure Input, and sensitive scenes are never
///   recorded.
/// - An owner-only (`0600`) JSON Lines file under the app's Application
///   Support directory; the current file is capped at 200 MB and rotates once
///   into `reply-lab.previous.jsonl` (about 400 MB total); never synced, never
///   sent anywhere.
/// - Both files are wiped by Delete Learning Data
///   (`TildeLocalOutcomeStores.deleteAll`) and by the Cloud Pause memory-index
///   delete.
/// - Never written to diagnostics.
actor ReplyLabStore {
    static let fileName = "reply-lab.jsonl"
    static let previousFileName = "reply-lab.previous.jsonl"
    /// Per-file byte cap before rotating `reply-lab.jsonl` to
    /// `reply-lab.previous.jsonl` (replacing any older previous file) and
    /// starting a fresh current file.
    static let defaultMaximumFileBytes: Int64 = 200 * 1_024 * 1_024
    /// Maximum number of served reply IDs kept in memory since the last delete
    /// to authorize subsequent outcome events; oldest entries are evicted.
    static let defaultMaximumTrackedReplyIDs = 2_000
    /// Bounded in-memory holdback for outcomes that arrive before their
    /// streaming Tier-1 served line is written.
    static let defaultMaximumPendingOutcomes = 256
    static let defaultPendingOutcomeTTLSeconds: TimeInterval = 10

    /// Process-wide store used by the app so writes and deletes serialize cleanly.
    static let shared = ReplyLabStore(isEnabled: {
        ReplyLabStore.isCaptureAllowed(settings: TildeSettings())
    })

    nonisolated static func isCaptureAllowed(settings: TildeSettings) -> Bool {
        settings.replyLabCaptureEnabled
    }

    /// Longest prompt or raw model output kept per record.
    static let maximumPromptCharacters = 64_000
    static let maximumRawOutputCharacters = 8_000

    static func fileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profile: TildeProductProfile = .current
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(profile.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("ReplyLab", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    static func previousFileURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(previousFileName)
    }

    static func previousFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profile: TildeProductProfile = .current
    ) -> URL {
        previousFileURL(for: fileURL(homeDirectory: homeDirectory, profile: profile))
    }

    /// Serializes file writes against synchronous `deleteAll` calls and tracks
    /// a monotonic delete generation, bounded served-reply-ID allowlist, and
    /// short-lived pending-outcome buffer per canonical file path so an
    /// in-flight write or delayed outcome captured before Delete Learning Data
    /// (or while capture was off) can never recreate or pollute the file.
    private final class FileCoordinator: @unchecked Sendable {
        enum RecordKind {
            case served(replyID: String, maximumTrackedReplyIDs: Int)
            case outcome(replyID: String)
            /// Attempts and messages: not joined to a served reply, so they
            /// skip the served-ID allowlist but keep the delete generation.
            case standalone
        }

        private struct PendingOutcome {
            let replyID: String
            let payload: Data
            let receivedAt: Date
        }

        private struct BoundedReplyIDSet {
            private var set: Set<String> = []
            private var order: [String] = []
            private var head = 0

            mutating func insert(_ replyID: String, limit: Int) {
                guard limit > 0 else { return }
                if set.insert(replyID).inserted {
                    order.append(replyID)
                    while set.count > limit, head < order.count {
                        let oldest = order[head]
                        head += 1
                        set.remove(oldest)
                    }
                    if head > 256, head * 2 >= order.count {
                        order.removeFirst(head)
                        head = 0
                    }
                }
            }

            func contains(_ replyID: String) -> Bool {
                set.contains(replyID)
            }
        }

        private let lock = NSLock()
        /// Separate lock for delete generations, never held across disk I/O so
        /// request-start reads never contend with `append` or `delete` I/O.
        /// Lock order when both are acquired: `lock` then `generationLock`.
        private let generationLock = NSLock()
        private var generations: [String: UInt64] = [:]
        private var servedReplyIDs: [String: BoundedReplyIDSet] = [:]
        private var pendingOutcomes: [String: [PendingOutcome]] = [:]

        private func key(for url: URL) -> String {
            // Pure lexical normalization (no filesystem calls) so the key
            // stays identical whether the file currently exists or was deleted.
            let path = url.standardized.path
            for prefix in ["/private/tmp", "/private/var", "/private/etc"] {
                if path == prefix || path.hasPrefix(prefix + "/") {
                    return String(path.dropFirst("/private".count))
                }
            }
            return path
        }

        func currentGeneration(for url: URL) -> UInt64 {
            let pathKey = key(for: url)
            return generationLock.withLock { generations[pathKey] ?? 0 }
        }

        func clearPendingOutcomes(for url: URL) {
            let pathKey = key(for: url)
            lock.withLock {
                _ = pendingOutcomes.removeValue(forKey: pathKey)
            }
        }

        func delete(at url: URL) -> Bool {
            lock.withLock {
                let pathKey = key(for: url)
                generationLock.withLock {
                    generations[pathKey] = (generations[pathKey] ?? 0) &+ 1
                }
                servedReplyIDs.removeValue(forKey: pathKey)
                pendingOutcomes.removeValue(forKey: pathKey)
                guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
                    return true
                }
                let previousURL = ReplyLabStore.previousFileURL(for: url)
                let currentRemoved = FileManager.default.fileExists(atPath: url.path)
                    ? SecureLocalStorage.removeOwnerOnlyFile(at: url)
                    : true
                let previousRemoved = FileManager.default.fileExists(atPath: previousURL.path)
                    ? SecureLocalStorage.removeOwnerOnlyFile(at: previousURL)
                    : true
                return currentRemoved && previousRemoved
            }
        }

        private func writePayloadLocked(
            _ payload: Data,
            to url: URL,
            maximumFileBytes: Int64
        ) -> Bool {
            guard maximumFileBytes > 0, Int64(payload.count) <= maximumFileBytes else {
                return false
            }
            let previousURL = ReplyLabStore.previousFileURL(for: url)
            guard SecureLocalStorage.ensureOwnerOnlyDirectory(at: url.deletingLastPathComponent()),
                  var handle = SecureLocalStorage.openFileForAppending(at: url) else {
                return false
            }
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else {
                try? handle.close()
                return false
            }
            let openSize = Int64(info.st_size)
            if openSize > 0, Int64(payload.count) > maximumFileBytes - openSize {
                try? handle.close()
                guard SecureLocalStorage.replaceOwnerOnlyFile(at: previousURL, with: url),
                      let rotatedHandle = SecureLocalStorage.openFileForAppending(at: url) else {
                    return false
                }
                handle = rotatedHandle
                guard fstat(handle.fileDescriptor, &info) == 0 else {
                    try? handle.close()
                    return false
                }
                let freshSize = Int64(info.st_size)
                guard freshSize < maximumFileBytes,
                      Int64(payload.count) <= maximumFileBytes - freshSize else {
                    try? handle.close()
                    return false
                }
            }
            defer { try? handle.close() }
            do {
                try handle.write(contentsOf: payload)
                return true
            } catch {
                return false
            }
        }

        private func pruneExpiredLocked(pathKey: String, now: Date) {
            guard var entries = pendingOutcomes[pathKey] else { return }
            entries.removeAll { now.timeIntervalSince($0.receivedAt) > ReplyLabStore.defaultPendingOutcomeTTLSeconds }
            if entries.isEmpty {
                pendingOutcomes.removeValue(forKey: pathKey)
            } else {
                pendingOutcomes[pathKey] = entries
            }
        }

        func append(
            _ payload: Data,
            kind: RecordKind,
            to url: URL,
            maximumFileBytes: Int64,
            expectedGeneration: UInt64?,
            now: Date
        ) {
            lock.withLock {
                let pathKey = key(for: url)
                let currentGeneration = generationLock.withLock { generations[pathKey] ?? 0 }
                if let expectedGeneration, expectedGeneration != currentGeneration {
                    return
                }
                if case let .outcome(replyID) = kind {
                    if servedReplyIDs[pathKey]?.contains(replyID) != true {
                        // Streaming Tier-1 replies can emit `.shown` or an early
                        // accept before the host writes the terminal served line.
                        // Buffer briefly in memory and flush only if the served
                        // line arrives within the TTL.
                        pruneExpiredLocked(pathKey: pathKey, now: now)
                        var entries = pendingOutcomes[pathKey] ?? []
                        entries.append(PendingOutcome(replyID: replyID, payload: payload, receivedAt: now))
                        if entries.count > ReplyLabStore.defaultMaximumPendingOutcomes {
                            entries.removeFirst(entries.count - ReplyLabStore.defaultMaximumPendingOutcomes)
                        }
                        pendingOutcomes[pathKey] = entries
                        return
                    }
                }
                guard writePayloadLocked(payload, to: url, maximumFileBytes: maximumFileBytes) else {
                    return
                }
                if case let .served(replyID, maximumTrackedReplyIDs) = kind {
                    var tracked = servedReplyIDs[pathKey] ?? BoundedReplyIDSet()
                    tracked.insert(replyID, limit: maximumTrackedReplyIDs)
                    servedReplyIDs[pathKey] = tracked

                    pruneExpiredLocked(pathKey: pathKey, now: now)
                    if let entries = pendingOutcomes[pathKey] {
                        var toFlush: [Data] = []
                        var remaining: [PendingOutcome] = []
                        remaining.reserveCapacity(entries.count)
                        for entry in entries {
                            if entry.replyID == replyID {
                                toFlush.append(entry.payload)
                            } else {
                                remaining.append(entry)
                            }
                        }
                        if remaining.isEmpty {
                            pendingOutcomes.removeValue(forKey: pathKey)
                        } else {
                            pendingOutcomes[pathKey] = remaining
                        }
                        for bufferedPayload in toFlush {
                            _ = writePayloadLocked(bufferedPayload, to: url, maximumFileBytes: maximumFileBytes)
                        }
                    }
                }
            }
        }
    }

    private static let coordinator = FileCoordinator()

    nonisolated static func currentGeneration(for url: URL = ReplyLabStore.fileURL()) -> UInt64 {
        coordinator.currentGeneration(for: url)
    }

    /// Lock-protected delete generation for this store's file. Safe to read
    /// synchronously from any thread at the moment the host decides to record.
    nonisolated var currentGeneration: UInt64 {
        Self.coordinator.currentGeneration(for: fileURL)
    }

    /// Drops any in-memory buffered outcomes for `url`, e.g. when capture is
    /// turned off on the host before a write reaches the store.
    nonisolated static func clearPendingOutcomes(for url: URL = ReplyLabStore.fileURL()) {
        coordinator.clearPendingOutcomes(for: url)
    }

    nonisolated func clearPendingOutcomes() {
        Self.coordinator.clearPendingOutcomes(for: fileURL)
    }

    private static func regularFileSize(at url: URL) -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return 0 }
        return Int64(info.st_size)
    }

    private let fileURL: URL
    private let isEnabled: @Sendable () -> Bool
    private let maximumFileBytes: Int64
    private let maximumTrackedReplyIDs: Int
    private let now: @Sendable () -> Date
    private let timestampFormatter = ISO8601DateFormatter()

    init(
        fileURL: URL = ReplyLabStore.fileURL(),
        isEnabled: @escaping @Sendable () -> Bool,
        maximumFileBytes: Int64 = ReplyLabStore.defaultMaximumFileBytes,
        maximumTrackedReplyIDs: Int = ReplyLabStore.defaultMaximumTrackedReplyIDs,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.isEnabled = isEnabled
        self.maximumFileBytes = max(0, maximumFileBytes)
        self.maximumTrackedReplyIDs = max(0, maximumTrackedReplyIDs)
        self.now = now
    }

    func recordServed(_ record: ReplyLabServedRecord, expectedGeneration: UInt64? = nil) {
        var line: [String: Any] = [
            "type": "served",
            "replyID": record.replyID,
            "app": record.app,
            "kind": record.kind.rawValue,
            "origin": record.origin.rawValue,
            "generatorMilliseconds": record.generatorMilliseconds,
            "context": record.context,
            "reply": record.reply,
            "source": record.source,
        ]
        if let scene = record.scene { line["scene"] = Self.sceneObject(scene) }
        if let model = record.model { line["model"] = model }
        if let digest = record.configurationDigest { line["configurationDigest"] = digest }
        let config = Self.scrubConfig(richContext: record.richContext)
        if let prompt = record.prompt {
            line["prompt"] = Self.scrubbed(prompt, limit: Self.maximumPromptCharacters, keep: .suffix, config: config)
        }
        if let raw = record.rawOutput {
            line["rawOutput"] = Self.scrubbed(raw, limit: Self.maximumRawOutputCharacters, keep: .prefix, config: config)
        }
        if let instruction = record.instruction { line["instruction"] = instruction }
        if record.richContext == true { line["richContext"] = true }
        if let register = record.register { line["register"] = register }
        if let value = record.requestMilliseconds { line["requestMilliseconds"] = value }
        if let value = record.sceneWaitMilliseconds { line["sceneWaitMilliseconds"] = value }
        if let value = record.firstStableWordMilliseconds { line["firstStableWordMilliseconds"] = value }
        if let streamCancelled = record.streamCancelled { line["streamCancelled"] = streamCancelled }
        append(
            line,
            kind: .served(replyID: record.replyID, maximumTrackedReplyIDs: maximumTrackedReplyIDs),
            expectedGeneration: expectedGeneration
        )
    }

    func recordOutcome(_ event: ReplyOutcomeEvent, expectedGeneration: UInt64? = nil) {
        guard event.isValid else { return }
        var line: [String: Any] = [
            "type": "outcome",
            "replyID": event.replyID,
            "outcome": event.kind.rawValue,
        ]
        guard event.kind != .message else { return }
        if let accepted = event.acceptedCharacters { line["acceptedCharacters"] = accepted }
        if let latency = event.latencyMilliseconds { line["latencyMilliseconds"] = latency }
        if let sent = event.sentText {
            // Re-scrub what the writer sent: the same rules the request path
            // applies, so a pasted secret never reaches the answer key.
            line["sentText"] = SecretRules.scrub(sent, config: .forPersistence).clean
        }
        append(
            line,
            kind: .outcome(replyID: event.replyID),
            expectedGeneration: expectedGeneration
        )
    }

    /// One Tier-2 attempt that showed nothing.
    func recordAttempt(_ record: ReplyLabAttemptRecord, expectedGeneration: UInt64? = nil) {
        guard UUID(uuidString: record.attemptID) != nil else { return }
        var line: [String: Any] = [
            "type": "attempt",
            "attemptID": record.attemptID,
            "app": record.app,
            "kind": record.kind.rawValue,
            "stage": record.stage,
            "origin": record.origin,
            "requestMilliseconds": record.requestMilliseconds,
        ]
        if let value = record.sceneWaitMilliseconds { line["sceneWaitMilliseconds"] = value }
        if let value = record.generatorMilliseconds { line["generatorMilliseconds"] = value }
        if let model = record.model { line["model"] = model }
        if let context = record.context { line["context"] = context }
        if let scene = record.scene { line["scene"] = Self.sceneObject(scene) }
        let config = Self.scrubConfig(richContext: record.richContext)
        if let prompt = record.prompt {
            line["prompt"] = Self.scrubbed(prompt, limit: Self.maximumPromptCharacters, keep: .suffix, config: config)
        }
        if let raw = record.rawOutput {
            line["rawOutput"] = Self.scrubbed(raw, limit: Self.maximumRawOutputCharacters, keep: .prefix, config: config)
        }
        if let instruction = record.instruction { line["instruction"] = instruction }
        if record.richContext == true { line["richContext"] = true }
        append(line, kind: .standalone, expectedGeneration: expectedGeneration)
    }

    /// One message the writer actually sent, with the scrubbed scene it
    /// answered when Screen Memory had one for that app.
    func recordMessage(
        _ event: ReplyOutcomeEvent,
        scene: ScreenScene.Scene?,
        expectedGeneration: UInt64? = nil
    ) {
        guard event.isValid, event.kind == .message,
              let app = event.app, let sent = event.sentText else { return }
        var line: [String: Any] = [
            "type": "message",
            "messageID": event.replyID,
            "app": app,
            "sentText": SecretRules.scrub(sent, config: .forPersistence).clean,
            "linkedReplyIDs": event.linkedReplyIDs ?? [],
        ]
        if let latency = event.latencyMilliseconds { line["composeMilliseconds"] = latency }
        if let scene { line["scene"] = Self.sceneObject(scene) }
        append(line, kind: .standalone, expectedGeneration: expectedGeneration)
    }

    private static func sceneObject(_ scene: ScreenScene.Scene) -> [String: Any] {
        var object: [String: Any] = [
            "mode": scene.mode.rawValue,
            "turns": scene.conversationTurns.map { ["speaker": $0.speaker.rawValue, "text": $0.text] },
            "references": scene.referenceSnippets,
        ]
        if let title = scene.windowTitle { object["title"] = title }
        return object
    }

    private enum TruncationEdge {
        case prefix
        case suffix
    }

    private static func scrubConfig(richContext: Bool?) -> SecretRules.ScrubConfig {
        CloudPausePromptBuilder.scrubConfig(richContext: richContext == true)
    }

    private static func scrubbed(
        _ text: String,
        limit: Int,
        keep: TruncationEdge,
        config: SecretRules.ScrubConfig = .forPersistence
    ) -> String {
        let bounded: Substring = switch keep {
        case .prefix: text.prefix(limit)
        case .suffix: text.suffix(limit)
        }
        return SecretRules.scrub(String(bounded), config: config).clean
    }

    /// Actor-serialized deletion for this store's file.
    @discardableResult
    func deleteAll() -> Bool {
        Self.coordinator.delete(at: fileURL)
    }

    private func append(
        _ object: [String: Any],
        kind: FileCoordinator.RecordKind,
        expectedGeneration: UInt64?
    ) {
        guard isEnabled() else {
            Self.coordinator.clearPendingOutcomes(for: fileURL)
            return
        }
        let timestamp = now()
        var stamped = object
        stamped["ts"] = timestampFormatter.string(from: timestamp)
        guard JSONSerialization.isValidJSONObject(stamped),
              let data = try? JSONSerialization.data(withJSONObject: stamped, options: [.sortedKeys]) else {
            return
        }
        Self.coordinator.append(
            data + Data([0x0A]),
            kind: kind,
            to: fileURL,
            maximumFileBytes: maximumFileBytes,
            expectedGeneration: expectedGeneration,
            now: timestamp
        )
    }

    /// Removes the answer key. Safe to call when nothing was ever written.
    @discardableResult
    nonisolated static func deleteAll(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profile: TildeProductProfile = .current
    ) -> Bool {
        coordinator.delete(at: fileURL(homeDirectory: homeDirectory, profile: profile))
    }

    nonisolated static func approximateBytes(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profile: TildeProductProfile = .current
    ) -> Int64 {
        let currentURL = fileURL(homeDirectory: homeDirectory, profile: profile)
        return regularFileSize(at: currentURL)
            + regularFileSize(at: previousFileURL(for: currentURL))
    }
}
