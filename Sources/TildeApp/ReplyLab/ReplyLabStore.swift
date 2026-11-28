import Foundation
import TildeCore

/// One served reply (Tier-2 cloud or Tier-1 local), as recorded for the Reply
/// Lab answer key. Every text field has already been scrubbed with
/// `SecretRules` (`.forPersistence`) on the request path before it reaches
/// this record; `prompt` and `rawOutput` are re-scrubbed again on write.
struct ReplyLabServedRecord: Sendable, Equatable {
    let replyID: String
    let app: String
    let kind: GhostBrainRequestKind
    let origin: CloudPauseProviderResponse.Origin
    let generatorMilliseconds: Int
    let scene: ScreenScene.Scene?
    let context: String
    let reply: String
    /// `cloud`, `local`, or `personal` (a Personal History word won).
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
/// - One owner-only (`0600`) JSON Lines file under the app's Application
///   Support directory (capped at 200 MB); never synced, never sent anywhere.
/// - Wiped by Delete Learning Data (`TildeLocalOutcomeStores.deleteAll`) and
///   by the Cloud Pause memory-index delete.
/// - Never written to diagnostics.
actor ReplyLabStore {
    static let fileName = "reply-lab.jsonl"
    /// Hard cap on the local answer-key file. Once appending the next line
    /// would exceed this limit, new lines are dropped while keeping existing
    /// data intact.
    static let defaultMaximumFileBytes: Int64 = 200 * 1_024 * 1_024
    /// Maximum number of served reply IDs kept in memory since the last delete
    /// to authorize subsequent outcome events; oldest entries are evicted.
    static let defaultMaximumTrackedReplyIDs = 2_000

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

    /// Serializes file writes against synchronous `deleteAll` calls and tracks
    /// a monotonic delete generation and bounded served-reply-ID allowlist per
    /// canonical file path so an in-flight write or delayed outcome captured
    /// before Delete Learning Data (or while capture was off) can never
    /// recreate or pollute the file.
    private final class FileCoordinator: @unchecked Sendable {
        enum RecordKind {
            case served(replyID: String, maximumTrackedReplyIDs: Int)
            case outcome(replyID: String)
            /// Attempts and messages: not joined to a served reply, so they
            /// skip the served-ID allowlist but keep the delete generation.
            case standalone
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
        private var generations: [String: UInt64] = [:]
        private var servedReplyIDs: [String: BoundedReplyIDSet] = [:]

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
            lock.withLock { generations[key(for: url)] ?? 0 }
        }

        func delete(at url: URL) -> Bool {
            lock.withLock {
                let pathKey = key(for: url)
                generations[pathKey] = (generations[pathKey] ?? 0) &+ 1
                servedReplyIDs.removeValue(forKey: pathKey)
                guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
                    return true
                }
                guard FileManager.default.fileExists(atPath: url.path) else { return true }
                return SecureLocalStorage.removeOwnerOnlyFile(at: url)
            }
        }

        func append(
            _ payload: Data,
            kind: RecordKind,
            to url: URL,
            maximumFileBytes: Int64,
            expectedGeneration: UInt64?
        ) {
            lock.withLock {
                let pathKey = key(for: url)
                if let expectedGeneration, expectedGeneration != (generations[pathKey] ?? 0) {
                    return
                }
                if case let .outcome(replyID) = kind {
                    guard servedReplyIDs[pathKey]?.contains(replyID) == true else {
                        return
                    }
                }
                let currentSize = ReplyLabStore.regularFileSize(at: url)
                guard currentSize < maximumFileBytes,
                      Int64(payload.count) <= maximumFileBytes - currentSize else {
                    return
                }
                guard SecureLocalStorage.ensureOwnerOnlyDirectory(at: url.deletingLastPathComponent()),
                      let handle = SecureLocalStorage.openFileForAppending(at: url) else {
                    return
                }
                defer { try? handle.close() }
                var info = stat()
                if fstat(handle.fileDescriptor, &info) == 0 {
                    let openSize = Int64(info.st_size)
                    guard openSize < maximumFileBytes,
                          Int64(payload.count) <= maximumFileBytes - openSize else {
                        return
                    }
                }
                do {
                    try handle.write(contentsOf: payload)
                } catch {
                    return
                }
                if case let .served(replyID, maximumTrackedReplyIDs) = kind {
                    var tracked = servedReplyIDs[pathKey] ?? BoundedReplyIDSet()
                    tracked.insert(replyID, limit: maximumTrackedReplyIDs)
                    servedReplyIDs[pathKey] = tracked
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

    private static func regularFileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true else { return 0 }
        return Int64(values?.fileSize ?? 0)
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
        if let prompt = record.prompt { line["prompt"] = Self.scrubbed(prompt, limit: Self.maximumPromptCharacters) }
        if let raw = record.rawOutput { line["rawOutput"] = Self.scrubbed(raw, limit: Self.maximumRawOutputCharacters) }
        if let register = record.register { line["register"] = register }
        if let value = record.requestMilliseconds { line["requestMilliseconds"] = value }
        if let value = record.sceneWaitMilliseconds { line["sceneWaitMilliseconds"] = value }
        if let value = record.firstStableWordMilliseconds { line["firstStableWordMilliseconds"] = value }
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
        if let prompt = record.prompt { line["prompt"] = Self.scrubbed(prompt, limit: Self.maximumPromptCharacters) }
        if let raw = record.rawOutput { line["rawOutput"] = Self.scrubbed(raw, limit: Self.maximumRawOutputCharacters) }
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

    private static func scrubbed(_ text: String, limit: Int) -> String {
        SecretRules.scrub(String(text.suffix(limit)), config: .forPersistence).clean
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
        guard isEnabled() else { return }
        var stamped = object
        stamped["ts"] = timestampFormatter.string(from: now())
        guard JSONSerialization.isValidJSONObject(stamped),
              let data = try? JSONSerialization.data(withJSONObject: stamped, options: [.sortedKeys]) else {
            return
        }
        Self.coordinator.append(
            data + Data([0x0A]),
            kind: kind,
            to: fileURL,
            maximumFileBytes: maximumFileBytes,
            expectedGeneration: expectedGeneration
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
        regularFileSize(at: fileURL(homeDirectory: homeDirectory, profile: profile))
    }
}
