import Foundation
import TildeCore

/// Lets an `@@` reply land with its first take while the second is still
/// being written. The coordinator hands over the grounding snippets before
/// the cloud call and offers the first take the moment a whole delimiter
/// line has streamed in after it; the host runs that take through every
/// serving filter and, if it passes, answers at once. Carried as a
/// task-local; set only for fresh (non-refine) instructed replies.
final class InstructedReplyTakeOneSink: @unchecked Sendable {
    @TaskLocal static var current: InstructedReplyTakeOneSink?

    struct TakeOne: Sendable {
        let raw: String
        let groundingSnippets: [String]
    }

    private let lock = NSLock()
    private var snippets: [String] = []
    private var offered: TakeOne?
    private var finished = false
    private var waiter: CheckedContinuation<TakeOne?, Never>?

    /// The memories the prompt was built with (the fact check needs them).
    func setGroundingSnippets(_ snippets: [String]) {
        lock.withLock { self.snippets = snippets }
    }

    /// The first take, once. Later offers are ignored.
    func offer(_ raw: String) {
        let (resume, take) = lock.withLock { () -> (CheckedContinuation<TakeOne?, Never>?, TakeOne?) in
            guard offered == nil, !finished else { return (nil, nil) }
            let take = TakeOne(raw: raw, groundingSnippets: snippets)
            offered = take
            defer { waiter = nil }
            return (waiter, take)
        }
        resume?.resume(returning: take)
    }

    /// The turn ended without a first take being offered.
    private func finish() {
        let resume = lock.withLock { () -> CheckedContinuation<TakeOne?, Never>? in
            guard !finished else { return nil }
            finished = true
            defer { waiter = nil }
            return offered == nil ? waiter : nil
        }
        resume?.resume(returning: nil)
    }

    /// The first take if it arrives before `provider` finishes, else `nil`.
    func firstTake<T: Sendable>(orEndOf provider: Task<T, Never>) async -> TakeOne? {
        Task { [weak self] in
            _ = await provider.value
            self?.finish()
        }
        return await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> (Bool, TakeOne?) in
                if let offered { return (true, offered) }
                if finished { return (true, nil) }
                waiter = continuation
                return (false, nil)
            }
            if ready.0 { continuation.resume(returning: ready.1) }
        }
    }
}

/// Second takes still being written after their first take landed, by
/// ticket. Memory only; each is taken once and expires after `lifetime`.
final class InstructedReplyAlternates: @unchecked Sendable {
    static let lifetime: TimeInterval = 60
    /// How long a request for a second take waits for it.
    static let waitNanoseconds: UInt64 = 8_000_000_000

    private let lock = NSLock()
    private var entries: [String: (task: Task<String?, Never>, storedAt: TimeInterval)] = [:]

    func store(_ ticket: String, task: Task<String?, Never>) {
        let now = ProcessInfo.processInfo.systemUptime
        let expired = lock.withLock { () -> [Task<String?, Never>] in
            let old = entries.filter { now - $0.value.storedAt > Self.lifetime }
            for key in old.keys { entries.removeValue(forKey: key) }
            entries[ticket] = (task, now)
            return old.values.map(\.task)
        }
        expired.forEach { $0.cancel() }
    }

    /// The second take for `ticket`, waiting up to `waitNanoseconds`.
    func take(_ ticket: String) async -> String? {
        guard let task = lock.withLock({ entries.removeValue(forKey: ticket)?.task }) else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: Self.waitNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
