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
final class ParakeetVoiceInstructionTranscriber: VoiceInstructionTranscribing, @unchecked Sendable {
    static let livePassNanoseconds: UInt64 = 350_000_000
    /// A window is closed once it holds this much audio…
    static let closeWindowSamples = 12 * ParakeetRecognizer.sampleRate
    /// …at its quietest point after this much.
    static let earliestCutSamples = 6 * ParakeetRecognizer.sampleRate
    /// New audio needed before another live pass.
    static let liveStepSamples = ParakeetRecognizer.sampleRate * 3 / 10

    private let store: ParakeetModelStore
    private let cache: ParakeetRecognizerCache
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var open: [Float] = []
    private var closed: [String] = []
    private var live = ""
    private var liveSampleCount = 0
    private var tapInstalled = false
    private var worker: Task<Void, Never>?
    private var onText: (@Sendable (String) -> Void)?
    /// Numbers for `voice-transcribe-timing`, one line per session.
    private var loadMilliseconds: Int?
    private var livePasses = 0
    private var livePassMaxMilliseconds = 0
    private var livePassTotalMilliseconds = 0
    private var windowsClosed = 0
    private var audioSamples = 0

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
        // Close full windows, then the rest.
        while let window = takeWindow(final: true) {
            let text = (try? recognizer.transcribe(window)) ?? ""
            lock.withLock {
                closed.append(text)
                windowsClosed += 1
            }
        }
        let finalPass = Self.milliseconds(since: finalBeganAt)
        let metadata: [String: String] = lock.withLock {
            [
                "loadMilliseconds": String(loadMilliseconds ?? 0),
                "livePasses": String(livePasses),
                "livePassMaxMilliseconds": String(livePassMaxMilliseconds),
                "livePassAverageMilliseconds": String(livePasses > 0 ? livePassTotalMilliseconds / livePasses : 0),
                "finalPassMilliseconds": String(finalPass),
                "windows": String(windowsClosed),
                "audioMilliseconds": String(audioSamples / (ParakeetRecognizer.sampleRate / 1_000)),
            ]
        }
        // Numbers only: never audio or words.
        DiagnosticsLog.shared.record("voice-transcribe-timing", metadata: metadata)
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
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.livePassNanoseconds)
            guard !Task.isCancelled else { return }
            if let window = takeWindow(final: false) {
                let text = (try? recognizer.transcribe(window)) ?? ""
                publish { me in
                    me.closed.append(text)
                    me.windowsClosed += 1
                }
                continue
            }
            let snapshot = lock.withLock { () -> [Float]? in
                guard open.count >= ParakeetRecognizer.minimumSamples,
                      open.count - liveSampleCount >= Self.liveStepSamples else { return nil }
                liveSampleCount = open.count
                return open
            }
            guard let snapshot, !Task.isCancelled else { continue }
            let passBeganAt = ProcessInfo.processInfo.systemUptime
            let text = (try? recognizer.transcribe(snapshot)) ?? ""
            let pass = Self.milliseconds(since: passBeganAt)
            lock.withLock {
                livePasses += 1
                livePassTotalMilliseconds += pass
                livePassMaxMilliseconds = max(livePassMaxMilliseconds, pass)
            }
            publish { me in
                // A window closed meanwhile makes this pass stale.
                if me.liveSampleCount == snapshot.count { me.live = text }
            }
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
                return window
            }
            guard final, !open.isEmpty else { return nil }
            defer {
                open = []
                live = ""
                liveSampleCount = 0
            }
            return open
        }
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
        open = []
        closed = []
        live = ""
        liveSampleCount = 0
        onText = nil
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
