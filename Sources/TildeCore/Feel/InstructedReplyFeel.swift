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
        case .drafting: "drafting"
        case .stillDrafting: "still drafting"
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
    public static func armFrames(host: FeelHost, cloudPauseEnabled: Bool) -> [FeelFrame] {
        var hint = armedHintFrame(host: host, cloudPauseEnabled: cloudPauseEnabled)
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

    /// The resting armed hint alone, with no delay and no cue.
    public static func armedHintFrame(host: FeelHost, cloudPauseEnabled: Bool) -> FeelFrame {
        switch (host, cloudPauseEnabled) {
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

    // MARK: Warp launch

    static let warpPatterns = ["█▓▒░", "░█▓▒", "░░█▓", "░░░█"]
    static let warpColors: [FeelRole] = [.warpCyan, .warpMagenta, .warpLime]

    /// The beam that fires when the writer presses Return.
    public static func warpFrames(host: FeelHost) -> [FeelFrame] {
        guard host == .native else {
            return [
                FeelFrame(
                    runs: [.plain(" ", .ghost), FeelRun.plain(warpPatterns[0], .warpCyan).underlined(.thick)],
                    cue: .launch,
                    haptic: true
                ),
                FeelFrame(
                    runs: [.plain(" ", .ghost), FeelRun.plain(warpPatterns[2], .warpMagenta).underlined(.thick)],
                    delayMilliseconds: 120
                )
            ]
        }
        return warpPatterns.enumerated().map { k, pattern in
            let blocks = pattern.enumerated().map { offset, char in
                let index = min(max(offset + k / 2, 0), warpColors.count - 1)
                return FeelRun.plain(String(char), warpColors[index], alpha: char == "░" ? 0.55 : 1)
            }
            return FeelFrame(
                runs: [.plain(" ", .ghost)] + blocks,
                delayMilliseconds: k == 0 ? 0 : 45,
                cue: k == 0 ? .launch : nil,
                haptic: k == 0
            )
        }
    }

    // MARK: Waiting loom

    static let spin = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    /// Fixed verb width, so the frame never changes width within a phase.
    static let verbWidth = 19
    static let flashMilliseconds = 80
    static let shimmerCycleMilliseconds = 900

    /// Milliseconds between loom ticks.
    public static func loomStepMilliseconds(host: FeelHost) -> Int {
        host == .native ? 80 : 120
    }

    /// One tick of the waiting animation. `phaseAgeMilliseconds` is the time
    /// since `phase` began; a fresh phase briefly flashes `✦✦✦` on native
    /// hosts.
    public static func loomFrame(
        tick: Int,
        phase: WritingPhase,
        phaseAgeMilliseconds: Int,
        host: FeelHost
    ) -> FeelFrame {
        let i = max(tick, 0)
        var runs: [FeelRun] = []
        if phase == .refining {
            runs.append(.plain(" ↻", .accent))
        }

        let flashing = host == .native && phase != .starting && phaseAgeMilliseconds < flashMilliseconds
        if flashing {
            runs.append(.plain(" ✦✦✦", .accent))
        } else {
            let cells = " " + spin[i % 10] + spin[(i + 1) % 10] + spin[(i + 2) % 10]
            let role: FeelRole = [.starting, .reading, .notes].contains(phase) ? .accent : .spinner
            let run = FeelRun.plain(cells, role)
            runs.append(host == .native ? run : run.underlined(.single, role: .spinner, alpha: 1))
        }

        let verb = phase.verb
        let padding = String(repeating: " ", count: max(verbWidth - verb.count, 0))
        if host == .native, !verb.isEmpty {
            runs.append(.plain(" ", .ghost))
            runs += shimmer(verb, tick: i)
            runs.append(.plain(padding, .ghost))
        } else {
            runs.append(.plain(" " + verb + padding, .ghost))
        }

        return FeelFrame(runs: runs, delayMilliseconds: tick == 0 ? 0 : loomStepMilliseconds(host: host))
    }

    /// A highlight that sweeps across `verb` once per shimmer cycle, entering
    /// and leaving one position past each end.
    static func shimmer(_ verb: String, tick: Int) -> [FeelRun] {
        let letters = Array(verb)
        let elapsed = (tick * loomStepMilliseconds(host: .native)) % shimmerCycleMilliseconds
        let positions = letters.count + 2
        let highlight = elapsed * positions / shimmerCycleMilliseconds - 1
        return letters.enumerated().map { index, letter in
            switch abs(index - highlight) {
            case 0: .plain(String(letter), .accent)
            case 1: .plain(String(letter), .ghost, alpha: 0.65)
            default: .plain(String(letter), .ghost, alpha: 0.35)
            }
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
