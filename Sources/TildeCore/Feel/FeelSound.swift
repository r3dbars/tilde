// Tilde's UI sounds, rendered offline from a small recipe table.
//
// OWNER TUNING: the recipes below are the owner's "Prism Glass" pack, ported
// verbatim from the Web Audio mockup. The owner will retune them; edit
// `FeelSoundPack.prismGlass` and nothing else. Units are milliseconds and
// hertz, and `p` is the voice's peak gain. Levels are normalized as a group
// (see `FeelSoundSynth.masterGain`), so relative levels between cues hold.

import Foundation

public enum FeelSoundCue: String, CaseIterable, Sendable {
    case arm, tick, launch, wait, arrive, cycle, cycleUp, cancel, fail, declined, send
}

/// One oscillator or noise voice in a cue, mirroring the mockup's shorthand.
struct FeelVoice: Sendable {
    enum Wave: Sendable { case sine, triangle, square }
    enum Noise: Sendable { case white, pink }
    enum Source: Sendable {
        /// `f` with an optional exponential glide to `f1` over `gl` ms and
        /// optional FM of depth `fm.freq * fm.index` Hz.
        case oscillator(Wave, f: Double, f1: Double?, gl: Double, fm: (freq: Double, index: Double)?)
        case noise(Noise)
    }

    struct Filter: Sendable {
        enum Kind: Sendable { case lowpass, highpass, bandpass }
        var kind: Kind
        var frequency: Double
        var q: Double
        var sweepTo: Double?
        var sweepMilliseconds: Double?

        static func lowpass(_ f: Double, _ q: Double = 0.7, _ sweepTo: Double? = nil, _ sweepMs: Double? = nil) -> Filter {
            Filter(kind: .lowpass, frequency: f, q: q, sweepTo: sweepTo, sweepMilliseconds: sweepMs)
        }

        static func highpass(_ f: Double, _ q: Double = 0.7, _ sweepTo: Double? = nil, _ sweepMs: Double? = nil) -> Filter {
            Filter(kind: .highpass, frequency: f, q: q, sweepTo: sweepTo, sweepMilliseconds: sweepMs)
        }

        static func bandpass(_ f: Double, _ q: Double = 0.7, _ sweepTo: Double? = nil, _ sweepMs: Double? = nil) -> Filter {
            Filter(kind: .bandpass, frequency: f, q: q, sweepTo: sweepTo, sweepMilliseconds: sweepMs)
        }
    }

    var source: Source
    var filter: Filter?
    /// Start offset.
    var at: Double
    /// Linear attack from 0.0001 to `p`.
    var a: Double
    /// Exponential decay to 0.0001, used when `h` is nil.
    var d: Double
    /// Optional hold at `p`, then a linear release over `r`.
    var h: Double?
    var r: Double
    var p: Double

    static func osc(
        _ wave: Wave, f: Double, f1: Double? = nil, gl: Double = 0, fm: (Double, Double)? = nil,
        at: Double = 0, a: Double, d: Double = 0, h: Double? = nil, r: Double = 0,
        flt: Filter? = nil, p: Double
    ) -> FeelVoice {
        FeelVoice(
            source: .oscillator(wave, f: f, f1: f1, gl: gl, fm: fm.map { (freq: $0.0, index: $0.1) }),
            filter: flt, at: at, a: a, d: d, h: h, r: r, p: p
        )
    }

    static func noise(
        _ kind: Noise, flt: Filter? = nil,
        at: Double = 0, a: Double, d: Double = 0, h: Double? = nil, r: Double = 0, p: Double
    ) -> FeelVoice {
        FeelVoice(source: .noise(kind), filter: flt, at: at, a: a, d: d, h: h, r: r, p: p)
    }

    /// Milliseconds from the cue's start until this voice is silent.
    var endMilliseconds: Double {
        at + max(a, 0.5) + (h.map { $0 + r } ?? d)
    }
}

struct FeelSoundPack: Sendable {
    struct Recipe: Sendable {
        var cue: FeelSoundCue
        var voices: [FeelVoice]
    }

    var name: String
    var trim: Double
    var recipes: [Recipe]

    func voices(for cue: FeelSoundCue) -> [FeelVoice] {
        recipes.first { $0.cue == cue }?.voices ?? []
    }

    // The owner's chosen pack. Retune here.
    static let prismGlass: FeelSoundPack = {
        let fail: [FeelVoice] = [
            .osc(.sine, f: 659.3, fm: (1384, 0.6), a: 3, d: 165, flt: .lowpass(1600, 1.1), p: 0.15),
            .osc(.sine, f: 587.3, at: 90, a: 3, d: 165, flt: .lowpass(1600, 1.1), p: 0.15)
        ]
        return FeelSoundPack(name: "Prism Glass", trim: 1, recipes: [
            Recipe(cue: .arm, voices: [
                .osc(.sine, f: 698.5, f1: 1046.5, gl: 48, a: 3, d: 120, flt: .highpass(300), p: 0.18),
                .osc(.sine, f: 1760, a: 3, d: 120, p: 0.04)
            ]),
            Recipe(cue: .tick, voices: [
                .osc(.sine, f: 1046.5, fm: (2884, 0.35), a: 2, d: 50, flt: .bandpass(2600, 1.2), p: 0.06)
            ]),
            Recipe(cue: .launch, voices: [
                .osc(.sine, f: 349.2, f1: 523.3, gl: 70, a: 4, d: 215, flt: .lowpass(4800), p: 0.15),
                .osc(.sine, f: 880, fm: (2425, 0.5), at: 30, a: 4, d: 215, flt: .lowpass(4800), p: 0.08),
                .osc(.sine, f: 1568, at: 65, a: 4, d: 215, flt: .lowpass(4800), p: 0.06),
                .noise(.white, flt: .bandpass(2200, 2.2, 5200, 60), a: 5, d: 60, p: 0.05)
            ]),
            Recipe(cue: .wait, voices: [
                .osc(.sine, f: 1046.5, a: 180, d: 520, flt: .bandpass(1800, 0.8), p: 0.045),
                .osc(.sine, f: 1318.5, a: 180, d: 520, flt: .bandpass(1800, 0.8), p: 0.04)
            ]),
            Recipe(cue: .arrive, voices: [
                .osc(.sine, f: 698.5, fm: (1925, 0.4), a: 5, d: 440, flt: .lowpass(5200, 0.7, 2600, 350), p: 0.1),
                .osc(.sine, f: 880, fm: (2425, 0.35), at: 40, a: 5, d: 440, flt: .lowpass(5200, 0.7, 2600, 350), p: 0.1),
                .osc(.sine, f: 1046.5, fm: (2884, 0.3), at: 80, a: 5, d: 440, flt: .lowpass(5200, 0.7, 2600, 350), p: 0.1),
                .osc(.sine, f: 1568, at: 125, a: 5, d: 440, p: 0.07)
            ]),
            Recipe(cue: .cycle, voices: [
                .osc(.sine, f: 880, f1: 1174.7, gl: 45, a: 2, d: 125, flt: .highpass(400), p: 0.15),
                .noise(.white, flt: .highpass(4500), a: 0.5, d: 12, p: 0.03)
            ]),
            Recipe(cue: .cycleUp, voices: [
                .osc(.sine, f: 1046.5, f1: 1396.9, gl: 45, a: 2, d: 125, flt: .highpass(400), p: 0.15)
            ]),
            Recipe(cue: .send, voices: [
                .osc(.sine, f: 1046.5, a: 8, d: 360, flt: .lowpass(4500, 0.6), p: 0.09),
                .osc(.sine, f: 1396.9, at: 55, a: 8, d: 360, flt: .lowpass(4500, 0.6), p: 0.09),
                .osc(.sine, f: 1760, at: 105, a: 8, d: 360, flt: .lowpass(4500, 0.6), p: 0.08),
                .noise(.pink, flt: .bandpass(1800, 1.6, 4800, 90), a: 5, d: 90, p: 0.035)
            ]),
            Recipe(cue: .cancel, voices: [
                .osc(.sine, f: 1046.5, f1: 698.5, gl: 65, a: 3, d: 120, p: 0.14)
            ]),
            Recipe(cue: .fail, voices: fail),
            Recipe(cue: .declined, voices: fail)
        ])
    }()
}

/// Renders `FeelSoundCue`s into mono samples or 16-bit PCM WAV bytes.
/// Deterministic: noise comes from a fixed-seed generator.
public enum FeelSoundSynth {
    static let pack = FeelSoundPack.prismGlass
    /// The loudest cue's peak after normalization. The mockup ran through a
    /// compressor and master gain; a group-wide gain is a simpler stand-in
    /// that keeps cues quiet and their relative levels intact.
    static let targetPeak = 0.55
    static let ceiling = 0.95
    static let silenceThreshold = 0.0005
    static let tailMilliseconds = 5.0

    /// One gain for every cue, so the loudest cue peaks at `targetPeak`.
    static let masterGain: Double = {
        let loudest = FeelSoundCue.allCases
            .map { raw(for: $0, sampleRate: 44_100).reduce(0) { max($0, abs($1)) } }
            .max() ?? 0
        return loudest > 0 ? targetPeak / loudest : 1
    }()

    /// Mono samples in -0.95...0.95, with trailing silence trimmed.
    public static func samples(for cue: FeelSoundCue, sampleRate: Double = 44_100) -> [Float] {
        let gain = masterGain
        var mix = raw(for: cue, sampleRate: sampleRate).map { softClip($0 * gain) }

        let tail = Int(tailMilliseconds / 1000 * sampleRate)
        let lastAudible = mix.lastIndex { abs($0) >= silenceThreshold } ?? -1
        mix = Array(mix.prefix(min(mix.count, lastAudible + 1 + tail)))

        let fade = min(tail, mix.count)
        for n in 0..<fade {
            mix[mix.count - fade + n] *= 1 - Double(n + 1) / Double(fade)
        }
        return mix.map { Float($0) }
    }

    /// A 16-bit PCM mono WAV file.
    public static func wavData(for cue: FeelSoundCue, sampleRate: Double = 44_100) -> [UInt8] {
        let pcm = samples(for: cue, sampleRate: sampleRate)
        let rate = UInt32(sampleRate.rounded())
        let dataSize = UInt32(pcm.count * 2)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(44 + pcm.count * 2)

        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }

        bytes += Array("RIFF".utf8)
        append32(36 + dataSize)
        bytes += Array("WAVEfmt ".utf8)
        append32(16) // fmt chunk size
        append16(1) // PCM
        append16(1) // mono
        append32(rate)
        append32(rate * 2) // byte rate
        append16(2) // block align
        append16(16) // bits per sample
        bytes += Array("data".utf8)
        append32(dataSize)
        for sample in pcm {
            append16(UInt16(bitPattern: Int16(clamping: Int((Double(sample) * 32_767).rounded()))))
        }
        return bytes
    }

    // MARK: Rendering

    /// The un-normalized mix with the pack trim applied.
    static func raw(for cue: FeelSoundCue, sampleRate: Double) -> [Double] {
        let voices = pack.voices(for: cue)
        let endMilliseconds = (voices.map(\.endMilliseconds).max() ?? 0) + 20
        var mix = [Double](repeating: 0, count: Int(endMilliseconds / 1000 * sampleRate))
        for (index, voice) in voices.enumerated() {
            render(voice, seed: UInt64(index + 1), sampleRate: sampleRate, into: &mix)
        }
        return mix.map { $0 * pack.trim }
    }

    /// Gentle limiter: transparent below 0.8, then eases toward `ceiling`.
    static func softClip(_ x: Double) -> Double {
        let knee = 0.8
        let magnitude = abs(x)
        guard magnitude > knee else { return x }
        let room = ceiling - knee
        return (x < 0 ? -1 : 1) * (knee + room * tanh((magnitude - knee) / room))
    }

    private static func render(_ voice: FeelVoice, seed: UInt64, sampleRate: Double, into mix: inout [Double]) {
        let start = Int(voice.at / 1000 * sampleRate)
        let length = Int((voice.endMilliseconds - voice.at) / 1000 * sampleRate)
        var oscillator = Oscillator(source: voice.source, seed: seed, sampleRate: sampleRate)
        var filter = voice.filter.map { Biquad(filter: $0, sampleRate: sampleRate) }

        for n in 0..<length where start + n < mix.count {
            let t = Double(n) / sampleRate * 1000
            var value = oscillator.next(milliseconds: t)
            if let filtered = filter?.process(value, milliseconds: t) {
                value = filtered
            }
            mix[start + n] += value * envelope(voice, milliseconds: t)
        }
    }

    /// Web Audio's ramps: linear attack from 0.0001, then an exponential
    /// decay to 0.0001, or a hold and linear release.
    static func envelope(_ voice: FeelVoice, milliseconds t: Double) -> Double {
        let floor = 0.0001
        let attack = max(voice.a, 0.5)
        if t < attack {
            return floor + (voice.p - floor) * t / attack
        }
        let after = t - attack
        if let hold = voice.h {
            if after < hold { return voice.p }
            let release = max(voice.r, 0.5)
            let progress = (after - hold) / release
            return progress < 1 ? voice.p + (floor - voice.p) * progress : 0
        }
        let decay = max(voice.d, 0.5)
        return after < decay ? voice.p * pow(floor / voice.p, after / decay) : 0
    }

    /// Value of Web Audio's `exponentialRampToValueAtTime` from `from` to `to`
    /// over `duration` ms, `t` ms in.
    static func exponentialRamp(from: Double, to: Double?, duration: Double?, milliseconds t: Double) -> Double {
        guard let to, let duration, duration > 0 else { return from }
        return from * pow(to / from, min(t / duration, 1))
    }

    private struct Oscillator {
        let source: FeelVoice.Source
        let sampleRate: Double
        var phase = 0.0
        var modulatorPhase = 0.0
        var rng: UInt64
        var pink = (0.0, 0.0, 0.0)

        init(source: FeelVoice.Source, seed: UInt64, sampleRate: Double) {
            self.source = source
            self.sampleRate = sampleRate
            self.rng = seed &* 0x9E37_79B9_7F4A_7C15
        }

        mutating func next(milliseconds t: Double) -> Double {
            switch source {
            case let .oscillator(wave, f, f1, gl, fm):
                var frequency = FeelSoundSynth.exponentialRamp(from: f, to: f1, duration: gl, milliseconds: t)
                if let fm {
                    frequency += fm.freq * fm.index * sin(modulatorPhase)
                    modulatorPhase += 2 * .pi * fm.freq / sampleRate
                }
                let value: Double = switch wave {
                case .sine: sin(phase)
                case .triangle: 2 / .pi * asin(sin(phase))
                case .square: sin(phase) >= 0 ? 1 : -1
                }
                phase = (phase + 2 * .pi * frequency / sampleRate).truncatingRemainder(dividingBy: 2 * .pi)
                return value
            case let .noise(kind):
                let white = nextWhite()
                guard kind == .pink else { return white }
                // Paul Kellet's economy pink filter.
                pink.0 = 0.99765 * pink.0 + white * 0.099046
                pink.1 = 0.963 * pink.1 + white * 0.2965164
                pink.2 = 0.57 * pink.2 + white * 1.0526913
                return (pink.0 + pink.1 + pink.2 + white * 0.1848) * 0.2
            }
        }

        /// 64-bit LCG (Knuth MMIX constants), mapped to -1..<1.
        private mutating func nextWhite() -> Double {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(rng >> 11) / Double(1 << 53) * 2 - 1
        }
    }

    /// RBJ cookbook biquad, transposed direct form II. Like Web Audio,
    /// lowpass/highpass read Q in dB and bandpass reads it as a plain Q.
    private struct Biquad {
        let filter: FeelVoice.Filter
        let sampleRate: Double
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
        var z1 = 0.0, z2 = 0.0
        var tunedFrequency = -1.0

        init(filter: FeelVoice.Filter, sampleRate: Double) {
            self.filter = filter
            self.sampleRate = sampleRate
        }

        mutating func process(_ x: Double, milliseconds t: Double) -> Double {
            let frequency = FeelSoundSynth.exponentialRamp(
                from: filter.frequency, to: filter.sweepTo, duration: filter.sweepMilliseconds, milliseconds: t
            )
            if frequency != tunedFrequency { tune(frequency) }
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        private mutating func tune(_ frequency: Double) {
            tunedFrequency = frequency
            let w0 = 2 * .pi * min(frequency, sampleRate * 0.49) / sampleRate
            let cosW = cos(w0)
            let sinW = sin(w0)
            let alpha = switch filter.kind {
            case .lowpass, .highpass: sinW / (2 * pow(10, filter.q / 20))
            case .bandpass: sinW / (2 * max(filter.q, 0.0001))
            }
            let a0 = 1 + alpha
            switch filter.kind {
            case .lowpass:
                b0 = (1 - cosW) / 2 / a0; b1 = (1 - cosW) / a0; b2 = b0
            case .highpass:
                b0 = (1 + cosW) / 2 / a0; b1 = -(1 + cosW) / a0; b2 = b0
            case .bandpass:
                b0 = alpha / a0; b1 = 0; b2 = -alpha / a0
            }
            a1 = -2 * cosW / a0
            a2 = (1 - alpha) / a0
        }
    }
}
