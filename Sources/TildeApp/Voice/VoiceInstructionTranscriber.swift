import AVFAudio
import AVFoundation
import Foundation
import Speech
import TildeCore

/// Why a listening session could not start. Maps onto the fixed wire
/// tokens in `VoiceInstructionPolicy.StopReason`.
enum VoiceInstructionStartError: Error, Equatable {
    case microphoneDenied
    case speechUnavailable
    case failed

    var stopReason: VoiceInstructionPolicy.StopReason {
        switch self {
        case .microphoneDenied: .microphoneDenied
        case .speechUnavailable: .speechUnavailable
        case .failed: .failed
        }
    }
}

/// One `@@` listening session: microphone in, on-device transcript out.
/// Audio is never written anywhere and never leaves the process; only the
/// transcript is returned. Injectable so the socket flow is testable
/// without a microphone.
protocol VoiceInstructionTranscribing: AnyObject, Sendable {
    /// Turns the microphone on and starts transcribing. `onText` receives
    /// the whole transcript so far (finalized plus in-progress words) each
    /// time it changes; `onLevel` each microphone buffer's loudness and
    /// band shape, for the listening line's dot strip.
    func start(
        onText: @escaping @Sendable (String) -> Void,
        onLevel: @escaping @Sendable (VoiceLevel) -> Void
    ) async throws(VoiceInstructionStartError)
    /// Stops the microphone, finishes transcribing what was already heard,
    /// and returns the transcript.
    func finish() async -> String
    /// Stops the microphone and drops everything heard.
    func cancel() async
}

/// A transcriber that can tell when its words are final while the writer
/// is still holding: everything heard so far has been read, and only
/// quiet followed. `finish` would return exactly that text if the writer
/// let go now.
protocol VoiceInstructionSettledReads: AnyObject {
    /// Called with the whole transcript each time a read settles.
    func onSettledRead(_ handler: @escaping @Sendable (String) -> Void)
}

/// Microphone authorization for the voice option. The prompt is shown at
/// most once, by macOS, the first time the writer turns the option on or
/// talks to `@@`.
enum VoiceInstructionMicrophone {
    enum Status: Equatable {
        case authorized
        case notDetermined
        case denied
    }

    static var status: Status {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    /// Asks macOS for microphone access when it was never asked; returns
    /// whether access is granted.
    static func requestIfNeeded() async -> Bool {
        switch status {
        case .authorized: return true
        case .denied: return false
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        }
    }
}

/// Picks the recognizer for one listening session: Parakeet once its
/// pinned model is installed; until then Apple's on-device recognizer, while
/// the Parakeet download starts in the background (Talk to `@@` is on, or
/// nobody would be listening).
enum VoiceInstructionTranscriberFactory {
    static func make(store: ParakeetModelStore = .shared) -> any VoiceInstructionTranscribing {
        if store.isInstalled {
            return ParakeetVoiceInstructionTranscriber(store: store)
        }
        Task.detached(priority: .utility) {
            if await store.install() {
                ParakeetRecognizerCache.shared.prewarm()
            }
        }
        return OnDeviceVoiceInstructionTranscriber()
    }

    /// Gets Parakeet ready when the writer turns Talk to `@@` on: download
    /// if needed, then load it once so the first listen is instant.
    static func prepare(store: ParakeetModelStore = .shared) async -> Bool {
        guard await store.install() else { return false }
        ParakeetRecognizerCache.shared.prewarm()
        return true
    }
}

/// The fallback transcriber: `AVAudioEngine` microphone buffers fed to Apple's
/// on-device `SpeechAnalyzer` / `SpeechTranscriber`. Nothing here touches
/// the network; macOS may download its own speech model for the writer's
/// language the first time (`AssetInventory`), which carries no user data.
final class OnDeviceVoiceInstructionTranscriber: VoiceInstructionTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var finalizedText = ""
    private var volatileText = ""
    private var tapInstalled = false

    /// Whether macOS has an on-device speech model for the writer's
    /// language installed (or can install one). Used by Settings.
    static func prepareSpeechModel() async -> Bool {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            return false
        }
        let transcriber = Self.makeTranscriber(locale: locale)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            return await AssetInventory.status(forModules: [transcriber]) == .installed
        } catch {
            return false
        }
    }

    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
    }

    func start(
        onText: @escaping @Sendable (String) -> Void,
        onLevel: @escaping @Sendable (VoiceLevel) -> Void
    ) async throws(VoiceInstructionStartError) {
        guard await VoiceInstructionMicrophone.requestIfNeeded() else {
            throw .microphoneDenied
        }
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            throw .speechUnavailable
        }
        let transcriber = Self.makeTranscriber(locale: locale)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            // Start the model download for next time; never on the key path.
            Task.detached(priority: .utility) { _ = await Self.prepareSpeechModel() }
            throw .speechUnavailable
        }

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw .failed }
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: inputFormat
        ) else { throw .speechUnavailable }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
        } catch {
            throw .speechUnavailable
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        let results = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    let text = String(result.text.characters)
                    let whole = self.lock.withLock { () -> String in
                        if result.isFinal {
                            self.finalizedText = Self.joined(self.finalizedText, text)
                            self.volatileText = ""
                        } else {
                            self.volatileText = text
                        }
                        return Self.joined(self.finalizedText, self.volatileText)
                    }
                    onText(whole)
                }
            } catch {
                // A recognizer failure ends the stream; `finish` returns
                // whatever was finalized.
            }
        }

        let converter = inputFormat == analyzerFormat ? nil : AVAudioConverter(from: inputFormat, to: analyzerFormat)
        inputNode.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { buffer, _ in
            if let channel = buffer.floatChannelData, buffer.frameLength > 0 {
                onLevel(VoiceSpectrum.level(
                    Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))),
                    sampleRate: inputFormat.sampleRate
                ))
            }
            guard let input = Self.converted(buffer, with: converter, to: analyzerFormat) else { return }
            continuation.yield(AnalyzerInput(buffer: input))
        }
        lock.withLock {
            self.analyzer = analyzer
            self.inputContinuation = continuation
            self.resultsTask = results
            self.tapInstalled = true
        }
        engine.prepare()
        do {
            try engine.start()
            try await analyzer.start(inputSequence: stream)
        } catch {
            await cancel()
            throw .failed
        }
    }

    func finish() async -> String {
        let (analyzer, results) = stopMicrophone()
        if let analyzer {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        await results?.value
        return lock.withLock {
            let whole = Self.joined(finalizedText, volatileText)
            finalizedText = ""
            volatileText = ""
            return whole
        }
    }

    func cancel() async {
        let (analyzer, results) = stopMicrophone()
        results?.cancel()
        await analyzer?.cancelAndFinishNow()
        lock.withLock {
            finalizedText = ""
            volatileText = ""
        }
    }

    /// Turns the microphone off and ends the audio stream. Idempotent.
    private func stopMicrophone() -> (SpeechAnalyzer?, Task<Void, Never>?) {
        let state = lock.withLock { () -> (Bool, SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?) in
            defer {
                tapInstalled = false
                analyzer = nil
                inputContinuation = nil
                resultsTask = nil
            }
            return (tapInstalled, analyzer, inputContinuation, resultsTask)
        }
        if state.0 {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
        state.2?.finish()
        return (state.1, state.3)
    }

    private static func converted(
        _ buffer: AVAudioPCMBuffer,
        with converter: AVAudioConverter?,
        to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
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
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }

    static func joined(_ head: String, _ tail: String) -> String {
        let a = head.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }
}
