import CoreML
import Foundation

/// Speech to text with NVIDIA's Parakeet TDT 0.6B v2 (English), converted
/// to Core ML: a mel preprocessor, a FastConformer encoder, an LSTM
/// prediction network, and a joint network that already picks the token
/// and how many encoder frames to skip (Token-and-Duration Transducer).
///
/// Everything runs on this Mac (the encoder on the Neural Engine). The
/// model files come from `ParakeetModelAsset`, pinned and checksummed;
/// nothing here touches the network. One window is at most 15 seconds of
/// 16 kHz mono audio; `ParakeetVoiceInstructionTranscriber` cuts longer
/// speech into windows at quiet points.
final class ParakeetRecognizer: @unchecked Sendable {
    static let sampleRate = 16_000
    static let maximumSamples = 240_000
    static let samplesPerEncoderFrame = 1_280
    /// Less audio than this is never speech worth sending.
    static let minimumSamples = 4_000

    private let preprocessor: MLModel
    private let encoder: MLModel
    private let decoder: MLModel
    private let joint: MLModel
    private let vocabulary: ParakeetVocabulary
    /// Core ML models are not safe to predict from two threads at once.
    private let lock = NSLock()
    /// The last pass's stages in milliseconds (preprocessor, encoder,
    /// decode), for numbers-only timing. Read under `lock`.
    private var stages: (preprocessor: Double, encoder: Double, decode: Double) = (0, 0, 0)

    /// The most recent pass's stage times, whole milliseconds.
    var lastStageMilliseconds: (preprocessor: Int, encoder: Int, decode: Int) {
        lock.withLock {
            (Int(stages.preprocessor.rounded()), Int(stages.encoder.rounded()), Int(stages.decode.rounded()))
        }
    }

    init(directory: URL) throws {
        let ane = MLModelConfiguration()
        ane.computeUnits = .cpuAndNeuralEngine
        // The prediction and joint networks run once per token; dispatching
        // those tiny graphs to the Neural Engine costs more than it saves.
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        func load(_ name: String, _ configuration: MLModelConfiguration) throws -> MLModel {
            try MLModel(contentsOf: directory.appendingPathComponent(name), configuration: configuration)
        }
        preprocessor = try load(ParakeetModelAsset.preprocessor, cpu)
        encoder = try load(ParakeetModelAsset.encoder, ane)
        decoder = try load(ParakeetModelAsset.decoder, cpu)
        joint = try load(ParakeetModelAsset.joint, cpu)
        vocabulary = try ParakeetVocabulary(
            contentsOf: directory.appendingPathComponent(ParakeetModelAsset.vocabulary)
        )
    }

    /// The words in `samples` (16 kHz mono, at most 15 s; longer input is
    /// cut). Returns "" for too little audio.
    func transcribe(_ samples: [Float]) throws -> String {
        let count = min(samples.count, Self.maximumSamples)
        guard count >= Self.minimumSamples else { return "" }
        return try lock.withLock {
            let tokens = try decode(samples, count: count)
            return vocabulary.text(for: tokens)
        }
    }

    private func decode(_ samples: [Float], count: Int) throws -> [Int] {
        // The preprocessor takes any length: give it only the real audio,
        // rounded up to a whole encoder frame (zero-padded), and pad its
        // mel to the encoder's fixed 15 s window. Bit-identical to padding
        // the audio to 15 s first (masked frames are zero either way), and
        // the preprocessor no longer runs over seconds of silence.
        let frameAligned = min(
            Self.maximumSamples,
            (count + Self.samplesPerEncoderFrame - 1) / Self.samplesPerEncoderFrame * Self.samplesPerEncoderFrame
        )
        let audio = try MLMultiArray(shape: [1, NSNumber(value: frameAligned)], dataType: .float32)
        let audioPointer = audio.dataPointer.bindMemory(to: Float.self, capacity: frameAligned)
        audioPointer.initialize(repeating: 0, count: frameAligned)
        samples.withUnsafeBufferPointer { source in
            audioPointer.update(from: source.baseAddress!, count: count)
        }
        let audioLength = try Self.int32Array([1], value: Int32(frameAligned))
        let began = ProcessInfo.processInfo.systemUptime
        let mel = try preprocessor.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "audio_signal": audio,
            "audio_length": audioLength
        ]))
        guard let melOutput = mel.featureValue(for: "mel")?.multiArrayValue,
              let melLength = mel.featureValue(for: "mel_length")?.multiArrayValue else {
            throw ParakeetError.unexpectedOutput
        }
        let melValue = try Self.encoderWindow(melOutput)
        let melDone = ProcessInfo.processInfo.systemUptime
        let encoded = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "mel": melValue,
            "mel_length": melLength
        ]))
        guard let frames = encoded.featureValue(for: "encoder")?.multiArrayValue,
              let encodedLength = encoded.featureValue(for: "encoder_length")?.multiArrayValue,
              frames.shape.count == 3,
              frames.shape[1].intValue == ParakeetTDT.encoderWidth else {
            throw ParakeetError.unexpectedOutput
        }
        let encodedAt = ProcessInfo.processInfo.systemUptime
        let available = frames.shape[2].intValue
        let frameCount = min(
            encodedLength[0].intValue,
            available,
            (frameAligned + Self.samplesPerEncoderFrame - 1) / Self.samplesPerEncoderFrame
        )
        let network = try CoreMLTransducer(decoder: decoder, joint: joint, frames: frames)
        let tokens = try ParakeetTDT.greedyDecode(frameCount: frameCount, network: network)
        let done = ProcessInfo.processInfo.systemUptime
        stages = ((melDone - began) * 1_000, (encodedAt - melDone) * 1_000, (done - encodedAt) * 1_000)
        return tokens
    }

    /// Mel bins and frames of the encoder's fixed 15 s input.
    static let melBins = 128
    static let encoderMelFrames = 1_501

    /// `mel` ([1, 128, T], T ≤ 1501) copied into a zeroed [1, 128, 1501]
    /// window, as the encoder's fixed input expects.
    static func encoderWindow(_ mel: MLMultiArray) throws -> MLMultiArray {
        guard mel.shape.count == 3, mel.shape[1].intValue == melBins, mel.dataType == .float32 else {
            throw ParakeetError.unexpectedOutput
        }
        let frames = min(mel.shape[2].intValue, encoderMelFrames)
        if frames == encoderMelFrames { return mel }
        let window = try MLMultiArray(
            shape: [1, NSNumber(value: melBins), NSNumber(value: encoderMelFrames)],
            dataType: .float32
        )
        let destination = window.dataPointer.bindMemory(to: Float.self, capacity: window.count)
        destination.initialize(repeating: 0, count: window.count)
        let source = mel.dataPointer.bindMemory(to: Float.self, capacity: mel.count)
        let sourceBin = mel.strides[1].intValue
        let sourceTime = mel.strides[2].intValue
        let destinationBin = window.strides[1].intValue
        let destinationTime = window.strides[2].intValue
        for bin in 0..<melBins {
            if sourceTime == 1, destinationTime == 1 {
                (destination + bin * destinationBin).update(from: source + bin * sourceBin, count: frames)
            } else {
                for frame in 0..<frames {
                    destination[bin * destinationBin + frame * destinationTime] = source[bin * sourceBin + frame * sourceTime]
                }
            }
        }
        return window
    }

    static func int32Array(_ shape: [NSNumber], value: Int32) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .int32)
        array[0] = NSNumber(value: value)
        return array
    }
}

enum ParakeetError: Error {
    case unexpectedOutput
    case badVocabulary
}

/// The two per-step networks of a transducer, abstracted so the decoding
/// loop is testable without Core ML.
protocol ParakeetTransducerNetwork {
    associatedtype State
    /// The prediction network fed one token: its output and next state.
    /// `state == nil` starts a fresh utterance.
    func predict(token: Int, state: State?) throws -> State
    /// The joint network for encoder frame `frame` after `state`: the most
    /// likely token and how many frames to advance.
    func join(frame: Int, state: State) throws -> (token: Int, duration: Int)
}

/// Greedy Token-and-Duration Transducer decoding for Parakeet TDT v2.
enum ParakeetTDT {
    static let blankID = 1_024
    static let encoderWidth = 1_024
    static let predictorWidth = 640
    /// Duration bins of the v2 model, in encoder frames.
    static let durations = [0, 1, 2, 3, 4]
    /// Hard stop against a runaway decode: far more than 15 s of speech.
    static let maximumTokens = 1_000

    static func greedyDecode<N: ParakeetTransducerNetwork>(frameCount: Int, network: N) throws -> [Int] {
        var tokens: [Int] = []
        guard frameCount > 0 else { return tokens }
        // Blank doubles as start-of-sequence.
        var state = try network.predict(token: blankID, state: nil)
        var frame = 0
        var lastEmissionFrame = -1
        var emissionsAtFrame = 0
        while frame < frameCount, tokens.count < maximumTokens {
            let decision = try network.join(frame: frame, state: state)
            var duration = decision.duration
            if decision.token == blankID {
                // Silence never changes the language context; a zero-length
                // blank would spin forever.
                frame += max(1, duration)
                continue
            }
            // Never emit more than two tokens without moving forward.
            if duration == 0, frame == lastEmissionFrame, emissionsAtFrame >= 1 {
                duration = 1
            }
            tokens.append(decision.token)
            state = try network.predict(token: decision.token, state: state)
            if frame == lastEmissionFrame {
                emissionsAtFrame += 1
            } else {
                lastEmissionFrame = frame
                emissionsAtFrame = 1
            }
            frame += duration
        }
        return tokens
    }
}

/// The Core ML prediction and joint networks over one window's encoder
/// output.
private struct CoreMLTransducer: ParakeetTransducerNetwork {
    struct State {
        let output: MLMultiArray
        let hidden: MLMultiArray
        let cell: MLMultiArray
    }

    let decoder: MLModel
    let joint: MLModel
    let frames: MLMultiArray
    private let target: MLMultiArray
    private let targetLength: MLMultiArray
    private let encoderStep: MLMultiArray

    init(decoder: MLModel, joint: MLModel, frames: MLMultiArray) throws {
        self.decoder = decoder
        self.joint = joint
        self.frames = frames
        target = try MLMultiArray(shape: [1, 1], dataType: .int32)
        targetLength = try ParakeetRecognizer.int32Array([1], value: 1)
        encoderStep = try MLMultiArray(shape: [1, NSNumber(value: ParakeetTDT.encoderWidth), 1], dataType: .float32)
    }

    func predict(token: Int, state: State?) throws -> State {
        let hidden: MLMultiArray
        let cell: MLMultiArray
        if let state {
            hidden = state.hidden
            cell = state.cell
        } else {
            hidden = try Self.zeros([2, 1, NSNumber(value: ParakeetTDT.predictorWidth)])
            cell = try Self.zeros([2, 1, NSNumber(value: ParakeetTDT.predictorWidth)])
        }
        target[0] = NSNumber(value: Int32(token))
        let out = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "targets": target,
            "target_length": targetLength,
            "h_in": hidden,
            "c_in": cell
        ]))
        guard let output = out.featureValue(for: "decoder")?.multiArrayValue,
              let nextHidden = out.featureValue(for: "h_out")?.multiArrayValue,
              let nextCell = out.featureValue(for: "c_out")?.multiArrayValue else {
            throw ParakeetError.unexpectedOutput
        }
        return State(output: output, hidden: nextHidden, cell: nextCell)
    }

    func join(frame: Int, state: State) throws -> (token: Int, duration: Int) {
        try copyFrame(frame)
        let out = try joint.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "encoder_step": encoderStep,
            "decoder_step": state.output
        ]))
        guard let token = out.featureValue(for: "token_id")?.multiArrayValue,
              let duration = out.featureValue(for: "duration")?.multiArrayValue else {
            throw ParakeetError.unexpectedOutput
        }
        let bin = duration[0].intValue
        let frames = ParakeetTDT.durations.indices.contains(bin) ? ParakeetTDT.durations[bin] : 1
        return (token[0].intValue, frames)
    }

    /// Copies encoder column `frame` ([1, 1024, T]) into the joint's input.
    private func copyFrame(_ frame: Int) throws {
        let width = ParakeetTDT.encoderWidth
        let destination = encoderStep.dataPointer.bindMemory(to: Float.self, capacity: width)
        let channelStride = frames.strides[1].intValue
        let timeStride = frames.strides[2].intValue
        switch frames.dataType {
        case .float32:
            let source = frames.dataPointer.bindMemory(to: Float.self, capacity: frames.count)
            for channel in 0..<width {
                destination[channel] = source[channel * channelStride + frame * timeStride]
            }
        case .float16:
            let source = frames.dataPointer.bindMemory(to: Float16.self, capacity: frames.count)
            for channel in 0..<width {
                destination[channel] = Float(source[channel * channelStride + frame * timeStride])
            }
        default:
            throw ParakeetError.unexpectedOutput
        }
    }

    private static func zeros(_ shape: [NSNumber]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        let count = array.count
        array.dataPointer.bindMemory(to: Float.self, capacity: count).initialize(repeating: 0, count: count)
        return array
    }
}

/// Parakeet's SentencePiece pieces by token id.
struct ParakeetVocabulary: Sendable {
    let pieces: [Int: String]

    init(pieces: [Int: String]) {
        self.pieces = pieces
    }

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw ParakeetError.badVocabulary
        }
        var pieces: [Int: String] = [:]
        for (key, piece) in object {
            guard let id = Int(key) else { throw ParakeetError.badVocabulary }
            pieces[id] = piece
        }
        guard (0..<ParakeetTDT.blankID).allSatisfy({ pieces[$0] != nil }) else {
            throw ParakeetError.badVocabulary
        }
        self.pieces = pieces
    }

    /// Joins pieces; "▁" starts a new word.
    func text(for tokens: [Int]) -> String {
        var text = ""
        for token in tokens where token != ParakeetTDT.blankID {
            guard let piece = pieces[token] else { continue }
            text += piece.replacingOccurrences(of: "▁", with: " ")
        }
        return text
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
