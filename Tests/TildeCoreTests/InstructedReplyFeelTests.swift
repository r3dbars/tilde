import Foundation
import Testing
@testable import TildeCore

@Suite("Instructed reply feel")
struct InstructedReplyFeelTests {
    @Test("Armed: aperture brackets then the hint, with the arm cue first")
    func armedNative() {
        let frames = InstructedReplyFeel.armFrames(host: .native, cloudPauseEnabled: true)
        #expect(frames.map(\.text) == [" ⟩", " ⟫", " ⟧", "  ⏎ what should it say?"])
        #expect(frames.map(\.delayMilliseconds) == [0, 45, 45, 50])
        #expect(frames.map(\.cue) == [.arm, nil, nil, nil])
        #expect(frames[2].runs[0].underline == .single)
        #expect(frames[2].runs[0].underlineAlpha == 0.4)
        #expect(frames[3].runs.allSatisfy { $0.role == .accent && $0.alpha == 0.7 })
        #expect(InstructedReplyFeel.armedHintFrame(host: .native, cloudPauseEnabled: true).runs == frames[3].runs)
    }

    @Test("Armed without Cloud Pause: one quiet hint, no cue")
    func armedWithoutCloudPause() {
        for host in [FeelHost.native, .calm] {
            let frames = InstructedReplyFeel.armFrames(host: host, cloudPauseEnabled: false)
            #expect(frames.count == 1)
            #expect(frames[0].text == "  @@ needs Cloud Pause · turn on in ~ menu")
            #expect(frames[0].cue == nil)
            #expect(frames[0].runs[0].role == .ghost)
        }
        let calm = InstructedReplyFeel.armFrames(host: .calm, cloudPauseEnabled: false)[0].runs[0]
        #expect(calm.underline == .dotted && calm.underlineRole == .ghost)
    }

    @Test("Armed on calm hosts: one underlined frame")
    func armedCalm() {
        let frames = InstructedReplyFeel.armFrames(host: .calm, cloudPauseEnabled: true)
        #expect(frames.count == 1)
        #expect(frames[0].text == " ‹ what should it say? ›")
        #expect(frames[0].cue == .arm)
        #expect(frames[0].runs[0].underline == .dotted && frames[0].runs[0].underlineRole == .accent)
    }

    @Test("Runway: rest frame, a pulse on native, one tick on calm")
    func runway() {
        #expect(InstructedReplyFeel.runwayRestFrame(host: .native).runs == [.plain("  ⏎", .accent, alpha: 0.45)])
        let pulse = InstructedReplyFeel.runwayPulseFrames(host: .native)
        #expect(pulse.map(\.text) == ["  ▸⏎", "  ⏎", "  ⏎"])
        #expect(pulse.map(\.delayMilliseconds) == [0, 60, 70])
        #expect(pulse.map { $0.runs[0].alpha } == [0.95, 0.75, 0.45])
        #expect(pulse.map(\.cue) == [.tick, nil, nil])

        let calm = InstructedReplyFeel.runwayPulseFrames(host: .calm)
        #expect(calm.count == 1 && calm[0].cue == .tick && calm[0].text == "  ⏎")
        #expect(calm[0].runs[0].underline == .dotted && calm[0].runs[0].underlineAlpha == 0.45)
    }

    @Test("Warp: per-frame color sweep from cyan to lime")
    func warpNative() {
        let frames = InstructedReplyFeel.warpFrames(host: .native)
        #expect(frames.map(\.text) == [" █▓▒░", " ░█▓▒", " ░░█▓", " ░░░█"])
        #expect(frames.map(\.delayMilliseconds) == [0, 45, 45, 45])
        #expect(frames.map(\.cue) == [.launch, nil, nil, nil])
        #expect(frames.map(\.haptic) == [true, false, false, false])

        let c = FeelRole.warpCyan, m = FeelRole.warpMagenta, l = FeelRole.warpLime
        let expected: [[FeelRole]] = [[c, m, l, l], [c, m, l, l], [m, l, l, l], [m, l, l, l]]
        for (frame, roles) in zip(frames, expected) {
            #expect(frame.runs[0] == .plain(" ", .ghost))
            #expect(frame.runs.dropFirst().map(\.role) == roles)
            for run in frame.runs.dropFirst() {
                #expect(run.alpha == (run.text == "░" ? 0.55 : 1))
            }
        }
    }

    @Test("Warp on calm hosts: two slow thick-underlined frames")
    func warpCalm() {
        let frames = InstructedReplyFeel.warpFrames(host: .calm)
        #expect(frames.map(\.text) == [" █▓▒░", " ░░█▓"])
        #expect(frames.map(\.delayMilliseconds) == [0, 120])
        #expect(frames[0].cue == .launch && frames[0].haptic)
        #expect(frames.map { $0.runs[1].underlineRole } == [.warpCyan, .warpMagenta])
        #expect(frames.allSatisfy { $0.runs[1].underline == .thick })
    }

    @Test("Loom: spinner cells advance and the verb is padded to a fixed width")
    func loomCellsAndPadding() {
        let first = InstructedReplyFeel.loomFrame(tick: 0, phase: .reading, phaseAgeMilliseconds: 500, host: .native)
        #expect(first.text == " ⠋⠙⠹ reading the thread ")
        #expect(first.runs[0].role == .accent)
        let wrap = InstructedReplyFeel.loomFrame(tick: 9, phase: .drafting, phaseAgeMilliseconds: 500, host: .native)
        #expect(wrap.text.hasPrefix(" ⠏⠋⠙ drafting"))
        #expect(wrap.runs[0].role == .spinner)
        #expect(wrap.delayMilliseconds == 80)

        for host in [FeelHost.native, .calm] {
            var widths = Set<Int>()
            for phase in WritingPhase.allCases where phase != .refining {
                for tick in 0..<30 {
                    for age in [0, 79, 80, 1_000] {
                        widths.insert(InstructedReplyFeel.loomFrame(
                            tick: tick, phase: phase, phaseAgeMilliseconds: age, host: host
                        ).text.count)
                    }
                }
            }
            #expect(widths == [24])

            let refining = Set((0..<30).map {
                InstructedReplyFeel.loomFrame(tick: $0, phase: .refining, phaseAgeMilliseconds: 1_000, host: host).text
            })
            #expect(refining.allSatisfy { $0.hasPrefix(" ↻ ") && $0.count == 26 })
        }
    }

    @Test("Loom: the ✦ flash shows only in the first 80 ms of a new phase")
    func loomFlash() {
        func cells(_ phase: WritingPhase, _ age: Int, _ host: FeelHost = .native) -> String {
            let frame = InstructedReplyFeel.loomFrame(tick: 3, phase: phase, phaseAgeMilliseconds: age, host: host)
            return frame.runs.first { $0.text != " ↻" }!.text
        }
        #expect(cells(.drafting, 0) == " ✦✦✦")
        #expect(cells(.drafting, 79) == " ✦✦✦")
        #expect(cells(.drafting, 80) == " ⠸⠼⠴")
        #expect(cells(.refining, 40) == " ✦✦✦")
        #expect(cells(.starting, 0) == " ⠸⠼⠴")
        #expect(cells(.drafting, 0, .calm) == " ⠸⠼⠴")
    }

    @Test("Loom shimmer: one accent letter, dimmer neighbors, sweeping over time")
    func loomShimmer() {
        var highlights: [Int] = []
        for tick in 0..<12 {
            let frame = InstructedReplyFeel.loomFrame(tick: tick, phase: .drafting, phaseAgeMilliseconds: 1_000, host: .native)
            let letters = Array(frame.runs.dropFirst(2).dropLast())
            #expect(letters.map(\.text).joined() == "drafting")
            #expect(frame.runs.last!.text.allSatisfy { $0 == " " })
            #expect(frame.runs.last!.role == .ghost)
            for (index, run) in letters.enumerated() where run.role == .accent {
                highlights.append(index)
                #expect(run.alpha == 1)
            }
            #expect(letters.allSatisfy { $0.role == .accent || ($0.role == .ghost && [0.65, 0.35].contains($0.alpha)) })
        }
        #expect(highlights.count > 5)
        #expect(highlights == highlights.sorted())

        let calm = InstructedReplyFeel.loomFrame(tick: 4, phase: .drafting, phaseAgeMilliseconds: 1_000, host: .calm)
        #expect(calm.runs.count == 2)
        #expect(calm.runs[0].underline == .single && calm.runs[0].underlineRole == .spinner)
        #expect(calm.delayMilliseconds == 120)
        #expect(InstructedReplyFeel.loomStepMilliseconds(host: .native) == 80)
        #expect(InstructedReplyFeel.loomStepMilliseconds(host: .calm) == 120)
    }

    static let replies = [
        "Thanks, Marlo! Thursday at 3 works for me.",
        String(repeating: "Sounds good to me, see you at the harbor café tomorrow. ", count: 8),
        "👍🏽 🇨🇦 👨‍👩‍👧 e\u{301}",
        "a",
        "ok"
    ]

    @Test("Typewriter covers the full reply, ends in ink with .arrive, and fits the budget", arguments: replies)
    func typewriter(reply: String) {
        for host in [FeelHost.native, .calm] {
            let frames = InstructedReplyFeel.typewriterFrames(reply: reply, host: host)
            #expect(frames.first!.delayMilliseconds == 0)
            #expect(frames.first!.cue == nil)
            #expect(frames.dropLast().allSatisfy { $0.cue == nil })
            #expect(frames.last! == FeelFrame(runs: [.plain(reply, .ink)], delayMilliseconds: frames.last!.delayMilliseconds, cue: .arrive))
            #expect(frames[frames.count - 2].text == reply)

            let total = frames.map(\.delayMilliseconds).reduce(0, +)
            #expect(total <= 760)
            if host == .calm {
                #expect(frames.count <= 8)
            }

            let chars = Array(reply)
            var previous = 0
            for frame in frames {
                let shown = Array(frame.text)
                #expect(Array(chars.prefix(shown.count)) == shown)
                #expect(shown.count >= previous)
                previous = shown.count
                // A run boundary inside a grapheme would merge on join and
                // change the character count.
                #expect(frame.runs.allSatisfy { !$0.text.isEmpty })
                #expect(frame.runs.map(\.text.count).reduce(0, +) == shown.count)
            }
        }
    }

    @Test("Typewriter native styling: wet, blooming, dried")
    func typewriterNativeStyling() {
        let reply = String(repeating: "x", count: 34) // per = 2
        let frames = InstructedReplyFeel.typewriterFrames(reply: reply, host: .native)
        #expect(frames.count == 18)
        #expect(frames.dropFirst().map(\.delayMilliseconds).allSatisfy { $0 == 40 })
        let middle = frames[4] // 10 characters shown
        #expect(middle.runs.map(\.text.count) == [6, 2, 2])
        #expect(middle.runs.map(\.role) == [.ink, .ghost, .success])
        #expect(middle.runs.map(\.alpha) == [1, 0.55, 0.9])
        #expect(middle.runs.allSatisfy { $0.underline == .single && $0.underlineRole == .ghost && $0.underlineAlpha == 0.5 })

        let calm = InstructedReplyFeel.typewriterFrames(reply: reply, host: .calm)
        #expect(calm.count == 8)
        let calmRuns = calm[2].runs
        #expect(calmRuns.allSatisfy { $0.role == .ink && $0.underline == .single })
        #expect(calmRuns.map(\.underlineRole) == [.ghost, .success])
        #expect(calm.dropFirst().allSatisfy { $0.delayMilliseconds == 100 })
    }

    @Test("Typewriter: empty and single-character replies")
    func typewriterEdges() {
        let empty = InstructedReplyFeel.typewriterFrames(reply: "", host: .native)
        #expect(empty == [FeelFrame(runs: [], cue: .arrive)])
        let one = InstructedReplyFeel.typewriterFrames(reply: "👨‍👩‍👧", host: .native)
        #expect(one.map(\.text) == ["👨‍👩‍👧", "👨‍👩‍👧"])
        #expect(one[0].runs.map(\.role) == [.success])
        #expect(one.map(\.cue) == [nil, .arrive])
    }

    @Test("Flip label and refine launch")
    func flip() {
        let rest = InstructedReplyFeel.flipLabel(index: 0, count: 2, justFlipped: false, host: .native)
        #expect(rest.runs == [.plain(" 1/2 ⇅", .accent, alpha: 0.65)])
        #expect(rest.cue == nil)
        let flipped = InstructedReplyFeel.flipLabel(index: 1, count: 2, justFlipped: true, host: .native)
        #expect(flipped.runs == [.plain(" 2/2 ✦", .accent)])
        #expect(flipped.cue == .cycle)
        #expect(InstructedReplyFeel.flipLabel(index: 0, count: 2, justFlipped: true, host: .native).cue == .cycleUp)
        let calm = InstructedReplyFeel.flipLabel(index: 0, count: 3, justFlipped: false, host: .calm)
        #expect(calm.text == " 1/3 ⇅" && calm.runs[0].underline == .dotted)

        let refine = InstructedReplyFeel.refineLaunchFrame(host: .native)
        #expect(refine.text == " ↻✦" && refine.cue == .launch && refine.runs[0].role == .accent)
        #expect(InstructedReplyFeel.refineLaunchFrame(host: .calm).runs[0].underline == .dotted)
    }

    @Test("Every palette color clears WCAG 3:1 on white and on black")
    func paletteContrast() {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func contrast(_ a: Double, _ b: Double) -> Double {
            (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        #expect(FeelPalette.inlineRGB(.ink) == nil)
        for role in FeelRole.allCases where role != .ink {
            let rgb = try! #require(FeelPalette.inlineRGB(role))
            let luminance = 0.2126 * linear(rgb.r) + 0.7152 * linear(rgb.g) + 0.0722 * linear(rgb.b)
            #expect((0.1...0.3).contains(luminance), "\(role) luminance \(luminance)")
            #expect(contrast(luminance, 1) >= 3, "\(role) on white")
            #expect(contrast(luminance, 0) >= 3, "\(role) on black")
        }
    }
}
