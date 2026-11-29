import TildeCore
import Foundation

/// Bounded, memory-only batching on the keyboard side. The key callback only
/// snapshots the local consent policy and enqueues a small value; event
/// creation and authenticated socket I/O happen later on a utility queue. The
/// Tilde app owns every disk write.
final class PersonalHistoryCapture: @unchecked Sendable {
    static let shared = PersonalHistoryCapture()

    private static let defaultMaximumBufferedEvents = 192
    private static let maximumDiscardedStreams = 192
    static let defaultFlushDelay: TimeInterval = 0.75
    private static let retryDelay: TimeInterval = 5

    /// Optional timer scheduler seam for deterministic tests. Returns a
    /// cancellation closure for the scheduled flush.
    typealias FlushScheduler = @Sendable (
        _ delay: TimeInterval,
        _ action: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void

    private let queue = DispatchQueue(label: "bar.r3d.inputmethod.personal-history", qos: .utility)
    private let defaults: UserDefaults
    private let policy = PersonalHistoryCapturePolicy()
    private let now: @Sendable () -> Date
    private let sender: @Sendable ([PersonalHistoryEvent]) async -> GhostBrainResponse
    private let flushScheduler: FlushScheduler?
    private let maximumBufferedEvents: Int
    private let flushDelay: TimeInterval
    private var pending: [PersonalHistoryEvent] = []
    private var cancelScheduledFlush: (@Sendable () -> Void)?
    private var sending = false
    private var attemptedEventIDs: Set<String> = []
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    private var discardedStreams: Set<StreamIdentity> = []
    private var discardedStreamOrder: [StreamIdentity] = []
    private var discardedSessionIdentifiers: Set<String> = []
    private var discardedSessionIdentifierOrder: [String] = []
    private var heldSessionIdentifiers: Set<String> = []

    struct Permit: Sendable {
        let appBundleIdentifier: String
        let timestampMilliseconds: Int64
        let historyIdentifier: String
        let consentIdentifier: String
    }

    private struct CaptureEnvelope: Sendable {
        let text: String
        let source: PersonalHistoryEventSource
        let sessionIdentifier: String
        let permit: Permit
    }

    private struct StreamIdentity: Hashable {
        let historyIdentifier: String
        let consentIdentifier: String
        let sessionIdentifier: String
        let appBundleIdentifier: String

        init(_ event: PersonalHistoryEvent) {
            historyIdentifier = event.historyIdentifier
            consentIdentifier = event.consentIdentifier
            sessionIdentifier = event.sessionIdentifier
            appBundleIdentifier = event.appBundleIdentifier
        }
    }

    init(
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        maximumBufferedEvents: Int = PersonalHistoryCapture.defaultMaximumBufferedEvents,
        flushDelay: TimeInterval = PersonalHistoryCapture.defaultFlushDelay,
        flushScheduler: FlushScheduler? = nil,
        sender: @escaping @Sendable ([PersonalHistoryEvent]) async -> GhostBrainResponse = {
            await GhostBrainClient.recordPersonalHistory($0)
        }
    ) {
        self.defaults = defaults
        self.now = now
        self.maximumBufferedEvents = max(1, maximumBufferedEvents)
        self.flushDelay = max(0, flushDelay)
        self.flushScheduler = flushScheduler
        self.sender = sender
    }

    func permit(
        appBundleIdentifier: String?,
        secureInput: Bool
    ) -> Permit? {
        // Snapshot consent and generation before leaving the key callback. A
        // delayed pre-deletion key must never be relabeled into a new history.
        if secureInput {
            sensitiveInputBegan()
            return nil
        }
        guard defaults.bool(forKey: PersonalHistorySettingsContract.enabledKey),
              let historyIdentifier = defaults.string(
                forKey: PersonalHistorySettingsContract.historyIdentifierKey
              ),
              let consentIdentifier = defaults.string(
                forKey: PersonalHistorySettingsContract.consentIdentifierKey
              ),
              case let .allowed(app) = policy.decision(
                enabled: true,
                secureInput: secureInput,
                appBundleIdentifier: appBundleIdentifier,
                excludedApps: Set(defaults.stringArray(
                    forKey: PersonalHistorySettingsContract.excludedAppsKey
                ) ?? [])
              ) else { return nil }
        return Permit(
            appBundleIdentifier: app,
            timestampMilliseconds: Int64(now().timeIntervalSince1970 * 1_000),
            historyIdentifier: historyIdentifier,
            consentIdentifier: consentIdentifier
        )
    }

    func record(
        text: String,
        source: PersonalHistoryEventSource,
        sessionIdentifier: String,
        permit: Permit
    ) {
        let envelope = CaptureEnvelope(
            text: text,
            source: source,
            sessionIdentifier: sessionIdentifier,
            permit: permit
        )
        queue.async { [self] in
            recordOnQueue(envelope)
        }
    }

    private func recordOnQueue(_ envelope: CaptureEnvelope) {
        guard let event = PersonalHistoryEvent(
            id: UUID().uuidString,
            timestampMilliseconds: envelope.permit.timestampMilliseconds,
            historyIdentifier: envelope.permit.historyIdentifier,
            consentIdentifier: envelope.permit.consentIdentifier,
            sessionIdentifier: envelope.sessionIdentifier,
            appBundleIdentifier: envelope.permit.appBundleIdentifier,
            source: envelope.source,
            text: envelope.text
        ) else { return }
        recordEventOnQueue(event)
    }

    private func recordEventOnQueue(_ event: PersonalHistoryEvent) {
        guard !discardedSessionIdentifiers.contains(event.sessionIdentifier),
              !discardedStreams.contains(StreamIdentity(event)) else { return }
        if event.source == .typed,
           let lastIndex = pending.indices.last,
           !attemptedEventIDs.contains(pending[lastIndex].id),
           let combined = pending[lastIndex].coalescing(with: event) {
            pending[lastIndex] = combined
        } else {
            pending.append(event)
        }
        if pending.count > maximumBufferedEvents {
            while pending.count > maximumBufferedEvents,
                  let index = pending.firstIndex(where: {
                      !attemptedEventIDs.contains($0.id)
                  }) {
                let stream = StreamIdentity(pending[index])
                discard(stream)
                heldSessionIdentifiers.remove(stream.sessionIdentifier)
                pending.removeAll {
                    StreamIdentity($0) == stream
                        && !attemptedEventIDs.contains($0.id)
                }
            }
            retainAttemptedIDsStillPending()
        }
        if !heldSessionIdentifiers.contains(event.sessionIdentifier) {
            scheduleFlush(after: flushDelay)
        }
    }

    func flush() {
        queue.async { [self] in scheduleFlushIfUnheldPending(after: 0) }
    }

    func flushAndWait() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                cancelScheduledFlush?()
                cancelScheduledFlush = nil
                sendWaiters.append(continuation)
                sendNextBatch()
                if !sending { resumeSendWaiters() }
            }
        }
    }

    /// Test seam: waits until all previously enqueued `queue.async` operations
    /// (records, holds, discards, flush schedules) have executed on the serial queue.
    func drainQueueForTesting() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// Holds back flushing buffered events for `sessionIdentifier` while a
    /// pending `@@` instructed-reply command is being typed so a pause longer
    /// than `flushDelay` inside the command never persists command keystrokes.
    func holdSegment(sessionIdentifier: String) {
        guard !sessionIdentifier.isEmpty else { return }
        queue.async { [self] in
            heldSessionIdentifiers.insert(sessionIdentifier)
            if !hasUnheldPendingEvents() {
                cancelScheduledFlush?()
                cancelScheduledFlush = nil
            }
        }
    }

    /// Releases a held segment (for example when a pending `@@` prefix is
    /// abandoned or stops looking like a valid command) so any buffered
    /// writing can flush normally.
    func releaseSegmentHold(sessionIdentifier: String) {
        guard !sessionIdentifier.isEmpty else { return }
        queue.async { [self] in
            guard heldSessionIdentifiers.remove(sessionIdentifier) != nil else { return }
            scheduleFlushIfUnheldPending(after: flushDelay)
        }
    }

    /// Discards only the trailing `@@ …` command portion from buffered events
    /// belonging to `sessionIdentifier` when the buffered tail matches
    /// `suffix`, preserving any earlier draft text in that segment and
    /// releasing its hold. When `suffix` itself ends with the entire buffered
    /// segment (a segment resumed mid-command after Backspace, a click, or
    /// arrow keys), removes only those buffered command events without marking
    /// `sessionIdentifier` permanently discarded so later typing is never
    /// dropped. If the buffered text mismatches unexpectedly, falls back to
    /// discarding the entire segment so command keystrokes can never become
    /// personalization data or voice examples.
    func discardCommandSuffix(_ suffix: String, sessionIdentifier: String) {
        guard !sessionIdentifier.isEmpty else { return }
        queue.async { [self] in
            heldSessionIdentifiers.remove(sessionIdentifier)
            let indices = pending.indices.filter {
                pending[$0].sessionIdentifier == sessionIdentifier
                    && !attemptedEventIDs.contains(pending[$0].id)
            }
            guard !indices.isEmpty else {
                if !hasUnheldPendingEvents() {
                    cancelScheduledFlush?()
                    cancelScheduledFlush = nil
                }
                return
            }
            guard !suffix.isEmpty else {
                discardSegmentOnQueue(sessionIdentifier: sessionIdentifier)
                return
            }
            let combined = indices.map { pending[$0].text }.joined()
            if suffix.hasSuffix(combined) {
                for idx in indices.sorted(by: >) {
                    pending.remove(at: idx)
                }
                retainAttemptedIDsStillPending()
                if hasUnheldPendingEvents() {
                    scheduleFlush(after: flushDelay)
                } else {
                    cancelScheduledFlush?()
                    cancelScheduledFlush = nil
                }
                return
            }
            guard combined.hasSuffix(suffix) else {
                discardSegmentOnQueue(sessionIdentifier: sessionIdentifier)
                return
            }
            var remainingToTrim = suffix.count
            var indicesToRemove: [Int] = []
            for idx in indices.reversed() {
                guard remainingToTrim > 0 else { break }
                let event = pending[idx]
                let count = event.text.count
                if count <= remainingToTrim {
                    indicesToRemove.append(idx)
                    remainingToTrim -= count
                } else {
                    let trimmedText = String(event.text.dropLast(remainingToTrim))
                    if let replacement = PersonalHistoryEvent(
                        id: event.id,
                        timestampMilliseconds: event.timestampMilliseconds,
                        historyIdentifier: event.historyIdentifier,
                        consentIdentifier: event.consentIdentifier,
                        sessionIdentifier: event.sessionIdentifier,
                        appBundleIdentifier: event.appBundleIdentifier,
                        source: event.source,
                        text: trimmedText
                    ) {
                        pending[idx] = replacement
                    } else {
                        indicesToRemove.append(idx)
                    }
                    remainingToTrim = 0
                }
            }
            for idx in indicesToRemove.sorted(by: >) {
                pending.remove(at: idx)
            }
            retainAttemptedIDsStillPending()
            if hasUnheldPendingEvents() {
                scheduleFlush(after: flushDelay)
            } else {
                cancelScheduledFlush?()
                cancelScheduledFlush = nil
            }
        }
    }

    /// Drops any unattempted buffered events belonging to `sessionIdentifier`
    /// and prevents late events for that segment from being enqueued (for
    /// example, `@@ <instruction>` keystrokes that started an instructed reply
    /// and must never become personalization data or voice examples).
    func discardSegment(sessionIdentifier: String) {
        guard !sessionIdentifier.isEmpty else { return }
        queue.async { [self] in
            discardSegmentOnQueue(sessionIdentifier: sessionIdentifier)
        }
    }

    private func discardSegmentOnQueue(sessionIdentifier: String) {
        heldSessionIdentifiers.remove(sessionIdentifier)
        let streams = Set(
            pending
                .filter { $0.sessionIdentifier == sessionIdentifier }
                .map(StreamIdentity.init)
        )
        for stream in streams {
            discard(stream)
        }
        if discardedSessionIdentifiers.insert(sessionIdentifier).inserted {
            if discardedSessionIdentifierOrder.count == Self.maximumDiscardedStreams {
                discardedSessionIdentifiers.remove(discardedSessionIdentifierOrder.removeFirst())
            }
            discardedSessionIdentifierOrder.append(sessionIdentifier)
        }
        pending.removeAll {
            $0.sessionIdentifier == sessionIdentifier && !attemptedEventIDs.contains($0.id)
        }
        retainAttemptedIDsStillPending()
        if !hasUnheldPendingEvents() {
            cancelScheduledFlush?()
            cancelScheduledFlush = nil
        }
    }

    func sensitiveInputBegan() {
        queue.async { [self] in
            cancelScheduledFlush?()
            cancelScheduledFlush = nil
            pending.removeAll(keepingCapacity: true)
            attemptedEventIDs.removeAll(keepingCapacity: true)
            discardedStreams.removeAll(keepingCapacity: true)
            discardedStreamOrder.removeAll(keepingCapacity: true)
            discardedSessionIdentifiers.removeAll(keepingCapacity: true)
            discardedSessionIdentifierOrder.removeAll(keepingCapacity: true)
            heldSessionIdentifiers.removeAll(keepingCapacity: true)
        }
    }

    private func hasUnheldPendingEvents() -> Bool {
        pending.contains { !heldSessionIdentifiers.contains($0.sessionIdentifier) }
    }

    private func scheduleFlushIfUnheldPending(after delay: TimeInterval) {
        guard hasUnheldPendingEvents() else { return }
        scheduleFlush(after: delay)
    }

    private func scheduleFlush(after delay: TimeInterval) {
        guard hasUnheldPendingEvents() else { return }
        cancelScheduledFlush?()
        if let flushScheduler {
            cancelScheduledFlush = flushScheduler(delay) { [weak self] in
                guard let self else { return }
                self.queue.async { [weak self] in
                    self?.sendNextBatch()
                }
            }
        } else {
            let work = DispatchWorkItem { [weak self] in self?.sendNextBatch() }
            cancelScheduledFlush = { work.cancel() }
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func sendNextBatch() {
        guard !sending, !pending.isEmpty else { return }
        guard defaults.bool(forKey: PersonalHistorySettingsContract.enabledKey),
              let historyIdentifier = defaults.string(
                forKey: PersonalHistorySettingsContract.historyIdentifierKey
              ),
              let consentIdentifier = defaults.string(
                forKey: PersonalHistorySettingsContract.consentIdentifierKey
              ) else {
            pending.removeAll(keepingCapacity: true)
            attemptedEventIDs.removeAll(keepingCapacity: true)
            heldSessionIdentifiers.removeAll(keepingCapacity: true)
            return
        }
        let excluded = Set(defaults.stringArray(
            forKey: PersonalHistorySettingsContract.excludedAppsKey
        ) ?? [])
        pending.removeAll {
            $0.historyIdentifier != historyIdentifier
                || $0.consentIdentifier != consentIdentifier
                || excluded.contains($0.appBundleIdentifier)
        }
        retainAttemptedIDsStillPending()
        let sendable = pending.filter { !heldSessionIdentifiers.contains($0.sessionIdentifier) }
        guard !sendable.isEmpty else { return }
        sending = true
        var batch = PersonalHistoryEvent.boundedBatchPrefix(sendable)
        while !batch.isEmpty, !GhostBrainClient.personalHistoryPayloadFits(batch) {
            batch.removeLast()
        }
        guard !batch.isEmpty else {
            if let oversized = sendable.first,
               let index = pending.firstIndex(where: { $0.id == oversized.id }) {
                pending.remove(at: index)
            }
            retainAttemptedIDsStillPending()
            sending = false
            scheduleFlushIfUnheldPending(after: flushDelay)
            return
        }
        let sentIDs = Set(batch.map(\.id))
        attemptedEventIDs.formUnion(sentIDs)

        Task { [weak self] in
            guard let self else { return }
            let response = await self.sender(batch)
            self.queue.async { [weak self] in
                guard let self else { return }
                sending = false
                if response == .recorded {
                    pending.removeAll { sentIDs.contains($0.id) }
                    attemptedEventIDs.subtract(sentIDs)
                    scheduleFlushIfUnheldPending(after: flushDelay)
                } else {
                    scheduleFlushIfUnheldPending(after: Self.retryDelay)
                }
                resumeSendWaiters()
            }
        }
    }

    private func retainAttemptedIDsStillPending() {
        attemptedEventIDs.formIntersection(Set(pending.map(\.id)))
    }

    private func resumeSendWaiters() {
        let waiters = sendWaiters
        sendWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0.resume() }
    }

    private func discard(_ stream: StreamIdentity) {
        guard discardedStreams.insert(stream).inserted else { return }
        if discardedStreamOrder.count == Self.maximumDiscardedStreams {
            discardedStreams.remove(discardedStreamOrder.removeFirst())
        }
        discardedStreamOrder.append(stream)
    }
}
