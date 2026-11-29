import Foundation

/// The stage the cloud writer is in while an `@@` reply is pending.
public enum WritingPhase: String, Sendable, CaseIterable {
    case starting, reading, notes, drafting, stillDrafting, refining

    /// The word shown after the spinner; empty while starting.
    public var verb: String {
        switch self {
        case .starting: ""
        case .reading: "reading the thread"
        case .notes: "checking your notes"
        case .drafting: "writing"
        case .stillDrafting: "still writing"
        case .refining: "refining"
        }
    }
}

/// Marked-text frames for the `@@` instructed-reply workflow, ported from
/// the owner's chosen mockups: armed brackets and hint, live runway, warp
/// launch, braille loom while waiting, typewriter arrival, and the A/B flip
/// label. Pure data; the input method plays the frames.
public enum InstructedReplyFeel {
    // MARK: Armed

    /// Shown after the caret once the writer types `@@ ` (or `@@`).
    public static func armFrames(host: FeelHost, cloudPauseEnabled: Bool, voiceEnabled: Bool = false) -> [FeelFrame] {
        var hint = armedHintFrame(host: host, cloudPauseEnabled: cloudPauseEnabled, voiceEnabled: voiceEnabled)
        guard cloudPauseEnabled else {
            return [hint]
        }
        guard host == .native else {
            hint.cue = .arm
            return [hint]
        }
        hint.delayMilliseconds = 50
        return [
            FeelFrame(runs: [.plain(" ⟩", .accent, alpha: 0.6)], cue: .arm),
            FeelFrame(runs: [.plain(" ⟫", .accent)], delayMilliseconds: 45),
            FeelFrame(
                runs: [FeelRun(" ⟧", .accent, alpha: 0.85, underline: .single, underlineRole: .accent, underlineAlpha: 0.4)],
                delayMilliseconds: 45
            ),
            hint
        ]
    }

    /// The resting armed hint alone, with no delay and no cue. With the
    /// voice option on, holding Space after a bare `@@` listens, so the
    /// hint says so.
    public static func armedHintFrame(host: FeelHost, cloudPauseEnabled: Bool, voiceEnabled: Bool = false) -> FeelFrame {
        if cloudPauseEnabled, voiceEnabled {
            switch host {
            case .native:
                return FeelFrame(runs: [
                    .plain("  hold space", .accent, alpha: 0.85),
                    .plain(" to talk, or type what it should say", .accent, alpha: 0.7)
                ])
            case .calm:
                return FeelFrame(runs: [
                    FeelRun.plain(" ‹ hold space to talk, or type what it should say ›", .accent, alpha: 0.7).underlined(.dotted)
                ])
            }
        }
        return switch (host, cloudPauseEnabled) {
        case (.native, true):
            FeelFrame(runs: [
                .plain("  ⏎", .accent, alpha: 0.7),
                .plain(" what should it say?", .accent, alpha: 0.7)
            ])
        case (.calm, true):
            FeelFrame(runs: [FeelRun.plain(" ‹ what should it say? ›", .accent, alpha: 0.7).underlined(.dotted)])
        case (_, false):
            FeelFrame(runs: [
                calmable(.plain("  @@ needs Cloud Pause · turn on in ~ menu", .ghost, alpha: 0.7), host, .dotted)
            ])
        }
    }

    // MARK: Runway

    /// The quiet Return glyph shown while the writer types the instruction.
    public static func runwayRestFrame(host: FeelHost) -> FeelFrame {
        FeelFrame(runs: [calmable(.plain("  ⏎", .accent, alpha: 0.45), host, .dotted)])
    }

    /// Played when the writer types a space inside the instruction.
    public static func runwayPulseFrames(host: FeelHost) -> [FeelFrame] {
        guard host == .native else {
            var rest = runwayRestFrame(host: host)
            rest.cue = .tick
            return [rest]
        }
        return [
            FeelFrame(runs: [.plain("  ▸⏎", .accent, alpha: 0.95)], cue: .tick),
            FeelFrame(runs: [.plain("  ⏎", .accent, alpha: 0.75)], delayMilliseconds: 60),
            FeelFrame(runs: [.plain("  ⏎", .accent, alpha: 0.45)], delayMilliseconds: 70)
        ]
    }

    // MARK: Listening (the voice option)

    /// How the writer is talking to `@@`: holding Space (let go to send)
    /// or hands-free after Return (Return again to send).
    public enum ListeningMode: Sendable, Equatable {
        case hold
        case handsFree
    }

    /// One frame of the listening line shown after the pencil while the
    /// writer talks: three small lines that bounce with the voice, a
    /// countdown in the last 30 seconds, everything heard so far (it grows
    /// and wraps with the field), and (hands-free) the Return glyph that
    /// sends it. `tick` is unused and kept for callers.
    public static func listeningFrame(
        tail: String,
        elapsedMilliseconds: Int,
        levels: [Int] = [],
        tick: Int = 0,
        host: FeelHost,
        mode: ListeningMode = .handsFree
    ) -> FeelFrame {
        var runs: [FeelRun] = [.plain("  ", .ghost), voiceLines(levels)]
        let remaining = VoiceInstructionPolicy.maximumListeningMilliseconds - max(0, elapsedMilliseconds)
        if remaining <= VoiceInstructionPolicy.countdownMilliseconds {
            let seconds = max(0, (remaining + 999) / 1_000)
            runs.append(.plain(String(format: " %d:%02d", seconds / 60, seconds % 60), .error))
        }
        let heard = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        if heard.isEmpty {
            runs.append(.plain(mode == .hold ? " listening…" : " listening… talk, then ⏎", .ghost, alpha: 0.7))
        } else {
            runs.append(.plain(" " + listeningDisplayText(heard), .ghost))
        }
        if mode == .handsFree {
            runs.append(.plain("  ⏎", .accent, alpha: 0.7))
        }
        if host == .calm {
            runs = runs.map { $0.underlined(.dotted) }
        }
        return FeelFrame(runs: runs)
    }

    /// The first listening frame, with the arm cue.
    public static func listeningStartFrame(host: FeelHost, mode: ListeningMode = .handsFree) -> FeelFrame {
        var frame = listeningFrame(tail: "", elapsedMilliseconds: 0, host: host, mode: mode)
        frame.cue = .arm
        return frame
    }

    /// Shown between the send (Return, or letting go of Space) and the
    /// transcript arriving: the lines settle short and dim.
    public static func listeningFinishingFrame(tail: String, host: FeelHost) -> FeelFrame {
        let heard = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = voiceLines([])
        lines.alpha = 0.3
        var runs: [FeelRun] = [.plain("  ", .ghost), lines]
        if !heard.isEmpty {
            runs.append(.plain(" " + listeningDisplayText(heard), .ghost))
        }
        if host == .calm {
            runs = runs.map { $0.underlined(.dotted) }
        }
        return FeelFrame(runs: runs)
    }

    static let voiceLineGlyphs: [Character] = ["ı", "l", "|"]
    /// Each line follows its own speech band, so the three move differently.
    static let voiceLineBands = [1, 0, 2]

    /// Three small lines that bounce in place with the voice: short, medium,
    /// or tall by each line's band level (0...8). One color; dim while quiet.
    public static func voiceLines(_ levels: [Int]) -> FeelRun {
        let maximum = VoiceInstructionPolicy.maximumLevel
        let heights = voiceLineBands.map { band -> Int in
            let level = levels.indices.contains(band) ? min(maximum, max(0, levels[band])) : 0
            return min(voiceLineGlyphs.count - 1, level * voiceLineGlyphs.count / (maximum + 1))
        }
        let text = heights.map { String(voiceLineGlyphs[$0]) }.joined(separator: "\u{200A}")
        return .plain(text, .accent, alpha: heights.allSatisfy { $0 == 0 } ? 0.5 : 0.9)
    }

    /// What was heard, as one paragraph.
    static func listeningDisplayText(_ heard: String) -> String {
        heard.replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: Launch and waiting (the real step, shimmering)

    static let shimmerCycleMilliseconds = 900

    /// The first waiting frame, with the launch cue and haptic.
    public static func launchFrames(host: FeelHost, refine: Bool = false) -> [FeelFrame] {
        var frame = loomFrame(tick: 0, phase: refine ? .refining : .starting, phaseAgeMilliseconds: 0, host: host)
        frame.cue = .launch
        frame.haptic = true
        return [frame]
    }

    /// Milliseconds between loom ticks.
    public static func loomStepMilliseconds(host: FeelHost) -> Int {
        host == .native ? 80 : 120
    }

    /// One tick of the waiting line: the step the app is really on ("reading
    /// the thread", "checking your notes", "writing"), with a highlight
    /// sweeping across it. Before any step is known it shows only "…": the
    /// words come from real progress lines, never a guess.
    /// `phaseAgeMilliseconds` is kept for callers.
    public static func loomFrame(
        tick: Int,
        phase: WritingPhase,
        phaseAgeMilliseconds: Int,
        host: FeelHost
    ) -> FeelFrame {
        let verb = phase.verb.isEmpty ? "…" : phase.verb
        var runs: [FeelRun] = [.plain("  ", .ghost)]
        if host == .native {
            runs += shimmer(verb, tick: max(tick, 0))
        } else {
            runs.append(.plain(verb, .accent))
            runs = runs.map { $0.underlined(.dotted) }
        }
        return FeelFrame(runs: runs, delayMilliseconds: tick == 0 ? 0 : loomStepMilliseconds(host: host))
    }

    /// A highlight that sweeps across `verb` once per shimmer cycle, entering
    /// and leaving a few positions past each end.
    static func shimmer(_ verb: String, tick: Int) -> [FeelRun] {
        let letters = Array(verb)
        let elapsed = (tick * loomStepMilliseconds(host: .native)) % shimmerCycleMilliseconds
        let positions = letters.count + 6
        let highlight = elapsed * positions / shimmerCycleMilliseconds - 3
        return letters.enumerated().map { index, letter in
            let alpha: Double = switch abs(index - highlight) {
            case 0: 1
            case 1: 0.8
            case 2: 0.6
            default: 0.4
            }
            return .plain(String(letter), .accent, alpha: alpha)
        }
    }

    // MARK: Arrival

    /// How long the finished reply shows tinted before it lands as real
    /// text ("ink dries").
    public static let arrivalTintMilliseconds = 160

    /// The check that follows a landed reply and fades (it never delays the
    /// landing: the reply is already real text).
    public static func landedCheckFrames(host: FeelHost) -> [FeelFrame] {
        [1.0, 0.6, 0.3].enumerated().map { index, alpha in
            FeelFrame(
                runs: [calmable(.plain(" ✓", .accent, alpha: alpha), host, .dotted)],
                delayMilliseconds: index == 0 ? 0 : 230
            )
        }
    }

    // MARK: Typewriter arrival

    static let typewriterBudgetMilliseconds = 700

    /// Types `reply` out as marked text in at most 700 ms, then shows it all
    /// in ink with the `.arrive` cue. Counts Characters, so a grapheme is
    /// never split.
    public static func typewriterFrames(reply: String, host: FeelHost) -> [FeelFrame] {
        let chars = Array(reply)
        guard !chars.isEmpty else {
            return [FeelFrame(runs: [], cue: .arrive)]
        }

        let step = host == .native ? 40 : 100
        let maxTypingFrames = typewriterBudgetMilliseconds / step
        let per = (chars.count + maxTypingFrames - 1) / maxTypingFrames
        let typingFrames = (chars.count + per - 1) / per

        var frames: [FeelFrame] = (1...typingFrames).map { n in
            let k = min(n * per, chars.count)
            return FeelFrame(
                runs: typewriterRuns(chars[..<k], per: per, host: host),
                delayMilliseconds: n == 1 ? 0 : step
            )
        }
        frames.append(FeelFrame(runs: [.plain(reply, .ink)], delayMilliseconds: step, cue: .arrive))
        return frames
    }

    private static func typewriterRuns(_ prefix: ArraySlice<Character>, per: Int, host: FeelHost) -> [FeelRun] {
        let end = prefix.endIndex
        let wetStart = max(prefix.startIndex, end - per)
        guard host == .native else {
            return [
                FeelRun.plain(String(prefix[..<wetStart]), .ink).underlined(.single, role: .ghost, alpha: 0.5),
                FeelRun.plain(String(prefix[wetStart...]), .ink).underlined(.single, role: .success, alpha: 0.8)
            ].filter { !$0.text.isEmpty }
        }
        let bloomStart = max(prefix.startIndex, wetStart - per)
        return [
            FeelRun.plain(String(prefix[..<bloomStart]), .ink),
            FeelRun.plain(String(prefix[bloomStart..<wetStart]), .ghost, alpha: 0.55),
            FeelRun.plain(String(prefix[wetStart...]), .success, alpha: 0.9)
        ]
        .filter { !$0.text.isEmpty }
        .map { $0.underlined(.single, role: .ghost, alpha: 0.5) }
    }

    // MARK: A/B flip

    /// The `1/2 ⇅` label after a reply when there are several to flip
    /// through. `index` is zero-based.
    public static func flipLabel(index: Int, count: Int, justFlipped: Bool, host: FeelHost) -> FeelFrame {
        let position = " \(index + 1)/\(count)"
        guard justFlipped else {
            return FeelFrame(runs: [calmable(.plain(position + " ⇅", .accent, alpha: 0.65), host, .dotted)])
        }
        return FeelFrame(
            runs: [calmable(.plain(position + " ✦", .accent), host, .dotted)],
            cue: index == 0 ? .cycleUp : .cycle
        )
    }

    /// Shown when the writer asks for a refined reply.
    public static func refineLaunchFrame(host: FeelHost) -> FeelFrame {
        FeelFrame(runs: [calmable(.plain(" ↻✦", .accent), host, .dotted)], cue: .launch)
    }

    // MARK: Helpers

    private static func calmable(_ run: FeelRun, _ host: FeelHost, _ style: FeelUnderline) -> FeelRun {
        host == .native ? run : run.underlined(style)
    }
}
