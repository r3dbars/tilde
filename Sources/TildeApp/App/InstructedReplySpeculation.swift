import CryptoKit
import Foundation
import TildeCore

/// Reply Lab writes a speculative `@@` reply holds back: run under the real
/// request's reply ID only if the speculation is used, dropped otherwise, so
/// Reply Lab never records a reply the writer did not see.
final class SpeculativeReplyLabWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [@Sendable (String?) -> Void] = []
    /// Set once the speculation is used; a write that arrives later (a
    /// first take that landed early writes Reply Lab when the whole turn
    /// ends) runs under it at once.
    private var usedReplyID: String??

    func add(_ write: @escaping @Sendable (String?) -> Void) {
        let replyID = lock.withLock { () -> String?? in
            if usedReplyID == nil { writes.append(write) }
            return usedReplyID
        }
        if let replyID { write(replyID) }
    }

    /// Runs every held write under `replyID`, once.
    func flush(replyID: String?) {
        let pending = lock.withLock { () -> [@Sendable (String?) -> Void] in
            usedReplyID = .some(replyID)
            defer { writes = [] }
            return writes
        }
        for write in pending { write(replyID) }
    }
}

/// `@@` replies written ahead of the writer's send, while they pause typing
/// the instruction or keep talking. Memory only, one at a time (a newer one
/// replaces the older and cancels it), at most `maximumStartsPerReply`
/// between two real requests, and gone after `lifetime`. The real request
/// is served from one only when its key matches exactly: same app, field,
/// draft, refine text, spoken flag, and instruction (ignoring only
/// whitespace runs and trailing punctuation).
final class InstructedReplySpeculations: @unchecked Sendable {
    static let maximumStartsPerReply = 3
    static let lifetime: TimeInterval = 60

    final class Entry: @unchecked Sendable {
        let key: String
        let startedAt: TimeInterval
        let task: Task<GhostBrainResponse, Never>
        let replyLab: SpeculativeReplyLabWrites

        init(key: String, startedAt: TimeInterval, task: Task<GhostBrainResponse, Never>, replyLab: SpeculativeReplyLabWrites) {
            self.key = key
            self.startedAt = startedAt
            self.task = task
            self.replyLab = replyLab
        }
    }

    private let lock = NSLock()
    private var latest: Entry?
    private var startsSinceLastTake = 0

    /// How many speculations started since the last real request.
    var startsBeforeTake: Int {
        lock.withLock { startsSinceLastTake }
    }

    /// Whether another speculation may start before the next real request.
    var canStart: Bool {
        lock.withLock { startsSinceLastTake < Self.maximumStartsPerReply }
    }

    /// Whether `key` is already being written (a repeat start is a no-op).
    func isWriting(_ key: String) -> Bool {
        lock.withLock { latest?.key == key }
    }

    /// Makes `entry` the speculation, cancelling the one it replaces.
    func replace(with entry: Entry) {
        let previous = lock.withLock { () -> Entry? in
            defer {
                latest = entry
                startsSinceLastTake += 1
            }
            return latest
        }
        previous?.task.cancel()
    }

    /// The speculation for `key` if it is the current one and still fresh.
    /// Any other speculation is cancelled: the real request supersedes it.
    func take(key: String, now: TimeInterval) -> Entry? {
        let (match, stale) = lock.withLock { () -> (Entry?, Entry?) in
            defer {
                latest = nil
                startsSinceLastTake = 0
            }
            guard let latest else { return (nil, nil) }
            if latest.key == key, now - latest.startedAt <= Self.lifetime {
                return (latest, nil)
            }
            return (nil, latest)
        }
        stale?.task.cancel()
        return match
    }

    /// Forgets everything (Cloud Pause off, backend switch).
    func clear() {
        let previous = lock.withLock { () -> Entry? in
            defer {
                latest = nil
                startsSinceLastTake = 0
            }
            return latest
        }
        previous?.task.cancel()
    }

    /// The match key for one `@@` request. A hash, so the instruction and
    /// draft are never kept around in the clear for matching.
    static func key(for request: GhostBrainRequest) -> String? {
        guard request.effectiveKind == .instructedReply, let instruction = request.instruction else { return nil }
        let parts = [
            request.app ?? "",
            request.fieldSessionIdentifier ?? "",
            request.context,
            normalizedInstruction(instruction),
            request.refineText ?? "",
            request.instructionIsSpoken == true ? "spoken" : "typed",
        ]
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Whitespace runs collapsed and trailing punctuation dropped: a spoken
    /// transcript read again after the writer lets go may gain a final
    /// period, and that is the same instruction.
    static func normalizedInstruction(_ instruction: String) -> String {
        var text = instruction
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        while let last = text.last, ".!?,;:…".contains(last) {
            text.removeLast()
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
