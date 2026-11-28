import Foundation
import TildeCore

/// One served Tier-2 cloud reply, as recorded for the Reply Lab answer key.
/// Every text field has already been scrubbed with `SecretRules`
/// (`.forPersistence`) on the request path before it reaches this record.
struct ReplyLabServedRecord: Sendable, Equatable {
    let replyID: String
    let app: String
    let kind: GhostBrainRequestKind
    let origin: CloudPauseProviderResponse.Origin
    let generatorMilliseconds: Int
    let scene: ScreenScene.Scene?
    let context: String
    let reply: String
}

/// Owner-approved, local-only Reply Lab answer key (2026-11-27 owner
/// directive): every served cloud reply with the scrubbed conversation it
/// answered, plus what the writer did with it (accepted word/all, dismissed,
/// typed past, and the text actually sent). It exists so faster candidate
/// generators (smaller cloud models, on-device models) can be compared on the
/// owner's real replies.
///
/// - Strictly OFF unless `ReplyLabCaptureEnabled` is on AND Cloud Pause
///   Thinker is on; when off, `record` writes nothing.
/// - One owner-only (`0600`) JSON Lines file under the app's Application
///   Support directory (capped at 50 MB); never synced, never sent anywhere.
/// - Wiped by Delete Learning Data (`TildeLocalOutcomeStores.deleteAll`) and
///   by the Cloud Pause memory-index delete.
/// - Never written to diagnostics.
actor ReplyLabStore {
    static let fileName = "reply-lab.jsonl"
    /// Hard cap on the local answer-key file. Once appending the next line
    /// would exceed this limit, new lines are dropped while keeping existing
    /// data intact.
    static let defaultMaximumFileBytes: Int64 = 50 * 1_024 * 1_024

    /// Process-wide store used by the app so writes and deletes serialize cleanly.
    static let shared = ReplyLabStore(isEnabled: {
        ReplyLabStore.isCaptureAllowed(settings: TildeSettings())
    })

    nonisolated static func isCaptureAllowed(settings: TildeSettings) -> Bool {
        settings.replyLabCaptureEnabled && settings.cloudPauseThinkerEnabled
    }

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
    /// a monotonic delete generation per canonical file path so an in-flight
    /// write captured before Delete Learning Data can never recreate the file.
    private final class FileCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var generations: [String: UInt64] = [:]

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
                guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
                    return true
                }
                guard FileManager.default.fileExists(atPath: url.path) else { return true }
                return SecureLocalStorage.removeOwnerOnlyFile(at: url)
            }
        }

        func append(
            _ payload: Data,
            to url: URL,
            maximumFileBytes: Int64,
            expectedGeneration: UInt64?
        ) {
            lock.withLock {
                let pathKey = key(for: url)
                if let expectedGeneration, expectedGeneration != (generations[pathKey] ?? 0) {
                    return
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
                try? handle.write(contentsOf: payload)
            }
        }
    }

    private static let coordinator = FileCoordinator()

    nonisolated static func currentGeneration(for url: URL = ReplyLabStore.fileURL()) -> UInt64 {
        coordinator.currentGeneration(for: url)
    }

    private static func regularFileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true else { return 0 }
        return Int64(values?.fileSize ?? 0)
    }

    private let fileURL: URL
    private let isEnabled: @Sendable () -> Bool
    private let maximumFileBytes: Int64
    private let now: @Sendable () -> Date
    private let timestampFormatter = ISO8601DateFormatter()

    init(
        fileURL: URL = ReplyLabStore.fileURL(),
        isEnabled: @escaping @Sendable () -> Bool,
        maximumFileBytes: Int64 = ReplyLabStore.defaultMaximumFileBytes,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.isEnabled = isEnabled
        self.maximumFileBytes = max(0, maximumFileBytes)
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
        ]
        if let scene = record.scene {
            var sceneObject: [String: Any] = [
                "mode": scene.mode.rawValue,
                "turns": scene.conversationTurns.map { ["speaker": $0.speaker.rawValue, "text": $0.text] },
                "references": scene.referenceSnippets,
            ]
            if let title = scene.windowTitle { sceneObject["title"] = title }
            line["scene"] = sceneObject
        }
        append(line, expectedGeneration: expectedGeneration)
    }

    func recordOutcome(_ event: ReplyOutcomeEvent, expectedGeneration: UInt64? = nil) {
        guard event.isValid else { return }
        var line: [String: Any] = [
            "type": "outcome",
            "replyID": event.replyID,
            "outcome": event.kind.rawValue,
        ]
        if let accepted = event.acceptedCharacters { line["acceptedCharacters"] = accepted }
        if let sent = event.sentText {
            // Re-scrub what the writer sent: the same rules the request path
            // applies, so a pasted secret never reaches the answer key.
            line["sentText"] = SecretRules.scrub(sent, config: .forPersistence).clean
        }
        append(line, expectedGeneration: expectedGeneration)
    }

    /// Actor-serialized deletion for this store's file.
    @discardableResult
    func deleteAll() -> Bool {
        Self.coordinator.delete(at: fileURL)
    }

    private func append(_ object: [String: Any], expectedGeneration: UInt64?) {
        guard isEnabled() else { return }
        var stamped = object
        stamped["ts"] = timestampFormatter.string(from: now())
        guard JSONSerialization.isValidJSONObject(stamped),
              let data = try? JSONSerialization.data(withJSONObject: stamped, options: [.sortedKeys]) else {
            return
        }
        Self.coordinator.append(
            data + Data([0x0A]),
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
