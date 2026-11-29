import AppKit
import TildeCore

/// Plays the `@@` workflow's short UI sounds. Each cue is rendered once from
/// `FeelSoundSynth` (off the key path when prewarmed) and kept as a couple of
/// `NSSound` copies so quick repeats such as runway ticks can overlap.
/// Callers gate every play: only while the app stamps `instructedReplySounds`,
/// never under Secure Input, and never for ghost suggestions (ghost accept
/// sounds stay banned). Main thread only, like every other touch of
/// keyboard state.
final class FeelSoundPlayer {
    static let shared = FeelSoundPlayer()

    static let volume: Float = 0.5
    static let copiesPerCue = 2

    private var sounds: [FeelSoundCue: [NSSound]] = [:]
    private var nextCopy: [FeelSoundCue: Int] = [:]
    private var prewarmStarted = false

    /// Renders every cue on a utility queue once; later plays reuse it.
    func prewarm() {
        guard !prewarmStarted else { return }
        prewarmStarted = true
        Task.detached(priority: .utility) {
            var rendered: [FeelSoundCue: Data] = [:]
            for cue in FeelSoundCue.allCases {
                rendered[cue] = Data(FeelSoundSynth.wavData(for: cue))
            }
            let finished = rendered
            DispatchQueue.main.async {
                FeelSoundPlayer.shared.install(finished)
            }
        }
    }

    func play(_ cue: FeelSoundCue) {
        let copies = sounds[cue] ?? makeSounds(Data(FeelSoundSynth.wavData(for: cue)), for: cue)
        guard !copies.isEmpty else { return }
        let index = (nextCopy[cue] ?? 0) % copies.count
        nextCopy[cue] = index + 1
        let sound = copies[index]
        if sound.isPlaying {
            sound.stop()
        }
        sound.play()
    }

    private func install(_ rendered: [FeelSoundCue: Data]) {
        for (cue, data) in rendered where sounds[cue] == nil {
            _ = makeSounds(data, for: cue)
        }
    }

    private func makeSounds(_ data: Data, for cue: FeelSoundCue) -> [NSSound] {
        let copies = (0..<Self.copiesPerCue).compactMap { _ -> NSSound? in
            guard let sound = NSSound(data: data) else { return nil }
            sound.volume = Self.volume
            return sound
        }
        sounds[cue] = copies
        return copies
    }
}
