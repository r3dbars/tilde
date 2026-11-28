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
///   Support directory; never synced, never sent anywhere.
/// - Wiped by Delete Learning Data (`TildeLocalOutcomeStores.deleteAll`) and
///   by Screen Memory's delete-everything.
/// - Never written to diagnostics.
actor ReplyLabStore {
    static let fileName = "reply-lab.jsonl"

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

    private let fileURL: URL
    private let isEnabled: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let timestampFormatter = ISO8601DateFormatter()

    init(
        fileURL: URL = ReplyLabStore.fileURL(),
        isEnabled: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.isEnabled = isEnabled
        self.now = now
    }

    func recordServed(_ record: ReplyLabServedRecord) {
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
        append(line)
    }

    func recordOutcome(_ event: ReplyOutcomeEvent) {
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
        append(line)
    }

    private func append(_ object: [String: Any]) {
        guard isEnabled() else { return }
        var stamped = object
        stamped["ts"] = timestampFormatter.string(from: now())
        guard JSONSerialization.isValidJSONObject(stamped),
              let data = try? JSONSerialization.data(withJSONObject: stamped, options: [.sortedKeys]),
              SecureLocalStorage.ensureOwnerOnlyDirectory(at: fileURL.deletingLastPathComponent()),
              let handle = SecureLocalStorage.openFileForAppending(at: fileURL) else {
            return
        }
        defer { try? handle.close() }
        try? handle.write(contentsOf: data + Data([0x0A]))
    }

    /// Removes the answer key. Safe to call when nothing was ever written.
    @discardableResult
    nonisolated static func deleteAll(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profile: TildeProductProfile = .current
    ) -> Bool {
        let url = fileURL(homeDirectory: homeDirectory, profile: profile)
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else { return true }
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        return SecureLocalStorage.removeOwnerOnlyFile(at: url)
    }

    nonisolated static func approximateBytes(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        profile: TildeProductProfile = .current
    ) -> Int64 {
        let url = fileURL(homeDirectory: homeDirectory, profile: profile)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.int64Value
        return size ?? 0
    }
}
