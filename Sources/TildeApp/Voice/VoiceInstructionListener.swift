import Foundation
import TildeCore

/// The one listening session the app allows at a time, addressable by the
/// keyboard's session id so a separate `.finish` connection can end it.
final class VoiceInstructionSessions: @unchecked Sendable {
    final class Session: @unchecked Sendable {
        let id: String
        private let lock = NSLock()
        private var finishRequested = false
        private var waiter: CheckedContinuation<Void, Never>?

        init(id: String) {
            self.id = id
        }

        func requestFinish() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                finishRequested = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }

        /// Returns as soon as finish is requested (at once if it already
        /// was) or the calling task is cancelled, so the listener never
        /// waits out a poll after the writer lets go.
        func waitForFinish() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resumeNow = lock.withLock { () -> Bool in
                        if finishRequested || Task.isCancelled { return true }
                        waiter = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    defer { waiter = nil }
                    return waiter
                }
                waiting?.resume()
            }
        }

        var isFinishRequested: Bool {
            lock.withLock { finishRequested }
        }
    }

    private let lock = NSLock()
    private var active: Session?

    /// A new session, or `nil` while another one is listening.
    func begin(id: String) -> Session? {
        lock.withLock {
            guard active == nil else { return nil }
            let session = Session(id: id)
            active = session
            return session
        }
    }

    func end(_ session: Session) {
        lock.withLock {
            if active === session { active = nil }
        }
    }

    /// Asks the session named `id` to stop listening and send what it
    /// heard. Returns whether that session is the one listening.
    @discardableResult
    func finish(id: String) -> Bool {
        let session = lock.withLock { active?.id == id ? active : nil }
        session?.requestFinish()
        return session != nil
    }

    var isListening: Bool {
        lock.withLock { active != nil }
    }
}

/// Runs one `@@` listening session on an open connection: re-checks the
/// gates, turns the microphone on, streams live listening lines (the
/// transcript's tail, the elapsed time, and the dot strip's levels, about
/// fifteen times a second, so a closed connection is noticed quickly), and
/// returns the terminal line —
/// the whole transcript once the keyboard asks to finish or five minutes
/// pass, or a fixed stop reason. Holds nothing after it returns.
enum VoiceInstructionListener {
    /// The level bars between frames: each bar's smoothed height and the
    /// whole step it last drew.
    struct LevelBars {
        var heights = [Float](repeating: 0, count: VoiceInstructionPolicy.levelBands)
        var drawn = [Int](repeating: 0, count: VoiceInstructionPolicy.levelBands)
    }

    /// Moves the bars one frame toward what was just heard: loudness sets
    /// the height (softened near the top so only real peaks fill a bar),
    /// the band shape spreads it, bars climb about halfway per frame and
    /// fall back gently, and a bar changes its drawn step only once its
    /// height is clearly past it, so it never flickers between two steps.
    /// Returns the frame's levels (0...8 per band).
    static func nextFrame(_ bars: inout LevelBars, heard: VoiceLevel) -> [Int] {
        let maximum = Float(VoiceInstructionPolicy.maximumLevel)
        let height = VoiceInstructionPolicy.levelFraction(forRMS: heard.rms) * maximum
        for band in bars.heights.indices {
            let shape = heard.bands.indices.contains(band) ? heard.bands[band] : 1
            var target = height * (0.35 + 0.65 * shape)
            if target > kneeLevel {
                target = kneeLevel + (target - kneeLevel) * kneeSlope
            }
            let current = bars.heights[band]
            if target >= current {
                bars.heights[band] = current + (target - current) * attack
            } else {
                bars.heights[band] = current * release + target * (1 - release)
            }
            let smoothed = bars.heights[band]
            if abs(smoothed - Float(bars.drawn[band])) >= stepHysteresis || smoothed < 0.5 {
                bars.drawn[band] = min(VoiceInstructionPolicy.maximumLevel, max(0, Int(smoothed.rounded())))
            }
        }
        return bars.drawn
    }

    /// One dot-strip frame per poll: 20 a second.
    static let pollNanoseconds: UInt64 = 50_000_000
    /// How far a bar climbs toward a louder target in one frame (fast), and
    /// how much of its height it keeps when the target drops (slow fall).
    static let attack: Float = 0.45
    static let release: Float = 0.78
    /// Above this level, targets are compressed by `kneeSlope`, so a bar
    /// reaches the top only on genuinely loud speech.
    static let kneeLevel: Float = 6
    static let kneeSlope: Float = 0.75
    /// A bar's drawn step moves only when its height is at least this far
    /// from it (rounding alone would flip between neighbors every frame).
    static let stepHysteresis: Float = 0.75

    static func run(
        sessionID: String,
        sessions: VoiceInstructionSessions,
        makeTranscriber: () -> any VoiceInstructionTranscribing,
        speechGate: Bool = true,
        blockedReason: @Sendable () -> VoiceInstructionPolicy.StopReason?,
        write: @Sendable (GhostBrainResponse) -> Bool,
        isDisconnected: @Sendable () -> Bool,
        record: @Sendable (_ stage: String) -> Void = { _ in },
        recordTiming: @Sendable (_ metadata: [String: String]) -> Void = { _ in },
        onSettledRead: (@Sendable (String) -> Void)? = nil,
        maximumListeningMilliseconds: Int = VoiceInstructionPolicy.maximumListeningMilliseconds,
        pollNanoseconds: UInt64 = pollNanoseconds,
        sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) async -> GhostBrainResponse {
        if let reason = blockedReason() {
            record("refused-\(reason.rawValue)")
            return .voiceStopped(reason)
        }
        guard let session = sessions.begin(id: sessionID) else {
            record("refused-busy")
            return .voiceStopped(.busy)
        }
        defer { sessions.end(session) }

        let heard = LockedText()
        let loudest = LockedLevel()
        var bars = LevelBars()
        var loudness = VoiceLoudnessScale()
        // Words count only once the writer has actually been heard: a
        // speech model makes up small talk out of a quiet room.
        let gate = LockedSpeechGate(enabled: speechGate)
        let transcriber = makeTranscriber()
        if let onSettledRead, let settling = transcriber as? VoiceInstructionSettledReads {
            settling.onSettledRead { text in
                gate.note(text: text)
                if gate.isOpen { onSettledRead(text) }
            }
        }
        let startBeganAt = uptime()
        do {
            try await transcriber.start(
                onText: {
                    heard.set($0)
                    gate.note(text: $0)
                },
                onLevel: {
                    loudest.note($0)
                    gate.note(rms: $0.rms)
                }
            )
        } catch {
            record("refused-\(error.stopReason.rawValue)")
            return .voiceStopped(error.stopReason)
        }
        record("listening")
        let startedAt = uptime()
        let startMilliseconds = max(0, Int(((startedAt - startBeganAt) * 1_000).rounded()))
        func elapsed() -> Int {
            max(0, Int(((uptime() - startedAt) * 1_000).rounded()))
        }

        while true {
            let now = elapsed()
            if Task.isCancelled || isDisconnected() {
                await transcriber.cancel()
                record("cancelled")
                return .voiceStopped(.failed, elapsedMilliseconds: now)
            }
            if let reason = blockedReason() {
                await transcriber.cancel()
                record("stopped-\(reason.rawValue)")
                return .voiceStopped(reason, elapsedMilliseconds: now)
            }
            if session.isFinishRequested || now >= maximumListeningMilliseconds {
                let capped = now >= maximumListeningMilliseconds && !session.isFinishRequested
                let finishBeganAt = uptime()
                let finished = await transcriber.finish()
                gate.note(text: finished)
                // Nothing at a speaking level was heard: no speech, whatever
                // the model wrote.
                let transcript = gate.heard(finished)
                let finishMilliseconds = max(0, Int(((uptime() - finishBeganAt) * 1_000).rounded()))
                let line = GhostBrainResponse.voiceTranscript(transcript, elapsedMilliseconds: min(now, maximumListeningMilliseconds))
                let stage = line.outcome == .suggestion ? (capped ? "sent-at-cap" : "sent") : "no-speech"
                record(stage)
                // Numbers only: how long the mic took to start, how long the
                // writer talked, and how long the final transcript took
                // after they let go.
                recordTiming([
                    "stage": stage,
                    "startMilliseconds": String(startMilliseconds),
                    "listenedMilliseconds": String(now),
                    "finishMilliseconds": String(finishMilliseconds),
                    "transcriptChars": String(line.suggestion?.count ?? 0),
                    // How loud the loudest moment was, as whole decibels
                    // below full scale (a number, never audio).
                    "peakBelowFullDecibels": gate.peakDecibels.map { String(Int((-$0).rounded())) } ?? "none",
                ])
                return line
            }
            // Five smoothed band levels for the text meter, then this
            // moment's own loudness for the drawn one.
            let level = loudest.take()
            let levels = Self.nextFrame(&bars, heard: level) + [loudness.level(rms: level.rms)]
            let tail = VoiceInstructionPolicy.liveText(gate.heard(heard.value))
            guard write(.listening(tail: tail, elapsedMilliseconds: now, levels: levels)) else {
                await transcriber.cancel()
                record("cancelled")
                return .voiceStopped(.failed, elapsedMilliseconds: now)
            }
            // The next frame, or the writer letting go, whichever is first.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await sleep(pollNanoseconds) }
                group.addTask { await session.waitForFinish() }
                _ = await group.next()
                group.cancelAll()
            }
        }
    }
}

/// `VoiceSpeechGate` shared between the microphone's thread and the
/// listening loop. Disabled, it is always open.
private final class LockedSpeechGate: @unchecked Sendable {
    private let lock = NSLock()
    private var gate = VoiceSpeechGate()
    private let enabled: Bool

    init(enabled: Bool) {
        self.enabled = enabled
    }

    func note(rms: Float) {
        lock.withLock { gate.note(rms: rms) }
    }

    func note(text: String) {
        lock.withLock { gate.note(text: text) }
    }

    var isOpen: Bool {
        !enabled || lock.withLock { gate.isOpen }
    }

    var peakDecibels: Double? {
        lock.withLock { gate.peakDecibels }
    }

    func heard(_ text: String) -> String {
        isOpen ? text : ""
    }
}

private final class LockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func set(_ value: String) {
        lock.withLock { text = value }
    }

    var value: String {
        lock.withLock { text }
    }
}

/// The microphone buffers since the last poll, averaged: one loud buffer
/// never spikes a frame on its own.
private final class LockedLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var rmsSum: Float = 0
    private var bandSums = [Float](repeating: 0, count: VoiceInstructionPolicy.levelBands)
    private var count = 0

    func note(_ level: VoiceLevel) {
        lock.withLock {
            rmsSum += level.rms
            for band in bandSums.indices where level.bands.indices.contains(band) {
                bandSums[band] += level.bands[band]
            }
            count += 1
        }
    }

    func take() -> VoiceLevel {
        lock.withLock {
            defer {
                rmsSum = 0
                bandSums = [Float](repeating: 0, count: bandSums.count)
                count = 0
            }
            guard count > 0 else { return .silent }
            let n = Float(count)
            let bands = bandSums.map { $0 / n }
            let loudest = bands.max() ?? 0
            return VoiceLevel(rms: rmsSum / n, bands: loudest > 0 ? bands.map { $0 / loudest } : bands)
        }
    }
}
