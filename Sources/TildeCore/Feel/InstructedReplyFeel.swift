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

    /// Bars in the level meter, mirrored around the middle one.
    public static let levelBarCount = 5
    /// Thin space between bars so they read as separate bars.
    static let levelBarGap = "\u{2009}"

    /// One frame of the listening line shown after a bare `@@` while the
    /// writer talks: the level meter (five bars, the voice's bands mirrored
    /// out from the middle, rising with loudness), a countdown in the last 30
    /// seconds, everything heard so far (it grows and wraps with the field
    /// as the writer talks), and (hands-free) the Return glyph that sends
    /// it. `tick` is unused and kept for callers.
    public static func listeningFrame(
        tail: String,
        elapsedMilliseconds: Int,
        levels: [Int] = [],
        tick: Int = 0,
        host: FeelHost,
        mode: ListeningMode = .handsFree
    ) -> FeelFrame {
        var runs: [FeelRun] = [.plain("  ", .ghost)]
        let bars = levelBars(levels, elapsedMilliseconds: elapsedMilliseconds)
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
        runs.insert(contentsOf: calmable(bars, host), at: 1)
        return FeelFrame(runs: runs)
    }

    /// Chromium/Electron hosts ignore text color in a composition and show
    /// only its underline color, so on calm hosts each bar carries a thick
    /// underline in its own heat color (the gaps a quiet dotted one).
    static func calmable(_ bars: [FeelRun], _ host: FeelHost) -> [FeelRun] {
        guard host == .calm else { return bars }
        return bars.map { run in
            run.role == .ghost
                ? run.underlined(.dotted)
                : run.underlined(.thick, role: run.role, alpha: max(0.6, run.alpha))
        }
    }

    /// The first listening frame, with the arm cue.
    public static func listeningStartFrame(host: FeelHost, mode: ListeningMode = .handsFree) -> FeelFrame {
        var frame = listeningFrame(tail: "", elapsedMilliseconds: 0, host: host, mode: mode)
        frame.cue = .arm
        return frame
    }

    /// Shown between the send (Return, or letting go of Space) and the
    /// transcript arriving: the bars settle flat and dim, and a spark
    /// takes the Return glyph's place.
    public static func listeningFinishingFrame(tail: String, host: FeelHost) -> FeelFrame {
        let heard = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        var runs: [FeelRun] = [.plain("  ", .ghost)]
        runs += levelBars([], elapsedMilliseconds: nil).map { run in
            var flat = run
            flat.alpha = 0.3
            return flat
        }
        if !heard.isEmpty {
            runs.append(.plain(" " + listeningDisplayText(heard), .ghost))
        }
        runs.append(.plain("  ✦", .accent))
        if host == .calm {
            runs = runs.map { $0.underlined(.dotted) }
        }
        return FeelFrame(runs: runs)
    }

    /// The level meter: five block-element bars (▁ through █, eight
    /// heights each, full text height), the voice's bands mirrored out from
    /// the middle (lowest tones in the center bar, higher ones outward), so
    /// it swells symmetrically as the writer talks. Each bar warms with its
    /// height ("heat": teal, sky, indigo, pink, rose at the peak), and quiet
    /// bars are dim, loud ones bright. While nothing is heard, a small bump
    /// drifts across a teal baseline so the meter never looks frozen
    /// (`elapsedMilliseconds == nil` draws it flat). Every color stays in
    /// `FeelPalette`'s luminance band, readable on light and dark hosts.
    public static func levelBars(_ levels: [Int], elapsedMilliseconds: Int?) -> [FeelRun] {
        let blocks = Array("▁▂▃▄▅▆▇█")
        let maximum = VoiceInstructionPolicy.maximumLevel
        func level(_ band: Int) -> Int {
            levels.indices.contains(band) ? min(maximum, max(0, levels[band])) : 0
        }
        // Bar -> band, mirrored: 2 1 0 1 2.
        let center = levelBarCount / 2
        let bars = (0..<levelBarCount).map { level(abs($0 - center)) }
        let quiet = bars.allSatisfy { $0 <= 1 }
        var bump: Int?
        if quiet, let elapsedMilliseconds {
            bump = (max(0, elapsedMilliseconds) / 120) % (levelBarCount + 3) - 1
        }
        var runs: [FeelRun] = []
        for (index, value) in bars.enumerated() {
            if index > 0 { runs.append(.plain(levelBarGap, .ghost)) }
            let glyph: Character
            let alpha: Double
            if quiet {
                glyph = blocks[index == bump ? 1 : 0]
                alpha = 0.45
            } else {
                glyph = blocks[max(0, value - 1)]
                alpha = ((0.55 + 0.45 * Double(value) / Double(maximum)) * 100).rounded() / 100
            }
            runs.append(.plain(String(glyph), heatRole(quiet ? 0 : value), alpha: alpha))
        }
        return runs
    }

    /// A level bar's color by height: the nearest of five stops from teal
    /// (quiet) through sky, indigo, and pink to rose (the loudest).
    public static func heatRole(_ level: Int) -> FeelRole {
        let heat: [FeelRole] = [.success, .spinner, .accent, .warpMagenta, .error]
        let clamped = min(VoiceInstructionPolicy.maximumLevel, max(1, level))
        let position = Double(clamped - 1) / Double(VoiceInstructionPolicy.maximumLevel - 1) * Double(heat.count - 1)
        return heat[Int(position.rounded())]
    }

    /// What was heard, as one paragraph.
    static func listeningDisplayText(_ heard: String) -> String {
        heard.replacingOccurrences(of: "\n", with: " ")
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
