import AVFAudio
import AVFoundation
import Foundation
import TildeCore

/// One `@@` listening session with Parakeet: microphone buffers converted
/// to 16 kHz mono, kept in memory only, and transcribed on this Mac. Live
/// words come from re-reading the open window every few hundred
/// milliseconds (about 50 ms of Neural Engine time per pass). Speech longer
/// than a window is cut at its quietest moment and the closed part is
/// transcribed once. Audio is never written anywhere; `finish` and
/// `cancel` drop it.
final class ParakeetVoiceInstructionTranscriber: VoiceInstructionTranscribing, VoiceInstructionSettledReads, @unchecked Sendable {
    static let livePassNanoseconds: UInt64 = 350_000_000
    /// A window is closed once it holds this much audio…
    static let closeWindowSamples = 12 * ParakeetRecognizer.sampleRate
    /// …at its quietest point after this much.
    static let earliestCutSamples = 6 * ParakeetRecognizer.sampleRate
    /// New audio needed before another live pass.
    static let liveStepSamples = ParakeetRecognizer.sampleRate * 3 / 10
    /// How often the live loop looks for a pass to run: a regular pass
    /// still waits `livePassNanoseconds`, but an end-of-speech pass runs as
    /// soon as the writer has been quiet for `ParakeetEndpoint.settleSamples`.
    static let liveTickNanoseconds: UInt64 = 50_000_000

    private let store: ParakeetModelStore
    private let cache: ParakeetRecognizerCache
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var open: [Float] = []
    private var closed: [String] = []
    private var live = ""
    private var liveSampleCount = 0
    /// The open-window samples `live` was read from; 0 when `live` is not
    /// a successful read of the current open window.
    private var liveTextSampleCount = 0
    private var tapInstalled = false
    private var worker: Task<Void, Never>?
    private var onText: (@Sendable (String) -> Void)?
    private var onSettled: (@Sendable (String) -> Void)?
    private var lastSettledText: String?
    /// Numbers for `voice-transcribe-timing`, one line per session.
    private var loadMilliseconds: Int?
    private var livePasses = 0
    private var livePassMaxMilliseconds = 0
    private var livePassTotalMilliseconds = 0
    private var windowsClosed = 0
    private var audioSamples = 0
    private var endpointPasses = 0

    init(store: ParakeetModelStore = .shared, cache: ParakeetRecognizerCache = .shared) {
        self.store = store
        self.cache = cache
    }

    func start(
        onText: @escaping @Sendable (String) -> Void,
        onLevel: @escaping @Sendable (VoiceLevel) -> Void
    ) async throws(VoiceInstructionStartError) {
        guard await VoiceInstructionMicrophone.requestIfNeeded() else {
            throw .microphoneDenied
        }
        guard store.isInstalled else {
            Task.detached(priority: .utility) { [store] in _ = await store.install() }
            throw .speechUnavailable
        }
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let target = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(ParakeetRecognizer.sampleRate),
                  channels: 1,
                  interleaved: false
              ),
              let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw .failed
        }
        lock.withLock {
            open = []
            closed = []
            live = ""
            liveSampleCount = 0
            liveTextSampleCount = 0
            self.onText = onText
        }
        input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { [weak self] buffer, _ in
            guard let samples = Self.converted(buffer, with: converter, to: target), !samples.isEmpty else { return }
            onLevel(VoiceSpectrum.level(samples, sampleRate: Double(ParakeetRecognizer.sampleRate)))
            self?.append(samples)
        }
        lock.withLock { tapInstalled = true }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            await cancel()
            throw .failed
        }
        let worker = Task.detached(priority: .userInitiated) { [weak self] () -> Void in
            await self?.runLivePasses()
        }
        lock.withLock { self.worker = worker }
    }

    func onSettledRead(_ handler: @escaping @Sendable (String) -> Void) {
        lock.withLock { onSettled = handler }
    }

    /// Tests only: the live passes without a microphone; audio arrives
    /// through `append`.
    func startLivePassesForTesting(onText: @escaping @Sendable (String) -> Void) {
        lock.withLock { self.onText = onText }
        let worker = Task.detached(priority: .userInitiated) { [weak self] () -> Void in
            await self?.runLivePasses()
        }
        lock.withLock { self.worker = worker }
    }

    /// The last session's `voice-transcribe-timing` numbers (tests).
    private(set) var lastTiming: [String: String] = [:]

    func finish() async -> String {
        stopMicrophone()
        let worker = lock.withLock { () -> Task<Void, Never>? in
            defer { self.worker = nil }
            return self.worker
        }
        worker?.cancel()
        await worker?.value
        let finalBeganAt = ProcessInfo.processInfo.systemUptime
        let loadBeganAt = ProcessInfo.processInfo.systemUptime
        guard let recognizer = try? cache.recognizer() else {
            return lock.withLock { clear() }
        }
        let loaded = Self.milliseconds(since: loadBeganAt)
        lock.withLock { if loadMilliseconds == nil { loadMilliseconds = loaded } }
        // The last live pass already heard everything: it ran after the
        // writer had been quiet long enough, and nothing but quiet came
        // after it. Its words are the final words; no pass after release.
        let reused = lock.withLock { () -> Bool in
            guard open.count <= ParakeetRecognizer.maximumSamples,
                  liveTextSampleCount > 0,
                  liveTextSampleCount == liveSampleCount,
                  !live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ParakeetEndpoint.isSettled(open, covered: liveTextSampleCount) else { return false }
            open = []
            return true
        }
        // Close full windows, then the rest.
        while !reused, let window = takeWindow(final: true) {
            let text = (try? recognizer.transcribe(window)) ?? ""
            lock.withLock {
                closed.append(text)
                windowsClosed += 1
            }
        }
        let finalPass = Self.milliseconds(since: finalBeganAt)
        // The stages of the last pass that ran (the final one, or the live
        // one it reused), to tell model time from waiting.
        let stage = recognizer.lastStageMilliseconds
        let metadata: [String: String] = lock.withLock {
            [
                "loadMilliseconds": String(loadMilliseconds ?? 0),
                "livePasses": String(livePasses),
                "livePassMaxMilliseconds": String(livePassMaxMilliseconds),
                "livePassAverageMilliseconds": String(livePasses > 0 ? livePassTotalMilliseconds / livePasses : 0),
                "finalPassMilliseconds": String(finalPass),
                "finalPassReused": String(reused),
                "preprocessorMilliseconds": String(stage.preprocessor),
                "encoderMilliseconds": String(stage.encoder),
                "decodeMilliseconds": String(stage.decode),
                "endpointPasses": String(endpointPasses),
                "windows": String(windowsClosed),
                "audioMilliseconds": String(audioSamples / (ParakeetRecognizer.sampleRate / 1_000)),
            ]
        }
        // Numbers only: never audio or words.
        DiagnosticsLog.shared.record("voice-transcribe-timing", metadata: metadata)
        lock.withLock { lastTiming = metadata }
        return lock.withLock { clear() }
    }

    func cancel() async {
        stopMicrophone()
        let worker = lock.withLock { () -> Task<Void, Never>? in
            defer { self.worker = nil }
            return self.worker
        }
        worker?.cancel()
        await worker?.value
        _ = lock.withLock { clear() }
    }

    // MARK: Live passes

    private func runLivePasses() async {
        // The first load after a download compiles the model; keep
        // capturing meanwhile.
        let loadBeganAt = ProcessInfo.processInfo.systemUptime
        guard let recognizer = try? cache.recognizer() else { return }
        let loaded = Self.milliseconds(since: loadBeganAt)
        lock.withLock { if loadMilliseconds == nil { loadMilliseconds = loaded } }
        var lastPassAt = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.liveTickNanoseconds)
            guard !Task.isCancelled else { return }
            if let window = takeWindow(final: false) {
                let text = (try? recognizer.transcribe(window)) ?? ""
                publish { me in
                    me.closed.append(text)
                    me.windowsClosed += 1
                }
                continue
            }
            let regularDue = ProcessInfo.processInfo.systemUptime - lastPassAt
                >= Double(Self.livePassNanoseconds) / 1_000_000_000
            let snapshot = lock.withLock { () -> (samples: [Float], endpoint: Bool)? in
                guard open.count >= ParakeetRecognizer.minimumSamples, open.count > liveSampleCount else { return nil }
                // Nothing but quiet since a read that already has every
                // word: another pass cannot change the words, and one in
                // flight would only delay letting go.
                let settled = ParakeetEndpoint.isSettled(open, covered: liveTextSampleCount)
                let regular = regularDue && !settled && open.count - liveSampleCount >= Self.liveStepSamples
                // The writer just went quiet after speech the last pass did
                // not settle: read it now, so letting go needs no pass.
                let endpoint = !regular && !settled && ParakeetEndpoint.endsQuiet(open)
                guard regular || endpoint else { return nil }
                liveSampleCount = open.count
                return (open, endpoint)
            }
            guard let snapshot, !Task.isCancelled else { continue }
            lastPassAt = ProcessInfo.processInfo.systemUptime
            let passBeganAt = ProcessInfo.processInfo.systemUptime
            let read = try? recognizer.transcribe(snapshot.samples)
            let pass = Self.milliseconds(since: passBeganAt)
            lock.withLock {
                livePasses += 1
                if snapshot.endpoint { endpointPasses += 1 }
                livePassTotalMilliseconds += pass
                livePassMaxMilliseconds = max(livePassMaxMilliseconds, pass)
            }
            publish { me in
                // A window closed meanwhile makes this pass stale.
                guard me.liveSampleCount == snapshot.samples.count else { return }
                me.live = read ?? ""
                me.liveTextSampleCount = read == nil ? 0 : snapshot.samples.count
            }
            reportSettledRead()
        }
    }

    /// Removes the next window to close from the open audio: a full window
    /// cut at its quietest point, or with `final`, whatever is left.
    private func takeWindow(final: Bool) -> [Float]? {
        lock.withLock {
            let limit = final ? ParakeetRecognizer.maximumSamples : Self.closeWindowSamples
            if open.count > limit {
                let cut = ParakeetSegmenter.quietestCut(
                    in: open,
                    from: Self.earliestCutSamples,
                    to: min(open.count, Self.closeWindowSamples)
                )
                let window = Array(open[..<cut])
                open.removeFirst(cut)
                live = ""
                liveSampleCount = 0
                liveTextSampleCount = 0
                return window
            }
            guard final, !open.isEmpty else { return nil }
            defer {
                open = []
                live = ""
                liveSampleCount = 0
                liveTextSampleCount = 0
            }
            return open
        }
    }

    /// Tells the settled-read handler when everything heard so far is read
    /// and only quiet followed, once per distinct transcript.
    private func reportSettledRead() {
        let settled = lock.withLock { () -> (String, @Sendable (String) -> Void)? in
            guard let onSettled,
                  open.count <= ParakeetRecognizer.maximumSamples,
                  liveTextSampleCount > 0,
                  liveTextSampleCount == liveSampleCount,
                  !live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ParakeetEndpoint.isSettled(open, covered: liveTextSampleCount) else { return nil }
            let text = wholeText
            guard text != lastSettledText else { return nil }
            lastSettledText = text
            return (text, onSettled)
        }
        if let (text, handler) = settled { handler(text) }
    }

    private func publish(_ change: (ParakeetVoiceInstructionTranscriber) -> Void) {
        let (text, onText) = lock.withLock { () -> (String, (@Sendable (String) -> Void)?) in
            change(self)
            return (wholeText, self.onText)
        }
        onText?(text)
    }

    /// Finished windows plus the live read of the open one. Caller holds
    /// the lock.
    private var wholeText: String {
        (closed + [live])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Returns the transcript and forgets all audio. Caller holds the lock.
    private func clear() -> String {
        let text = wholeText
        loadMilliseconds = nil
        livePasses = 0
        livePassMaxMilliseconds = 0
        livePassTotalMilliseconds = 0
        windowsClosed = 0
        audioSamples = 0
        endpointPasses = 0
        open = []
        closed = []
        live = ""
        liveSampleCount = 0
        liveTextSampleCount = 0
        onText = nil
        onSettled = nil
        lastSettledText = nil
        return text
    }

    func append(_ samples: [Float]) {
        lock.withLock {
            // Five minutes of 16 kHz audio is about 19 MB; never more.
            guard open.count < VoiceInstructionPolicy.maximumListeningMilliseconds * 16 + ParakeetRecognizer.sampleRate else { return }
            open.append(contentsOf: samples)
            audioSamples += samples.count
        }
    }

    private func stopMicrophone() {
        let installed = lock.withLock { () -> Bool in
            defer { tapInstalled = false }
            return tapInstalled
        }
        if installed {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
    }

    static func milliseconds(since uptime: TimeInterval) -> Int {
        max(0, Int(((ProcessInfo.processInfo.systemUptime - uptime) * 1_000).rounded()))
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }

    private static func converted(
        _ buffer: AVAudioPCMBuffer,
        with converter: AVAudioConverter,
        to format: AVAudioFormat
    ) -> [Float]? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let channel = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }
}

/// Where to cut a long run of speech so no word is split.
enum ParakeetSegmenter {
    /// 100 ms at 16 kHz.
    static let frameSamples = 1_600

    /// The start of the quietest 100 ms between `lower` and `upper`
    /// (sample offsets into `samples`), aligned to 100 ms frames.
    static func quietestCut(in samples: [Float], from lower: Int, to upper: Int) -> Int {
        let upper = min(upper, samples.count)
        guard upper - lower >= frameSamples else { return max(1, min(upper, samples.count)) }
        var best = upper
        var bestEnergy = Float.greatestFiniteMagnitude
        var start = lower / frameSamples * frameSamples
        while start + frameSamples <= upper {
            if start >= lower {
                var energy: Float = 0
                for index in start..<(start + frameSamples) {
                    energy += samples[index] * samples[index]
                }
                if energy < bestEnergy {
                    bestEnergy = energy
                    best = start
                }
            }
            start += frameSamples
        }
        return max(1, best)
    }
}

/// Where speech has ended, from loudness alone: 100 ms frames, "quiet"
/// meaning below a twentieth (-26 dB) of the window's loudest frame (and an absolute
/// floor for a silent room). Real-model check: a read that ends at least
/// 200 ms after the last loud frame has the same words as one with all the
/// trailing quiet; 0-100 ms can drop a final sound ("work" for "works").
enum ParakeetEndpoint {
    static let frameSamples = ParakeetSegmenter.frameSamples
    /// Quiet needed after the last loud frame before a read is final.
    static let settleSamples = 2 * frameSamples
    static let absoluteQuietRMS: Float = 0.002
    static let relativeQuietFraction: Float = 0.05

    /// The loudness below which a frame counts as quiet in `samples`.
    static func quietThreshold(_ samples: [Float]) -> Float {
        var peak: Float = 0
        var start = 0
        while start + frameSamples <= samples.count {
            peak = max(peak, rms(samples, start..<(start + frameSamples)))
            start += frameSamples
        }
        return max(absoluteQuietRMS, relativeQuietFraction * peak)
    }

    /// The end of the last loud 100 ms frame in `samples[..<end]` (frames
    /// counted from the start), or 0 when none is loud.
    static func lastLoudEnd(_ samples: [Float], before end: Int, threshold: Float) -> Int {
        var frameEnd = min(end, samples.count) / frameSamples * frameSamples
        // A partial frame at the end counts too.
        if min(end, samples.count) > frameEnd,
           rms(samples, frameEnd..<min(end, samples.count)) >= threshold {
            return min(end, samples.count)
        }
        while frameEnd >= frameSamples {
            if rms(samples, (frameEnd - frameSamples)..<frameEnd) >= threshold { return frameEnd }
            frameEnd -= frameSamples
        }
        return 0
    }

    /// Whether `samples` end in at least `settleSamples` of quiet after
    /// some speech.
    static func endsQuiet(_ samples: [Float]) -> Bool {
        let threshold = quietThreshold(samples)
        let loud = lastLoudEnd(samples, before: samples.count, threshold: threshold)
        return loud > 0 && samples.count - loud >= settleSamples
    }

    /// Whether a read of `samples[..<covered]` already has every word of
    /// `samples`: it ended at least `settleSamples` after the last loud
    /// frame, and nothing loud came after it.
    static func isSettled(_ samples: [Float], covered: Int) -> Bool {
        guard covered > 0, covered <= samples.count else { return false }
        let threshold = quietThreshold(samples)
        let loud = lastLoudEnd(samples, before: samples.count, threshold: threshold)
        guard loud > 0 else { return false }
        return covered - loud >= settleSamples
    }

    private static func rms(_ samples: [Float], _ range: Range<Int>) -> Float {
        guard !range.isEmpty else { return 0 }
        var sum: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            for index in range { sum += buffer[index] * buffer[index] }
        }
        return (sum / Float(range.count)).squareRoot()
    }
}
