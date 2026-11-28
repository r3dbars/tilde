import TildeCore
import Foundation
import Testing
@testable import InlineGhostIME

@Suite("Personal History keyboard capture")
struct PersonalHistoryCaptureTests {
    @Test("Consent, exclusions, and secure input fail closed before enqueue")
    func permitPolicy() {
        let fixture = Fixture()
        #expect(fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        ) == nil)

        fixture.enable()
        fixture.defaults.set(
            ["com.example.Editor"],
            forKey: PersonalHistorySettingsContract.excludedAppsKey
        )
        #expect(fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        ) == nil)
        #expect(fixture.capture.permit(
            appBundleIdentifier: "com.example.Other",
            secureInput: true
        ) == nil)
    }

    @Test("A permitted event is delivered with its captured generation and timestamp")
    func recordsPermittedEvent() async {
        let fixture = Fixture()
        fixture.enable()
        let permit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .acceptedSuggestion,
            sessionIdentifier: "segment",
            permit: permit
        )
        fixture.capture.flush()

        let events = await eventuallyRecorded(fixture.sink)
        #expect(events.count == 1)
        let typed = events.first
        #expect(typed?.historyIdentifier == "history-a")
        #expect(typed?.consentIdentifier == "consent-a")
        #expect(typed?.timestampMilliseconds == 1_786_485_600_000)
        #expect(typed?.sessionIdentifier == "segment")
        #expect(typed?.appBundleIdentifier == "com.example.Editor")
        #expect(typed?.source == .acceptedSuggestion)
        #expect(typed?.text == "PRIVATE_SENTINEL")
    }

    @Test("Generation and exclusion changes purge queued text before delivery")
    func rechecksPolicyBeforeSend() async {
        let fixture = Fixture()
        fixture.enable()
        let oldPermit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .typed,
            sessionIdentifier: "segment",
            permit: oldPermit
        )
        fixture.defaults.set(
            "history-b",
            forKey: PersonalHistorySettingsContract.historyIdentifierKey
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)

        let currentPermit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .typed,
            sessionIdentifier: "segment",
            permit: currentPermit
        )
        fixture.defaults.set(
            ["com.example.Editor"],
            forKey: PersonalHistorySettingsContract.excludedAppsKey
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)

        fixture.defaults.set(
            [],
            forKey: PersonalHistorySettingsContract.excludedAppsKey
        )
        fixture.defaults.set(
            "consent-b",
            forKey: PersonalHistorySettingsContract.consentIdentifierKey
        )
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .typed,
            sessionIdentifier: "segment",
            permit: currentPermit
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)
    }

    @Test("Overflow discards the affected writing stream until a new boundary")
    func overflowPreservesDiscontinuity() async {
        let fixture = Fixture(maximumBufferedEvents: 2)
        fixture.enable()
        let permit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        for session in ["discarded", "kept-a", "kept-b", "discarded"] {
            fixture.capture.record(
                text: "private",
                source: .typed,
                sessionIdentifier: session,
                permit: permit
            )
        }
        fixture.capture.flush()

        let events = await eventuallyRecorded(fixture.sink)
        #expect(events.map(\.sessionIdentifier).sorted() == ["kept-a", "kept-b"])
    }

    @Test("discardSegment drops buffered and subsequent events for that segment while preserving others")
    func discardSegmentDropsOnlyTargetSegment() async {
        let fixture = Fixture()
        fixture.enable()
        let permit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.record(
            text: "kept text",
            source: .typed,
            sessionIdentifier: "seg-keep",
            permit: permit
        )
        fixture.capture.record(
            text: "@@ tell her yes",
            source: .typed,
            sessionIdentifier: "seg-command",
            permit: permit
        )
        fixture.capture.discardSegment(sessionIdentifier: "seg-command")
        // Late events on the same discarded segment are also ignored.
        fixture.capture.record(
            text: " trailing",
            source: .typed,
            sessionIdentifier: "seg-command",
            permit: permit
        )
        await fixture.capture.flushAndWait()

        let events = await fixture.sink.events
        #expect(events.count == 1)
        #expect(events.first?.sessionIdentifier == "seg-keep")
        #expect(events.first?.text == "kept text")
    }

    @Test("Held segment does not flush past flushDelay, and discardCommandSuffix strips only the @@ portion while keeping the draft")
    func holdSegmentAndDiscardCommandSuffix() async throws {
        let fixture = Fixture(flushDelay: 0.04)
        fixture.enable()
        let permit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!

        // Draft before `@@`, then hold once boundary `@@` is typed.
        fixture.capture.record(
            text: "Hey Maya, ",
            source: .typed,
            sessionIdentifier: "seg-cmd",
            permit: permit
        )
        fixture.capture.holdSegment(sessionIdentifier: "seg-cmd")
        fixture.capture.record(
            text: "@@ tell her",
            source: .typed,
            sessionIdentifier: "seg-cmd",
            permit: permit
        )
        // An unrelated unheld segment still flushes on time.
        fixture.capture.record(
            text: "other note",
            source: .typed,
            sessionIdentifier: "seg-other",
            permit: permit
        )

        // Wait well past flushDelay: only the unheld segment may flush; the held command segment must stay buffered.
        try await Task.sleep(for: .milliseconds(100))
        let midEvents = await fixture.sink.events
        #expect(midEvents.map(\.sessionIdentifier) == ["seg-other"])

        // Finish typing the instruction and start the command: discard only the `@@ …` suffix.
        fixture.capture.record(
            text: " yes",
            source: .typed,
            sessionIdentifier: "seg-cmd",
            permit: permit
        )
        fixture.capture.discardCommandSuffix("@@ tell her yes", sessionIdentifier: "seg-cmd")
        await fixture.capture.flushAndWait()

        let finalEvents = await fixture.sink.events
        #expect(finalEvents.count == 2)
        let keptDraft = try #require(finalEvents.first { $0.sessionIdentifier == "seg-cmd" })
        #expect(keptDraft.text == "Hey Maya, ")
        #expect(!finalEvents.contains { $0.text.contains("@@") || $0.text.contains("tell her") })
    }

    @Test("discardCommandSuffix drops only the held tail on a resumed segment without dropping later typing, and fails closed on mismatch")
    func discardCommandSuffixFallbackDropsSegment() async {
        // 1. Resumed segment buffered only the tail ("her yes") of "@@ tell her yes":
        //    discards that buffered command tail without poisoning the segment for later typing.
        do {
            let fixture = Fixture(flushDelay: 0.04)
            fixture.enable()
            let permit = fixture.capture.permit(
                appBundleIdentifier: "com.example.Editor",
                secureInput: false
            )!
            fixture.capture.holdSegment(sessionIdentifier: "seg-partial")
            fixture.capture.record(
                text: "her yes",
                source: .typed,
                sessionIdentifier: "seg-partial",
                permit: permit
            )
            fixture.capture.discardCommandSuffix("@@ tell her yes", sessionIdentifier: "seg-partial")
            await fixture.capture.flushAndWait()
            #expect(await fixture.sink.events.isEmpty)

            // Later ordinary typing on the same segment must not be dropped.
            fixture.capture.record(
                text: "ordinary follow-up",
                source: .typed,
                sessionIdentifier: "seg-partial",
                permit: permit
            )
            await fixture.capture.flushAndWait()
            let events = await fixture.sink.events
            #expect(events.map(\.text) == ["ordinary follow-up"])
        }

        // 2. Genuine mismatch (buffered text is neither a superset nor a suffix of the command):
        //    fails closed and discards the segment.
        do {
            let fixture = Fixture(flushDelay: 0.04)
            fixture.enable()
            let permit = fixture.capture.permit(
                appBundleIdentifier: "com.example.Editor",
                secureInput: false
            )!
            fixture.capture.holdSegment(sessionIdentifier: "seg-mismatch")
            fixture.capture.record(
                text: "unrelated draft",
                source: .typed,
                sessionIdentifier: "seg-mismatch",
                permit: permit
            )
            fixture.capture.discardCommandSuffix("@@ tell her yes", sessionIdentifier: "seg-mismatch")
            await fixture.capture.flushAndWait()
            #expect(await fixture.sink.events.isEmpty)
        }
    }

    @Test("releaseSegmentHold allows an abandoned held segment to flush")
    func releaseSegmentHoldFlushesNormally() async {
        let fixture = Fixture(flushDelay: 0.02)
        fixture.enable()
        let permit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.holdSegment(sessionIdentifier: "seg-abandoned")
        fixture.capture.record(
            text: "@@ 123",
            source: .typed,
            sessionIdentifier: "seg-abandoned",
            permit: permit
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)

        fixture.capture.releaseSegmentHold(sessionIdentifier: "seg-abandoned")
        await fixture.capture.flushAndWait()
        let events = await fixture.sink.events
        #expect(events.count == 1)
        #expect(events.first?.text == "@@ 123")
    }

    private actor Sink {
        private(set) var events: [PersonalHistoryEvent] = []

        func record(_ batch: [PersonalHistoryEvent]) -> GhostBrainResponse {
            events.append(contentsOf: batch)
            return .recorded
        }
    }

    private struct Fixture {
        let defaults: UserDefaults
        let sink = Sink()
        let capture: PersonalHistoryCapture

        init(maximumBufferedEvents: Int = 192, flushDelay: TimeInterval = PersonalHistoryCapture.defaultFlushDelay) {
            let suite = "tilde.tests.personal-history-capture.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let sink = self.sink
            capture = PersonalHistoryCapture(
                defaults: defaults,
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                maximumBufferedEvents: maximumBufferedEvents,
                flushDelay: flushDelay,
                sender: { await sink.record($0) }
            )
        }

        func enable() {
            defaults.set(true, forKey: PersonalHistorySettingsContract.enabledKey)
            defaults.set(
                "history-a",
                forKey: PersonalHistorySettingsContract.historyIdentifierKey
            )
            defaults.set(
                "consent-a",
                forKey: PersonalHistorySettingsContract.consentIdentifierKey
            )
        }
    }

    private func eventuallyRecorded(_ sink: Sink) async -> [PersonalHistoryEvent] {
        for _ in 0..<100 {
            let events = await sink.events
            if !events.isEmpty { return events }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await sink.events
    }
}
