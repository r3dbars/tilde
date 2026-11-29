import Foundation
import Testing
@testable import TildeCore

@Suite("Feel sound synth")
struct FeelSoundSynthTests {
    @Test("Rendering is deterministic")
    func deterministic() {
        for cue in FeelSoundCue.allCases {
            #expect(FeelSoundSynth.wavData(for: cue) == FeelSoundSynth.wavData(for: cue))
        }
    }

    @Test("Every cue is audible, gentle, and short", arguments: FeelSoundCue.allCases)
    func shape(cue: FeelSoundCue) {
        let samples = FeelSoundSynth.samples(for: cue)
        let peak = samples.reduce(0) { max($0, abs($1)) }
        #expect(peak > 0.01)
        #expect(peak <= 0.95)
        #expect(Double(samples.count) / 44_100 < 1.2)
        // Starts and ends near silence, so playback never clicks.
        #expect(abs(samples.first!) < 0.01)
        #expect(abs(samples.last!) < 0.001)
    }

    @Test("Group normalization puts the loudest cue near 0.55")
    func normalization() {
        let peaks = FeelSoundCue.allCases.map { cue in
            FeelSoundSynth.samples(for: cue).reduce(0) { max($0, abs($1)) }
        }
        #expect((0.5...0.6).contains(peaks.max()!))
        let fail = FeelSoundSynth.samples(for: .fail)
        #expect(fail == FeelSoundSynth.samples(for: .declined))
    }

    @Test("WAV header describes 16-bit mono PCM")
    func wavHeader() {
        let bytes = FeelSoundSynth.wavData(for: .arrive)
        func u32(_ offset: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
        }
        func u16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        func tag(_ offset: Int) -> String {
            String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
        }

        let sampleCount = FeelSoundSynth.samples(for: .arrive).count
        #expect(tag(0) == "RIFF")
        #expect(u32(4) == UInt32(bytes.count - 8))
        #expect(tag(8) == "WAVE")
        #expect(tag(12) == "fmt ")
        #expect(u32(16) == 16)
        #expect(u16(20) == 1)
        #expect(u16(22) == 1)
        #expect(u32(24) == 44_100)
        #expect(u32(28) == 88_200)
        #expect(u16(32) == 2)
        #expect(u16(34) == 16)
        #expect(tag(36) == "data")
        #expect(u32(40) == UInt32(sampleCount * 2))
        #expect(bytes.count == 44 + sampleCount * 2)

        let rate = FeelSoundSynth.wavData(for: .tick, sampleRate: 48_000)
        #expect(Array(rate[24..<28]) == [0x80, 0xBB, 0x00, 0x00])
    }

    @Test("Envelope ramps from the floor to the peak and back")
    func envelope() {
        let voice = FeelVoice.osc(.sine, f: 440, a: 10, d: 100, p: 0.2)
        #expect(FeelSoundSynth.envelope(voice, milliseconds: 0) == 0.0001)
        #expect(abs(FeelSoundSynth.envelope(voice, milliseconds: 10) - 0.2) < 1e-9)
        #expect(abs(FeelSoundSynth.envelope(voice, milliseconds: 109.999) - 0.0001) < 1e-5)
        #expect(FeelSoundSynth.envelope(voice, milliseconds: 111) == 0)

        let held = FeelVoice.osc(.sine, f: 440, a: 10, h: 50, r: 20, p: 0.2)
        #expect(FeelSoundSynth.envelope(held, milliseconds: 40) == 0.2)
        #expect(abs(FeelSoundSynth.envelope(held, milliseconds: 70) - 0.10005) < 1e-9)
        #expect(held.endMilliseconds == 80)
    }
}
