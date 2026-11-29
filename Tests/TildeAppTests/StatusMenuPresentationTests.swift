import Foundation
import Testing
@testable import TildeApp
import TildeCore

struct StatusMenuPresentationTests {
    private let modelURL = URL(fileURLWithPath: "/tmp/model.gguf")

    @Test("Ready menu is concise and useful")
    func ready() {
        let menu = StatusMenuHost.Presentation.make(
            state: .ready,
            model: .ready(modelURL),
            wordsToday: 13
        )

        #expect(menu.status == "Tilde is Ready")
        #expect(menu.detail == "13 words with Tilde today")
        #expect(menu.primaryAction == "Pause for 1 Hour")
    }

    @Test("Paused menu offers one resume action")
    func paused() {
        let menu = StatusMenuHost.Presentation.make(
            state: .paused(until: Date().addingTimeInterval(3_600)),
            model: .ready(modelURL),
            wordsToday: 13
        )

        #expect(menu.status == "Tilde is Paused")
        #expect(menu.detail == "13 words with Tilde today")
        #expect(menu.primaryAction == "Resume Tilde")
    }

    /// `.disabled` covers two different user choices. When the Screen Memory
    /// master toggle is the reason, the resume action turns a privacy
    /// control back on, so the menu has to say which switch it is flipping
    /// instead of hiding it behind "Resume Tilde".
    @Test("Screen Memory off is named, not disguised as a pause")
    func screenMemoryOff() {
        let menu = StatusMenuHost.Presentation.make(
            state: .disabled,
            model: .ready(modelURL),
            wordsToday: 13,
            screenMemory: .disabled
        )

        #expect(menu.status == "Screen Memory is Off")
        #expect(menu.detail == "Tilde suggests nothing until it can read the screen")
        #expect(menu.primaryAction == "Turn Screen Memory Back On")
    }

    @Test("Suggestions off with Screen Memory on is still an ordinary pause")
    func suggestionsOffIsStillAPause() {
        let menu = StatusMenuHost.Presentation.make(
            state: .disabled,
            model: .ready(modelURL),
            wordsToday: 13,
            screenMemory: .on
        )

        #expect(menu.status == "Tilde is Paused")
        #expect(menu.primaryAction == "Resume Tilde")
    }

    @Test("Attention menu points to setup")
    func attention() {
        let menu = StatusMenuHost.Presentation.make(
            state: .needsPermission,
            model: .downloading(receivedBytes: 1_400_000_000, totalBytes: 3_400_000_000),
            wordsToday: 13
        )

        #expect(menu.status == "Tilde Needs Attention")
        #expect(menu.detail == "Finish setup to start suggesting")
        #expect(menu.primaryAction == "Finish Setup")
    }

    @Test("Download menu reports bounded model progress")
    func downloading() {
        let menu = StatusMenuHost.Presentation.make(
            state: .preparingModel,
            model: .downloading(receivedBytes: 1_400_000_000, totalBytes: 3_400_000_000),
            wordsToday: 13
        )

        #expect(menu.status == "Downloading Local Model · 41%")
        #expect(menu.detail == "1.4 GB of 3.4 GB")
        #expect(menu.primaryAction == nil)
    }
}

/// The menu bar's `@@` feel: a check on a sent message, and after a failure a
/// red dot plus one disabled explainer line built only from fixed tokens.
@Suite("Menu bar @@ feedback")
struct InstructedReplyMenuFeedbackTests {
    private let backend = CloudPauseBackendChoice.antigravityHydrogen.shortName

    @Test("Each failure reason reads as plain words with rounded seconds and the backend")
    func failureLines() {
        let cases: [(InstructedReplyEvent.Reason, Int?, String)] = [
            (.timeout, 18_400, "Last @@: took too long (18 s, Gemini 4 Hydrogen)"),
            (.declined, 2_500, "Last @@: couldn't write that (3 s, Gemini 4 Hydrogen)"),
            (.unreachable, 6_000, "Last @@: couldn't reach Gemini 4 Hydrogen (6 s)"),
            (.lost, 400, "Last @@: the text field changed (0 s, Gemini 4 Hydrogen)"),
            (.replacementIgnored, 1_000, "Last @@: the app didn't take the text (1 s, Gemini 4 Hydrogen)"),
            (.timeout, nil, "Last @@: took too long (Gemini 4 Hydrogen)"),
            (.unreachable, nil, "Last @@: couldn't reach Gemini 4 Hydrogen"),
        ]
        for (reason, elapsed, expected) in cases {
            #expect(InstructedReplyMenuFeedback.failureLine(
                reason: reason,
                elapsedMilliseconds: elapsed,
                backendName: backend
            ) == expected)
        }
    }

    @Test("Backends have short menu names without a nested parenthetical")
    func shortNames() {
        #expect(CloudPauseBackendChoice.allCases.map(\.shortName) == [
            "Gemini 4 Hydrogen", "Gemini 4 Neon", "Gemini 3.8 Flash", "Claude Sonnet 5.5", "GPT-6.2 Sol",
        ])
        for choice in CloudPauseBackendChoice.allCases {
            #expect(choice.displayName.hasPrefix(choice.shortName))
            #expect(!choice.shortName.contains("("))
        }
    }

    @Test("A failure shows the dot until the menu opens and the line for one open; a sent message clears both and flashes the check")
    func lifecycle() {
        var feedback = InstructedReplyMenuFeedback()
        #expect(feedback.failureLine == nil)
        #expect(!feedback.showsFailureDot)

        let flashed = feedback.record(
            InstructedReplyEvent(kind: .failed, reason: .timeout, elapsedMilliseconds: 12_000),
            backendName: backend
        )
        #expect(!flashed)
        #expect(feedback.showsFailureDot)
        #expect(feedback.failureLine == "Last @@: took too long (12 s, Gemini 4 Hydrogen)")

        feedback.menuWillOpen()
        #expect(!feedback.showsFailureDot)
        #expect(feedback.failureLine != nil)
        feedback.menuWillOpen()
        #expect(feedback.failureLine == nil)

        feedback.record(InstructedReplyEvent(kind: .failed, reason: .lost), backendName: backend)
        let sentFlashes = feedback.record(InstructedReplyEvent(kind: .sent), backendName: backend)
        #expect(sentFlashes)
        #expect(feedback.failureLine == nil)
        #expect(!feedback.showsFailureDot)

        // An invalid event changes nothing.
        let before = feedback
        let invalidFlashes = feedback.record(InstructedReplyEvent(kind: .failed), backendName: backend)
        #expect(!invalidFlashes)
        #expect(feedback == before)
        #expect(InstructedReplyMenuFeedback.checkSeconds == 0.8)
    }

    @Test("Sounds for @@ are on by default and persist when turned off")
    func soundsSettingDefault() {
        let suite = "tilde-sounds-\(UUID().uuidString)"
        let app = UserDefaults(suiteName: suite)!
        app.removePersistentDomain(forName: suite)
        defer { app.removePersistentDomain(forName: suite) }
        let settings = TildeSettings(keyboard: app, app: app)
        #expect(settings.instructedReplySoundsEnabled)
        settings.instructedReplySoundsEnabled = false
        #expect(!TildeSettings(keyboard: app, app: app).instructedReplySoundsEnabled)
        #expect(TildeSettings.AppKey.instructedReplySoundsEnabled.rawValue == "InstructedReplySoundsEnabled")
    }
}
