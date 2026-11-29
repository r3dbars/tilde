import Accelerate
import Foundation
import TildeCore

/// One microphone buffer's loudness and the rough shape of its sound, for
/// the listening line's dot strip. Numbers only: never audio.
struct VoiceLevel: Sendable, Equatable {
    /// Root-mean-square level, 0...1.
    var rms: Float
    /// Energy in each of `VoiceSpectrum.bandCount` speech bands, low to
    /// high, relative to the loudest band in the buffer (0...1).
    var bands: [Float]

    static let silent = VoiceLevel(rms: 0, bands: Array(repeating: 0, count: VoiceSpectrum.bandCount))
}

/// Splits a microphone buffer into a few log-spaced speech bands with one
/// small FFT. Height comes from loudness (`VoiceInstructionPolicy`); the
/// bands only say how that height spreads across the strip, so no band
/// needs calibrating to a particular microphone.
enum VoiceSpectrum {
    static let bandCount = VoiceInstructionPolicy.levelBands
    static let fftSize = 1_024
    /// Speech lives here: band edges are log-spaced across it.
    static let lowHertz: Double = 120
    static let highHertz: Double = 4_500

    /// Built once; used only under `lock` (one microphone tap at a time in
    /// practice, but never two threads in the same setup).
    nonisolated(unsafe) private static let setup = vDSP.FFT(log2n: vDSP_Length(log2(Double(fftSize))), radix: .radix2, ofType: DSPSplitComplex.self)
    private static let lock = NSLock()
    private static let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: fftSize, isHalfWindow: false)

    static func level(_ samples: [Float], sampleRate: Double) -> VoiceLevel {
        guard !samples.isEmpty else { return .silent }
        let rms = vDSP.rootMeanSquare(samples)
        return VoiceLevel(rms: rms, bands: bands(samples, sampleRate: sampleRate))
    }

    /// Relative energy per band (0...1, the loudest band is 1), or zeros
    /// for silence.
    static func bands(_ samples: [Float], sampleRate: Double) -> [Float] {
        guard let setup, sampleRate > 0, !samples.isEmpty else {
            return Array(repeating: 0, count: bandCount)
        }
        // The newest `fftSize` samples, zero-padded at the front.
        var frame = [Float](repeating: 0, count: fftSize)
        let take = min(fftSize, samples.count)
        frame.replaceSubrange((fftSize - take)..<fftSize, with: samples.suffix(take))
        frame = vDSP.multiply(frame, window)

        let half = fftSize / 2
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var outReal = [Float](repeating: 0, count: half)
        var outImaginary = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                outReal.withUnsafeMutableBufferPointer { outRealPointer in
                    outImaginary.withUnsafeMutableBufferPointer { outImaginaryPointer in
                        var input = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                        var output = DSPSplitComplex(realp: outRealPointer.baseAddress!, imagp: outImaginaryPointer.baseAddress!)
                        frame.withUnsafeBytes { bytes in
                            vDSP.convert(
                                interleavedComplexVector: Array(bytes.bindMemory(to: DSPComplex.self)),
                                toSplitComplexVector: &input
                            )
                        }
                        lock.withLock { setup.forward(input: input, output: &output) }
                        power.withUnsafeMutableBufferPointer { powerPointer in
                            vDSP.squareMagnitudes(output, result: &powerPointer)
                        }
                    }
                }
            }
        }

        let binHertz = sampleRate / Double(fftSize)
        let ratio = pow(highHertz / lowHertz, 1 / Double(bandCount))
        var energies = [Float](repeating: 0, count: bandCount)
        for band in 0..<bandCount {
            let low = lowHertz * pow(ratio, Double(band))
            let high = low * ratio
            let first = max(1, Int(low / binHertz))
            let last = min(half - 1, max(first, Int(high / binHertz)))
            guard first <= last else { continue }
            var sum: Float = 0
            for bin in first...last { sum += power[bin] }
            energies[band] = sum / Float(last - first + 1)
        }
        guard let loudest = energies.max(), loudest > 0 else {
            return Array(repeating: 0, count: bandCount)
        }
        // Square root spreads the bands so one strong formant never leaves
        // the rest flat.
        return energies.map { ($0 / loudest).squareRoot() }
    }
}
