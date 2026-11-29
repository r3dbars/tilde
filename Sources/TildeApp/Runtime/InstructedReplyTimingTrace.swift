import Foundation

/// The `@@` speed scoreboard inside the app: one collector per instructed
/// reply that each stage fills in as the request passes through (scene,
/// memories, prompt, cloud session, first word, cleanup), logged as a single
/// `instructed-reply-timing` diagnostics line. Numbers, counts, and fixed
/// tokens only: never prompt, instruction, or reply text.
///
/// Carried as a task-local so the coordinator and the cloud client can add
/// their stages without new parameters; read-ahead and pause requests never
/// set one, so they add nothing.
final class InstructedReplyTimingTrace: @unchecked Sendable {
    @TaskLocal static var current: InstructedReplyTimingTrace?

    private let lock = NSLock()
    private var fields: [String: String] = [:]

    /// A stage's duration; `key` ends in `Milliseconds`.
    func set(_ key: String, milliseconds: Int) {
        lock.withLock { fields[key] = String(max(0, milliseconds)) }
    }

    /// A count (`promptChars`, `memories`, …).
    func set(_ key: String, count: Int) {
        lock.withLock { fields[key] = String(max(0, count)) }
    }

    /// A fixed token from an allowlisted vocabulary (`sessionKind`).
    func set(_ key: String, token: String) {
        lock.withLock { fields[key] = token }
    }

    var metadata: [String: String] {
        lock.withLock { fields }
    }

    /// Whole milliseconds since a `ProcessInfo.systemUptime` reading.
    static func milliseconds(since uptime: TimeInterval) -> Int {
        max(0, Int(((ProcessInfo.processInfo.systemUptime - uptime) * 1_000).rounded()))
    }
}
