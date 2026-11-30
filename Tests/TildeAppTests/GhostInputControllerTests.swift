import AppKit
import InputMethodKit
import Testing
@testable import InlineGhostIME
@testable import TildeCore

@Suite("Ghost input controller")
struct GhostInputControllerTests {
    @Test("The backtick/tilde key accepts all while modified chords remain printable")
    func tildeFullAcceptShortcut() {
        #expect(GhostInputController.shouldAcceptWholeSuggestion(
            keyCode: 50,
            modifiers: [.shift]
        ))
        #expect(GhostInputController.shouldAcceptWholeSuggestion(
            keyCode: 50,
            modifiers: []
        ))
        #expect(GhostInputController.shouldAcceptWholeSuggestion(
            keyCode: 50,
            modifiers: [.capsLock]
        ))
        #expect(!GhostInputController.shouldAcceptWholeSuggestion(
            keyCode: 50,
            modifiers: [.shift, .command]
        ))
        #expect(!GhostInputController.shouldAcceptWholeSuggestion(
            keyCode: 48,
            modifiers: [.shift]
        ))
    }

    @Test("Slow-key timing separates queue delay from handler work")
    func slowKeyTiming() throws {
        let timing = try #require(GhostInputController.slowKeyTiming(
            eventTimestamp: 10,
            handlerStartedAt: 10.060,
            handlerFinishedAt: 10.080
        ))
        #expect(timing.totalMilliseconds == 80)
        #expect(timing.queuedMilliseconds == 60)
        #expect(timing.handlerMilliseconds == 20)
        #expect(GhostInputController.slowKeyTiming(
            eventTimestamp: 10,
            handlerStartedAt: 10.020,
            handlerFinishedAt: 10.049
        ) == nil)
    }

    @Test("Complete words do not grow into longer completions")
    func completeWordsStayComplete() {
        #expect(GhostInputController.dictionarySuffix(
            for: "the",
            candidates: ["the", "they", "there"]
        ).isEmpty)
        #expect(GhostInputController.dictionarySuffix(
            for: "AND",
            candidates: ["and", "android"]
        ).isEmpty)
    }

    @Test("Unfinished words keep a useful suffix")
    func unfinishedWordsComplete() {
        #expect(GhostInputController.dictionarySuffix(
            for: "inst",
            candidates: ["instant", "instead"]
        ) == "ant")
    }

    @Test("Trailing context reads are bounded and require a caret")
    func trailingContextRangeIsSafe() {
        #expect(GhostInputController.trailingContextRange(
            selection: NSRange(location: 20, length: 0),
            markedRange: NSRange(location: NSNotFound, length: 0),
            documentLength: 150
        ) == NSRange(location: 20, length: 80))
        #expect(GhostInputController.trailingContextRange(
            selection: NSRange(location: 20, length: 0),
            markedRange: NSRange(location: NSNotFound, length: 0),
            documentLength: 25
        ) == NSRange(location: 20, length: 5))
        #expect(GhostInputController.trailingContextRange(
            selection: NSRange(location: 20, length: 0),
            markedRange: NSRange(location: 20, length: 8),
            documentLength: 35
        ) == NSRange(location: 28, length: 7))
        #expect(GhostInputController.trailingContextRange(
            selection: NSRange(location: 25, length: 0),
            markedRange: NSRange(location: NSNotFound, length: 0),
            documentLength: 25
        ) == nil)
        #expect(GhostInputController.trailingContextRange(
            selection: NSRange(location: 20, length: 3),
            markedRange: NSRange(location: NSNotFound, length: 0),
            documentLength: 25
        ) == nil)
    }

    @Test("Password managers stay excluded from the outcome watch")
    func passwordManagersAreExcluded() {
        #expect(
            GhostInputController.isOutcomeExcluded(
                bundleIdentifier: "com.1password.1password",
                secureInput: false
            )
        )
        #expect(
            !GhostInputController.isOutcomeExcluded(
                bundleIdentifier: "com.apple.mail",
                secureInput: false
            )
        )
        #expect(
            GhostInputController.isOutcomeExcluded(
                bundleIdentifier: "com.apple.mail",
                secureInput: true
            )
        )
    }

    @Test("Cadence excludes auto-repeat and active accept-all while flagging boundary keys")
    func cadenceHygieneRules() {
        #expect(GhostInputController.shouldRecordCadence(
            isRepeat: false, typedGrapheme: "a", keyCode: 0, modifiers: [], isGhostVisible: false
        ))
        #expect(!GhostInputController.shouldRecordCadence(
            isRepeat: true, typedGrapheme: "a", keyCode: 0, modifiers: [], isGhostVisible: false
        ))
        // Pressing `~`/backtick to accept a visible ghost must not pollute typing strides.
        #expect(!GhostInputController.shouldRecordCadence(
            isRepeat: false, typedGrapheme: "`", keyCode: 50, modifiers: [], isGhostVisible: true
        ))
        #expect(!GhostInputController.shouldRecordCadence(
            isRepeat: false, typedGrapheme: "~", keyCode: 50, modifiers: [.shift], isGhostVisible: true
        ))
        // When no ghost is visible, typing literal backtick/tilde still records normally.
        #expect(GhostInputController.shouldRecordCadence(
            isRepeat: false, typedGrapheme: "`", keyCode: 50, modifiers: [], isGhostVisible: false
        ))
        // Word and punctuation boundaries flag the following keystroke as an inter-word stride.
        #expect(GhostInputController.startsCadenceBoundary(typedGrapheme: " "))
        #expect(GhostInputController.startsCadenceBoundary(typedGrapheme: "."))
        #expect(GhostInputController.startsCadenceBoundary(typedGrapheme: ","))
        #expect(!GhostInputController.startsCadenceBoundary(typedGrapheme: "a"))
        #expect(!GhostInputController.startsCadenceBoundary(typedGrapheme: nil))
    }

    @MainActor
    @Test("Seeding focus owner on activateServer preserves first-keystroke continuity for empty-cursor prefetch")
    func focusOwnerContinuityOnFirstKeystroke() {
        let controller = GhostInputController()
        let emptyClient = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.MobileSMS",
            selection: NSRange(location: 0, length: 0)
        )

        // Simulating activateServer's owner seed on a freshly focused empty field.
        controller.seedFallbackOwnerOnFocus(client: emptyClient)

        // First printable keystroke arrives at caret 0 in the same app -> must NOT look like an owner change
        // so an in-flight `.emptyCursor` prefetch stays alive for speculative prefix slicing.
        let firstKey = controller.synchronizeFallbackDetectingOwnerChange(with: emptyClient)
        #expect(!firstKey.ownerChanged)
        #expect(firstKey.observation.owner == GhostInputController.FallbackOwner(bundle: "com.apple.MobileSMS", caret: 0))

        // Jumping to a different caret or different app bundle MUST still detect an owner change.
        let jumpedCaretClient = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.MobileSMS",
            selection: NSRange(location: 12, length: 0)
        )
        #expect(controller.synchronizeFallbackDetectingOwnerChange(with: jumpedCaretClient).ownerChanged)

        let switchedAppClient = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 12, length: 0)
        )
        #expect(controller.synchronizeFallbackDetectingOwnerChange(with: switchedAppClient).ownerChanged)
    }

    @Test("Typing before 500 ms pause floor cancels pauseEscalation while typing after 500 ms and emptyCursor preserve prefix slicing")
    func pauseEscalationTypingCancellationEnforces500msFloor() {
        let pauseStarted = ContinuousClock.now
        let revealNotBefore = pauseStarted + .milliseconds(500)

        // Resuming typing at 350 ms (or 499 ms) during speculative 250 ms prefetch MUST cancel pauseEscalation.
        #expect(GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .pauseEscalation,
            revealNotBefore: revealNotBefore,
            now: pauseStarted + .milliseconds(350)
        ))
        #expect(GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .pauseEscalation,
            revealNotBefore: revealNotBefore,
            now: pauseStarted + .milliseconds(499)
        ))

        // Typing at or after the 500 ms floor (e.g. 500 ms or 550 ms while cloud is completing) preserves prefix slicing.
        #expect(!GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .pauseEscalation,
            revealNotBefore: revealNotBefore,
            now: pauseStarted + .milliseconds(500)
        ))
        #expect(!GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .pauseEscalation,
            revealNotBefore: revealNotBefore,
            now: pauseStarted + .milliseconds(550)
        ))

        // Missing revealNotBefore on pauseEscalation fails closed (cancels).
        #expect(GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .pauseEscalation,
            revealNotBefore: nil,
            now: pauseStarted + .milliseconds(600)
        ))

        // Empty-cursor focus prefetch MUST preserve first-keystroke prefix slicing.
        #expect(!GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .emptyCursor,
            revealNotBefore: nil,
            now: pauseStarted + .milliseconds(200)
        ))
        #expect(!GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: .emptyCursor,
            revealNotBefore: revealNotBefore,
            now: pauseStarted + .milliseconds(200)
        ))

        // No active cloud pause request -> nothing to cancel.
        #expect(!GhostInputController.shouldCancelInFlightCloudPauseOnTyping(
            kind: nil,
            revealNotBefore: nil,
            now: pauseStarted
        ))
    }

    @Test("Reply Lab send clear-detection fires only when field clears or is replaced by much shorter unrelated text")
    func replyLabClearDetection() {
        let draft = "Sounds good, I can meet you at 10 tomorrow morning"

        // Cleared field (empty or whitespace-only) yields send.
        #expect(GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: ""
        ))
        #expect(GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: "   \n\t "
        ))

        // Unchanged, newline appended, or additional text yields no send.
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: draft
        ))
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: draft + "\n"
        ))
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: draft + "\nAlso let me check the agenda."
        ))

        // Shrink caused by an unrelated edit while keeping a prefix of the snapshot yields no send.
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: "Sounds good"
        ))
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: "Sounds good, I can"
        ))

        // Replaced by much shorter unrelated text yields send.
        #expect(GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: "ok"
        ))

        // Empty snapshot or nil inputs never yield send.
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: "   ",
            postCommitContext: ""
        ))
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: nil,
            postCommitContext: ""
        ))
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: draft,
            postCommitContext: nil
        ))
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: nil,
            postCommitContext: nil
        ))

        // Pending send evaluation treats nil re-read as unknown (.wait) until final (.drop).
        #expect(GhostInputController.evaluatePendingReplyLabSend(
            snapshot: draft,
            postCommitContext: nil,
            final: false
        ) == .wait)
        #expect(GhostInputController.evaluatePendingReplyLabSend(
            snapshot: draft,
            postCommitContext: nil,
            final: true
        ) == .drop)
        #expect(GhostInputController.evaluatePendingReplyLabSend(
            snapshot: nil,
            postCommitContext: "",
            final: false
        ) == .drop)
        #expect(GhostInputController.evaluatePendingReplyLabSend(
            snapshot: draft,
            postCommitContext: "",
            final: false
        ) == .send)
        #expect(GhostInputController.evaluatePendingReplyLabSend(
            snapshot: draft,
            postCommitContext: draft + "\n",
            final: false
        ) == .wait)
        #expect(GhostInputController.evaluatePendingReplyLabSend(
            snapshot: draft,
            postCommitContext: draft + "\n",
            final: true
        ) == .drop)
    }

    @Test("Strict Reply Lab reader fails closed on unreadable fields and never falls back")
    func strictReplyLabContextReader() {
        // Valid empty field at caret 0.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: false,
            selection: NSRange(location: 0, length: 0),
            readSubstring: { _ in nil }
        ) == "")

        // Valid readable text before caret.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: false,
            selection: NSRange(location: 11, length: 0),
            readSubstring: { range in
                range == NSRange(location: 0, length: 11) ? "Sounds good" : nil
            }
        ) == "Sounds good")

        // Secure Input -> nil.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: true,
            selection: NSRange(location: 5, length: 0),
            readSubstring: { _ in "hello" }
        ) == nil)

        // No caret (NSNotFound) -> nil.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: false,
            selection: NSRange(location: NSNotFound, length: 0),
            readSubstring: { _ in "hello" }
        ) == nil)

        // Non-empty selection -> nil.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: false,
            selection: NSRange(location: 5, length: 3),
            readSubstring: { _ in "hello" }
        ) == nil)

        // attributedSubstring returns nil for caret > 0 -> nil.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: false,
            selection: NSRange(location: 10, length: 0),
            readSubstring: { _ in nil }
        ) == nil)

        // Caret > 0 with empty string returned -> nil.
        #expect(GhostInputController.readableReplyLabContext(
            isSecureInput: false,
            selection: NSRange(location: 10, length: 0),
            readSubstring: { _ in "" }
        ) == nil)
    }

    @Test("Active cloud reply field matching compares bundle and generation, and owner-switch ignores nil resets")
    func activeCloudReplyFieldMatching() {
        #expect(GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            replyFieldGeneration: 3,
            currentBundle: "com.example.chat",
            currentFieldGeneration: 3
        ))
        // A field generation bump (e.g. commitComposition, activateServer, content reset) fails closed.
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            replyFieldGeneration: 3,
            currentBundle: "com.example.chat",
            currentFieldGeneration: 4
        ))
        // Different app bundle fails closed.
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            replyFieldGeneration: 3,
            currentBundle: "com.apple.Notes",
            currentFieldGeneration: 3
        ))
        // Empty bundle fails closed.
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "",
            replyFieldGeneration: 3,
            currentBundle: "",
            currentFieldGeneration: 3
        ))

        // Real same-client fallback owner switch requires BOTH owners non-nil and differing.
        let ownerA = GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 24)
        let ownerB = GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 0)
        #expect(GhostInputController.isRealFallbackOwnerSwitch(previous: ownerA, current: ownerB))
        #expect(!GhostInputController.isRealFallbackOwnerSwitch(previous: ownerA, current: ownerA))
        #expect(!GhostInputController.isRealFallbackOwnerSwitch(previous: nil, current: ownerB))
        #expect(!GhostInputController.isRealFallbackOwnerSwitch(previous: ownerA, current: nil))
        #expect(!GhostInputController.isRealFallbackOwnerSwitch(previous: nil, current: nil))

        // Insert-settle caret lag only matches lagging carets in the same field,
        // never a real same-app switch to an unrelated caret (such as caret 0).
        let chrome = "com.google.Chrome"
        #expect(GhostInputController.isInstructedReplyInsertSettleCaretLag(
            previous: GhostInputController.FallbackOwner(bundle: chrome, caret: 53),
            current: GhostInputController.FallbackOwner(bundle: chrome, caret: 52),
            pendingBundle: chrome,
            spinnerStartLocation: 52,
            expectedSettledCaret: 49
        ))
        #expect(GhostInputController.isInstructedReplyInsertSettleCaretLag(
            previous: GhostInputController.FallbackOwner(bundle: chrome, caret: 53),
            current: GhostInputController.FallbackOwner(bundle: chrome, caret: 49),
            pendingBundle: chrome,
            spinnerStartLocation: 52,
            expectedSettledCaret: 49
        ))
        #expect(GhostInputController.isInstructedReplyInsertSettleCaretLag(
            previous: GhostInputController.FallbackOwner(bundle: chrome, caret: 55),
            current: GhostInputController.FallbackOwner(bundle: chrome, caret: 53),
            pendingBundle: chrome,
            spinnerStartLocation: 52,
            expectedSettledCaret: 49
        ))
        #expect(!GhostInputController.isInstructedReplyInsertSettleCaretLag(
            previous: GhostInputController.FallbackOwner(bundle: chrome, caret: 53),
            current: GhostInputController.FallbackOwner(bundle: chrome, caret: 0),
            pendingBundle: chrome,
            spinnerStartLocation: 52,
            expectedSettledCaret: 49
        ))
        #expect(!GhostInputController.isInstructedReplyInsertSettleCaretLag(
            previous: GhostInputController.FallbackOwner(bundle: chrome, caret: 53),
            current: GhostInputController.FallbackOwner(bundle: chrome, caret: 200),
            pendingBundle: chrome,
            spinnerStartLocation: 52,
            expectedSettledCaret: 49
        ))
        #expect(!GhostInputController.isInstructedReplyInsertSettleCaretLag(
            previous: GhostInputController.FallbackOwner(bundle: chrome, caret: 53),
            current: GhostInputController.FallbackOwner(bundle: "com.apple.Notes", caret: 52),
            pendingBundle: chrome,
            spinnerStartLocation: 52,
            expectedSettledCaret: 49
        ))
    }

    @Test("ServedInteractionPolicy adopts replyLabEnabled (defaulting off for older apps) and gates outcome reporting")
    func replyLabEnabledAdoptionAndOutcomeGate() throws {
        var served = ServedInteractionPolicy(default: .conservative)
        #expect(!served.replyLabEnabled)

        // Older app omitting `replyLabEnabled` keeps it off.
        let legacyJSON = #"{"outcome":"recorded","cloudPauseEnabled":true}"#
        let legacyResponse = try JSONDecoder().decode(GhostBrainResponse.self, from: Data(legacyJSON.utf8))
        #expect(legacyResponse.replyLabEnabled == nil)
        served.adopt(legacyResponse)
        #expect(served.cloudPauseEnabled)
        #expect(!served.replyLabEnabled)

        // App explicitly advertising Reply Lab ON enables it; OFF turns it back off.
        served.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true, replyLabEnabled: true))
        #expect(served.replyLabEnabled)
        served.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true, replyLabEnabled: false))
        #expect(!served.replyLabEnabled)

        #expect(GhostInputController.shouldReportCloudReplyOutcome(replyLabEnabled: true, isSecureInput: false))
        #expect(!GhostInputController.shouldReportCloudReplyOutcome(replyLabEnabled: false, isSecureInput: false))
        #expect(!GhostInputController.shouldReportCloudReplyOutcome(replyLabEnabled: true, isSecureInput: true))
    }
}

/// Serializes all suites that mutate process-wide IME singletons
/// (`ServedConfiguration`, `GhostOutcomeLedger`, `GhostInputController.cadence`,
/// `GhostStats`, and `PersonalHistoryCapture.shared`) so tests never race
/// across `await` suspension points under full-suite concurrency.
@Suite("Ghost input controller shared state", .serialized)
enum GhostInputControllerSharedStateSuites {}

extension GhostInputControllerSharedStateSuites {
@Suite("Ghost input controller Reply Lab lifecycle", .serialized)
@MainActor
struct GhostInputControllerReplyLabLifecycleTests {
    private func withReplyLabEnabled(_ enabled: Bool, body: () throws -> Void) rethrows {
        ServedConfiguration.adopt(
            GhostBrainResponse.recorded.stamped(
                cloudPauseEnabled: true,
                replyLabEnabled: enabled
            )
        )
        defer {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(
                    cloudPauseEnabled: false,
                    replyLabEnabled: false
                )
            )
        }
        try body()
    }

    @Test("Accept, Backspace, type, then Return still yields .sent and present overwrites stale fallbackOwner")
    func editAfterPresentStillAttributesSent() {
        withReplyLabEnabled(true) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }

            let chatClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )

            // Seed a stale non-nil fallbackOwner from an earlier caret position.
            let staleClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 42, length: 0),
                text: String(repeating: "x", count: 42)
            )
            controller.seedFallbackOwnerOnFocus(client: staleClient)
            #expect(controller.fallbackOwnerForTesting == GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 42))

            // Presenting a new reply updates fallbackOwner from the live field (caret 0).
            let replyID = UUID().uuidString
            let response = GhostBrainResponse.suggestion(
                "Sounds good",
                register: .chat,
                source: .cloudPause
            ).stamped(opportunityID: replyID, reason: .shown, generated: true)
            controller.finalizeCloudReplyPresentation(
                isVisible: true,
                result: response,
                expectedReplyID: replyID,
                field: GhostInputController.FieldSnapshot(
                    selection: NSRange(location: 0, length: 0),
                    bundleIdentifier: "com.example.chat"
                )
            )
            #expect(controller.activeCloudReplyIDForTesting == replyID)
            #expect(controller.fallbackOwnerForTesting == GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 0))
            #expect(events.map(\.kind) == [.shown])

            // Simulate accept ("Sounds good", advancing fallbackOwner to caret 11),
            // Backspace (keyCode 51 resets fallbackOwner to nil),
            // then typing "!" -> "Sounds goo!".
            chatClient.setText("Sounds good")
            controller.appendFallbackForTesting("Sounds good", client: chatClient)
            #expect(controller.fallbackOwnerForTesting == GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 11))
            if let backspaceEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: "\u{7F}",
                charactersIgnoringModifiers: "\u{7F}",
                isARepeat: false,
                keyCode: 51
            ) {
                _ = controller.handle(backspaceEvent, client: chatClient)
            }
            #expect(controller.fallbackOwnerForTesting == nil)
            #expect(controller.activeCloudReplyIDForTesting == replyID)
            chatClient.setText("Sounds goo")

            // Next printable keystroke sees previous fallbackOwner == nil -> must NOT clear activeCloudReply.
            if let bangEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: "!",
                charactersIgnoringModifiers: "!",
                isARepeat: false,
                keyCode: 18
            ) {
                _ = controller.handle(bangEvent, client: chatClient)
            }
            #expect(controller.activeCloudReplyIDForTesting == replyID)

            // Plain Return captures strict snapshot and schedules pending send.
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)

            // Host fires commitComposition and clears the field after send:
            // commitComposition must NOT wipe pendingReplyLabSend.
            controller.commitComposition(chatClient)
            #expect(controller.activeCloudReplyIDForTesting == nil)
            #expect(controller.hasPendingReplyLabSendForTesting)

            chatClient.setText("")
            controller.resolvePendingReplyLabSendForTesting(client: chatClient, final: false)
            #expect(!controller.hasPendingReplyLabSendForTesting)
            #expect(events.last(where: { $0.kind != .message })?.kind == .sent)
            #expect(events.last(where: { $0.kind != .message })?.replyID == replyID)
            #expect(events.last(where: { $0.kind != .message })?.sentText == "Sounds goo!")
        }
    }

    @Test("Every confirmed plain-Return send becomes one .message with its app, even with no suggestion shown")
    func plainSendBecomesMessage() {
        withReplyLabEnabled(true) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            let chatClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )
            chatClient.setText("see you at 6")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)
            #expect(controller.pendingReplyLabSendReplyIDForTesting == nil)
            chatClient.setText("")
            controller.resolvePendingReplyLabSendForTesting(client: chatClient, final: false)
            #expect(events.count == 1)
            let message = events.first
            #expect(message?.kind == .message)
            #expect(message?.app == "com.example.chat")
            #expect(message?.sentText == "see you at 6")
            #expect(message?.linkedReplyIDs == [])
            #expect(message?.isValid == true)

            // A newline that does not clear the field is not a send.
            chatClient.setText("line one")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            chatClient.setText("line one\n")
            controller.resolvePendingReplyLabSendForTesting(client: chatClient, final: true)
            #expect(events.count == 1)
        }
    }

    @Test("With Reply Lab off, a send records nothing")
    func plainSendOffRecordsNothing() {
        withReplyLabEnabled(false) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            let chatClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )
            chatClient.setText("see you at 6")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            #expect(!controller.hasPendingReplyLabSendForTesting)
            #expect(events.isEmpty)
        }
    }

    @Test("Bundle change and generation bumps do not attribute; pending send survives content reset and failed present but cancels on deactivateServer and bundle change")
    func boundaryAndPendingSendCancellationRules() {
        withReplyLabEnabled(true) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }

            let chatClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )
            let notesClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 5, length: 0),
                text: "draft"
            )

            func presentReply() -> String {
                let id = UUID().uuidString
                let response = GhostBrainResponse.suggestion(
                    "Sounds good",
                    register: .chat,
                    source: .cloudPause
                ).stamped(opportunityID: id, reason: .shown, generated: true)
                controller.finalizeCloudReplyPresentation(
                    isVisible: true,
                    result: response,
                    expectedReplyID: id,
                    field: GhostInputController.FieldSnapshot(
                        selection: chatClient.selection,
                        bundleIdentifier: "com.example.chat"
                    )
                )
                return id
            }

            // 1. Content reset bumps generation and clears activeCloudReply -> Return does not attribute.
            _ = presentReply()
            let genBeforeReset = controller.replyLabFieldGenerationForTesting
            controller.noteContentResetForTesting()
            #expect(controller.replyLabFieldGenerationForTesting != genBeforeReset)
            #expect(controller.activeCloudReplyIDForTesting == nil)
            chatClient.setText("different thread")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            // v2: the send is still a `.message` candidate, just unattributed.
            #expect(controller.hasPendingReplyLabSendForTesting)
            #expect(controller.pendingReplyLabSendReplyIDForTesting == nil)

            // 2. Genuine bundle change at Return clears activeCloudReply and does not attribute.
            _ = presentReply()
            controller.noteCommitKeyForTesting(notesClient, sends: true)
            #expect(controller.activeCloudReplyIDForTesting == nil)
            #expect(controller.pendingReplyLabSendReplyIDForTesting == nil)

            // 3. Pending send survives content reset and failed present, then sends on clear.
            let pendingID = presentReply()
            chatClient.setText("On my way")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)
            controller.noteContentResetForTesting()
            #expect(controller.hasPendingReplyLabSendForTesting)
            controller.finalizeCloudReplyPresentation(
                isVisible: false,
                result: .silence,
                expectedReplyID: UUID().uuidString,
                field: GhostInputController.FieldSnapshot(
                    selection: chatClient.selection,
                    bundleIdentifier: "com.example.chat"
                )
            )
            #expect(controller.hasPendingReplyLabSendForTesting)
            chatClient.setText("")
            controller.resolvePendingReplyLabSendForTesting(client: chatClient, final: false)
            #expect(events.last(where: { $0.kind != .message })?.kind == .sent)
            #expect(events.last(where: { $0.kind != .message })?.replyID == pendingID)
            #expect(events.last(where: { $0.kind != .message })?.sentText == "On my way")
            #expect(events.last(where: { $0.kind != .message })?.fieldSessionIdentifier == nil)
            let messageEvent = events.last(where: { $0.kind == .message })
            #expect(messageEvent?.fieldSessionIdentifier == controller.suggestionSessionIdentifierForTesting)
            #expect(messageEvent?.fieldSessionIdentifier.flatMap(UUID.init(uuidString:)) != nil)

            // 4. deactivateServer cancels pending send.
            _ = presentReply()
            chatClient.setText("See you soon")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)
            controller.handleDeactivateServer(client: chatClient)
            #expect(!controller.hasPendingReplyLabSendForTesting)

            // 5. Bundle change cancels pending send.
            _ = presentReply()
            chatClient.setText("See you at 5")
            controller.noteCommitKeyForTesting(chatClient, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)
            controller.resolvePendingReplyLabSendForTesting(client: notesClient, final: false)
            #expect(!controller.hasPendingReplyLabSendForTesting)

            // 6. Real non-nil -> different non-nil fallbackOwner switch in the same app bumps
            //    replyLabFieldGeneration and clears activeCloudReply.
            chatClient.setText("Sounds good")
            _ = presentReply()
            let genBeforeSameAppSwitch = controller.replyLabFieldGenerationForTesting
            #expect(controller.activeCloudReplyIDForTesting != nil)
            #expect(controller.fallbackOwnerForTesting == GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 11))
            let otherFieldSameApp = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )
            if let keyEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: 0
            ) {
                _ = controller.handle(keyEvent, client: otherFieldSameApp)
            }
            #expect(controller.replyLabFieldGenerationForTesting != genBeforeSameAppSwitch)
            #expect(controller.activeCloudReplyIDForTesting == nil)
        }
    }

    @Test("Unreadable fields skip Return snapshot and drop pending sends after unreadable final re-read")
    func unreadableFieldDoesNotFabricateSent() {
        withReplyLabEnabled(true) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }

            let replyID = UUID().uuidString
            let response = GhostBrainResponse.suggestion(
                "Sounds good",
                register: .chat,
                source: .cloudPause
            ).stamped(opportunityID: replyID, reason: .shown, generated: true)
            controller.finalizeCloudReplyPresentation(
                isVisible: true,
                result: response,
                expectedReplyID: replyID,
                field: GhostInputController.FieldSnapshot(
                    selection: NSRange(location: 0, length: 0),
                    bundleIdentifier: "com.example.chat"
                )
            )

            // Unreadable at Return (caret > 0, attributedSubstring nil) -> no pending send.
            let unreadableClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 11, length: 0),
                text: nil
            )
            controller.noteCommitKeyForTesting(unreadableClient, sends: true)
            #expect(!controller.hasPendingReplyLabSendForTesting)

            // Readable at Return, then unreadable at intermediate re-read (waits) and final re-read (drops).
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: "Sounds good"
            )
            controller.noteCommitKeyForTesting(client, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)

            client.text = nil
            client.selection = NSRange(location: 11, length: 0)
            controller.resolvePendingReplyLabSendForTesting(client: client, final: false)
            #expect(controller.hasPendingReplyLabSendForTesting)

            controller.resolvePendingReplyLabSendForTesting(client: client, final: true)
            #expect(!controller.hasPendingReplyLabSendForTesting)
            #expect(!events.contains(where: { $0.kind == .sent }))
        }
    }

    @Test("When Reply Lab is off, controller sets no activeCloudReply and makes zero Reply Lab host queries at Return")
    func replyLabOffDoesZeroWorkAndZeroHostQueries() {
        withReplyLabEnabled(false) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }

            let replyID = UUID().uuidString
            let response = GhostBrainResponse.suggestion(
                "Sounds good",
                register: .chat,
                source: .cloudPause
            ).stamped(opportunityID: replyID, reason: .shown, generated: true)
            controller.finalizeCloudReplyPresentation(
                isVisible: true,
                result: response,
                expectedReplyID: replyID,
                field: GhostInputController.FieldSnapshot(
                    selection: NSRange(location: 0, length: 0),
                    bundleIdentifier: "com.example.chat"
                )
            )
            #expect(controller.activeCloudReplyIDForTesting == nil)
            #expect(events.isEmpty)

            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: "Sounds good"
            )
            client.resetCallCounts()
            controller.noteCommitKeyForTesting(client, sends: true)
            #expect(client.selectedRangeCalls == 0)
            #expect(client.bundleIdentifierCalls == 0)
            #expect(client.attributedSubstringCalls == 0)
            #expect(!controller.hasPendingReplyLabSendForTesting)
            #expect(events.isEmpty)
        }
    }

    @Test("Local reply tracking requires matching echoed opportunityID and clears activeLocalReply on excluded fields")
    func localReplyTrackingRequiresMatchingEchoedOpportunityIDAndClearsOnExcludedField() {
        withReplyLabEnabled(true) {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }

            let opportunityID = UUID()
            let echoedResponse = GhostBrainResponse.suggestion(
                "sounds good",
                register: .chat,
                source: .baseModel
            ).stamped(opportunityID: opportunityID.uuidString, reason: .shown, generated: true)
            #expect(GhostDecisionReceipt(echoedResponse).opportunityID == opportunityID.uuidString)
            #expect(GhostDecisionReceipt.none.opportunityID == nil)

            // Matching echoed opportunityID tracks activeLocalReply and reports .shown.
            controller.noteReplyLabLocalShown(
                answeredID: opportunityID,
                echoedOpportunityID: opportunityID.uuidString,
                source: .baseModel
            )
            #expect(controller.activeLocalReplyIDForTesting == opportunityID.uuidString)
            #expect(events.map(\.kind) == [.shown])
            #expect(events.first?.replyID == opportunityID.uuidString)

            // Missing echoed opportunityID (e.g. speculative chained prefetch or dictionary guess) clears activeLocalReply.
            controller.noteReplyLabLocalShown(
                answeredID: UUID(),
                echoedOpportunityID: nil,
                source: .baseModel
            )
            #expect(controller.activeLocalReplyIDForTesting == nil)
            #expect(events.count == 1)

            // Re-establish a tracked local reply, then verify mismatched echoed ID clears it.
            controller.noteReplyLabLocalShown(
                answeredID: opportunityID,
                echoedOpportunityID: opportunityID.uuidString,
                source: .baseModel
            )
            #expect(controller.activeLocalReplyIDForTesting == opportunityID.uuidString)
            controller.noteReplyLabLocalShown(
                answeredID: opportunityID,
                echoedOpportunityID: UUID().uuidString,
                source: .baseModel
            )
            #expect(controller.activeLocalReplyIDForTesting == nil)
            #expect(events.count == 2)

            // Re-establish a tracked local reply, then verify outcome-excluded field clears it before returning.
            controller.noteReplyLabLocalShown(
                answeredID: opportunityID,
                echoedOpportunityID: opportunityID.uuidString,
                source: .baseModel
            )
            #expect(controller.activeLocalReplyIDForTesting == opportunityID.uuidString)
            let excludedClient = FakeIMKTextInputClient(
                bundleIdentifier: "com.1password.1password",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )
            controller.recordOutcomeShownForTesting(excludedClient)
            #expect(controller.activeLocalReplyIDForTesting == nil)
            #expect(events.count == 3)
        }
    }
}
}

private final class FakeIMKTextInputClient: NSObject, IMKTextInput {
    let clientBundleIdentifier: String
    var selection: NSRange
    var text: String?
    private(set) var selectedRangeCalls = 0
    private(set) var bundleIdentifierCalls = 0
    private(set) var attributedSubstringCalls = 0
    private(set) var attributesCalls = 0
    /// Every `setMarkedText` string and `insertText` string, in order.
    private(set) var setMarkedTextCalls: [String] = []
    private(set) var insertTextCalls: [String] = []
    /// Both kinds of call in one ordered log ("mark:…" / "insert:…").
    private(set) var hostCalls: [String] = []
    /// NSTextView semantics: marked text lives INSIDE `text` at `activeMarkedRange`.
    private var activeMarkedRange = NSRange(location: NSNotFound, length: 0)
    private var activeMarkedText = ""
    /// The marked text the host currently shows, if any.
    var markedText: String { activeMarkedText }
    /// A Chromium-style host applies `insertText` later; `settle()` applies it.
    var appliesInsertsImmediately = true
    private var pendingInserts: [(text: String, replacementRange: NSRange)] = []
    /// Optional hook run immediately after an `insertText` mutates `text`
    /// (for simulating hosts that re-commit a trailing spinner after insert).
    var afterInsertTextHook: ((FakeIMKTextInputClient, String, NSRange) -> Void)?
    /// The `replacementRange` of every `setMarkedText` / `insertText` call.
    private(set) var setMarkedTextReplacementRanges: [NSRange] = []
    private(set) var setMarkedTextSelectionRanges: [NSRange] = []
    private(set) var insertTextReplacementRanges: [NSRange] = []
    /// A host that ignores `setMarkedText`'s / `insertText`'s `replacementRange`.
    var honorsReplacementRange = true
    /// A Chromium/Electron-like host whose `attributedSubstring` and
    /// `selectedRange` reads return a cached pre-mutation snapshot until
    /// `settle()` refreshes the snapshot, while `markedRange()` is browser-side
    /// and synchronous and mutations apply to the live document.
    var readsLagMutations = false {
        didSet {
            if readsLagMutations {
                cachedText = text
                cachedSelection = selection
            } else {
                cachedText = nil
                cachedSelection = nil
            }
        }
    }
    private var cachedText: String?
    private var cachedSelection: NSRange?
    /// A host that clamps an out-of-range `replacementRange` end to `doc.length`
    /// (like Chromium's range clamping) instead of falling back to inserting at caret.
    var clampOutOfRangeReplacement = false
    /// A host that commits marked text into the document when `setMarkedText("")`
    /// arrives while marked text is active.
    var commitsMarkedTextOnClear = false
    /// Attributes from the most recent `setMarkedText` NSAttributedString call.
    private(set) var lastSetMarkedTextAttributes: [NSAttributedString.Key: Any]?
    /// A Chromium-style async host applies `setMarkedText` later;
    /// `settleMarkedText()` applies it.
    var appliesMarkedTextImmediately = true
    private var pendingMarkedText: (marked: String, selectionRange: NSRange, replacementRange: NSRange)?
    /// Optional override for `markedRange()` to simulate misreporting hosts.
    var markedRangeOverride: NSRange?
    /// Optional override for `attributedSubstring(from:)` to simulate offset misreports.
    var attributedSubstringOverride: ((NSRange) -> String?)?

    private func validRange(_ range: NSRange) -> NSRange? {
        guard range.location != NSNotFound, range.length != NSNotFound,
              range.location >= 0, range.length >= 0,
              let text else { return nil }
        let length = (text as NSString).length
        if NSMaxRange(range) <= length { return range }
        if clampOutOfRangeReplacement, range.location <= length {
            return NSRange(location: range.location, length: length - range.location)
        }
        return nil
    }

    /// Returns `activeMarkedRange` only when it is still live inside `text`
    /// and matches `activeMarkedText` (so tests that directly overwrite
    /// `client.text` never trigger an out-of-bounds removal).
    private func liveMarkedRange() -> NSRange? {
        guard activeMarkedRange.location != NSNotFound,
              !activeMarkedText.isEmpty,
              let current = text else { return nil }
        let ns = current as NSString
        guard NSMaxRange(activeMarkedRange) <= ns.length,
              ns.substring(with: activeMarkedRange) == activeMarkedText else {
            return nil
        }
        return activeMarkedRange
    }

    init(bundleIdentifier: String, selection: NSRange, text: String? = nil) {
        self.clientBundleIdentifier = bundleIdentifier
        self.text = text
        if let text, selection.location == 0, selection.length == 0, !text.isEmpty {
            self.selection = NSRange(location: text.utf16.count, length: 0)
        } else {
            self.selection = selection
        }
    }

    func setText(_ newText: String, caret: Int? = nil) {
        activeMarkedRange = NSRange(location: NSNotFound, length: 0)
        activeMarkedText = ""
        text = newText
        selection = NSRange(location: caret ?? newText.utf16.count, length: 0)
        if readsLagMutations {
            cachedText = text
            cachedSelection = selection
        }
    }

    func resetCallCounts() {
        selectedRangeCalls = 0
        bundleIdentifierCalls = 0
        attributedSubstringCalls = 0
        attributesCalls = 0
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        guard let inserted = (string as? String) ?? (string as? NSAttributedString)?.string else { return }
        insertTextCalls.append(inserted)
        insertTextReplacementRanges.append(replacementRange)
        hostCalls.append("insert:\(inserted)")
        if appliesInsertsImmediately {
            applyInsert(inserted, replacementRange: replacementRange, preserveLaterMarkedRange: false)
        } else {
            pendingInserts.append((inserted, replacementRange))
        }
    }

    private func applyInsert(
        _ inserted: String,
        replacementRange: NSRange,
        preserveLaterMarkedRange: Bool
    ) {
        if honorsReplacementRange, let range = validRange(replacementRange), let current = text {
            // NSTextView semantics: marked text lives INSIDE `text`. An
            // `insertText` with an explicit `replacementRange` replaces only
            // that range and commits any uncovered marked text in place.
            activeMarkedRange = NSRange(location: NSNotFound, length: 0)
            activeMarkedText = ""
            let replaced = (current as NSString).replacingCharacters(in: range, with: inserted)
            text = replaced
            selection = NSRange(location: range.location + inserted.utf16.count, length: 0)
            afterInsertTextHook?(self, inserted, replacementRange)
            return
        }
        if !preserveLaterMarkedRange, let mark = liveMarkedRange(), let current = text {
            // `insertText` with unset (or ignored) `replacementRange` replaces
            // the active marked text in place.
            activeMarkedRange = NSRange(location: NSNotFound, length: 0)
            activeMarkedText = ""
            text = (current as NSString).replacingCharacters(in: mark, with: inserted)
            selection = NSRange(location: mark.location + inserted.utf16.count, length: 0)
            afterInsertTextHook?(self, inserted, replacementRange)
            return
        }
        if let current = text {
            let ns = current as NSString
            let loc = selection.location == NSNotFound ? ns.length : min(max(0, selection.location), ns.length)
            let len = selection.location == NSNotFound ? 0 : min(max(0, selection.length), ns.length - loc)
            let targetRange = NSRange(location: loc, length: len)
            text = ns.replacingCharacters(in: targetRange, with: inserted)
            let delta = inserted.utf16.count - len
            selection = NSRange(location: loc + inserted.utf16.count, length: 0)
            if preserveLaterMarkedRange,
               activeMarkedRange.location != NSNotFound,
               activeMarkedRange.location >= loc {
                activeMarkedRange.location += delta
            } else if !preserveLaterMarkedRange {
                activeMarkedRange = NSRange(location: NSNotFound, length: 0)
                activeMarkedText = ""
            }
            afterInsertTextHook?(self, inserted, replacementRange)
        }
    }

    func settle() {
        let inserts = pendingInserts
        pendingInserts = []
        for entry in inserts {
            applyInsert(entry.text, replacementRange: entry.replacementRange, preserveLaterMarkedRange: true)
        }
        if readsLagMutations {
            cachedText = text
            cachedSelection = selection
        }
    }

    /// The host finalizes its marked text into real text in place, the way a
    /// click outside the composition or `unmarkText()` does in NSTextView.
    func simulateHostUnmark(keepCaretBeforeSpinner: Bool = false) {
        let mark = liveMarkedRange()
        activeMarkedRange = NSRange(location: NSNotFound, length: 0)
        activeMarkedText = ""
        if let mark {
            selection = NSRange(
                location: keepCaretBeforeSpinner ? mark.location : NSMaxRange(mark),
                length: 0
            )
        }
        if readsLagMutations {
            cachedText = text
            cachedSelection = selection
        }
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        if let attributed = string as? NSAttributedString, attributed.length > 0 {
            lastSetMarkedTextAttributes = attributed.attributes(at: 0, effectiveRange: nil)
        }
        let marked = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        setMarkedTextCalls.append(marked)
        setMarkedTextSelectionRanges.append(selectionRange)
        setMarkedTextReplacementRanges.append(replacementRange)
        hostCalls.append("mark:\(marked)")
        if !appliesMarkedTextImmediately {
            pendingMarkedText = (marked, selectionRange, replacementRange)
            return
        }
        if commitsMarkedTextOnClear, marked.isEmpty, liveMarkedRange() != nil {
            simulateHostUnmark()
            return
        }
        applyMarkedText(marked, selectionRange: selectionRange, replacementRange: replacementRange)
        // Like IMKit, the host can deliver the next key while a synchronous
        // `setMarkedText` call is still in flight.
        if let hook = duringSetMarkedTextHook {
            duringSetMarkedTextHook = nil
            hook(self, marked)
        }
    }
    /// One-shot hook run inside `setMarkedText`, after the mark applies.
    var duringSetMarkedTextHook: ((FakeIMKTextInputClient, String) -> Void)?

    private func applyMarkedText(_ marked: String, selectionRange: NSRange, replacementRange: NSRange) {
        guard let current = text else {
            activeMarkedRange = NSRange(location: NSNotFound, length: 0)
            activeMarkedText = marked
            return
        }
        let ns = current as NSString
        let targetRange: NSRange
        if honorsReplacementRange, let range = validRange(replacementRange) {
            targetRange = range
        } else if let mark = liveMarkedRange() {
            targetRange = mark
        } else if activeMarkedRange.location != NSNotFound {
            // `text` was overwritten directly by a test while marked text was
            // active; clearing marked text must not corrupt the new text.
            if marked.isEmpty {
                activeMarkedRange = NSRange(location: NSNotFound, length: 0)
                activeMarkedText = ""
                return
            }
            let loc = selection.location == NSNotFound ? ns.length : min(max(0, selection.location), ns.length)
            let len = selection.location == NSNotFound ? 0 : min(max(0, selection.length), ns.length - loc)
            targetRange = NSRange(location: loc, length: len)
        } else {
            let loc = selection.location == NSNotFound ? ns.length : min(max(0, selection.location), ns.length)
            let len = selection.location == NSNotFound ? 0 : min(max(0, selection.length), ns.length - loc)
            targetRange = NSRange(location: loc, length: len)
        }
        text = ns.replacingCharacters(in: targetRange, with: marked)
        if marked.isEmpty {
            activeMarkedRange = NSRange(location: NSNotFound, length: 0)
            activeMarkedText = ""
            selection = NSRange(location: targetRange.location, length: 0)
        } else {
            activeMarkedRange = NSRange(location: targetRange.location, length: marked.utf16.count)
            activeMarkedText = marked
            let selLoc = selectionRange.location == NSNotFound
                ? marked.utf16.count
                : min(max(0, selectionRange.location), marked.utf16.count)
            let selLen = selectionRange.location == NSNotFound
                ? 0
                : min(max(0, selectionRange.length), marked.utf16.count - selLoc)
            selection = NSRange(location: targetRange.location + selLoc, length: selLen)
        }
    }

    func settleMarkedText() {
        guard let pending = pendingMarkedText else { return }
        pendingMarkedText = nil
        applyMarkedText(
            pending.marked,
            selectionRange: pending.selectionRange,
            replacementRange: pending.replacementRange
        )
    }

    func selectedRange() -> NSRange {
        selectedRangeCalls += 1
        if readsLagMutations, let cachedSelection {
            return cachedSelection
        }
        return selection
    }

    func markedRange() -> NSRange {
        if let markedRangeOverride { return markedRangeOverride }
        return activeMarkedRange
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        attributedSubstringCalls += 1
        if let attributedSubstringOverride {
            return attributedSubstringOverride(range).map(NSAttributedString.init(string:))
        }
        let readableText = readsLagMutations ? cachedText : text
        guard let readableText else { return nil }
        let ns = readableText as NSString
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              NSMaxRange(range) <= ns.length else {
            return nil
        }
        return NSAttributedString(string: ns.substring(with: range))
    }
    func length() -> Int { (readsLagMutations ? cachedText : text)?.utf16.count ?? 0 }
    func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
    /// Where this host says one character is on screen, by its index in
    /// the field (`nil`: it does not say), and every index it was asked
    /// about.
    var characterRect: ((Int) -> NSRect)?
    private(set) var attributesIndexes: [Int] = []
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
        attributesCalls += 1
        attributesIndexes.append(index)
        if let characterRect, let lineRect { lineRect.pointee = characterRect(index) }
        return nil
    }
    func validAttributesForMarkedText() -> [Any]! { [] }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
    func selectMode(_ modeIdentifier: String!) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String! {
        bundleIdentifierCalls += 1
        return clientBundleIdentifier
    }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String! { "fake-client" }
    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { "" }
    /// Where this host says a character range is on screen (`.zero`: it
    /// does not say), and every range it was asked about.
    var firstRectResult: NSRect = .zero
    /// The range this host says its rectangle covers (`nil`: it leaves the
    /// range unset).
    var firstRectActualRange: NSRange?
    private(set) var firstRectRanges: [NSRange] = []
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect {
        firstRectRanges.append(aRange)
        if let firstRectActualRange, let actualRange { actualRange.pointee = firstRectActualRange }
        return firstRectResult
    }
}

/// Stands in for the drawn voice meter's window.
private final class VoiceMeterRecorder: VoiceMeterPresenting {
    private(set) var shown: [(rect: NSRect, loudness: Double)] = []
    private(set) var hides = 0
    private(set) var isVisible = false
    private(set) var owners: [String] = []
    func show(over rect: NSRect, loudness: Double, owner: String) {
        shown.append((rect, loudness))
        owners.append(owner)
        isVisible = true
    }
    func hide(owner: String) {
        hides += 1
        isVisible = false
    }
}

/// Runs `operation` with a bounded timeout so a broken wait records a test
/// failure instead of hanging the suite.
private func awaitWithTimeout<T: Sendable>(
    seconds: Double = 5,
    _ label: String,
    fallback: T,
    operation: @escaping @Sendable () async -> T
) async -> T {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        if let value = first {
            return value
        }
        Issue.record("Timed out waiting for \(label) after \(seconds)s")
        return fallback
    }
}

/// Deterministic sleep clock for controller tests: each `sleep(nanoseconds:)`
/// suspends until the test explicitly fires it (or the calling task cancels).
private final class ManualSleepClock: @unchecked Sendable {
    private struct Entry {
        let id: UUID
        let nanoseconds: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var recordedSleeps: [UInt64] = []
    private var sleepWaiters: [(id: UUID, predicate: @Sendable ([UInt64]) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

    func sleep(nanoseconds: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let waitersToResume: [CheckedContinuation<Void, Never>] = lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return []
                    }
                    entries.append(Entry(id: id, nanoseconds: nanoseconds, continuation: continuation))
                    recordedSleeps.append(nanoseconds)
                    let pendingDurations = entries.map(\.nanoseconds)
                    let ready = sleepWaiters.filter { $0.predicate(pendingDurations) }.map(\.continuation)
                    sleepWaiters.removeAll { $0.predicate(pendingDurations) }
                    return ready
                }
                waitersToResume.forEach { $0.resume() }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, Error>? = lock.withLock {
                guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
                return entries.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func waitForSleeps(count: Int, timeoutSeconds: Double = 5) async {
        await waitForPendingSleeps(
            label: "\(count) pending sleep(s)",
            timeoutSeconds: timeoutSeconds
        ) { $0.count >= count }
    }

    func waitForSleep(nanoseconds target: UInt64, timeoutSeconds: Double = 5) async {
        await waitForPendingSleeps(
            label: "pending sleep(\(target) ns)",
            timeoutSeconds: timeoutSeconds
        ) { $0.contains(target) }
    }

    private func waitForPendingSleeps(
        label: String,
        timeoutSeconds: Double,
        predicate: @escaping @Sendable ([UInt64]) -> Bool
    ) async {
        await awaitWithTimeout(seconds: timeoutSeconds, label, fallback: ()) {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let already: Bool = self.lock.withLock {
                        if Task.isCancelled || predicate(self.entries.map(\.nanoseconds)) { return true }
                        self.sleepWaiters.append((id, predicate, continuation))
                        return false
                    }
                    if already { continuation.resume() }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    guard let idx = self.sleepWaiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.sleepWaiters.remove(at: idx).continuation
                }
                cancelled?.resume()
            }
        }
    }

    @discardableResult
    func fireNext() -> UInt64? {
        let next: Entry? = lock.withLock {
            entries.isEmpty ? nil : entries.removeFirst()
        }
        next?.continuation.resume()
        return next?.nanoseconds
    }

    @discardableResult
    func fireFirst(where predicate: (UInt64) -> Bool) -> UInt64? {
        let match: Entry? = lock.withLock {
            guard let idx = entries.firstIndex(where: { predicate($0.nanoseconds) }) else { return nil }
            return entries.remove(at: idx)
        }
        match?.continuation.resume()
        return match?.nanoseconds
    }

    func fireAll() {
        let all: [Entry] = lock.withLock {
            let copy = entries
            entries.removeAll(keepingCapacity: true)
            return copy
        }
        all.forEach { $0.continuation.resume() }
    }

    var pendingCount: Int { lock.withLock { entries.count } }
    var allRecordedSleeps: [UInt64] { lock.withLock { recordedSleeps } }
}

/// Deterministic event counter/waiter for controller test callbacks.
private final class SignalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(id: UUID, target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func signal() {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            count += 1
            let matched = waiters.filter { count >= $0.target }.map(\.continuation)
            waiters.removeAll { count >= $0.target }
            return matched
        }
        ready.forEach { $0.resume() }
    }

    func wait(count target: Int = 1, timeoutSeconds: Double = 5) async {
        await awaitWithTimeout(seconds: timeoutSeconds, "signal(\(target))", fallback: ()) {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let already: Bool = self.lock.withLock {
                        if Task.isCancelled || self.count >= target { return true }
                        self.waiters.append((id, target, continuation))
                        return false
                    }
                    if already { continuation.resume() }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    guard let idx = self.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.waiters.remove(at: idx).continuation
                }
                cancelled?.resume()
            }
        }
    }

    var currentCount: Int { lock.withLock { count } }
}

/// Deterministic Personal History flush timer for controller tests: captures
/// scheduled flush work without any wall-clock sleep.
private final class ManualFlushScheduler: @unchecked Sendable {
    private struct Entry {
        let id: UUID
        let action: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var pending: [Entry] = []

    var scheduler: PersonalHistoryCapture.FlushScheduler {
        { [weak self] _, action in
            let id = UUID()
            self?.lock.withLock {
                self?.pending.append(Entry(id: id, action: action))
            }
            return { [weak self] in
                self?.lock.withLock {
                    self?.pending.removeAll { $0.id == id }
                }
            }
        }
    }

    var pendingCount: Int { lock.withLock { pending.count } }

    func fireAll() {
        let actions: [@Sendable () -> Void] = lock.withLock {
            let copy = pending.map(\.action)
            pending.removeAll(keepingCapacity: true)
            return copy
        }
        actions.forEach { $0() }
    }
}

/// Clicks never commit an unaccepted ghost, and type-through keeps a ghost
/// sticky while the writer's letters follow it.
extension GhostInputControllerSharedStateSuites {
@Suite("Ghost input controller clicks and type-through", .serialized)
@MainActor
struct GhostInputControllerClickAndTypeThroughTests {
    private func withReplyLab(_ body: () throws -> Void) rethrows {
        ServedConfiguration.adopt(
            GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true, replyLabEnabled: true)
        )
        defer {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: false)
            )
        }
        try body()
    }

    private func key(_ characters: String, keyCode: UInt16) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
    }

    private func mouseDown(_ type: NSEvent.EventType = .leftMouseDown) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )
    }

    private func presentCloudReply(
        _ text: String,
        controller: GhostInputController,
        client: FakeIMKTextInputClient
    ) -> String {
        controller.presentGhostForTesting(text, client: client, source: .cloudPause)
        let replyID = UUID().uuidString
        let response = GhostBrainResponse.suggestion(text, register: .chat, source: .cloudPause)
            .stamped(opportunityID: replyID, reason: .shown, generated: true)
        controller.finalizeCloudReplyPresentation(
            isVisible: true,
            result: response,
            expectedReplyID: replyID,
            field: GhostInputController.FieldSnapshot(
                selection: client.selection,
                bundleIdentifier: client.clientBundleIdentifier
            )
        )
        return replyID
    }

    @Test("The input method asks for key, modifier, and every mouse-down event")
    func recognizedEventsIncludeMouseDowns() {
        let mask = NSEvent.EventTypeMask(rawValue: UInt64(GhostInputController().recognizedEvents(nil)))
        #expect(mask.contains(.keyDown))
        #expect(mask.contains(.flagsChanged))
        #expect(mask.contains(.leftMouseDown))
        #expect(mask.contains(.rightMouseDown))
        #expect(mask.contains(.otherMouseDown))
        #expect(!mask.contains(.mouseMoved))
    }

    @Test("A click while a ghost is visible clears it without inserting, rejecting, or dropping a pending send")
    func clickClearsVisibleGhost() {
        withReplyLab {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            var closes: [GhostCloseReason] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            controller.onGhostClosedForTesting = { closes.append($0) }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: "Thanks for the update"
            )
            controller.noteCommitKeyForTesting(client, sends: true)
            #expect(controller.hasPendingReplyLabSendForTesting)
            let replyID = presentCloudReply(" talk soon", controller: controller, client: client)
            #expect(controller.isGhostVisibleForTesting)
            #expect(client.markedText == " talk soon")
            let generation = controller.replyLabFieldGenerationForTesting

            for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
                let event = mouseDown(type)!
                #expect(controller.handle(event, client: client) == false)
            }

            #expect(!controller.isGhostVisibleForTesting)
            #expect(client.markedText.isEmpty)
            #expect(client.setMarkedTextCalls.last == "")
            #expect(client.insertTextCalls.isEmpty)
            #expect(client.text == "Thanks for the update")
            #expect(!events.contains { $0.kind == .dismissed || $0.kind == .typedPast })
            #expect(controller.hasPendingReplyLabSendForTesting)
            #expect(controller.activeCloudReplyIDForTesting == replyID)
            #expect(controller.replyLabFieldGenerationForTesting == generation)
            #expect(controller.refractoryRejectStreakForTesting == 0)
            // Idempotent: the second and third mouse-downs found nothing to do.
            #expect(closes == [.click])
        }
    }

    @Test("The IMKit mouse-down callback clears the ghost and stops tracking")
    func mouseDownCallbackClearsGhost() {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "See you"
        )
        controller.presentGhostForTesting(" tomorrow", client: client)
        var keepTracking = ObjCBool(true)
        let handled = controller.mouseDown(
            onCharacterIndex: 2,
            coordinate: .zero,
            withModifier: 0,
            continueTracking: &keepTracking,
            client: client
        )
        #expect(handled == false)
        #expect(keepTracking.boolValue == false)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.markedText.isEmpty)
        #expect(client.insertTextCalls.isEmpty)
    }

    @Test("A click with no ghost touches nothing, and a buffered ghost is dropped")
    func clickWithNothingVisible() throws {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "Draft"
        )
        #expect(controller.handle(try #require(mouseDown()), client: client) == false)
        #expect(client.setMarkedTextCalls.isEmpty)
        #expect(client.insertTextCalls.isEmpty)

        controller.bufferRevealForTesting(" notes", client: client)
        #expect(controller.hasBufferedRevealForTesting)
        #expect(controller.handle(try #require(mouseDown()), client: client) == false)
        #expect(!controller.hasBufferedRevealForTesting)
        #expect(client.setMarkedTextCalls.isEmpty)
    }

    @Test("Tab and backtick after a click-clear insert nothing")
    func acceptKeysAfterClickInsertNothing() throws {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "Let me "
        )
        controller.presentGhostForTesting("check", client: client)
        _ = controller.handle(try #require(mouseDown()), client: client)
        #expect(controller.handle(try #require(key("\t", keyCode: 48)), client: client) == false)
        #expect(controller.handle(try #require(key("`", keyCode: 50)), client: client) == false)
        #expect(client.insertTextCalls.isEmpty)
        #expect(client.text == "Let me ")
    }

    @Test("Composition endings and clicks always clear marked text except when markedRange is NSNotFound with an active selection")
    func commitCompositionNeverInserts() {
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "I think "
        )
        controller.presentGhostForTesting("so", client: client)
        controller.commitComposition(client)
        #expect(client.insertTextCalls.isEmpty)
        #expect(client.markedText.isEmpty)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.text == "I think ")

        // Even when markedRange() reports NSNotFound (e.g. host misreports it),
        // commitComposition still clears marked text as long as selection.length == 0.
        controller.presentGhostForTesting("so", client: client)
        client.simulateHostUnmark()
        let markedCallsBeforeCommit = client.setMarkedTextCalls.count
        controller.commitComposition(client)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.setMarkedTextCalls.count == markedCallsBeforeCommit + 1)
        #expect(client.setMarkedTextCalls.last == "")
        #expect(client.insertTextCalls.isEmpty)
        #expect(closes == [.commitComposition, .commitComposition])

        // When markedRange is NSNotFound AND selection.length > 0, commitComposition
        // only resets internal state so clearing marked text cannot delete the selection.
        client.setText("I think so")
        controller.presentGhostForTesting(" now", client: client)
        client.simulateHostUnmark()
        client.selection = NSRange(location: 0, length: 4)
        let markedCallsBeforeSelectionCommit = client.setMarkedTextCalls.count
        controller.commitComposition(client)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.setMarkedTextCalls.count == markedCallsBeforeSelectionCommit)
        #expect(client.insertTextCalls.isEmpty)

        // Same selection guard for handleMouseDown.
        client.setText("I think so")
        controller.presentGhostForTesting(" now", client: client)
        client.simulateHostUnmark()
        client.selection = NSRange(location: 2, length: 5)
        let markedCallsBeforeSelectionClick = client.setMarkedTextCalls.count
        controller.handleMouseDown(client: client)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.setMarkedTextCalls.count == markedCallsBeforeSelectionClick)
        #expect(client.insertTextCalls.isEmpty)

        // Deactivation clears marked text when markedRange is NSNotFound and selection is empty.
        client.setText("I think so")
        controller.presentGhostForTesting(" again", client: client)
        client.simulateHostUnmark()
        let markedCallsBeforeDeactivate = client.setMarkedTextCalls.count
        controller.handleDeactivateServer(client: client)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.setMarkedTextCalls.count == markedCallsBeforeDeactivate + 1)
        #expect(client.setMarkedTextCalls.last == "")
        #expect(client.insertTextCalls.isEmpty)
        #expect(closes.last == .focusLost)
    }

    @Test("Allow-listed Apple NSTextView hosts type through with no blank frame and reuse cached style")
    func nativeTypeThroughHasNoBlankFrame() throws {
        #expect(GhostInputController.inlineTypeThroughBundleIdentifiers == [
            "com.apple.Notes",
            "com.apple.TextEdit",
        ])
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "I "
        )
        controller.clientOverrideForTesting = .client(client)
        controller.presentGhostForTesting("don\u{2019}t", client: client)
        #expect(client.hostCalls == ["mark:don\u{2019}t"])
        #expect(client.attributesCalls == 1)
        for (character, code) in [("D", UInt16(2)), ("o", 31), ("n", 45), ("'", 39)] {
            #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
        }
        #expect(client.hostCalls == [
            "mark:don\u{2019}t",
            "insert:D", "mark:on\u{2019}t",
            "insert:o", "mark:n\u{2019}t",
            "insert:n", "mark:\u{2019}t",
            "insert:'", "mark:t",
        ])
        #expect(client.attributesCalls == 1)
        #expect(controller.visibleGhostTextForTesting == "t")
        #expect(client.markedText == "t")
        #expect(client.text == "I Don't")

        // Typing the last character exhausts it: no typed-past, no refractory.
        #expect(controller.handle(try #require(key("t", keyCode: 17)), client: client))
        #expect(client.hostCalls.last == "insert:t")
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.markedText.isEmpty)
        #expect(client.text == "I Don't")
        #expect(closes == [.exhausted])
        #expect(controller.refractoryRejectStreakForTesting == 0)
    }

    @Test("Non-allow-listed hosts keep the hide-first type-through sequence while preserving cached style")
    func nonAllowListedNativeHostUsesHideFirstAndKeepsCachedStyle() throws {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "I "
        )
        controller.presentGhostForTesting("don\u{2019}t", client: client)
        #expect(client.attributesCalls == 1)
        #expect(controller.handle(try #require(key("D", keyCode: 2)), client: client))
        #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
        #expect(client.hostCalls == [
            "mark:don\u{2019}t",
            "mark:", "insert:D", "mark:on\u{2019}t",
            "mark:", "insert:o", "mark:n\u{2019}t",
        ])
        // Style is still cached across hide-first type-through keys.
        #expect(client.attributesCalls == 1)
    }

    @Test("A lagging calm host still applying earlier inserts keeps the ghost instead of reading as a mismatch")
    func laggingHostStillSettles() throws {
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.google.Chrome",
            selection: NSRange(location: 0, length: 0),
            text: "he"
        )
        controller.presentGhostForTesting("llo there", client: client)
        client.appliesInsertsImmediately = false
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        // The field still reads "he": the calm host has not applied the first key.
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        #expect(controller.isGhostVisibleForTesting)
        #expect(controller.visibleGhostTextForTesting == "o there")
        client.settle()
        #expect(client.text == "hello there")
        #expect(client.markedText == "o there")
        #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
        #expect(controller.visibleGhostTextForTesting == " there")
        #expect(closes.isEmpty)
    }

    @Test("On a native host, reverting to an earlier chain state is field drift, not settling")
    func nativeHostEarlierChainStateIsDrift() throws {
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "he"
        )
        controller.presentGhostForTesting("llo there", client: client)
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        #expect(client.text == "hello there")
        #expect(client.markedText == "lo there")
        #expect(controller.visibleGhostTextForTesting == "lo there")

        // A real edit back to the earlier chain state "he" on a native host must drift.
        client.setText("he")
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        #expect(!controller.isGhostVisibleForTesting)
        #expect(closes == [.fieldDrift])
    }

    @Test("A field drift hides the ghost without typed-past or refractory; a real mismatch reports both")
    func fieldDriftIsNotTypedPast() {
        withReplyLab {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            var closes: [GhostCloseReason] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            controller.onGhostClosedForTesting = { closes.append($0) }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: "Sounds "
            )
            _ = presentCloudReply("good to me", controller: controller, client: client)
            // The host rewrote the field (autocorrect) under the ghost.
            client.setText("Sound ")
            #expect(controller.handle(key("g", keyCode: 5)!, client: client))
            #expect(!controller.isGhostVisibleForTesting)
            #expect(closes == [.fieldDrift])
            #expect(!events.contains { $0.kind == .typedPast })
            #expect(controller.refractoryRejectStreakForTesting == 0)

            client.setText("Sounds ")
            _ = presentCloudReply("good to me", controller: controller, client: client)
            #expect(controller.handle(key("f", keyCode: 3)!, client: client))
            #expect(closes == [.fieldDrift, .firstCharMismatch])
            #expect(events.contains { $0.kind == .typedPast })
            #expect(controller.refractoryRejectStreakForTesting == 1)
        }
    }

    @Test("A buffered ghost the key agrees with is promoted, not discarded")
    func bufferedRevealIsPromoted() throws {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "Let me "
        )
        controller.bufferRevealForTesting("check that", client: client)
        #expect(controller.handle(try #require(key("c", keyCode: 8)), client: client))
        #expect(controller.isGhostVisibleForTesting)
        #expect(controller.visibleGhostTextForTesting == "heck that")
        #expect(!controller.hasBufferedRevealForTesting)
        #expect(client.hostCalls == ["insert:c", "mark:heck that"])
    }

    @Test("Chromium hosts get a click monitor only while a ghost is visible")
    func chromiumClickMonitorIsScoped() {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.google.Chrome",
            selection: NSRange(location: 0, length: 0),
            text: "Meeting at "
        )
        #expect(!controller.hasClickMonitorForTesting)
        controller.presentGhostForTesting("noon", client: client)
        #expect(controller.hasClickMonitorForTesting)
        controller.handleMouseDown(client: client)
        #expect(!controller.hasClickMonitorForTesting)
        controller.presentGhostForTesting("noon", client: client)
        #expect(controller.hasClickMonitorForTesting)
        controller.handleDeactivateServer(client: client)
        #expect(!controller.hasClickMonitorForTesting)
        // Calm hosts keep the hide-first type-through sequence.
        controller.presentGhostForTesting("noon", client: client)
        _ = controller.handle(key("n", keyCode: 45), client: client)
        #expect(Array(client.hostCalls.suffix(3)) == ["mark:", "insert:n", "mark:oon"])
        controller.commitComposition(client)
        #expect(!controller.hasClickMonitorForTesting)
    }

    @Test("Monitored mouse-down with no client clears only when a ghost is visible or buffered and always resets the chain")
    func monitoredMouseDownWithoutClientPreservesPendingWork() {
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        controller.clientOverrideForTesting = .client(nil)

        // Pending speculative prefetch with nothing visible/buffered survives monitored click.
        controller.seedCompletedSpeculativeChainForTesting(
            context: "hello ",
            bundleIdentifier: "com.google.Chrome",
            response: GhostBrainResponse.suggestion("there", register: .chat, source: .baseModel)
        )
        controller.handleMonitoredMouseDown()
        #expect(controller.hasActiveSpeculativeChainForTesting)
        #expect(controller.typeThroughChainEntryCountForTesting == 0)
        #expect(closes.isEmpty)

        // When a ghost IS visible and client() is nil, monitored click clears state and pending work.
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.google.Chrome",
            selection: NSRange(location: 0, length: 0),
            text: "hello "
        )
        controller.presentGhostForTesting("there", client: client)
        #expect(controller.typeThroughChainEntryCountForTesting == 1)
        controller.handleMonitoredMouseDown()
        #expect(!controller.isGhostVisibleForTesting)
        #expect(!controller.hasActiveSpeculativeChainForTesting)
        #expect(controller.typeThroughChainEntryCountForTesting == 0)
        #expect(closes == [.click])
    }

    @Test("Lagging calm host skips false owner-change teardown and keeps Reply Lab acceptedWord working on Tab while settling")
    func laggingCalmHostPreservesCloudReplyAndAcceptsTabWhileSettling() throws {
        try withReplyLab {
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.google.Chrome",
                selection: NSRange(location: 0, length: 0),
                text: "Sounds "
            )
            let replyID = presentCloudReply("good to me", controller: controller, client: client)
            client.appliesInsertsImmediately = false

            // First keystroke advances expected caret to 8 while host lags at 7.
            let gKey = try #require(key("g", keyCode: 5))
            #expect(controller.handle(gKey, client: client))
            #expect(controller.activeCloudReplyIDForTesting == replyID)
            #expect(controller.visibleGhostTextForTesting == "ood to me")

            // Second keystroke sees caret 7 vs expected 8: must NOT clear activeCloudReply.
            let oKey = try #require(key("o", keyCode: 31))
            #expect(controller.handle(oKey, client: client))
            #expect(controller.activeCloudReplyIDForTesting == replyID)
            #expect(controller.visibleGhostTextForTesting == "od to me")

            // Tab while host is still settling at caret 7 accepts the word and reports .acceptedWord.
            let tabKey = try #require(key("\t", keyCode: 48))
            #expect(controller.handle(tabKey, client: client))
            #expect(controller.visibleGhostTextForTesting == "to me")
            #expect(events.contains { $0.kind == .acceptedWord && $0.replyID == replyID })

            client.settle()
            #expect(client.text == "Sounds good to me")
            #expect(client.markedText == "to me")
        }
    }

    @Test("Exhaustion with cached continuation respects flow-reveal timing and typing before reveal never records typedPast")
    func exhaustionWithCachedContinuationRespectsRevealTiming() async throws {
        GhostInputController.resetCadenceForTesting()
        func adoptLocalReplyLab() {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: true)
            )
        }
        adoptLocalReplyLab()
        defer {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: false)
            )
        }

        // 1. `.oneSeparatorAway` path (`presentCachedContinuation`): buffered until revealNotBefore.
        do {
            let controller = GhostInputController()
            let clock = ManualSleepClock()
            let revealDone = SignalBox()
            controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
            controller.onRevealTaskCompletedForTesting = { revealDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "hell"
            )
            controller.clientOverrideForTesting = .client(client)
            controller.presentGhostForTesting("o", client: client)
            controller.seedCompletedSpeculativeChainForTesting(
                context: "hello ",
                bundleIdentifier: "com.apple.Notes",
                response: GhostBrainResponse.suggestion("there", register: .prose, source: .baseModel)
            )

            // Typing "o" exhausts "o" -> cached continuation " there" is buffered, NOT immediately visible.
            #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
            #expect(!controller.isGhostVisibleForTesting)
            #expect(controller.hasBufferedRevealForTesting)

            // Wait for the reveal timer to arm, then fire it deterministically.
            await clock.waitForSleeps(count: 1)
            adoptLocalReplyLab()
            #expect(!controller.isGhostVisibleForTesting)
            #expect(clock.fireNext() != nil)
            await revealDone.wait()
            adoptLocalReplyLab()
            #expect(controller.isGhostVisibleForTesting)
            #expect(controller.visibleGhostTextForTesting == " there")
        }

        // 2. Typing a diverging key before revealNotBefore records neither typedPast nor refractory.
        do {
            let controller = GhostInputController()
            let clock = ManualSleepClock()
            controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "hell"
            )
            controller.clientOverrideForTesting = .client(client)
            controller.presentGhostForTesting("o", client: client)
            controller.seedCompletedSpeculativeChainForTesting(
                context: "hello ",
                bundleIdentifier: "com.apple.Notes",
                response: GhostBrainResponse.suggestion("there", register: .prose, source: .baseModel)
            )

            #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
            #expect(!controller.isGhostVisibleForTesting)
            #expect(controller.hasBufferedRevealForTesting)

            // Type "x" before revealNotBefore elapses -> drops buffered reveal cleanly without typedPast.
            #expect(controller.handle(try #require(key("x", keyCode: 7)), client: client))
            #expect(!controller.isGhostVisibleForTesting)
            #expect(!controller.hasBufferedRevealForTesting)
            #expect(!events.contains { $0.kind == .typedPast })
            #expect(controller.refractoryRejectStreakForTesting == 0)
        }

        // 3. `.hit` path (`presentSpeculativeOrOverlappedChain` from typing) also respects revealNotBefore.
        do {
            let controller = GhostInputController()
            let clock = ManualSleepClock()
            let revealDone = SignalBox()
            controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
            controller.onRevealTaskCompletedForTesting = { revealDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: ""
            )
            controller.clientOverrideForTesting = .client(client)
            controller.seedFallbackOwnerOnFocus(client: client)
            client.setText("hello")
            controller.appendFallbackForTesting("hello", client: client)
            controller.seedCompletedSpeculativeChainForTesting(
                context: "hello ",
                bundleIdentifier: "com.apple.Notes",
                response: GhostBrainResponse.suggestion("there", register: .prose, source: .baseModel)
            )

            #expect(controller.handle(try #require(key(" ", keyCode: 49)), client: client))
            await clock.waitForSleeps(count: 1)
            adoptLocalReplyLab()
            #expect(!controller.isGhostVisibleForTesting)
            #expect(controller.hasBufferedRevealForTesting)

            #expect(clock.fireNext() != nil)
            await revealDone.wait()
            adoptLocalReplyLab()
            #expect(controller.isGhostVisibleForTesting)
            #expect(controller.visibleGhostTextForTesting == "there")
        }
    }

    @Test("Typing never runs two concurrent local model requests across prefetch and scheduling")
    func neverTwoConcurrentLocalRequests() async throws {
        final class ConcurrencyTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var inFlight = 0
            private(set) var maxConcurrent = 0
            private(set) var totalStarted = 0

            func enter() {
                lock.lock()
                inFlight += 1
                totalStarted += 1
                maxConcurrent = max(maxConcurrent, inFlight)
                lock.unlock()
            }

            func leave() {
                lock.lock()
                inFlight -= 1
                lock.unlock()
            }
        }

        let tracker = ConcurrencyTracker()
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "he"
        )
        controller.clientOverrideForTesting = .client(client)

        // Enable chaining and mid-word requests so both prefetch and `.oneSeparatorAway`
        // would fire if unguarded.
        func adoptTuned9B() {
            ServedConfiguration.adopt(
                GhostBrainResponse(
                    outcome: .recorded,
                    suggestion: nil,
                    interaction: .tuned9B,
                    cloudPauseEnabled: false,
                    replyLabEnabled: false
                )
            )
        }
        adoptTuned9B()
        defer {
            ServedConfiguration.adopt(
                GhostBrainResponse(
                    outcome: .recorded,
                    suggestion: nil,
                    interaction: TildeProductProfile.current.interactionPolicy,
                    cloudPauseEnabled: false,
                    replyLabEnabled: false
                )
            )
        }

        let gate = SpeculativePrefetchGate()
        let chainDone = SignalBox()
        controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
        controller.localCompletionForTesting = { context, _, _, _, _, _ in
            tracker.enter()
            defer { tracker.leave() }
            return await gate.handle(context: context)
        }

        // Case A: While a model request is already in flight, typing through to <= 1 word
        // skips prefetchContinuationIfRemainderShort.
        controller.presentGhostForTesting("llo", client: client)
        controller.seedInFlightModelRevisionForTesting()
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        await Task.yield()
        adoptTuned9B()
        #expect(!controller.hasActiveSpeculativeChainForTesting)
        #expect(tracker.totalStarted == 0)

        // Case B: Clear the synthetic in-flight revision, let short-remainder prefetch start,
        // then exhaust the ghost at `.oneSeparatorAway` while the prefetch is still running.
        // No second concurrent local request may start.
        controller.commitComposition(client)
        client.setText("hel")
        controller.presentGhostForTesting("lo", client: client)
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        _ = await gate.waitForStart()
        adoptTuned9B()
        #expect(controller.hasActiveSpeculativeChainForTesting)
        #expect(tracker.totalStarted == 1)

        // Exhaust "o" while the prefetch for "hello " is still in flight.
        #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
        #expect(tracker.totalStarted == 1)
        gate.complete(with: GhostBrainResponse.suggestion("there", register: .prose, source: .baseModel))
        await chainDone.wait()
        #expect(tracker.maxConcurrent <= 1)
    }

    @Test("Kept-alive stream rebases later frames through present() and consumes the origin opportunity")
    func keptAliveStreamRebasesLaterFramesThroughPresent() throws {
        GhostOutcomeLedger.resetForTesting()
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "see "
        )
        controller.clientOverrideForTesting = .client(client)

        let originTicket = controller.presentGhostForTesting("you", client: client, source: .dictionary)
        let originOpportunityID = try #require(
            controller.openOpportunityForTesting(client: client, ticket: originTicket)
        )
        controller.seedInFlightModelRevisionForTesting()
        #expect(controller.hasOpenOpportunityForTesting)

        // Typing "Y" (tolerant match) keeps the producing stream and origin opportunity alive.
        #expect(controller.handle(try #require(key("Y", keyCode: 16)), client: client))
        #expect(controller.visibleGhostTextForTesting == "ou")
        #expect(controller.isModelTaskInFlightForTesting)
        #expect(controller.hasOpenOpportunityForTesting)

        // A later frame from the kept-alive stream rebases onto the remainder and consumes the opportunity.
        let modelResponse = GhostBrainResponse.suggestion("you soon", register: .prose, source: .baseModel)
            .stamped(opportunityID: originOpportunityID.uuidString, reason: .shown, generated: true)
        controller.presentFrameForTesting(
            "you soon",
            ticket: originTicket,
            response: modelResponse,
            bundleIdentifier: "com.apple.Notes"
        )
        #expect(controller.visibleGhostTextForTesting == "ou soon")
        #expect(client.markedText == "ou soon")
        #expect(!controller.hasOpenOpportunityForTesting)
        #expect(GhostOutcomeLedger.liveOpportunityForTesting?.id == originOpportunityID)

        // Shrinking or diverging frames from the same stream are ignored.
        controller.presentFrameForTesting(
            "yes indeed",
            ticket: originTicket,
            response: GhostBrainResponse.suggestion("yes indeed", register: .prose, source: .baseModel),
            bundleIdentifier: "com.apple.Notes"
        )
        #expect(controller.visibleGhostTextForTesting == "ou soon")
    }

    @Test("Stale bufferedReveal and revealTask do not survive a type-through key")
    func staleBufferedRevealDoesNotSurviveTypeThrough() async throws {
        let controller = GhostInputController()
        let clock = ManualSleepClock()
        controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "say "
        )
        controller.clientOverrideForTesting = .client(client)
        controller.presentGhostForTesting("hello", client: client)
        controller.bufferRevealForTesting("hello world", client: client, delaySeconds: 0.05)
        await clock.waitForSleeps(count: 1)
        #expect(controller.hasBufferedRevealForTesting)
        #expect(controller.hasRevealTaskForTesting)

        // Typing through "h" must cancel the stale revealTask and clear bufferedReveal.
        #expect(controller.handle(try #require(key("h", keyCode: 4)), client: client))
        #expect(!controller.hasBufferedRevealForTesting)
        #expect(!controller.hasRevealTaskForTesting)
        #expect(controller.visibleGhostTextForTesting == "ello")

        clock.fireAll()
        await Task.yield()
        #expect(controller.visibleGhostTextForTesting == "ello")
    }

    @Test("Exhaustion records noteTyped and closes the old ledger opportunity before scheduling the next ghost")
    func exhaustionNotesTypedBeforeNextGhost() throws {
        GhostOutcomeLedger.resetForTesting()
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "hell"
        )
        controller.clientOverrideForTesting = .client(client)
        controller.presentGhostForTesting("o", client: client)
        #expect(GhostOutcomeLedger.liveOpportunityForTesting?.typedAfterShow == false)

        #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
        #expect(!controller.isGhostVisibleForTesting)
        #expect(GhostOutcomeLedger.liveOpportunityForTesting == nil)
    }

    @Test("Growing a visible ghost via a newer request keeps Reply Lab and ledger attribution on the original presentation")
    func presentPendingGrowthKeepsAttributionOnOriginalPresentation() throws {
        try withReplyLab {
            GhostOutcomeLedger.resetForTesting()
            let controller = GhostInputController()
            var events: [ReplyOutcomeEvent] = []
            controller.onReplyLabOutcomeForTesting = { events.append($0) }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.example.chat",
                selection: NSRange(location: 0, length: 0),
                text: "Sounds "
            )
            controller.clientOverrideForTesting = .client(client)

            let replyID = presentCloudReply("good", controller: controller, client: client)
            #expect(controller.isCloudReplyVisibleForTesting)
            #expect(GhostOutcomeLedger.liveOpportunityForTesting?.candidateSource == TextFreeCandidateSource.cloudPause.rawValue)
            let originalLedgerID = GhostOutcomeLedger.liveOpportunityForTesting?.id

            // Request B arrives on the same field state and grows "good" -> "good to me".
            let localResponse = GhostBrainResponse.suggestion("good to me", register: .chat, source: .baseModel)
                .stamped(opportunityID: UUID().uuidString, reason: .shown, generated: true)
            _ = controller.awaitAndPresentForTesting(
                "good to me",
                client: client,
                response: localResponse,
                openOpportunity: true
            )

            #expect(controller.visibleGhostTextForTesting == "good to me")
            #expect(controller.isCloudReplyVisibleForTesting)
            #expect(controller.activeCloudReplyIDForTesting == replyID)
            #expect(!controller.hasOpenOpportunityForTesting)
            #expect(GhostOutcomeLedger.liveOpportunityForTesting?.id == originalLedgerID)
            #expect(GhostOutcomeLedger.liveOpportunityForTesting?.candidateSource == TextFreeCandidateSource.cloudPause.rawValue)
            // No second `.shown` event was fired by growth.
            #expect(events.filter { $0.kind == .shown }.count == 1)

            // Accepting still attributes to the original Cloud Reply A.
            let tabKey = try #require(key("\t", keyCode: 48))
            #expect(controller.handle(tabKey, client: client))
            #expect(events.contains { $0.kind == .acceptedWord && $0.replyID == replyID })
        }
    }

    private final class SpeculativePrefetchGate: @unchecked Sendable {
        private let lock = NSLock()
        private var startedContinuation: CheckedContinuation<String, Never>?
        private var startedContext: String?
        private var releaseContinuation: CheckedContinuation<GhostBrainResponse, Never>?
        private var queuedResponse: GhostBrainResponse?
        private(set) var callCount = 0

        func handle(context: String) async -> GhostBrainResponse {
            let notify: CheckedContinuation<String, Never>? = lock.withLock {
                callCount += 1
                startedContext = context
                let cont = startedContinuation
                startedContinuation = nil
                return cont
            }
            notify?.resume(returning: context)
            return await withCheckedContinuation { continuation in
                let immediate: GhostBrainResponse? = lock.withLock {
                    if let response = queuedResponse {
                        queuedResponse = nil
                        return response
                    }
                    releaseContinuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        }

        func waitForStart() async -> String {
            await withCheckedContinuation { continuation in
                let already: String? = lock.withLock {
                    if let context = startedContext {
                        return context
                    }
                    startedContinuation = continuation
                    return nil
                }
                if let already {
                    continuation.resume(returning: already)
                }
            }
        }

        func complete(with response: GhostBrainResponse) {
            let cont: CheckedContinuation<GhostBrainResponse, Never>? = lock.withLock {
                if let existing = releaseContinuation {
                    releaseContinuation = nil
                    return existing
                }
                queuedResponse = response
                return nil
            }
            cont?.resume(returning: response)
        }
    }

    @Test("Exhausting a ghost while its continuation prefetch is still in flight reveals the continuation after the pause")
    func exhaustionWhilePrefetchInFlightRevealsContinuationAfterPause() async throws {
        GhostInputController.resetCadenceForTesting()
        GhostOutcomeLedger.resetForTesting()
        func adoptLocalReplyLab() {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: true)
            )
        }
        adoptLocalReplyLab()
        defer {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: false)
            )
        }

        let controller = GhostInputController()
        let clock = ManualSleepClock()
        let chainDone = SignalBox()
        let revealDone = SignalBox()
        controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
        controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
        controller.onRevealTaskCompletedForTesting = { revealDone.signal() }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.apple.Notes",
            selection: NSRange(location: 0, length: 0),
            text: "Meet "
        )
        controller.clientOverrideForTesting = .client(client)

        let gate = SpeculativePrefetchGate()
        controller.localCompletionForTesting = { context, _, _, _, _, _ in
            await gate.handle(context: context)
        }

        controller.presentGhostForTesting("in ten", client: client)

        // Type through "in" so only one word ("ten") remains and triggers continuation prefetch.
        #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
        #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
        let prefetchedContext = await gate.waitForStart()
        adoptLocalReplyLab()
        #expect(prefetchedContext == "Meet in ten ")
        #expect(gate.callCount == 1)
        #expect(controller.hasActiveSpeculativeChainForTesting)

        // Exhaust the rest of the ghost while the prefetch is still pending.
        for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14), ("n", 45)] {
            #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
        }
        #expect(!controller.isGhostVisibleForTesting)
        #expect(!controller.hasBufferedRevealForTesting)
        #expect(client.text == "Meet in ten")
        #expect(gate.callCount == 1)

        // Complete the in-flight prefetch: it must be buffered behind typingRevealNotBefore, never instant.
        gate.complete(with: GhostBrainResponse.suggestion("minutes", register: .prose, source: .baseModel))
        await chainDone.wait()
        await clock.waitForSleeps(count: 1)
        adoptLocalReplyLab()
        #expect(!controller.isGhostVisibleForTesting)
        #expect(controller.hasBufferedRevealForTesting)
        #expect(gate.callCount == 1)

        // Fire the reveal timer deterministically and verify the continuation becomes visible.
        #expect(clock.fireNext() != nil)
        await revealDone.wait()
        adoptLocalReplyLab()
        #expect(gate.callCount == 1)
        #expect(controller.isGhostVisibleForTesting)
        #expect(controller.visibleGhostTextForTesting == " minutes")
        #expect(client.markedText == " minutes")
        #expect(controller.activeLocalReplyIDForTesting == nil)
        #expect(GhostOutcomeLedger.liveOpportunityForTesting?.candidateSource == TextFreeCandidateSource.baseModel.rawValue)
    }

    @Test("In-flight exhausted continuation handles space follow-up and drops silently on field change, click, or visible ghost")
    func inFlightExhaustedContinuationGuards() async throws {
        GhostInputController.resetCadenceForTesting()

        // 1. Typing a trailing space while the prefetch is still in flight consumes `.hit` without starting a second request.
        do {
            let controller = GhostInputController()
            let clock = ManualSleepClock()
            let revealDone = SignalBox()
            controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
            controller.onRevealTaskCompletedForTesting = { revealDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "Meet "
            )
            controller.clientOverrideForTesting = .client(client)
            let gate = SpeculativePrefetchGate()
            controller.localCompletionForTesting = { context, _, _, _, _, _ in
                await gate.handle(context: context)
            }

            controller.presentGhostForTesting("in ten", client: client)
            #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            _ = await gate.waitForStart()
            for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14), ("n", 45)] {
                #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
            }
            // Type the separator while the prefetch is still running.
            #expect(controller.handle(try #require(key(" ", keyCode: 49)), client: client))
            #expect(client.text == "Meet in ten ")
            #expect(gate.callCount == 1)

            gate.complete(with: GhostBrainResponse.suggestion("minutes", register: .prose, source: .baseModel))
            await clock.waitForSleeps(count: 1)
            #expect(!controller.isGhostVisibleForTesting)
            #expect(controller.hasBufferedRevealForTesting)

            #expect(clock.fireNext() != nil)
            await revealDone.wait()
            #expect(gate.callCount == 1)
            #expect(controller.isGhostVisibleForTesting)
            #expect(controller.visibleGhostTextForTesting == "minutes")
            #expect(client.markedText == "minutes")
        }

        // 2. If the field changes before the prefetch completes, drop it silently.
        do {
            let controller = GhostInputController()
            let chainDone = SignalBox()
            controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "Meet "
            )
            controller.clientOverrideForTesting = .client(client)
            let gate = SpeculativePrefetchGate()
            controller.localCompletionForTesting = { context, _, _, _, _, _ in
                await gate.handle(context: context)
            }

            controller.presentGhostForTesting("in ten", client: client)
            #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            _ = await gate.waitForStart()
            for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14), ("n", 45)] {
                #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
            }
            // Mutate the field underneath before the prefetch resolves.
            client.setText("Meet in ten!")
            gate.complete(with: GhostBrainResponse.suggestion("minutes", register: .prose, source: .baseModel))
            await chainDone.wait()
            #expect(!controller.isGhostVisibleForTesting)
            #expect(!controller.hasBufferedRevealForTesting)
            #expect(client.markedText.isEmpty)
            #expect(gate.callCount == 1)
        }

        // 3. Never overwrite another ghost that became visible while the prefetch was in flight.
        do {
            let controller = GhostInputController()
            let chainDone = SignalBox()
            controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "Meet "
            )
            controller.clientOverrideForTesting = .client(client)
            let gate = SpeculativePrefetchGate()
            controller.localCompletionForTesting = { context, _, _, _, _, _ in
                await gate.handle(context: context)
            }

            controller.presentGhostForTesting("in ten", client: client)
            #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            _ = await gate.waitForStart()
            for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14), ("n", 45)] {
                #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
            }
            controller.presentGhostForTesting(" sharp", client: client)
            gate.complete(with: GhostBrainResponse.suggestion("minutes", register: .prose, source: .baseModel))
            await chainDone.wait()
            #expect(controller.isGhostVisibleForTesting)
            #expect(controller.visibleGhostTextForTesting == " sharp")
            #expect(!controller.hasBufferedRevealForTesting)
        }

        // 4. A mouse click while the prefetch is in flight disarms the late reveal.
        do {
            let controller = GhostInputController()
            let chainDone = SignalBox()
            controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "Meet "
            )
            controller.clientOverrideForTesting = .client(client)
            let gate = SpeculativePrefetchGate()
            controller.localCompletionForTesting = { context, _, _, _, _, _ in
                await gate.handle(context: context)
            }

            controller.presentGhostForTesting("in ten", client: client)
            #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            _ = await gate.waitForStart()
            for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14), ("n", 45)] {
                #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
            }
            controller.handleMouseDown(client: client)
            gate.complete(with: GhostBrainResponse.suggestion("minutes", register: .prose, source: .baseModel))
            await chainDone.wait()
            #expect(!controller.isGhostVisibleForTesting)
            #expect(!controller.hasBufferedRevealForTesting)
        }

        // 5. Non-suggestion outcomes (.timeout / .error / .unavailable / empty /
        //    non-escalating .silence for a distinct context) fall back to
        //    scheduleSuggestion when the field still matches and revision is unchanged.
        for outcomeResponse in [
            GhostBrainResponse.timeout,
            GhostBrainResponse.error,
            GhostBrainResponse.unavailable,
            GhostBrainResponse(outcome: .suggestion, suggestion: ""),
            GhostBrainResponse.silence,
        ] {
            let controller = GhostInputController()
            let chainDone = SignalBox()
            controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.apple.Notes",
                selection: NSRange(location: 0, length: 0),
                text: "Meet "
            )
            controller.clientOverrideForTesting = .client(client)
            let gate = SpeculativePrefetchGate()
            let secondRequestGate = SpeculativePrefetchGate()
            controller.localCompletionForTesting = { context, _, _, _, _, _ in
                if gate.callCount == 0 {
                    return await gate.handle(context: context)
                }
                return await secondRequestGate.handle(context: context)
            }

            controller.presentGhostForTesting("in ten", client: client)
            #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            _ = await gate.waitForStart()
            for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14), ("n", 45)] {
                #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
            }
            // Complete the prefetch with a non-suggestion outcome; the helper
            // slot is now free so scheduleSuggestion runs (bumping scheduleRevision).
            let revisionBefore = controller.scheduleRevisionForTesting
            gate.complete(with: outcomeResponse)
            await chainDone.wait()
            #expect(controller.scheduleRevisionForTesting > revisionBefore)
            #expect(!controller.hasActiveSpeculativeChainForTesting)
            secondRequestGate.complete(with: GhostBrainResponse.silence)
        }

        // 6. Calm host still settling (fieldMatches == false, priorChain matches)
        //    always buffers rather than presenting directly.
        do {
            let controller = GhostInputController()
            let clock = ManualSleepClock()
            let chainDone = SignalBox()
            controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
            controller.onSpeculativeChainCompletedForTesting = { chainDone.signal() }
            let client = FakeIMKTextInputClient(
                bundleIdentifier: "com.google.Chrome",
                selection: NSRange(location: 0, length: 0),
                text: "Meet "
            )
            client.appliesInsertsImmediately = false
            controller.clientOverrideForTesting = .client(client)
            let gate = SpeculativePrefetchGate()
            controller.localCompletionForTesting = { context, _, _, _, _, _ in
                await gate.handle(context: context)
            }

            controller.presentGhostForTesting("in ten", client: client)
            #expect(controller.handle(try #require(key("i", keyCode: 34)), client: client))
            client.settle()
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            client.settle()
            _ = await gate.waitForStart()
            for (character, code) in [(" ", UInt16(49)), ("t", 17), ("e", 14)] {
                #expect(controller.handle(try #require(key(character, keyCode: code)), client: client))
                client.settle()
            }
            // Final key exhausts the ghost, but Chrome hasn't settled `insertText("n")` yet.
            #expect(controller.handle(try #require(key("n", keyCode: 45)), client: client))
            #expect(client.text == "Meet in te")

            gate.complete(with: GhostBrainResponse.suggestion("minutes", register: .prose, source: .baseModel))
            await chainDone.wait()
            await clock.waitForSleeps(count: 1)
            // Must buffer while unsettled, never directly present.
            #expect(!controller.isGhostVisibleForTesting)
            #expect(controller.hasBufferedRevealForTesting)
            client.settle()
            #expect(client.text == "Meet in ten")
        }
    }
}
}

/// Where a request may start, and what the flight recorder files it under.
/// The fifth rule of the live ledger: an opportunity is a model request, and
/// every eligible one ends with exactly one terminal reason.
@Suite("Request opportunities")
struct GhostInputControllerOpportunityTests {
    private func boundary(
        _ context: String,
        punctuation: Bool = false,
        midWord: Bool = false
    ) -> TextFreeCursorBoundary? {
        GhostInputController.opportunityBoundary(
            context: context,
            allowsPunctuation: punctuation,
            allowsMidWordContinuation: midWord
        )
    }

    @Test("Production asks only at word boundaries")
    func productionAsksAtWordBoundaries() {
        #expect(boundary("see you ") == .wordBoundary)
        #expect(boundary("that works. ") == .wordBoundary)
        // A letter under the caret is the dictionary's business alone: no
        // model request, so no opportunity to explain.
        #expect(boundary("I am wri") == nil)
        #expect(boundary("one thing,") == nil)
        #expect(boundary("") == nil)
    }

    @Test("A mid-word request is an eligible opportunity, recorded as mid-word")
    func midWordIsAnEligibleOpportunity() {
        #expect(boundary("I am wri", midWord: true) == .midWord)
        // The character before the caret is what the ledger files the
        // opportunity under (`TextFreeCursorBoundary.from`), so the two
        // cannot drift apart.
        #expect(TextFreeCursorBoundary.from(precedingCharacter: "I am wri".last) == .midWord)
    }

    @Test("Mid-word keeps the dictionary's floor and does not fire on a pasted blob")
    func midWordKeepsTheSharedBounds() {
        // Two letters is what the system dictionary already refuses to
        // complete; the model is not asked earlier than that.
        #expect(boundary("since we", midWord: true) == nil)
        #expect(GhostInputController.dictionarySuffix(
            for: "we",
            candidates: ["week", "went"]
        ).isEmpty)
        #expect(boundary("key \(String(repeating: "a", count: 64))", midWord: true) == nil)
    }

    @Test("Only the mid-word path is throttled, and by more than a fast typist's keystroke")
    func onlyMidWordIsThrottled() {
        let tuned = InteractionPolicy.tuned9B
        #expect(GhostInputController.requestThrottleNanoseconds(for: .wordBoundary, policy: tuned) == 0)
        #expect(GhostInputController.requestThrottleNanoseconds(for: .sentenceBoundary, policy: tuned) == 0)
        #expect(GhostInputController.requestThrottleNanoseconds(for: nil, policy: tuned) == 0)
        // Production asks mid-word only after a genuine 240 ms mid-word pause.
        let prodThrottle = GhostInputController.requestThrottleNanoseconds(for: .midWord, policy: .conservative)
        #expect(prodThrottle == 240_000_000)
        let throttle = GhostInputController.requestThrottleNanoseconds(for: .midWord, policy: tuned)
        // A fast typist lands roughly ten characters a second. The wait has
        // to outlast that gap, or a burst still spends one request a letter.
        #expect(throttle >= 100_000_000)
        // And stay short enough that a pause still gets an answer promptly.
        #expect(throttle <= 250_000_000)
    }

    @Test("A known stride lengthens the mid-word wait, bounded, and never the boundary paths")
    func cadenceLengthensMidWordWait() {
        var cadence = TypingCadenceTracker()
        var clock: TimeInterval = 100
        cadence.noteKeystroke(atUptime: clock)
        for interval in [180, 190, 200, 210, 220, 230] {
            clock += Double(interval) / 1_000
            cadence.noteKeystroke(atUptime: clock)
        }
        let policy = InteractionPolicy.conservative
        let gated = GhostInputController.requestThrottleNanoseconds(for: .midWord, policy: policy, cadence: cadence)
        #expect(gated == 345_000_000)
        #expect(gated <= UInt64(policy.flowReveal.maximumMidWordRequestMilliseconds) * 1_000_000)
        #expect(GhostInputController.requestThrottleNanoseconds(for: .wordBoundary, policy: policy, cadence: cadence) == 0)
    }

    @Test("The two permissions are independent doors")
    func permissionsAreIndependent() {
        #expect(boundary("one thing,", punctuation: true) == .wordBoundary)
        #expect(boundary("that works.", punctuation: true) == .sentenceBoundary)
        #expect(boundary("one thing,", midWord: true) == nil)
        #expect(boundary("I am wri", punctuation: true) == nil)
        // Both on: each still answers only for its own caret.
        #expect(boundary("I am wri", punctuation: true, midWord: true) == .midWord)
        #expect(boundary("one thing,", punctuation: true, midWord: true) == .wordBoundary)
        #expect(boundary("see you ", punctuation: true, midWord: true) == .wordBoundary)
    }
}

private final class InstructedCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [GhostInputController.InstructedReplyTestRequest] = []
    func record(_ request: GhostInputController.InstructedReplyTestRequest) {
        lock.withLock { items.append(request) }
    }
    var calls: [GhostInputController.InstructedReplyTestRequest] { lock.withLock { items } }
}

/// Holds the `onPartial` a test completion received, so a test can send the
/// app's text-free progress lines whenever it chooses.
private final class PartialBox: @unchecked Sendable {
    private let lock = NSLock()
    private var onPartial: (@Sendable (GhostBrainResponse) -> Void)?
    func set(_ handler: @escaping @Sendable (GhostBrainResponse) -> Void) {
        lock.withLock { onPartial = handler }
    }
    func send(_ response: GhostBrainResponse) {
        let handler = lock.withLock { onPartial }
        handler?(response)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.withLock {
            defer { count += 1 }
            return count
        }
    }
}

/// Deterministic completion gate for `@@` instructed-reply tests: suspends the
/// request task until explicitly released or cancelled, with zero wall-clock sleeps.
private final class InstructedReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var startedReplyID: String?
    private var startWaiters: [(id: UUID, continuation: CheckedContinuation<String, Never>)] = []
    private var cancelled = false
    private var cancelWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    private var releaseContinuation: CheckedContinuation<GhostBrainResponse, Never>?
    private var queuedResponse: GhostBrainResponse?

    func wait(replyID: String) async -> GhostBrainResponse {
        let toStart: [CheckedContinuation<String, Never>] = lock.withLock {
            startedReplyID = replyID
            let waiters = startWaiters.map(\.continuation)
            startWaiters.removeAll(keepingCapacity: true)
            return waiters
        }
        toStart.forEach { $0.resume(returning: replyID) }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: GhostBrainResponse? = lock.withLock {
                    if let queued = queuedResponse {
                        queuedResponse = nil
                        return queued
                    }
                    if Task.isCancelled {
                        return .unavailable
                    }
                    releaseContinuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let (cont, waiters): (CheckedContinuation<GhostBrainResponse, Never>?, [CheckedContinuation<Void, Never>]) = lock.withLock {
                cancelled = true
                let c = releaseContinuation
                releaseContinuation = nil
                let w = cancelWaiters.map(\.continuation)
                cancelWaiters.removeAll(keepingCapacity: true)
                return (c, w)
            }
            cont?.resume(returning: .unavailable)
            waiters.forEach { $0.resume() }
        }
    }

    func waitForStart(timeoutSeconds: Double = 5) async -> String {
        await awaitWithTimeout(seconds: timeoutSeconds, "instructed-reply start", fallback: "") {
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let existing: String? = self.lock.withLock {
                        if let startedReplyID = self.startedReplyID { return startedReplyID }
                        if Task.isCancelled { return "" }
                        self.startWaiters.append((id, continuation))
                        return nil
                    }
                    if let existing { continuation.resume(returning: existing) }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<String, Never>? = self.lock.withLock {
                    guard let idx = self.startWaiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.startWaiters.remove(at: idx).continuation
                }
                cancelled?.resume(returning: "")
            }
        }
    }

    func waitForCancel(timeoutSeconds: Double = 5) async {
        await awaitWithTimeout(seconds: timeoutSeconds, "instructed-reply cancel", fallback: ()) {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let already: Bool = self.lock.withLock {
                        if self.cancelled || Task.isCancelled { return true }
                        self.cancelWaiters.append((id, continuation))
                        return false
                    }
                    if already { continuation.resume() }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    guard let idx = self.cancelWaiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.cancelWaiters.remove(at: idx).continuation
                }
                cancelled?.resume()
            }
        }
    }

    func release(with response: GhostBrainResponse) {
        let cont: CheckedContinuation<GhostBrainResponse, Never>? = lock.withLock {
            if let existing = releaseContinuation {
                releaseContinuation = nil
                return existing
            }
            queuedResponse = response
            return nil
        }
        cont?.resume(returning: response)
    }
}

/// Deterministic stage observer for `onInstructedReplyStageForTesting`.
private final class StageWaiter: @unchecked Sendable {
    private static let terminalStages: Set<String> = [
        "inserted", "restored", "declined-note", "unreachable-note",
        "lost", "discarded", "replacement-ignored", "offset-mismatch",
    ]
    private let lock = NSLock()
    private var recorded: [String] = []
    private var waiters: [(id: UUID, predicate: @Sendable (String) -> Bool, continuation: CheckedContinuation<String, Never>)] = []

    func record(_ stage: String) {
        let ready: [CheckedContinuation<String, Never>] = lock.withLock {
            recorded.append(stage)
            var matched: [CheckedContinuation<String, Never>] = []
            waiters.removeAll { waiter in
                if waiter.predicate(stage) {
                    matched.append(waiter.continuation)
                    return true
                }
                return false
            }
            return matched
        }
        ready.forEach { $0.resume(returning: stage) }
    }

    var stages: [String] { lock.withLock { recorded } }

    func waitForTerminal(timeoutSeconds: Double = 5) async -> String {
        await waitFor(label: "terminal instructed-reply stage", timeoutSeconds: timeoutSeconds) {
            Self.terminalStages.contains($0)
        }
    }

    func waitFor(
        label: String = "instructed-reply stage",
        timeoutSeconds: Double = 5,
        _ predicate: @escaping @Sendable (String) -> Bool
    ) async -> String {
        await awaitWithTimeout(seconds: timeoutSeconds, label, fallback: "") {
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let existing: String? = self.lock.withLock {
                        if let match = self.recorded.first(where: predicate) { return match }
                        if Task.isCancelled { return "" }
                        self.waiters.append((id, predicate, continuation))
                        return nil
                    }
                    if let existing { continuation.resume(returning: existing) }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<String, Never>? = self.lock.withLock {
                    guard let idx = self.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.waiters.remove(at: idx).continuation
                }
                cancelled?.resume(returning: "")
            }
        }
    }
}

/// `@@ <instruction>` + plain Return: the keyboard keeps the command untouched
/// while marking a spinner after it, replaces command+spinner once ready, and
/// removes only the spinner on every other ending.
extension GhostInputControllerSharedStateSuites {
@Suite("Ghost input controller instructed replies", .serialized)
@MainActor
struct GhostInputControllerInstructedReplyTests {
    private let chat = "com.example.chat"
    private let command = "@@ tell her thursday works but I'll be late"
    private var original: String { "Hey Maya, " + command }

    private func withCloudPause(
        _ enabled: Bool = true,
        replyLab: Bool = true,
        _ body: () async throws -> Void
    ) async rethrows {
        ServedConfiguration.adopt(
            GhostBrainResponse.recorded.stamped(cloudPauseEnabled: enabled, replyLabEnabled: replyLab)
        )
        defer {
            ServedConfiguration.adopt(
                GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: false)
            )
        }
        try await body()
    }

    private func key(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    private var returnKey: NSEvent { key("\r", keyCode: 36) }
    private var keypadEnterKey: NSEvent { key("\u{03}", keyCode: 76) }
    private var escapeKey: NSEvent { key("\u{1B}", keyCode: 53) }

    private struct Harness {
        let controller: GhostInputController
        let client: FakeIMKTextInputClient
        let stages: StageWaiter
        let clock: ManualSleepClock
        let events: () -> [ReplyOutcomeEvent]
        let cues: () -> [FeelSoundCue]
        let haptics: () -> Int
        /// Menu-bar events (sent / failed); the speed scoreboard's
        /// `.landed` lines are in `landedEvents`.
        let replyEvents: () -> [InstructedReplyEvent]
        let landedEvents: () -> [InstructedReplyEvent]
        /// The drawn voice meter's per-app scoreboard lines.
        let meterReports: () -> [VoiceMeterReport]
    }

    /// One waiting step (launch frame or loom tick) on the manual clock.
    static let spinnerNS: UInt64 = 400_000_000

    /// The marked strings the waiting animation shows on a native host.
    static func waitingFrames(_ count: Int, host: FeelHost = .native) -> [String] {
        GhostInputController.instructedReplyWaitingFrameTexts(host: host, count: count)
    }

    static var firstFrame: String { waitingFrames(1)[0] }

    /// Whether `text` holds any glyph only an `@@` animation ever marks.
    static func hasAnimationArtifact(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.contains { "█▓▒░⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏→✦↻⟩⟫⟧⏎⇅".contains($0) }
    }

    private func makeHarness(
        text: String? = nil,
        bundle: String? = nil,
        reply: (@Sendable (String) -> GhostBrainResponse)? = nil,
        gate: InstructedReplyGate? = nil,
        recorder: InstructedCallRecorder = InstructedCallRecorder(),
        progress: [InstructedReplyProgress] = [],
        feelClock: ManualSleepClock? = nil
    ) -> Harness {
        let controller = GhostInputController()
        let client = FakeIMKTextInputClient(
            bundleIdentifier: bundle ?? chat,
            selection: NSRange(location: 0, length: 0),
            text: text ?? original
        )
        let stages = StageWaiter()
        let clock = ManualSleepClock()
        controller.clientOverrideForTesting = .client(client)
        controller.onInstructedReplyStageForTesting = { stages.record($0) }
        controller.sleepNanosecondsForTesting = { try await clock.sleep(nanoseconds: $0) }
        var events: [ReplyOutcomeEvent] = []
        controller.onReplyLabOutcomeForTesting = { events.append($0) }
        let reply = reply ?? { replyID in
            GhostBrainResponse.suggestion("Thursday works, but I'll be a bit late!", register: .chat, source: .cloudPause)
                .stamped(opportunityID: replyID, reason: .shown, generated: true)
                .stamped(cloudPauseEnabled: true, replyLabEnabled: true)
        }
        controller.instructedReplyCompletionForTesting = { request, onPartial in
            recorder.record(request)
            progress.forEach { onPartial(.progress($0, opportunityID: request.replyID)) }
            if let gate {
                return await gate.wait(replyID: request.replyID)
            }
            return reply(request.replyID)
        }
        // Waiting steps tick on the manual clock one interval at a time; the
        // frames inside one animation (arrival, brackets, pulses) run at once
        // unless a test hands them a clock of their own.
        controller.showsInstructedReplyLandedCheck = false
        controller.instructedReplySpinnerIntervalNanoseconds = Self.spinnerNS
        if let feelClock {
            controller.feelSleepNanosecondsForTesting = { try await feelClock.sleep(nanoseconds: $0) }
        } else {
            controller.feelSleepNanosecondsForTesting = { @Sendable _ in }
        }
        var cues: [FeelSoundCue] = []
        controller.onFeelCueForTesting = { cues.append($0) }
        var haptics = 0
        controller.onFeelHapticForTesting = { haptics += 1 }
        var replyEvents: [InstructedReplyEvent] = []
        controller.onInstructedReplyEventForTesting = { replyEvents.append($0) }
        return Harness(
            controller: controller,
            client: client,
            stages: stages,
            clock: clock,
            events: { events },
            cues: { cues },
            haptics: { haptics },
            replyEvents: { replyEvents.filter { $0.kind != .landed && $0.kind != .meter } },
            landedEvents: { replyEvents.filter { $0.kind == .landed } },
            meterReports: { replyEvents.compactMap(\.meter) }
        )
    }

    private func defaultSuccessResponse(replyID: String) -> GhostBrainResponse {
        GhostBrainResponse.suggestion("Thursday works, but I'll be a bit late!", register: .chat, source: .cloudPause)
            .stamped(opportunityID: replyID, reason: .shown, generated: true)
            .stamped(cloudPauseEnabled: true, replyLabEnabled: true)
    }

    /// Other `@MainActor` suites adopt (and reset) the process-wide served
    /// configuration while this suite is suspended, so every awaited step
    /// re-adopts it afterwards, and every test reply is stamped the way the
    /// app stamps every line.
    private func readopt() {
        ServedConfiguration.adopt(
            GhostBrainResponse.recorded.stamped(cloudPauseEnabled: true, replyLabEnabled: true)
        )
    }

    nonisolated private static func stamped(_ response: GhostBrainResponse) -> GhostBrainResponse {
        response.stamped(cloudPauseEnabled: true, replyLabEnabled: true)
    }

    @discardableResult
    private func waitUntilDone(_ harness: Harness) async -> String {
        let stage = await harness.stages.waitForTerminal()
        readopt()
        return stage
    }

    @discardableResult
    private func waitForStart(_ gate: InstructedReplyGate) async -> String {
        let replyID = await gate.waitForStart()
        readopt()
        return replyID
    }

    // MARK: - Detection

    @Test("Detection takes a sole @@ on the current line with a letter-led instruction, rejects diff headers and U+FFFC, and maps the range")
    func detectionRules() throws {
        func detect(_ text: String, caret: Int? = nil) -> GhostInputController.InstructedReplyCommand? {
            GhostInputController.instructedReplyCommand(
                textBeforeCaret: text,
                caretLocation: caret ?? (text as NSString).length
            )
        }
        let found = try #require(detect("Hey Maya, @@ tell her yes"))
        #expect(found.instruction == "tell her yes")
        #expect(found.draft == "Hey Maya, ")
        #expect(found.commandText == "@@ tell her yes")
        #expect(found.commandRange == NSRange(location: 10, length: 15))

        // Another `@@` earlier on the same line (including git diff hunk headers) never triggers.
        #expect(detect("@@ one then @@ two") == nil)
        #expect(detect("@@ -1,2 +1,3 @@ def foo():") == nil)
        #expect(detect("foo@@bar @@ two") == nil)
        // An `@@` on a previous line is fine; the current line still triggers.
        let nextLine = try #require(detect("@@ one\n@@ two"))
        #expect(nextLine.instruction == "two")
        #expect(nextLine.draft == "@@ one\n")

        // First character of the instruction must be a letter.
        #expect(detect("@@ -1,2 +1,3") == nil)
        #expect(detect("@@ 123") == nil)
        #expect(detect("@@ !important") == nil)
        #expect(detect("@@ @maya") == nil)
        #expect(detect("@@ Écris un mot")?.instruction == "Écris un mot")

        // Rich-text attachments / mentions (`U+FFFC`) inside the command refuse to start.
        #expect(detect("@@ tell \u{FFFC} yes") == nil)
        #expect(detect("Hey \u{FFFC} @@ tell her yes")?.instruction == "tell her yes")

        #expect(detect("@@tell her yes")?.instruction == "tell her yes")
        #expect(detect("mail me at x@@y.com")?.instruction == nil)
        #expect(detect("@@ real one, cc x@@y")?.instruction == "real one, cc x@@y")
        #expect(detect("@@ first line\nsecond") == nil)
        #expect(detect("@@   ") == nil)
        #expect(detect("@@") == nil)
        #expect(detect("no command here") == nil)
        #expect(detect("@@ " + String(repeating: "a", count: GhostBrainRequest.maximumInstructionCharacters))?.instruction.count
            == GhostBrainRequest.maximumInstructionCharacters)
        #expect(detect("@@ " + String(repeating: "a", count: GhostBrainRequest.maximumInstructionCharacters + 1)) == nil)
        // A window that starts mid-document is not the start of the field.
        #expect(detect("@@ hi", caret: 50) == nil)
        let windowed = try #require(detect("x @@ hi", caret: 50))
        #expect(windowed.commandRange == NSRange(location: 45, length: 5))
    }

    @Test("Only an eligible field may look for a command: Cloud Pause on, not paused, no Secure Input, not excluded")
    func eligibility() {
        #expect(GhostInputController.isInstructedReplyEligible(
            cloudPauseEnabled: true, suggestionsActive: true, isSecureInput: false, bundleIdentifier: chat
        ))
        #expect(!GhostInputController.isInstructedReplyEligible(
            cloudPauseEnabled: false, suggestionsActive: true, isSecureInput: false, bundleIdentifier: chat
        ))
        #expect(!GhostInputController.isInstructedReplyEligible(
            cloudPauseEnabled: true, suggestionsActive: false, isSecureInput: false, bundleIdentifier: chat
        ))
        #expect(!GhostInputController.isInstructedReplyEligible(
            cloudPauseEnabled: true, suggestionsActive: true, isSecureInput: true, bundleIdentifier: chat
        ))
        #expect(!GhostInputController.isInstructedReplyEligible(
            cloudPauseEnabled: true, suggestionsActive: true, isSecureInput: false, bundleIdentifier: "com.1password.1password"
        ))
        #expect(!GhostInputController.isInstructedReplyEligible(
            cloudPauseEnabled: true, suggestionsActive: true, isSecureInput: false, bundleIdentifier: ""
        ))
    }

    @Test("With Cloud Pause off, in an excluded app, or without a command, Return is exactly today's Return")
    func returnUntouched() async {
        await withCloudPause(false) {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(recorder: recorder)
            #expect(!h.controller.handle(returnKey, client: h.client))
            #expect(h.client.setMarkedTextCalls.isEmpty)
            #expect(h.client.text == original)
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(recorder.calls.isEmpty)
        }
        await withCloudPause {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(bundle: "com.1password.1password", recorder: recorder)
            #expect(!h.controller.handle(returnKey, client: h.client))
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(recorder.calls.isEmpty)
        }
        await withCloudPause {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "Hey Maya, see you soon", recorder: recorder)
            h.client.resetCallCounts()
            #expect(!h.controller.handle(returnKey, client: h.client))
            // Reply Lab send detection still runs for an ordinary Return, and
            // reuses the single 3,000-char read done by `@@` detection.
            #expect(h.controller.hasPendingReplyLabSendForTesting)
            #expect(h.client.attributedSubstringCalls == 1)
            #expect(recorder.calls.isEmpty)
        }
        await withCloudPause {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(recorder: recorder)
            #expect(!h.controller.handle(key("\r", keyCode: 36, modifiers: [.shift]), client: h.client))
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(recorder.calls.isEmpty)
        }
    }

    // MARK: - Success

    @Test("Return leaves the command untouched with a marked spinner after it, then replaces command+spinner with the reply")
    func successInsertsMessage() async throws {
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate, recorder: recorder)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.controller.isInstructedReplyWritingForTesting)
            let firstFrame = Self.firstFrame
            #expect(h.client.setMarkedTextCalls.last == firstFrame)
            #expect(h.client.setMarkedTextSelectionRanges.last == NSRange(location: firstFrame.utf16.count, length: 0))
            // Spinner is marked at the caret (replacementRange unset), inside
            // the document text (NSTextView semantics) after the untouched command.
            #expect(h.client.setMarkedTextReplacementRanges.last?.location == NSNotFound)
            #expect(h.client.text == original + firstFrame)
            #expect(h.client.markedText == firstFrame)
            #expect(!h.controller.hasPendingReplyLabSendForTesting)

            let replyID = await waitForStart(gate)
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")

            let call = try #require(recorder.calls.first)
            #expect(call.draft == "Hey Maya, ")
            #expect(call.instruction == "tell her thursday works but I'll be late")
            #expect(call.app == chat)
            // Spinner was cleared BEFORE insertText so NSTextView/WKWebView
            // never commit an uncovered marked spinner into real text.
            let clearIndex = try #require(h.client.hostCalls.lastIndex(of: "mark:"))
            let insertIndex = try #require(h.client.hostCalls.lastIndex(of: "insert:Thursday works, but I'll be a bit late!"))
            #expect(clearIndex < insertIndex)
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            #expect(h.client.insertTextCalls.last == "Thursday works, but I'll be a bit late!")
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: 10, length: (command as NSString).length))
            #expect(h.client.markedText.isEmpty)
            #expect(!h.client.insertTextCalls.contains { Self.hasAnimationArtifact($0) })
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll])
            #expect(h.events().last?.acceptedCharacters == "Thursday works, but I'll be a bit late!".count)
            #expect(h.events().allSatisfy { $0.replyID == call.replyID })
            #expect(h.controller.activeCloudReplyIDForTesting == call.replyID)

            // The writer edits nothing and presses Return: a normal send that
            // Reply Lab attributes to the inserted reply.
            #expect(!h.controller.handle(returnKey, client: h.client))
            #expect(h.controller.pendingReplyLabSendReplyIDForTesting == call.replyID)
        }

        // Exact short-reply case + defensive post-insert trailing frame cleanup
        // if a host leaves the job's current marked frame (here, the arrival's
        // finished " → reply" frame) right after the reply.
        try await withCloudPause {
            let h = makeHarness(
                text: "Hi there @@ say no",
                reply: { id in
                    Self.stamped(GhostBrainResponse.suggestion("No thanks.", register: .chat, source: .cloudPause)
                        .stamped(opportunityID: id, reason: .shown, generated: true))
                }
            )
            let frame0 = try #require(GhostInputController.instructedReplyRevealFrames(reply: "No thanks.", host: .native).last).text
            var injectedOnce = false
            h.client.afterInsertTextHook = { client, inserted, _ in
                guard !injectedOnce, inserted == "No thanks." else { return }
                injectedOnce = true
                client.text = (client.text ?? "") + frame0
                client.selection = NSRange(location: (client.text ?? "").utf16.count, length: 0)
            }
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.client.text == "Hi there No thanks.")
            #expect(h.client.insertTextCalls == ["No thanks.", ""])
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: 9 + "No thanks.".utf16.count, length: frame0.utf16.count))
        }
    }

    @Test("A visible ghost is dismissed, never committed, when the command starts")
    func visibleGhostDismissed() async throws {
        try await withCloudPause {
            let h = makeHarness()
            h.controller.presentGhostForTesting(" GHOST_TEXT", client: h.client)
            #expect(h.controller.isGhostVisibleForTesting)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(!h.controller.isGhostVisibleForTesting)
            #expect(await waitUntilDone(h) == "inserted")
            #expect(!h.client.insertTextCalls.contains { $0.contains("GHOST_TEXT") })
            #expect(h.client.text?.contains("GHOST_TEXT") == false)
        }
    }

    // MARK: - Restore (removes only the spinner; command stays untouched)

    @Test("Genuine declines show the declined note, infrastructure failures show the unreachable note, and mismatched IDs restore silently")
    func failureRestores() async throws {
        // 0. Classification distinguishes genuine model declines / post-generation
        //    filter rejections from infrastructure, gate, cancellation, and timeout failures.
        let sampleID = UUID().uuidString
        #expect(GhostInputController.instructedReplyFailureNoteKind(
            for: .silence(reason: .emptyOutput, opportunityID: sampleID, generated: true),
            expectedReplyID: sampleID
        ) == .declined)
        #expect(GhostInputController.instructedReplyFailureNoteKind(
            for: .silence(reason: .noSuggestion, opportunityID: sampleID, generated: true),
            expectedReplyID: sampleID
        ) == .declined)
        for reason: SuggestionDecisionReason in [
            .unsupportedFact, .sceneEcho, .unsafeCharacter, .promptLeak,
            .prefixReplay, .contextReplay, .selfRepetition, .lowConfidence,
        ] {
            #expect(GhostInputController.instructedReplyFailureNoteKind(
                for: .silence(reason: reason, opportunityID: sampleID),
                expectedReplyID: sampleID
            ) == .declined, "reason=\(reason.rawValue)")
        }
        #expect(GhostInputController.instructedReplyFailureNoteKind(
            for: GhostBrainResponse(outcome: .suggestion, suggestion: "   ", opportunityID: sampleID),
            expectedReplyID: sampleID
        ) == .declined)
        #expect(GhostInputController.instructedReplyFailureNoteKind(
            for: GhostBrainResponse(outcome: .silence, suggestion: nil, opportunityID: sampleID, generated: true),
            expectedReplyID: sampleID
        ) == .declined)

        let unreachableCases: [GhostBrainResponse] = [
            .silence(reason: .emptyOutput, opportunityID: sampleID, generated: false),
            .silence(reason: .noSuggestion, opportunityID: sampleID, generated: false),
            .silence(reason: .suggestionsPaused, opportunityID: sampleID, generated: true),
            .silence(reason: .fieldTargetLost, opportunityID: sampleID, generated: true),
            .silence(reason: .promptInjectionScene, opportunityID: sampleID, generated: false),
            .silence(reason: .runtimeUnavailable, opportunityID: sampleID, generated: false),
            .silence(reason: .timeout, opportunityID: sampleID, generated: false),
            .silence(reason: .protocolError, opportunityID: sampleID, generated: false),
            .unavailable,
            .timeout,
            .error,
            .invalidRequest,
            .silence,
        ]
        for response in unreachableCases {
            #expect(GhostInputController.instructedReplyFailureNoteKind(
                for: response,
                expectedReplyID: sampleID
            ) == .unreachable, "outcome=\(response.outcome) reason=\(response.reason ?? "nil")")
        }
        #expect(GhostInputController.instructedReplyFailureNoteKind(
            for: GhostBrainResponse.suggestion("for someone else", source: .cloudPause)
                .stamped(opportunityID: UUID().uuidString, reason: .shown, generated: true),
            expectedReplyID: sampleID
        ) == nil)

        // 1. Mismatched opportunity IDs and responses turning Cloud Pause off restore silently with no note.
        let silentRestores: [@Sendable (String) -> GhostBrainResponse] = [
            { _ in Self.stamped(GhostBrainResponse.suggestion("for someone else", source: .cloudPause)
                .stamped(opportunityID: UUID().uuidString, reason: .shown, generated: true)) },
            { id in GhostBrainResponse.silence(reason: .suggestionsPaused, opportunityID: id)
                .stamped(cloudPauseEnabled: false, replyLabEnabled: true) },
        ]
        for failure in silentRestores {
            try await withCloudPause {
                let h = makeHarness(reply: failure)
                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "restored")
                #expect(!h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
                #expect(h.client.text == original)
                // Command was never removed, so restore never calls insertText.
                #expect(h.client.insertTextCalls.isEmpty)
                #expect(h.client.setMarkedTextCalls.last == "")
                #expect(h.client.markedText.isEmpty)
                #expect(h.events().map(\.kind) == [.dismissed])
                #expect(h.controller.activeCloudReplyIDForTesting == nil)
            }
        }

        // 2. Genuine model declines / post-generation rejections show the declined
        //    ghost note, log stage "declined-note", and auto-clear after ~2.5 s.
        let declinedNote = GhostInputController.instructedReplyDeclinedGhostNote
        let unreachableNote = GhostInputController.instructedReplyUnreachableGhostNote
        let noteDelay = GhostInputController.defaultInstructedReplyDeclinedNoteNanoseconds
        let declinedResponses: [@Sendable (String) -> GhostBrainResponse] = [
            { id in Self.stamped(GhostBrainResponse.silence(reason: .unsupportedFact, opportunityID: id, generated: true)) },
            { id in Self.stamped(GhostBrainResponse.silence(reason: .emptyOutput, opportunityID: id, generated: true)) },
            { id in Self.stamped(GhostBrainResponse(outcome: .suggestion, suggestion: "   ", opportunityID: id)) },
        ]
        for declined in declinedResponses {
            try await withCloudPause {
                let h = makeHarness(reply: declined)
                let cleared = SignalBox()
                h.controller.onInstructedReplyDeclinedNoteClearedForTesting = { cleared.signal() }
                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "declined-note")
                #expect(!h.stages.stages.contains("restored"))
                #expect(h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
                #expect(h.client.markedText == declinedNote)
                #expect(h.client.text == original + declinedNote)
                #expect(h.client.insertTextCalls.isEmpty)
                #expect(h.client.lastSetMarkedTextAttributes?[.foregroundColor] != nil)
                #expect(h.client.lastSetMarkedTextAttributes?[.font] != nil)
                #expect(h.events().map(\.kind) == [.dismissed])
                #expect(h.controller.activeCloudReplyIDForTesting == nil)

                // Wait for the ~2.5 s dismiss timer to arm, then fire it.
                await h.clock.waitForSleep(nanoseconds: noteDelay)
                readopt()
                #expect(h.clock.fireFirst(where: { $0 == noteDelay }) != nil)
                await cleared.wait()
                #expect(!h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
                #expect(h.client.markedText.isEmpty)
                #expect(h.client.text == original)
                #expect(h.client.insertTextCalls.isEmpty)
            }
        }

        // 3. Infrastructure failures (provider returned nothing / CLI signed out /
        //    network / blocked / cancelled / socket timeout) show the distinct
        //    unreachable ghost note, log stage "unreachable-note", and auto-clear.
        let unreachableResponses: [@Sendable (String) -> GhostBrainResponse] = [
            { id in Self.stamped(GhostBrainResponse.silence(reason: .emptyOutput, opportunityID: id, generated: false)) },
            { id in Self.stamped(GhostBrainResponse.silence(reason: .suggestionsPaused, opportunityID: id, generated: true)) },
            { id in Self.stamped(GhostBrainResponse.silence(reason: .noSuggestion, opportunityID: id, generated: false)) },
            { _ in Self.stamped(.unavailable) },
            { _ in Self.stamped(.timeout) },
            { _ in Self.stamped(.error) },
        ]
        for unreachable in unreachableResponses {
            try await withCloudPause {
                let h = makeHarness(reply: unreachable)
                let cleared = SignalBox()
                h.controller.onInstructedReplyDeclinedNoteClearedForTesting = { cleared.signal() }
                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "unreachable-note")
                #expect(!h.stages.stages.contains("restored"))
                #expect(h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
                #expect(h.client.markedText == unreachableNote)
                #expect(h.client.text == original + unreachableNote)
                #expect(h.client.insertTextCalls.isEmpty)
                #expect(h.client.lastSetMarkedTextAttributes?[.foregroundColor] != nil)
                #expect(h.events().map(\.kind) == [.dismissed])
                #expect(h.controller.activeCloudReplyIDForTesting == nil)

                await h.clock.waitForSleep(nanoseconds: noteDelay)
                readopt()
                #expect(h.clock.fireFirst(where: { $0 == noteDelay }) != nil)
                await cleared.wait()
                #expect(!h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
                #expect(h.client.markedText.isEmpty)
                #expect(h.client.text == original)
                #expect(h.client.insertTextCalls.isEmpty)
            }
        }

        // 4. Both ghost notes are removed immediately on Escape, any typed key, click, or blur (never inserted).
        let dismissals: [(String, (Harness) -> Void, String)] = [
            ("escape", { h in
                #expect(h.controller.handle(self.escapeKey, client: h.client))
            }, original),
            ("typed key", { h in
                _ = h.controller.handle(self.key("!", keyCode: 18), client: h.client)
            }, original + "!"),
            ("click", { h in
                h.controller.handleMouseDown(client: h.client)
            }, original),
            ("blur", { h in
                h.controller.handleDeactivateServer(client: h.client)
            }, original),
        ]
        let noteVariants: [(String, String, String, @Sendable (String) -> GhostBrainResponse)] = [
            ("declined", "declined-note", declinedNote, { id in
                Self.stamped(GhostBrainResponse.silence(reason: .emptyOutput, opportunityID: id, generated: true))
            }),
            ("unreachable", "unreachable-note", unreachableNote, { id in
                Self.stamped(GhostBrainResponse.silence(reason: .emptyOutput, opportunityID: id, generated: false))
            }),
        ]
        for (variantLabel, expectedStage, expectedNote, replyBuilder) in noteVariants {
            for (label, dismissAction, expectedText) in dismissals {
                try await withCloudPause {
                    let h = makeHarness(reply: replyBuilder)
                    #expect(h.controller.handle(returnKey, client: h.client))
                    #expect(await waitUntilDone(h) == expectedStage, "\(variantLabel)/\(label)")
                    #expect(h.client.markedText == expectedNote, "\(variantLabel)/\(label)")
                    dismissAction(h)
                    #expect(!h.controller.isInstructedReplyDeclinedNoteVisibleForTesting, "\(variantLabel)/\(label)")
                    #expect(h.client.markedText.isEmpty, "\(variantLabel)/\(label)")
                    #expect(h.client.text == expectedText, "\(variantLabel)/\(label)")
                    #expect(!h.client.insertTextCalls.contains { $0.contains("couldn't") }, "\(variantLabel)/\(label)")
                }
            }
        }
    }

    @Test("Escape while writing removes only the spinner, keeps the command intact, and is swallowed")
    func escapeRestores() async throws {
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(h.client.text == original)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.insertTextCalls.isEmpty)
            #expect(h.events().map(\.kind) == [.dismissed])
            // Cancellation completes cleanly and a late answer never lands.
            await gate.waitForCancel()
            await Task.yield()
            #expect(h.client.text == original)
        }
    }

    @Test("A second Return while writing keeps writing and never sends the command")
    func secondReturnKeepsWriting() async throws {
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.controller.isInstructedReplyWritingForTesting)
            #expect(!h.controller.hasPendingReplyLabSendForTesting)
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
        }
    }

    @Test("The timeout shows the unreachable ghost note and clears cleanly, leaving the command intact")
    func timeoutRestores() async throws {
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            let cleared = SignalBox()
            h.controller.onInstructedReplyDeclinedNoteClearedForTesting = { cleared.signal() }
            h.controller.instructedReplyTimeoutSeconds = 20
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            // Wait for the timeout sleep to arm, then fire it.
            let timeoutNS = UInt64(20 * 1_000_000_000)
            await h.clock.waitForSleep(nanoseconds: timeoutNS)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == timeoutNS }) != nil)
            #expect(await waitUntilDone(h) == "unreachable-note")
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
            #expect(h.client.markedText == GhostInputController.instructedReplyUnreachableGhostNote)
            #expect(h.client.insertTextCalls.isEmpty)

            // Wait for the ~2.5 s dismiss timer to arm, then fire it.
            let noteDelay = GhostInputController.defaultInstructedReplyDeclinedNoteNanoseconds
            await h.clock.waitForSleep(nanoseconds: noteDelay)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == noteDelay }) != nil)
            await cleared.wait()
            #expect(!h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
            #expect(h.client.text == original)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.insertTextCalls.isEmpty)
        }
    }

    @Test("Any other key clears the spinner first without rewriting the command, then types normally")
    func otherKeyRestoresThenTypes() async throws {
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            _ = h.controller.handle(key("!", keyCode: 18), client: h.client)
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(h.client.text == original + "!")
            #expect(h.client.markedText.isEmpty)
            let clearIndex = try #require(h.client.hostCalls.lastIndex(of: "mark:"))
            let typedIndex = try #require(h.client.hostCalls.lastIndex(of: "insert:!"))
            #expect(clearIndex < typedIndex)
            #expect(!h.client.insertTextCalls.contains(command))
        }
    }

    @Test("A click, commitComposition, or deactivation while writing removes only the spinner and leaves the command intact")
    func compositionEndingsRestore() async throws {
        let endings: [(String, (GhostInputController, FakeIMKTextInputClient) -> Void)] = [
            ("click", { controller, client in controller.handleMouseDown(client: client) }),
            ("mouse event", { controller, client in
                let event = NSEvent.mouseEvent(
                    with: .leftMouseDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )
                _ = controller.handle(event, client: client)
            }),
            ("commitComposition", { controller, client in controller.commitComposition(client) }),
            ("deactivate", { controller, client in controller.handleDeactivateServer(client: client) }),
        ]
        for (label, end) in endings {
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(gate: gate)
                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitForStart(gate)
                end(h.controller, h.client)
                #expect(!h.controller.isInstructedReplyWritingForTesting, "\(label)")
                #expect(h.client.text == original, "\(label)")
                #expect(h.client.markedText.isEmpty, "\(label)")
                #expect(h.client.insertTextCalls.isEmpty, "\(label)")
                #expect(!Self.hasAnimationArtifact(h.client.text), "\(label)")
                #expect(h.events().map(\.kind) == [.dismissed], "\(label)")
                await gate.waitForCancel()
                await Task.yield()
                #expect(h.client.text == original, "\(label)")
            }
        }
    }

    // MARK: - Host quirks: misreported markedRange, committed spinner, non-empty selection, offset mismatch, replacementRange ignored

    @Test("Host misreporting markedRange (e.g. location 0) still animates, verifies via command text, and inserts or drops safely")
    func misreportedMarkedRangeAtZero() async throws {
        // 1. Success path: host reports markedRange at location 0 with length > 0.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            let tickSignal = SignalBox()
            h.controller.onInstructedReplySpinnerTickForTesting = { tickSignal.signal() }
            let firstFrame = Self.firstFrame
            h.client.markedRangeOverride = NSRange(location: 0, length: firstFrame.utf16.count)

            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            #expect(h.client.text == original + firstFrame)

            // Spinner animates even though markedRange.location == 0 != caret.
            let spinnerNS = Self.spinnerNS
            await h.clock.waitForSleep(nanoseconds: spinnerNS)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == spinnerNS }) != nil)
            await tickSignal.wait()
            readopt()
            #expect(h.client.setMarkedTextCalls.count == 2)
            #expect(h.client.setMarkedTextCalls.last == Self.waitingFrames(2)[1])

            // Reply arrives: verified via command text + draft tail and replaces commandRange cleanly.
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            #expect(h.client.markedText.isEmpty)
            #expect(!Self.hasAnimationArtifact(h.client.text))
        }

        // 2. Field mutated underneath while markedRange is misreported at 0: drops safely, clears marked spinner, logs "lost".
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.client.markedRangeOverride = NSRange(location: 0, length: 10)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            h.client.text = "Different draft altogether"
            let insertsBefore = h.client.insertTextCalls.count
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "lost")
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.setMarkedTextCalls.last == "")
            #expect(h.client.text == "Different draft altogether")
        }

        // 3. Restore when markedRange misreports NSNotFound with empty selection
        //    still calls setMarkedText("") (mirroring ghost dismissal) and clears the spinner.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.client.markedRangeOverride = NSRange(location: NSNotFound, length: 0)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            #expect(h.client.text == original + Self.firstFrame)
            let marksBefore = h.client.setMarkedTextCalls.count
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(h.client.setMarkedTextCalls.count == marksBefore + 1)
            #expect(h.client.setMarkedTextCalls.last == "")
            #expect(h.client.text == original)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.insertTextCalls.isEmpty)
            #expect(h.stages.stages.contains("restored"))
        }
    }

    @Test("Host committing the spinner stops animation, lets restore remove only the active frame, and lets success replace command+spinner")
    func committedSpinnerHandledSafely() async throws {
        // 1. Spinner tick after host commits spinner stops animating without re-marking a second spinner.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            let tickSignal = SignalBox()
            h.controller.onInstructedReplySpinnerTickForTesting = { tickSignal.signal() }
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            #expect(h.client.setMarkedTextCalls.count == 1)

            // Host commits the spinner after the untouched command.
            h.client.simulateHostUnmark()
            #expect(h.client.text == original + Self.firstFrame)

            let spinnerNS = Self.spinnerNS
            await h.clock.waitForSleep(nanoseconds: spinnerNS)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == spinnerNS }) != nil)
            await tickSignal.wait()
            readopt()
            // Never re-marks a second spinner, and keeps the job alive for finish.
            #expect(h.client.setMarkedTextCalls.count == 1)
            #expect(h.controller.isInstructedReplyWritingForTesting)

            // Reply finishes: replaces command + committed spinner in one insertText call.
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            #expect(!Self.hasAnimationArtifact(h.client.text))
        }

        // 2. Restore after host commits spinner removes ONLY the committed frame via insertText("", replacementRange: frameRange).
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            let frame0 = Self.firstFrame
            h.client.simulateHostUnmark()
            #expect(h.client.text == original + frame0)

            h.controller.handleMouseDown(client: h.client)
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(h.client.text == original)
            #expect(h.client.insertTextCalls.last == "")
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: (original as NSString).length, length: frame0.utf16.count))
        }

        // 3. Host commits the job's current frame (for every frame index) and keeps caret before spinner -> success replaces command+spinner cleanly.
        for (frameIndex, frame) in Self.waitingFrames(3).enumerated() {
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(gate: gate)
                let tickSignal = SignalBox()
                h.controller.onInstructedReplySpinnerTickForTesting = { tickSignal.signal() }
                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                let spinnerNS = Self.spinnerNS
                for step in 0..<frameIndex {
                    await h.clock.waitForSleep(nanoseconds: spinnerNS)
                    readopt()
                    #expect(h.clock.fireFirst(where: { $0 == spinnerNS }) != nil)
                    await tickSignal.wait(count: step + 1)
                    readopt()
                }
                #expect(h.client.markedText == frame)
                h.client.simulateHostUnmark(keepCaretBeforeSpinner: true)
                #expect(h.client.text == original + frame)

                gate.release(with: defaultSuccessResponse(replyID: replyID))
                #expect(await waitUntilDone(h) == "inserted")
                #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            }
        }

        // 4. Committed-frame matching matches ONLY the job's current frame (not
        //    longest-first across all frames), so writer's trailing ".." is never eaten.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            let frame0 = Self.firstFrame
            h.client.simulateHostUnmark()
            h.client.text = original + frame0 + ".."
            h.client.selection = NSRange(location: (original as NSString).length, length: 0)

            h.controller.handleMouseDown(client: h.client)
            #expect(h.client.text == original + "..")
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: (original as NSString).length, length: frame0.utf16.count))
        }
    }

    @Test("Restore and finish never touch a non-empty selection, and draft-tail mismatch drops safely and clears committed spinner")
    func selectionAndDraftTailProtection() async throws {
        // 1. Non-empty selection during finish: reply dropped, selection untouched, stage "lost".
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            h.client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            h.client.selection = NSRange(location: 10, length: 9)
            let insertsBefore = h.client.insertTextCalls.count
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "lost")
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.text == original)
            #expect(!h.events().contains { $0.kind == .shown || $0.kind == .acceptedAll })
        }

        // 2. Non-empty selection during restore (even with committed spinner): never touches field, stage "lost".
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            h.client.simulateHostUnmark()
            let textWithSpinner = h.client.text
            h.client.selection = NSRange(location: 0, length: 8)
            let insertsBefore = h.client.insertTextCalls.count
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.text == textWithSpinner)
            #expect(h.stages.stages.contains("lost"))
        }

        // 3. Draft-tail fingerprint changed underneath while commandRange text coincidentally matches: drops safely, clears marked spinner, stage "lost".
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            // Replace same-length prefix before commandRange ("Hey Maya, " -> "Hey Alex, ") while spinner is marked.
            let frame0 = Self.firstFrame
            h.client.text = "Hey Alex, " + command + frame0
            let insertsBefore = h.client.insertTextCalls.count
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "lost")
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.text == "Hey Alex, " + command)
        }

        // 4. Draft-tail changed AND host committed spinner with empty selection: "lost" path removes the exact committed spinner frame.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            let frame0 = Self.firstFrame
            h.client.simulateHostUnmark()
            h.client.text = "Hey Alex, " + command + frame0
            h.client.selection = NSRange(location: ("Hey Alex, " + command).utf16.count, length: 0)
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "lost")
            #expect(h.client.text == "Hey Alex, " + command)
            #expect(h.client.insertTextCalls.last == "")
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: (original as NSString).length, length: frame0.utf16.count))
        }
    }

    @Test("Pre-start offset mismatch swallows only the first Return and logs offset-mismatch without locking out later Returns")
    func preStartOffsetMismatchSwallowsReturn() async throws {
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(recorder: recorder)
            h.client.attributedSubstringOverride = { range in
                if range.location == 0 { return self.original }
                return "SHIFTED_TEXT"
            }
            // First Return MUST be swallowed (true) so the host never sends literal `@@ ...`.
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(!h.controller.hasPendingReplyLabSendForTesting)
            #expect(h.client.setMarkedTextCalls.isEmpty)
            #expect(h.client.insertTextCalls.isEmpty)
            #expect(recorder.calls.isEmpty)
            #expect(h.stages.stages == ["offset-mismatch"])

            // Second Return on the same unchanged mismatch passes through (false) instead of locking out Return forever.
            #expect(!h.controller.handle(returnKey, client: h.client))
            #expect(h.stages.stages == ["offset-mismatch"])
        }
    }

    @Test("Host ignoring replacementRange on insertText preserves the command, never inserts twice, and logs replacement-ignored")
    func ignoredReplacementRangeOnInsert() async throws {
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.client.honorsReplacementRange = false
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "replacement-ignored")
            #expect(h.client.insertTextCalls.count == 1)
            #expect(h.client.text == original + "Thursday works, but I'll be a bit late!")
            #expect(h.client.markedText.isEmpty)
            #expect(!h.events().contains { $0.kind == .shown || $0.kind == .acceptedAll })
        }
    }

    @Test("Async calm host defers post-insert verification before reporting inserted or replacement-ignored and Reply Lab outcomes")
    func asyncCalmHostDefersPostInsertVerification() async throws {
        let verifyDelay = GhostInputController.instructedReplyAsyncPostInsertVerifyNanoseconds

        // 1. Success on an async Chromium host (`appliesInsertsImmediately = false`):
        //    must NOT falsely log "replacement-ignored" before `settle()`.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(bundle: "com.google.Chrome", gate: gate)
            h.client.appliesInsertsImmediately = false
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            gate.release(with: defaultSuccessResponse(replyID: replyID))

            // Wait for the deferred 100 ms post-insert verification sleep to arm.
            await h.clock.waitForSleep(nanoseconds: verifyDelay)
            readopt()
            // Host has not applied the insert yet: no premature decision or outcomes.
            #expect(h.client.text == original)
            #expect(h.stages.stages == ["writing"])
            #expect(h.events().isEmpty)

            // Host settles the insert, then the deferred check runs.
            h.client.settle()
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll])
            #expect(h.controller.activeCloudReplyIDForTesting == replyID)
        }

        // 2. Async host that actually ignores `replacementRange`: after settle +
        //    deferred verification, logs "replacement-ignored" and skips Reply Lab outcomes.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(bundle: "com.google.Chrome", gate: gate)
            h.client.appliesInsertsImmediately = false
            h.client.honorsReplacementRange = false
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            gate.release(with: defaultSuccessResponse(replyID: replyID))

            await h.clock.waitForSleep(nanoseconds: verifyDelay)
            readopt()
            h.client.settle()
            #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
            #expect(await waitUntilDone(h) == "replacement-ignored")
            #expect(h.client.insertTextCalls.count == 1)
            #expect(h.events().isEmpty)
        }

        // 3. Return arriving within the 100 ms deferred verification window flushes
        //    verification synchronously before noteCommitKey so Reply Lab attributes
        //    the send to the inserted reply without duplicate events.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(bundle: "com.google.Chrome", gate: gate)
            h.client.appliesInsertsImmediately = false
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            gate.release(with: defaultSuccessResponse(replyID: replyID))

            await h.clock.waitForSleep(nanoseconds: verifyDelay)
            readopt()
            // Host settles the reply, and the writer hits Return BEFORE the 100 ms timer fires.
            h.client.settle()
            #expect(h.stages.stages == ["writing"])
            #expect(h.events().isEmpty)

            #expect(!h.controller.handle(returnKey, client: h.client))
            #expect(h.stages.stages == ["writing", "inserted"])
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll])
            #expect(h.controller.activeCloudReplyIDForTesting == replyID)
            #expect(h.controller.pendingReplyLabSendReplyIDForTesting == replyID)
            #expect(h.controller.messageAcceptedReplyIDsForTesting == [replyID])

            // Host clears the field on send: `.sent` and `.message` attribute to `replyID`.
            h.client.setText("")
            h.controller.resolvePendingReplyLabSendForTesting(client: h.client, final: true)
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll, .sent, .message])
            #expect(h.events().first { $0.kind == .sent }?.replyID == replyID)
            #expect(h.events().first { $0.kind == .message }?.linkedReplyIDs == [replyID])
        }

        // 4. Key arriving BEFORE the async host settles sees the command still
        //    present: treat the early flush as inconclusive (keep the deferred
        //    timer/verification and attribute provisionally) instead of falsely
        //    concluding "replacement-ignored" and clearing `activeCloudReply`.
        for readsLag in [false, true] {
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(bundle: "com.google.Chrome", gate: gate)
                if readsLag {
                    h.client.readsLagMutations = true
                } else {
                    h.client.appliesInsertsImmediately = false
                }
                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                if readsLag { h.client.settle() }
                gate.release(with: defaultSuccessResponse(replyID: replyID))

                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                // Host has NOT settled yet: cached read still shows the command.
                #expect(h.stages.stages == ["writing"])
                #expect(h.events().isEmpty)

                // A key arrives before the async host settles: inconclusive!
                _ = h.controller.handle(key("!", keyCode: 18), client: h.client)
                #expect(h.stages.stages == ["writing"], "readsLag=\(readsLag)")
                #expect(!h.stages.stages.contains("replacement-ignored"), "readsLag=\(readsLag)")
                #expect(h.controller.activeCloudReplyIDForTesting == replyID, "readsLag=\(readsLag)")
                #expect(h.events().map(\.kind) == [.shown, .acceptedAll], "readsLag=\(readsLag)")
                #expect(h.controller.messageAcceptedReplyIDsForTesting == [replyID], "readsLag=\(readsLag)")

                // A second early key before settle does not duplicate provisional outcomes.
                _ = h.controller.handle(key("?", keyCode: 44), client: h.client)
                #expect(h.stages.stages == ["writing"], "readsLag=\(readsLag)")
                #expect(h.events().map(\.kind) == [.shown, .acceptedAll], "readsLag=\(readsLag)")

                // Host settles, then the deferred timer completes as "inserted" without duplicating outcomes.
                h.client.settle()
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil, "readsLag=\(readsLag)")
                #expect(await waitUntilDone(h) == "inserted", "readsLag=\(readsLag)")
                #expect(h.stages.stages == ["writing", "inserted"], "readsLag=\(readsLag)")
                #expect(h.controller.activeCloudReplyIDForTesting == replyID, "readsLag=\(readsLag)")
                #expect(h.events().map(\.kind) == [.shown, .acceptedAll], "readsLag=\(readsLag)")
            }
        }

        // 5. Async host that ACTUALLY ignores `replacementRange`: an early key
        //    before settle stays inconclusive, then the deferred timer after settle
        //    concludes "replacement-ignored", clears provisional attribution,
        //    strips matching IDs from pendingReplyLabSend, and emits a text-free
        //    `.retracted` correction outcome so events() stay consistent.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(bundle: "com.google.Chrome", gate: gate)
            h.client.appliesInsertsImmediately = false
            h.client.honorsReplacementRange = false
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            gate.release(with: defaultSuccessResponse(replyID: replyID))

            await h.clock.waitForSleep(nanoseconds: verifyDelay)
            readopt()
            _ = h.controller.handle(key("!", keyCode: 18), client: h.client)
            #expect(h.stages.stages == ["writing"])
            #expect(h.controller.activeCloudReplyIDForTesting == replyID)
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll])

            // Simulate a plain-Return pending send captured during the provisional
            // window (referencing `replyID` in both `replyID` and `linkedReplyIDs`).
            h.controller.noteCommitKeyForTesting(h.client, sends: true)
            #expect(h.controller.pendingReplyLabSendReplyIDForTesting == replyID)
            #expect(h.controller.pendingReplyLabSendLinkedReplyIDsForTesting == [replyID])

            h.client.settle()
            #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
            #expect(await waitUntilDone(h) == "replacement-ignored")
            #expect(h.controller.activeCloudReplyIDForTesting == nil)
            #expect(h.controller.messageAcceptedReplyIDsForTesting.isEmpty)
            #expect(h.controller.pendingReplyLabSendReplyIDForTesting == nil)
            #expect(h.controller.pendingReplyLabSendLinkedReplyIDsForTesting == [])
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll, .retracted])
            let retracted = try #require(h.events().last)
            #expect(retracted.replyID == replyID)
            #expect(retracted.sentText == nil)
            #expect(retracted.acceptedCharacters == nil)
            #expect(retracted.isValid)

            // When the pending send later clears, no `.sent` is emitted for the
            // retracted reply and `.message` carries no link to it.
            h.client.setText("")
            h.controller.resolvePendingReplyLabSendForTesting(client: h.client, final: true)
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll, .retracted, .message])
            #expect(!h.events().contains { $0.kind == .sent })
            #expect(h.events().last?.linkedReplyIDs == [])
        }

        // 6. During the deferred verification window on a calm host, a lagging
        //    caret in the same field does NOT bump `replyLabFieldGeneration`,
        //    while a REAL same-app field switch DOES bump it, clears provisional
        //    attribution, and cancels the pending verification.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(bundle: "com.google.Chrome", gate: gate)
            h.client.readsLagMutations = true
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            h.client.settle()
            gate.release(with: defaultSuccessResponse(replyID: replyID))

            await h.clock.waitForSleep(nanoseconds: verifyDelay)
            readopt()
            // Key 1 in the same field triggers provisional attribution and sets fallbackOwner.
            let genBeforeKeys = h.controller.replyLabFieldGenerationForTesting
            _ = h.controller.handle(key("!", keyCode: 18), client: h.client)
            #expect(h.controller.replyLabFieldGenerationForTesting == genBeforeKeys)
            #expect(h.controller.activeCloudReplyIDForTesting == replyID)
            // Key 2 sees the lagging pre-insert caret in the same field: still NOT a real switch.
            _ = h.controller.handle(key("?", keyCode: 44), client: h.client)
            #expect(h.controller.replyLabFieldGenerationForTesting == genBeforeKeys)
            #expect(h.controller.activeCloudReplyIDForTesting == replyID)

            // Now simulate a REAL same-app field switch in Chrome (different caret 0)
            // even while `attributedSubstring` at commandRange still happens to match.
            h.client.setText(original, caret: 0)
            _ = h.controller.handle(key("a", keyCode: 0), client: h.client)
            #expect(h.controller.replyLabFieldGenerationForTesting != genBeforeKeys)
            #expect(h.controller.activeCloudReplyIDForTesting == nil)
            #expect(h.controller.messageAcceptedReplyIDsForTesting.isEmpty)
        }
    }

    @Test("Stale-read Chromium/Electron host and commit-on-clear host never delete text after caret on finish, lost, or restore")
    func staleReadAndCommitOnClearHostsPreserveTextAfterCaret() async throws {
        let verifyDelay = GhostInputController.instructedReplyAsyncPostInsertVerifyNanoseconds
        let before = "Hi there "
        let cmd = "@@ say no"
        let replyText = "No thanks."
        let tailCases: [(String, String)] = [
            ("caret-at-end", ""),
            ("text-after-caret", " -- sent from my phone, call me later"),
        ]

        // 1. Stale-read Chromium host (`readsLagMutations = true`, both clamp and at-caret modes):
        //    markedRange() is read BEFORE setMarkedText(""), so spinnerLength stays 0 and
        //    text after the caret is never eaten.
        for clamp in [true, false] {
            for (label, after) in tailCases {
                try await withCloudPause {
                    let gate = InstructedReplyGate()
                    let h = makeHarness(
                        text: before + cmd + after,
                        bundle: "com.google.Chrome",
                        gate: gate
                    )
                    h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                    h.client.readsLagMutations = true
                    h.client.clampOutOfRangeReplacement = clamp

                    #expect(h.controller.handle(returnKey, client: h.client))
                    let replyID = await waitForStart(gate)
                    // Renderer acks the marked spinner while the cloud call is in flight.
                    h.client.settle()
                    #expect(h.client.text == before + cmd + Self.firstFrame + after)

                    gate.release(with: Self.stamped(
                        GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                            .stamped(opportunityID: replyID, reason: .shown, generated: true)
                    ))
                    await h.clock.waitForSleep(nanoseconds: verifyDelay)
                    readopt()
                    h.client.settle()
                    #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                    #expect(await waitUntilDone(h) == "inserted", "\(label) clamp=\(clamp)")
                    #expect(h.client.text == before + replyText + after, "\(label) clamp=\(clamp)")
                    #expect(h.client.insertTextReplacementRanges.last == NSRange(
                        location: (before as NSString).length,
                        length: (cmd as NSString).length
                    ), "\(label) clamp=\(clamp)")
                }
            }
        }

        // 2. Stale-read host on the failed-verification ("lost") branch with text after caret:
        //    skips committed-frame lookup because markedRange was non-empty before clear,
        //    so zero characters after the caret are deleted.
        try await withCloudPause {
            let after = " -- sent from my phone, call me later"
            let gate = InstructedReplyGate()
            let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
            h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
            h.client.readsLagMutations = true
            h.client.clampOutOfRangeReplacement = true

            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            // Renderer acks spinner, then the prefix before the command changes underneath while spinner remains marked.
            h.client.settle()
            let mutatedPrefix = "Yo there "
            h.client.text = mutatedPrefix + cmd + Self.firstFrame + after
            h.client.settle()
            let insertsBefore = h.client.insertTextCalls.count

            gate.release(with: Self.stamped(
                GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                    .stamped(opportunityID: replyID, reason: .shown, generated: true)
            ))
            #expect(await waitUntilDone(h) == "lost")
            h.client.settle()
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.text == mutatedPrefix + cmd + after)
        }

        // 3. Stale-read host on restore (Escape / click) with text after caret:
        //    clears marked spinner only, never calls insertText(""), preserves trailing text.
        try await withCloudPause {
            let after = " -- sent from my phone, call me later"
            let gate = InstructedReplyGate()
            let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
            h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
            h.client.readsLagMutations = true
            h.client.clampOutOfRangeReplacement = true

            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            h.client.settle()

            #expect(h.controller.handle(escapeKey, client: h.client))
            h.client.settle()
            #expect(h.client.insertTextCalls.isEmpty)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.text == before + cmd + after)
        }

        // 4. Commit-on-clear host (`commitsMarkedTextOnClear = true`):
        //    spinnerLength is 0 on insertText, and verifyAndCompleteInstructedReplyInsert's
        //    trailing-frame cleanup removes ONLY the committed frame, preserving text after caret.
        for (label, after) in tailCases {
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.commitsMarkedTextOnClear = true

                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                gate.release(with: Self.stamped(
                    GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                        .stamped(opportunityID: replyID, reason: .shown, generated: true)
                ))
                #expect(await waitUntilDone(h) == "inserted", "\(label)")
                #expect(h.client.text == before + replyText + after, "\(label)")
                #expect(h.client.markedText.isEmpty, "\(label)")
            }
        }

        // 5. `seq5m`: Stale-read Chromium host that ALSO misreports
        //    `markedRange() == NSNotFound` (both clamp modes, with and without
        //    text after caret): never extends `replacementRange` over real text
        //    after the caret on finish, lost, or restore.
        for clamp in [true, false] {
            for (label, after) in tailCases {
                try await withCloudPause {
                    let gate = InstructedReplyGate()
                    let h = makeHarness(
                        text: before + cmd + after,
                        bundle: "com.google.Chrome",
                        gate: gate
                    )
                    h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                    h.client.readsLagMutations = true
                    h.client.clampOutOfRangeReplacement = clamp
                    h.client.markedRangeOverride = NSRange(location: NSNotFound, length: 0)

                    #expect(h.controller.handle(returnKey, client: h.client))
                    let replyID = await waitForStart(gate)
                    h.client.settle()
                    #expect(h.client.text == before + cmd + Self.firstFrame + after)

                    gate.release(with: Self.stamped(
                        GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                            .stamped(opportunityID: replyID, reason: .shown, generated: true)
                    ))
                    await h.clock.waitForSleep(nanoseconds: verifyDelay)
                    readopt()
                    h.client.settle()
                    #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                    #expect(await waitUntilDone(h) == "inserted", "seq5m \(label) clamp=\(clamp)")
                    #expect(h.client.text == before + replyText + after, "seq5m \(label) clamp=\(clamp)")
                    #expect(h.client.insertTextReplacementRanges.last == NSRange(
                        location: (before as NSString).length,
                        length: (cmd as NSString).length
                    ), "seq5m \(label) clamp=\(clamp)")
                }
            }
        }

        // 6. `seq5m` on lost and restore with text after caret: clearing marked
        //    text removes the hidden spinner without deleting text after caret.
        try await withCloudPause {
            let after = " -- sent from my phone, call me later"
            let gate = InstructedReplyGate()
            let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
            h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
            h.client.readsLagMutations = true
            h.client.clampOutOfRangeReplacement = true
            h.client.markedRangeOverride = NSRange(location: NSNotFound, length: 0)

            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            h.client.settle()
            let mutatedPrefix = "Yo there "
            h.client.text = mutatedPrefix + cmd + Self.firstFrame + after
            h.client.settle()
            let insertsBefore = h.client.insertTextCalls.count

            gate.release(with: Self.stamped(
                GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                    .stamped(opportunityID: replyID, reason: .shown, generated: true)
            ))
            #expect(await waitUntilDone(h) == "lost")
            h.client.settle()
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.text == mutatedPrefix + cmd + after)
        }

        try await withCloudPause {
            let after = " -- sent from my phone, call me later"
            let gate = InstructedReplyGate()
            let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
            h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
            h.client.readsLagMutations = true
            h.client.clampOutOfRangeReplacement = true
            h.client.markedRangeOverride = NSRange(location: NSNotFound, length: 0)

            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            h.client.settle()

            #expect(h.controller.handle(escapeKey, client: h.client))
            await h.clock.waitForSleep(nanoseconds: verifyDelay)
            readopt()
            h.client.settle()
            #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
            #expect(await waitUntilDone(h) == "restored")
            h.client.settle()
            #expect(h.client.insertTextCalls.isEmpty)
            #expect(h.client.text == before + cmd + after)
        }

        // 7. Stale-read Chromium host where spinner genuinely committed before
        //    finish: deferred verification removes ONLY the trailing committed
        //    spinner and preserves text after caret.
        for (label, after) in tailCases {
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.readsLagMutations = true
                h.client.clampOutOfRangeReplacement = true

                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                h.client.settle()
                h.client.simulateHostUnmark()

                gate.release(with: Self.stamped(
                    GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                        .stamped(opportunityID: replyID, reason: .shown, generated: true)
                ))
                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                h.client.settle()
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                #expect(await waitUntilDone(h) == "inserted", "committed-calm \(label)")
                h.client.settle()
                #expect(h.client.text == before + replyText + after, "committed-calm \(label)")
            }
        }

        // 8. Calm host with honestly committed spinner (`simulateHostUnmark()`)
        //    on lost and restore: schedules the ~100 ms settle check, deletes
        //    ONLY the exact spinner frame when command is still at commandRange
        //    and selection is empty, and logs "restored" only when that holds.
        for (label, after) in tailCases {
            // 8a. Calm lost with pre-committed spinner (draft tail changed, command still present).
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.readsLagMutations = true
                h.client.clampOutOfRangeReplacement = true
                let cleaned = SignalBox()
                h.controller.onInstructedReplyCalmCleanupCompletedForTesting = { cleaned.signal() }

                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                h.client.settle()
                h.client.simulateHostUnmark()
                let mutatedPrefix = "Yo there "
                h.client.text = mutatedPrefix + cmd + Self.firstFrame + after
                h.client.settle()

                gate.release(with: Self.stamped(
                    GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                        .stamped(opportunityID: replyID, reason: .shown, generated: true)
                ))
                #expect(await waitUntilDone(h) == "lost", "calm-lost-precommit \(label)")
                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                h.client.settle()
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                await cleaned.wait()
                h.client.settle()
                #expect(h.client.text == mutatedPrefix + cmd + after, "calm-lost-precommit \(label)")
            }

            // 8b. Calm restore with pre-committed spinner -> deletes spinner after settle and logs "restored".
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.readsLagMutations = true
                h.client.clampOutOfRangeReplacement = true

                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitForStart(gate)
                h.client.settle()
                h.client.simulateHostUnmark()

                #expect(h.controller.handle(escapeKey, client: h.client))
                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                h.client.settle()
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                #expect(await waitUntilDone(h) == "restored", "calm-restore-precommit \(label)")
                h.client.settle()
                #expect(h.client.text == before + cmd + after, "calm-restore-precommit \(label)")
            }
        }

        // 8c. Calm restore when command disappeared (or selection became non-empty)
        //     before settle: deletes nothing and logs "lost" (never "restored").
        for scenario in ["command-changed", "non-empty-selection"] {
            try await withCloudPause {
                let after = " -- sent from my phone, call me later"
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.readsLagMutations = true
                h.client.clampOutOfRangeReplacement = true

                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitForStart(gate)
                h.client.settle()
                h.client.simulateHostUnmark()

                #expect(h.controller.handle(escapeKey, client: h.client))
                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                let frame0 = Self.firstFrame
                if scenario == "command-changed" {
                    h.client.setText(before + "@@ zzz zz" + frame0 + after, caret: (before + "@@ zzz zz").utf16.count)
                } else {
                    h.client.selection = NSRange(location: 0, length: 5)
                    h.client.settle()
                }
                let expectedUnchanged = h.client.text
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                #expect(await waitUntilDone(h) == "lost", "\(scenario)")
                #expect(!h.stages.stages.contains("restored"), "\(scenario)")
                #expect(h.client.insertTextCalls.isEmpty, "\(scenario)")
                #expect(h.client.text == expectedUnchanged, "\(scenario)")
            }
        }

        // 9. Calm host note path (including timeout -> unreachable note) with
        //    stale reads + misreported markedRange AND with host-committed
        //    spinner/note: never deletes text after caret synchronously, and
        //    cleans committed spinner/note after ~100 ms settle.
        for preCommitAll in [false, true] {
            try await withCloudPause {
                let after = " -- sent from my phone, call me later"
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, bundle: "com.google.Chrome", gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.readsLagMutations = true
                h.client.clampOutOfRangeReplacement = true
                if !preCommitAll {
                    h.client.markedRangeOverride = NSRange(location: NSNotFound, length: 0)
                }
                h.controller.instructedReplyTimeoutSeconds = 20
                let cleared = SignalBox()
                h.controller.onInstructedReplyDeclinedNoteClearedForTesting = { cleared.signal() }

                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitForStart(gate)
                h.client.settle()
                if preCommitAll {
                    h.client.simulateHostUnmark()
                }

                // Trigger timeout -> enters showInstructedReplyFailureNote(.unreachable).
                let timeoutNS = UInt64(20 * 1_000_000_000)
                await h.clock.waitForSleep(nanoseconds: timeoutNS)
                readopt()
                #expect(h.clock.fireFirst(where: { $0 == timeoutNS }) != nil)
                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                // Before settle: zero synchronous insertText("") deletions.
                #expect(h.client.insertTextCalls.isEmpty, "preCommitAll=\(preCommitAll)")

                h.client.settle()
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                #expect(await waitUntilDone(h) == "unreachable-note", "preCommitAll=\(preCommitAll)")
                h.client.settle()
                #expect(
                    h.client.text == before + cmd + GhostInputController.instructedReplyUnreachableGhostNote + after,
                    "preCommitAll=\(preCommitAll)"
                )

                if preCommitAll {
                    h.client.simulateHostUnmark()
                }
                #expect(h.controller.handle(escapeKey, client: h.client))
                await h.clock.waitForSleep(nanoseconds: verifyDelay)
                readopt()
                h.client.settle()
                #expect(h.clock.fireFirst(where: { $0 == verifyDelay }) != nil)
                await cleared.wait()
                readopt()
                h.client.settle()
                #expect(h.client.text == before + cmd + after, "preCommitAll=\(preCommitAll)")
                if !preCommitAll {
                    #expect(h.client.insertTextCalls.isEmpty)
                }
            }
        }

        // 10. Sync commit-on-clear host (`commitsMarkedTextOnClear = true`) for
        //     lost, restore, and note clear: fresh read after clearing removes
        //     committed spinners and notes regardless of hadMarkedSpinner/hadMarkedNote.
        for (label, after) in tailCases {
            // 10a. Commit-on-clear `lost` (draft tail changed while spinner marked).
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.commitsMarkedTextOnClear = true

                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                let mutatedPrefix = "Yo there "
                h.client.text = mutatedPrefix + cmd + Self.firstFrame + after

                gate.release(with: Self.stamped(
                    GhostBrainResponse.suggestion(replyText, register: .chat, source: .cloudPause)
                        .stamped(opportunityID: replyID, reason: .shown, generated: true)
                ))
                #expect(await waitUntilDone(h) == "lost", "coc-lost \(label)")
                #expect(h.client.text == mutatedPrefix + cmd + after, "coc-lost \(label)")
            }

            // 10b. Commit-on-clear `restore` (Escape while spinner marked).
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let h = makeHarness(text: before + cmd + after, gate: gate)
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.commitsMarkedTextOnClear = true

                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitForStart(gate)
                #expect(h.controller.handle(escapeKey, client: h.client))
                #expect(h.stages.stages.contains("restored"), "coc-restore \(label)")
                #expect(h.client.text == before + cmd + after, "coc-restore \(label)")
                #expect(h.client.markedText.isEmpty, "coc-restore \(label)")
            }

            // 10c. Commit-on-clear `note clear` (decline note shown, then cleared by Escape).
            try await withCloudPause {
                let h = makeHarness(
                    text: before + cmd + after,
                    reply: { id in
                        Self.stamped(GhostBrainResponse.silence(reason: .emptyOutput, opportunityID: id, generated: true))
                    }
                )
                h.client.setText(before + cmd + after, caret: (before + cmd as NSString).length)
                h.client.commitsMarkedTextOnClear = true

                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "declined-note", "coc-note \(label)")
                #expect(h.client.markedText == GhostInputController.instructedReplyDeclinedGhostNote, "coc-note \(label)")

                #expect(h.controller.handle(escapeKey, client: h.client))
                #expect(!h.controller.isInstructedReplyDeclinedNoteVisibleForTesting, "coc-note \(label)")
                #expect(h.client.text == before + cmd + after, "coc-note \(label)")
                #expect(h.client.markedText.isEmpty, "coc-note \(label)")
            }
        }
    }

    @Test("Only one job at a time per controller")
    func oneJobAtATime() async throws {
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate, recorder: recorder)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            let firstID = h.controller.instructedReplyIDForTesting
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.controller.instructedReplyIDForTesting == firstID)
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(recorder.calls.count == 1)
        }
    }

    @Test("Secure Input mid-request removes only marked spinner without extra reads, and Secure Input + Return is swallowed")
    func secureInputMidRequestAndSwallowedReturn() async throws {
        // 1. Secure Input + finish while spinner is marked: clears marked spinner with zero extra reads; command stays untouched.
        try await withCloudPause {
            var secure = false
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.controller.secureEventInputOverrideForTesting = { secure }
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            secure = true
            h.client.resetCallCounts()

            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "restored")
            #expect(h.client.text == original)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.insertTextCalls.isEmpty)
            #expect(h.client.selectedRangeCalls == 0)
            #expect(h.client.attributedSubstringCalls == 0)
            #expect(h.client.bundleIdentifierCalls == 0)
        }

        // 2. Secure Input + finish when spinner is unmarked: zero reads beyond markedRange, zero writes, logs "lost".
        try await withCloudPause {
            var secure = false
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.controller.secureEventInputOverrideForTesting = { secure }
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            h.client.simulateHostUnmark()
            let textBefore = h.client.text
            let insertsBefore = h.client.insertTextCalls.count
            let marksBefore = h.client.setMarkedTextCalls.count
            secure = true
            h.client.resetCallCounts()

            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "lost")
            #expect(h.client.text == textBefore)
            #expect(h.client.insertTextCalls.count == insertsBefore)
            #expect(h.client.setMarkedTextCalls.count == marksBefore)
            #expect(h.client.selectedRangeCalls == 0)
            #expect(h.client.attributedSubstringCalls == 0)
            #expect(h.client.bundleIdentifierCalls == 0)
        }

        // 3. Secure Input mid-request + Return / keypad Enter: removes spinner and swallows Return so host never sends `@@`.
        for commitKey in [returnKey, keypadEnterKey] {
            try await withCloudPause {
                var secure = false
                let gate = InstructedReplyGate()
                let h = makeHarness(gate: gate)
                h.controller.secureEventInputOverrideForTesting = { secure }
                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitForStart(gate)
                secure = true
                h.client.resetCallCounts()

                #expect(h.controller.handle(commitKey, client: h.client))
                #expect(!h.controller.isInstructedReplyWritingForTesting)
                #expect(h.client.text == original)
                #expect(h.client.markedText.isEmpty)
                #expect(h.client.selectedRangeCalls == 0)
                #expect(h.client.attributedSubstringCalls == 0)
                #expect(h.client.bundleIdentifierCalls == 0)
                #expect(h.stages.stages.contains("restored"))
            }
        }

        // 4. Secure Input latch: after an async Secure Input abort (finish or
        //    spinner tick), the next plain Return / keypad Enter under Secure
        //    Input is swallowed until any other key or 10 s.
        for commitKey in [returnKey, keypadEnterKey] {
            try await withCloudPause {
                var secure = false
                var now = Date(timeIntervalSince1970: 1_800_000_000)
                let gate = InstructedReplyGate()
                let h = makeHarness(gate: gate)
                h.controller.secureEventInputOverrideForTesting = { secure }
                h.controller.nowForTesting = { now }
                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                secure = true
                gate.release(with: defaultSuccessResponse(replyID: replyID))
                #expect(await waitUntilDone(h) == "restored")
                h.client.resetCallCounts()

                // Within 10 s under Secure Input: swallowed once so `@@ ...` cannot be sent.
                now = now.addingTimeInterval(5)
                #expect(h.controller.handle(commitKey, client: h.client))
                #expect(h.client.selectedRangeCalls == 0)
                #expect(h.client.attributedSubstringCalls == 0)
                // Latch was consumed: a second Return is not swallowed forever.
                #expect(!h.controller.handle(commitKey, client: h.client))
            }
        }

        // 5. Any other key (or Shift-Return) clears the Secure Input latch.
        try await withCloudPause {
            var secure = false
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            let tickSignal = SignalBox()
            h.controller.onInstructedReplySpinnerTickForTesting = { tickSignal.signal() }
            h.controller.secureEventInputOverrideForTesting = { secure }
            h.controller.nowForTesting = { now }
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            let spinnerNS = Self.spinnerNS
            await h.clock.waitForSleep(nanoseconds: spinnerNS)
            readopt()
            secure = true
            #expect(h.clock.fireFirst(where: { $0 == spinnerNS }) != nil)
            await tickSignal.wait()
            readopt()

            // Pressing another key clears the latch; the following Return is not swallowed.
            #expect(!h.controller.handle(key("x", keyCode: 7), client: h.client))
            #expect(!h.controller.handle(returnKey, client: h.client))
        }

        // 6. After 10 s the Secure Input latch expires.
        try await withCloudPause {
            var secure = false
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.controller.secureEventInputOverrideForTesting = { secure }
            h.controller.nowForTesting = { now }
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            secure = true
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "restored")

            now = now.addingTimeInterval(GhostInputController.secureInputReturnLatchSeconds)
            #expect(!h.controller.handle(returnKey, client: h.client))
        }
    }

    @Test("Personal History holds back flushing across a long pause inside @@ and discards only the @@ portion on command start")
    func personalHistoryHoldBackAcrossLongPause() async throws {
        let suite = "tilde.tests.instructed-history.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PersonalHistorySettingsContract.enabledKey)
        defaults.set("history-test", forKey: PersonalHistorySettingsContract.historyIdentifierKey)
        defaults.set("consent-test", forKey: PersonalHistorySettingsContract.consentIdentifierKey)

        actor EventSink {
            var events: [PersonalHistoryEvent] = []
            func record(_ batch: [PersonalHistoryEvent]) -> GhostBrainResponse {
                events.append(contentsOf: batch)
                return .recorded
            }
        }

        func flushWithTimeout(_ capture: PersonalHistoryCapture) async {
            await awaitWithTimeout("PersonalHistoryCapture.flushAndWait", fallback: ()) {
                await capture.flushAndWait()
            }
        }

        // 1. Draft before `@@` + long pause past flushDelay inside the command -> nothing flushes during pause,
        //    and starting the command discards only `@@ …` while preserving the draft. Zero wall-clock sleeps.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = PersonalHistoryCapture(
                defaults: defaults,
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                flushDelay: 0.75,
                flushScheduler: flushClock.scheduler,
                sender: { await sink.record($0) }
            )
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Hey Maya, @@ tell" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                // Fire any scheduled flushes AND explicitly flushAndWait: held segment must NOT flush.
                await capture.drainQueueForTesting()
                flushClock.fireAll()
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.isEmpty)

                for ch in " her yes" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                // The live runway sits after the caret as marked text only.
                #expect(h.client.markedText == InstructedReplyFeel.runwayRestFrame(host: .native).text)
                #expect(h.client.text == "Hey Maya, @@ tell her yes" + h.client.markedText)
                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "inserted")

                await flushWithTimeout(capture)
                let recorded = await sink.events
                #expect(recorded.count == 1)
                #expect(recorded.first?.text == "Hey Maya, ")
            }
        }

        // 2. Command with no draft before `@@` + long pause -> zero Personal History events persisted.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = PersonalHistoryCapture(
                defaults: defaults,
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                flushDelay: 0.75,
                flushScheduler: flushClock.scheduler,
                sender: { await sink.record($0) }
            )
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "@@ tell" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                await capture.drainQueueForTesting()
                flushClock.fireAll()
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.isEmpty)

                for ch in " her yes" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "inserted")

                await flushWithTimeout(capture)
                #expect(await sink.events.isEmpty)
            }
        }
    }

    @Test("Personal History never saves half-typed @@ instructions on Backspace, deactivate, app switch, or deinit, while releasing ordinary text")
    func personalHistoryDiscardsHalfTypedCommandOnSegmentEnd() async throws {
        let suite = "tilde.tests.instructed-history-mid.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PersonalHistorySettingsContract.enabledKey)
        defaults.set("history-test", forKey: PersonalHistorySettingsContract.historyIdentifierKey)
        defaults.set("consent-test", forKey: PersonalHistorySettingsContract.consentIdentifierKey)

        actor EventSink {
            var events: [PersonalHistoryEvent] = []
            func record(_ batch: [PersonalHistoryEvent]) -> GhostBrainResponse {
                events.append(contentsOf: batch)
                return .recorded
            }
        }

        func makeCapture(_ sink: EventSink, _ flushClock: ManualFlushScheduler) -> PersonalHistoryCapture {
            PersonalHistoryCapture(
                defaults: defaults,
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                flushDelay: 0.75,
                flushScheduler: flushClock.scheduler,
                sender: { await sink.record($0) }
            )
        }

        func flushWithTimeout(_ capture: PersonalHistoryCapture) async {
            await awaitWithTimeout("PersonalHistoryCapture.flushAndWait", fallback: ()) {
                await capture.flushAndWait()
            }
        }

        let backspaceKey = key("\u{7F}", keyCode: 51)

        // 1. Backspace inside the instruction (plus continuing to type inside the instruction):
        //    draft before `@@` is kept; half-typed instruction is never handed to history ingest.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Hey Maya, @@ tell" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                _ = h.controller.handle(backspaceKey, client: h.client)
                // Simulate host deleting the last character ("l").
                h.client.setText("Hey Maya, @@ tel")
                await flushWithTimeout(capture)
                readopt()
                let afterBackspace = await sink.events
                #expect(afterBackspace.map(\.text) == ["Hey Maya, "])

                // Continuing to type inside the edited command stays held and is also discarded on Backspace/deactivate.
                for ch in "l him" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                await capture.drainQueueForTesting()
                flushClock.fireAll()
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.map(\.text) == ["Hey Maya, "])

                h.controller.handleDeactivateServer(client: h.client)
                await flushWithTimeout(capture)
                let finalTexts = await sink.events.map(\.text)
                #expect(finalTexts == ["Hey Maya, "])
                #expect(!finalTexts.contains { $0.contains("@@") || $0.contains("tel") || $0.contains("him") })
            }
        }

        // 2. Focus loss / deactivate mid-instruction: keeps draft before `@@`, discards instruction.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Hey Maya, @@ write politely" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                h.controller.handleDeactivateServer(client: h.client)
                await flushWithTimeout(capture)
                let recorded = await sink.events
                #expect(recorded.map(\.text) == ["Hey Maya, "])
                #expect(!recorded.contains { $0.text.contains("@@") || $0.text.contains("politely") })
            }
        }

        // 3. App switch mid-instruction (direct typing in a new app without deactivate):
        //    discards the instruction from App A while preserving App A's draft and App B's writing.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Hey Maya, @@ secret draft" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                let otherApp = FakeIMKTextInputClient(
                    bundleIdentifier: "com.example.notes",
                    selection: NSRange(location: 0, length: 0),
                    text: ""
                )
                for ch in "Meeting notes" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: otherApp)
                }
                await flushWithTimeout(capture)
                let recorded = await sink.events
                #expect(recorded.map(\.text) == ["Hey Maya, ", "Meeting notes"])
                #expect(!recorded.contains { $0.text.contains("@@") || $0.text.contains("secret") })
            }
        }

        // 4. Controller deinit mid-instruction discards the pending `@@` suffix and keeps the draft.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                do {
                    let h = makeHarness(text: "")
                    h.controller.personalHistoryCapture = capture
                    for ch in "Hey Maya, @@ unfinished" {
                        readopt()
                        _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                    }
                }
                await flushWithTimeout(capture)
                let recorded = await sink.events
                #expect(recorded.map(\.text) == ["Hey Maya, "])
                #expect(!recorded.contains { $0.text.contains("@@") || $0.text.contains("unfinished") })
            }
        }

        // 5. Turning a pending `@@` prefix into ordinary text (non-letter after `@@`, or Shift-Return newline)
        //    releases the hold normally so ordinary text flushes intact.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Diff @@ 123" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                await flushWithTimeout(capture)
                #expect(await sink.events.map(\.text) == ["Diff @@ 123"])
            }
        }

        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Note @@ alpha" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                // Shift-Return inserts a newline rather than triggering `@@`.
                #expect(!h.controller.handle(key("\r", keyCode: 36, modifiers: [.shift]), client: h.client))
                await flushWithTimeout(capture)
                #expect(await sink.events.map(\.text) == ["Note @@ alpha"])
            }
        }

        // 6. Click inside an `@@` command then continue typing: holds the resumed
        //    segment via a single live-context read (no per-keystroke reads) and
        //    never flushes command characters into Personal History.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Hey Maya, @@ tell" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                // Click inside `"@@ tell"` (after `"@@ te"`).
                h.controller.handleMouseDown(client: h.client)
                h.client.selection = NSRange(location: ("Hey Maya, @@ te" as NSString).length, length: 0)
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.map(\.text) == ["Hey Maya, "])

                h.client.resetCallCounts()
                // First keystroke reads live context once; subsequent keystrokes do zero live reads.
                _ = h.controller.handle(key("x", keyCode: 0), client: h.client)
                let readsAfterFirst = h.client.attributedSubstringCalls
                #expect(readsAfterFirst == 1)
                for ch in "yz" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                #expect(h.client.attributedSubstringCalls == readsAfterFirst)
                await capture.drainQueueForTesting()
                flushClock.fireAll()
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.map(\.text) == ["Hey Maya, "])

                h.controller.handleDeactivateServer(client: h.client)
                await flushWithTimeout(capture)
                let finalTexts = await sink.events.map(\.text)
                #expect(finalTexts == ["Hey Maya, "])
                #expect(!finalTexts.contains { $0.contains("@@") || $0.contains("xyz") || $0.contains("te") })
            }
        }

        // 7. Left/Right arrow keys inside an `@@` command then continue typing:
        //    nothing from the command is flushed into Personal History.
        do {
            let sink = EventSink()
            let flushClock = ManualFlushScheduler()
            let capture = makeCapture(sink, flushClock)
            let leftArrow = key("\u{F702}", keyCode: 123, modifiers: [.numericPad, .function])
            let rightArrow = key("\u{F703}", keyCode: 124, modifiers: [.numericPad, .function])
            await withCloudPause {
                let h = makeHarness(text: "")
                h.controller.personalHistoryCapture = capture
                for ch in "Hey Maya, @@ tell" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                readopt()
                // Move left two characters inside `"@@ tell"`, then type `"st"`.
                #expect(!h.controller.handle(leftArrow, client: h.client))
                h.client.selection = NSRange(location: ("Hey Maya, @@ te" as NSString).length, length: 0)
                for ch in "st" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                await capture.drainQueueForTesting()
                flushClock.fireAll()
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.map(\.text) == ["Hey Maya, "])

                // Move right to the end of `"@@ testll"` and continue typing `" him"`.
                #expect(!h.controller.handle(rightArrow, client: h.client))
                h.client.selection = NSRange(location: ("Hey Maya, @@ testll" as NSString).length, length: 0)
                for ch in " him" {
                    readopt()
                    _ = h.controller.handle(key(String(ch), keyCode: 0), client: h.client)
                }
                await capture.drainQueueForTesting()
                flushClock.fireAll()
                await flushWithTimeout(capture)
                readopt()
                #expect(await sink.events.map(\.text) == ["Hey Maya, "])

                h.controller.handleDeactivateServer(client: h.client)
                await flushWithTimeout(capture)
                let finalTexts = await sink.events.map(\.text)
                #expect(finalTexts == ["Hey Maya, "])
                #expect(!finalTexts.contains { $0.contains("@@") || $0.contains("st") || $0.contains("him") })
            }
        }
    }

    @Test("Long multibyte draft is capped at a word boundary so the wire request stays under maximumWireBytes")
    func multibyteDraftWireCapThroughController() async throws {
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            // Each word is 11 UTF-16 code units but encodes to ~60 JSON bytes
            // (escaped UTF-16/control + CJK), so the full draft fits inside the
            // 3,000 UTF-16 window read from the host while its raw JSON wire
            // frame exceeds GhostBrainRequest.maximumWireBytes (16 KiB).
            let word = String(repeating: "\u{001F}", count: 24) + "計 "
            let heavyDraft = String(repeating: word, count: 100) + "tailnote "
            let heavyInstruction = "r" + String(repeating: "\u{001F}", count: 380)
            let fullText = heavyDraft + "@@ " + heavyInstruction
            #expect((fullText as NSString).length <= 3_000)
            let rawWire = GhostBrainRequest(
                context: heavyDraft,
                app: chat,
                fieldSessionIdentifier: UUID().uuidString,
                opportunityID: UUID().uuidString,
                requestKind: .instructedReply,
                instruction: heavyInstruction
            )
            #expect(try JSONEncoder().encode(rawWire).count + 1 > GhostBrainRequest.maximumWireBytes)

            let h = makeHarness(text: fullText, recorder: recorder)

            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            let call = try #require(recorder.calls.first)
            #expect(call.instruction == heavyInstruction)
            #expect(!call.draft.isEmpty)
            #expect(call.draft.count < heavyDraft.count)
            #expect(call.draft.hasSuffix("tailnote "))
            #expect(call.draft.hasPrefix(word) || call.draft == "tailnote ")
            let wire = GhostBrainRequest(
                context: call.draft,
                app: call.app,
                fieldSessionIdentifier: UUID().uuidString,
                opportunityID: call.replyID,
                requestKind: .instructedReply,
                instruction: call.instruction
            )
            let encoded = try JSONEncoder().encode(wire)
            #expect(encoded.count + 1 <= GhostBrainRequest.maximumWireBytes)
        }
    }

    // MARK: - Feel: armed hint, runway, warp, loom, arrival, flip, steering, menu bar

    private var tabKey: NSEvent { key("\t", keyCode: 48) }
    private var optionTabKey: NSEvent { key("\t", keyCode: 48, modifiers: [.option]) }
    private var backspaceKey: NSEvent { key("\u{7F}", keyCode: 51) }
    private var leftArrowKey: NSEvent { key("\u{F702}", keyCode: 123, modifiers: [.numericPad, .function]) }
    private var backtickKey: NSEvent { key("`", keyCode: 50) }

    /// Types `text` one key at a time. Synchronous, so no other suite can
    /// adopt a different served configuration in between.
    private func type(_ text: String, _ h: Harness) {
        for ch in text {
            _ = h.controller.handle(key(String(ch), keyCode: ch == " " ? 49 : 0), client: h.client)
        }
    }

    private func adoptSounds(replyLab: Bool = true) {
        ServedConfiguration.adopt(GhostBrainResponse.recorded.stamped(
            cloudPauseEnabled: true,
            replyLabEnabled: replyLab,
            instructedReplySounds: true
        ))
    }

    private func withSounds(replyLab: Bool = true, _ body: () async throws -> Void) async rethrows {
        adoptSounds(replyLab: replyLab)
        defer {
            ServedConfiguration.adopt(GhostBrainResponse.recorded.stamped(
                cloudPauseEnabled: false,
                replyLabEnabled: false,
                instructedReplySounds: false
            ))
        }
        try await body()
    }

    /// Lets main-actor animation tasks run until `condition` holds; never a
    /// wall-clock assertion, only a bounded wait for work already scheduled.
    private func eventually(_ label: String, _ condition: () -> Bool) async {
        for attempt in 0..<2_000 {
            if condition() { return }
            if attempt % 100 == 99 {
                try? await Task.sleep(nanoseconds: 1_000_000)
            } else {
                await Task.yield()
            }
        }
        Issue.record("Timed out waiting for \(label)")
    }

    private func fireWaitingTicks(_ h: Harness, _ ticks: SignalBox, from first: Int, through last: Int) async {
        guard first <= last else { return }
        for step in first...last {
            await h.clock.waitForSleep(nanoseconds: Self.spinnerNS)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == Self.spinnerNS }) != nil)
            await ticks.wait(count: step)
            readopt()
        }
    }

    @Test("A bare @@ arms the hint after the caret; Return over it is swallowed, never sent, and the hint comes back")
    func armedHintAndSwallowedReturn() async throws {
        let arm = InstructedReplyFeel.armFrames(host: .native, cloudPauseEnabled: true)
        let armedRest = InstructedReplyFeel.armedHintFrame(host: .native, cloudPauseEnabled: true).text
        try await withSounds {
            let feel = ManualSleepClock()
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "", recorder: recorder, feelClock: feel)
            type("Hey Maya, @@", h)
            #expect(h.client.markedText == arm[0].text)
            #expect(h.controller.instructedReplyHintTextForTesting == arm[0].text)
            // The caret stays before the hint, the way a ghost sits.
            #expect(h.client.selection == NSRange(location: ("Hey Maya, @@" as NSString).length, length: 0))
            #expect(h.client.setMarkedTextSelectionRanges.last == NSRange(location: 0, length: 0))
            #expect(h.client.setMarkedTextReplacementRanges.last?.location == NSNotFound)
            #expect(h.cues() == [.arm])
            for frame in arm.dropFirst() {
                await feel.waitForSleep(nanoseconds: GhostInputController.nanoseconds(milliseconds: frame.delayMilliseconds))
                adoptSounds()
                #expect(feel.fireNext() != nil)
                await eventually("arm frame") { h.client.markedText == frame.text }
            }
            #expect(h.client.markedText == armedRest)
            #expect(h.client.text == "Hey Maya, @@" + armedRest)
            #expect(h.cues() == [.arm])

            // Return over a bare `@@` is spent: nothing sent, no request, hint back.
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(recorder.calls.isEmpty)
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(!h.controller.hasPendingReplyLabSendForTesting)
            #expect(h.client.markedText == armedRest)
            #expect(h.client.text == "Hey Maya, @@" + armedRest)
            #expect(h.stages.stages.contains("armed-return"))

            // `@@ ` stays armed with the resting hint and no second arm cue.
            type(" ", h)
            #expect(h.client.markedText == armedRest)
            #expect(h.cues() == [.arm])
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.client.text == "Hey Maya, @@ " + armedRest)
            #expect(recorder.calls.isEmpty)
            #expect(!h.client.insertTextCalls.contains { Self.hasAnimationArtifact($0) })
        }

        // Cloud Pause off: the local-only hint, no sound, and today's Return.
        try await withCloudPause(false) {
            let h = makeHarness(text: "")
            type("@@", h)
            let offHint = InstructedReplyFeel.armedHintFrame(host: .native, cloudPauseEnabled: false).text
            #expect(h.client.markedText == offHint)
            #expect(h.cues().isEmpty)
            #expect(!h.controller.handle(returnKey, client: h.client))
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.text == "@@")
            // Letters after `@@` with Cloud Pause off are ordinary text: no runway.
            type(" tell", h)
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.text == "@@ tell")
            #expect(h.replyEvents().isEmpty)
        }

        // Excluded apps and Secure Input never show a hint.
        try await withCloudPause {
            let h = makeHarness(text: "", bundle: "com.1password.1password")
            type("@@", h)
            #expect(h.client.markedText.isEmpty)
            #expect(h.controller.instructedReplyHintTextForTesting == nil)
        }
        try await withCloudPause {
            let h = makeHarness(text: "")
            h.controller.secureEventInputOverrideForTesting = { true }
            type("@@", h)
            #expect(h.client.markedText.isEmpty)
            #expect(h.controller.instructedReplyHintTextForTesting == nil)
        }
    }

    @Test("The hint is never accepted or committed: Tab, backtick, Escape, Backspace, arrows, clicks, blur, and commit-on-clear hosts")
    func hintNeverCommitted() async throws {
        let typed = "Hey Maya, @@ tell"
        let runway = InstructedReplyFeel.runwayRestFrame(host: .native).text
        let endings: [(String, (Harness) -> Bool?)] = [
            ("tab", { h in h.controller.handle(self.tabKey, client: h.client) }),
            ("backtick", { h in h.controller.handle(self.backtickKey, client: h.client) }),
            ("escape", { h in h.controller.handle(self.escapeKey, client: h.client) }),
            ("backspace", { h in h.controller.handle(self.backspaceKey, client: h.client) }),
            ("left arrow", { h in h.controller.handle(self.leftArrowKey, client: h.client) }),
            ("click", { h in h.controller.handleMouseDown(client: h.client); return nil }),
            ("blur", { h in h.controller.handleDeactivateServer(client: h.client); return nil }),
            ("commitComposition", { h in h.controller.commitComposition(h.client); return nil }),
        ]
        for commitsOnClear in [false, true] {
            for (label, end) in endings {
                try await withCloudPause {
                    let h = makeHarness(text: "")
                    h.client.commitsMarkedTextOnClear = commitsOnClear
                    type(typed, h)
                    let context = "\(label) commitsOnClear=\(commitsOnClear)"
                    #expect(h.client.markedText == runway, "\(context)")
                    // Typing through the hint never left a committed copy behind.
                    #expect(h.client.text == typed + runway, "\(context)")
                    let handled = end(h)
                    #expect(h.client.markedText.isEmpty, "\(context)")
                    #expect(h.client.text == typed, "\(context)")
                    #expect(h.controller.instructedReplyHintTextForTesting == nil, "\(context)")
                    #expect(!h.client.insertTextCalls.contains { Self.hasAnimationArtifact($0) }, "\(context)")
                    switch label {
                    case "tab", "backtick", "backspace", "left arrow":
                        // Never accepted: the key stays the host's.
                        #expect(handled == false, "\(context)")
                    case "escape":
                        // Escape that only dismissed the hint is spent, like a ghost's.
                        #expect(handled == true, "\(context)")
                    default:
                        break
                    }
                }
            }
        }
    }

    @Test("Typing the instruction turns the armed hint into the live runway; every space pulses with a tick")
    func runwayPulses() async throws {
        try await withSounds {
            let h = makeHarness(text: "")
            let rest = InstructedReplyFeel.runwayRestFrame(host: .native).text
            let pulse = InstructedReplyFeel.runwayPulseFrames(host: .native)
            type("@@ t", h)
            #expect(h.client.markedText == rest)
            #expect(h.cues() == [.arm])
            type("ell", h)
            #expect(h.client.markedText == rest)
            type(" ", h)
            #expect(h.client.markedText == pulse[0].text)
            #expect(h.cues() == [.arm, .tick])
            await eventually("pulse settles") { h.client.setMarkedTextCalls.last == pulse.last?.text }
            adoptSounds()
            type("her ", h)
            #expect(h.cues() == [.arm, .tick, .tick])
            #expect(h.client.text == "@@ tell her " + h.client.markedText)
            // The command owns the caret: no ghost was ever shown over it.
            #expect(!h.controller.isGhostVisibleForTesting)
        }
    }

    @Test("Calm hosts keep a hint marked from `@@` to Return, so the page never sees Return before the input method")
    func calmHostHint() async throws {
        try await withCloudPause {
            let h = makeHarness(text: "", bundle: "com.google.Chrome")
            let armed = InstructedReplyFeel.armedHintFrame(host: .calm, cloudPauseEnabled: true).text
            let rest = InstructedReplyFeel.runwayRestFrame(host: .calm).text
            type("@@", h)
            // Marked synchronously with the key, not after a calm delay.
            #expect(h.client.markedText == armed)
            #expect(h.client.lastSetMarkedTextAttributes?[.underlineStyle] != nil)
            type(" ", h)
            #expect(h.client.markedText == armed)
            type("tell her", h)
            #expect(h.client.markedText == rest)
            #expect(h.client.text == "@@ tell her" + rest)
            // Nothing the writer typed was ever committed with a hint in it.
            #expect(!h.client.insertTextCalls.contains { Self.hasAnimationArtifact($0) })
            // Return arrives while the composition exists: it starts the job.
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.controller.isInstructedReplyWritingForTesting)
            #expect(h.client.markedText == InstructedReplyFeel.launchFrames(host: .calm)[0].text)
        }
    }

    @Test("A calm host whose caret reads trail by a key keeps the runway marked through the whole instruction")
    func calmHostLaggingCaretKeepsRunway() async throws {
        try await withCloudPause {
            let h = makeHarness(text: "", bundle: "com.google.Chrome")
            h.client.readsLagMutations = true
            let rest = InstructedReplyFeel.runwayRestFrame(host: .calm).text
            for ch in "@@ " {
                type(String(ch), h)
                h.client.settle()
            }
            #expect(!h.client.markedText.isEmpty)
            // Settle only every other key: each read trails the live caret.
            for (index, ch) in "tell her".enumerated() {
                type(String(ch), h)
                if index % 2 == 1 { h.client.settle() }
                #expect(h.client.markedText == rest, "after \(ch)")
            }
            h.client.settle()
            #expect(h.client.text == "@@ tell her" + rest)
            #expect(!h.client.insertTextCalls.contains { Self.hasAnimationArtifact($0) })
        }
    }

    @Test("Only a calm host gets caret slack, and only up to Tilde's own overlay")
    func caretSlackIsBounded() {
        // Native: exact only.
        #expect(GhostInputController.caretMatchesOverlay(reported: 10, expected: 10, lowerBound: 5, overlayLength: 4, calm: false))
        #expect(!GhostInputController.caretMatchesOverlay(reported: 9, expected: 10, lowerBound: 5, overlayLength: 4, calm: false))
        // Calm: from the lower bound through the end of the overlay, no further.
        #expect(GhostInputController.caretMatchesOverlay(reported: 5, expected: 10, lowerBound: 5, overlayLength: 4, calm: true))
        #expect(GhostInputController.caretMatchesOverlay(reported: 14, expected: 10, lowerBound: 5, overlayLength: 4, calm: true))
        #expect(!GhostInputController.caretMatchesOverlay(reported: 4, expected: 10, lowerBound: 5, overlayLength: 4, calm: true))
        #expect(!GhostInputController.caretMatchesOverlay(reported: 15, expected: 10, lowerBound: 5, overlayLength: 4, calm: true))
        #expect(!GhostInputController.caretMatchesOverlay(reported: NSNotFound, expected: 10, lowerBound: 5, overlayLength: 4, calm: true))
    }

    @Test("A key IMKit delivers while a pulse frame is being marked never loses the command")
    func reentrantKeyDuringPulseKeepsRunway() async throws {
        try await withCloudPause {
            let feel = ManualSleepClock()
            let h = makeHarness(text: "", feelClock: feel)
            let rest = InstructedReplyFeel.runwayRestFrame(host: .native).text
            type("@@ tell", h)
            type(" ", h)
            // The space's later pulse frame is marked by a timer; the next key
            // arrives while that synchronous mark is in flight.
            h.client.duringSetMarkedTextHook = { [controller = h.controller] client, _ in
                _ = controller.handle(self.key("h", keyCode: 4), client: client)
            }
            await feel.waitForSleeps(count: 1)
            readopt()
            #expect(feel.fireNext() != nil)
            await eventually("reentrant key handled") { h.client.text?.hasPrefix("@@ tell h") == true }
            feel.fireAll()
            for _ in 0..<20 { await Task.yield() }
            type("er", h)
            #expect(h.client.markedText == rest)
            #expect(h.client.text == "@@ tell her" + rest)
            #expect(h.controller.instructedReplyHintTextForTesting == rest)
        }
    }

    @Test("Calm hosts schedule no ghost request while the instruction is typed, but ordinary typing still does")
    func calmHostCommandSchedulesNoGhost() async throws {
        try await withCloudPause {
            let feel = ManualSleepClock()
            let h = makeHarness(text: "", bundle: "com.google.Chrome", feelClock: feel)
            type("hi there", h)
            #expect(h.controller.hasScheduledSuggestionWorkForTesting)
            type(" @@ tell her", h)
            #expect(!h.controller.hasScheduledSuggestionWorkForTesting)
            #expect(!h.controller.isGhostVisibleForTesting)
        }
    }

    @Test("Return fires the warp, the loom waits, the reply types itself out after the untouched command, then lands in one insert")
    func warpLoomTypewriterSingleInsert() async throws {
        let reply = "Thursday works, but I'll be a bit late!"
        try await withSounds {
            let gate = InstructedReplyGate()
            let feel = ManualSleepClock()
            let h = makeHarness(gate: gate, feelClock: feel)
            let ticks = SignalBox()
            h.controller.onInstructedReplySpinnerTickForTesting = { ticks.signal() }
            #expect(h.controller.handle(returnKey, client: h.client))
            let waiting = Self.waitingFrames(6)
            #expect(h.client.markedText == waiting[0])
            #expect(h.client.text == original + waiting[0])
            #expect(h.cues() == [.launch])
            #expect(h.haptics() == 1)
            let replyID = await waitForStart(gate)
            adoptSounds()
            for step in 1..<waiting.count {
                await fireWaitingTicks(h, ticks, from: step, through: step)
                adoptSounds()
                #expect(h.client.markedText == waiting[step], "step \(step)")
                #expect(h.client.text == original + waiting[step], "step \(step)")
            }
            #expect(h.client.setMarkedTextCalls == waiting)
            #expect(h.client.insertTextCalls.isEmpty)

            let reveal = GhostInputController.instructedReplyRevealFrames(reply: reply, host: .native)
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            await feel.waitForSleeps(count: 1)
            adoptSounds()
            #expect(h.controller.isInstructedReplyRevealingForTesting)
            #expect(h.client.markedText == reveal[0].text)
            #expect(reveal.allSatisfy { $0.text.hasPrefix(" → ") })
            // The command is still untouched while the reply types out after it.
            #expect(h.client.text == original + reveal[0].text)
            #expect(h.client.insertTextCalls.isEmpty)
            for _ in reveal.indices {
                await feel.waitForSleeps(count: 1)
                adoptSounds()
                #expect(feel.fireNext() != nil)
            }
            #expect(await waitUntilDone(h) == "inserted")
            #expect(Array(h.client.setMarkedTextCalls.suffix(reveal.count + 1)) == reveal.map(\.text) + [""])
            #expect(h.client.insertTextCalls == [reply])
            #expect(h.client.insertTextReplacementRanges == [NSRange(location: 10, length: (command as NSString).length)])
            #expect(h.client.text == "Hey Maya, " + reply)
            #expect(h.client.markedText.isEmpty)
            #expect(h.cues() == [.launch, .arrive])
            #expect(h.replyEvents().isEmpty)
        }
    }

    @Test("Escape, a click, or Secure Input during the arrival keeps the command, drops the reply, and leaves no artifact")
    func revealAborts() async throws {
        for ending in ["escape", "click", "secure"] {
            try await withSounds {
                var secure = false
                let gate = InstructedReplyGate()
                let feel = ManualSleepClock()
                let h = makeHarness(gate: gate, feelClock: feel)
                h.controller.secureEventInputOverrideForTesting = { secure }
                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                gate.release(with: defaultSuccessResponse(replyID: replyID))
                await feel.waitForSleeps(count: 1)
                adoptSounds()
                #expect(h.controller.isInstructedReplyRevealingForTesting, "\(ending)")
                switch ending {
                case "escape":
                    #expect(h.controller.handle(escapeKey, client: h.client))
                case "click":
                    h.controller.handleMouseDown(client: h.client)
                default:
                    secure = true
                    #expect(feel.fireNext() != nil)
                    await eventually("secure restore") { !h.controller.isInstructedReplyWritingForTesting }
                }
                #expect(!h.controller.isInstructedReplyWritingForTesting, "\(ending)")
                #expect(h.client.text == original, "\(ending)")
                #expect(h.client.markedText.isEmpty, "\(ending)")
                #expect(h.client.insertTextCalls.isEmpty, "\(ending)")
                #expect(h.stages.stages.contains("restored"), "\(ending)")
                feel.fireAll()
                for _ in 0..<20 { await Task.yield() }
                #expect(h.client.text == original, "\(ending)")
                #expect(h.client.insertTextCalls.isEmpty, "\(ending)")
                if ending == "escape" {
                    #expect(h.cues().last == .cancel)
                }
            }
        }
    }

    @Test("Return during the arrival lands the reply at once and is never sent; any other key keeps the command, like during the spinner")
    func revealKeysLandTheReply() async throws {
        let reply = "Thursday works, but I'll be a bit late!"
        for landingKey in ["return", "other"] {
            try await withCloudPause {
                let gate = InstructedReplyGate()
                let feel = ManualSleepClock()
                let h = makeHarness(gate: gate, feelClock: feel)
                let original = h.client.text
                #expect(h.controller.handle(returnKey, client: h.client))
                let replyID = await waitForStart(gate)
                gate.release(with: defaultSuccessResponse(replyID: replyID))
                await feel.waitForSleeps(count: 1)
                readopt()
                #expect(h.controller.isInstructedReplyRevealingForTesting)
                if landingKey == "return" {
                    #expect(h.controller.handle(returnKey, client: h.client))
                    #expect(h.client.text == "Hey Maya, " + reply)
                    #expect(h.client.insertTextCalls == [reply])
                    // Never a send: no pending send, and the host never saw Return.
                    #expect(!h.controller.hasPendingReplyLabSendForTesting)
                    #expect(h.stages.stages.contains("inserted"))
                } else {
                    // Backspace must never edit a reply that did not land.
                    _ = h.controller.handle(key("\u{7F}", keyCode: 51), client: h.client)
                    #expect(h.client.text == original)
                    #expect(!h.client.insertTextCalls.contains(reply))
                    #expect(h.stages.stages.contains("restored"))
                }
                #expect(!h.controller.isInstructedReplyWritingForTesting, "\(landingKey)")
                #expect(h.client.markedText.isEmpty, "\(landingKey)")
                feel.fireAll()
                for _ in 0..<20 { await Task.yield() }
                #expect(h.client.insertTextCalls.filter { $0 == reply }.count == (landingKey == "return" ? 1 : 0), "\(landingKey)")
            }
        }
    }

    @Test("The loom's words come only from real progress lines, in order; .wait plays on entering drafting only after a real pause")
    func progressVerbsOnlyFromRealLines() async throws {
        let verbs = WritingPhase.allCases.map(\.verb).filter { !$0.isEmpty }

        // 1. No progress line: the loom never names a phase.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let recorder = InstructedCallRecorder()
            let h = makeHarness(gate: gate, recorder: recorder)
            let ticks = SignalBox()
            h.controller.onInstructedReplySpinnerTickForTesting = { ticks.signal() }
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            // The request asks the app for its text-free progress lines.
            #expect(recorder.calls.first?.streamResponses == true)
            await fireWaitingTicks(h, ticks, from: 1, through: 8)
            #expect(!h.client.setMarkedTextCalls.contains { call in verbs.contains { call.contains($0) } })
            #expect(h.controller.instructedReplyPhaseForTesting == .starting)
        }

        // 2. reading, notes, drafting from real lines; stale, foreign, and
        //    backward lines never move the loom.
        try await withSounds {
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let gate = InstructedReplyGate()
            let partials = PartialBox()
            let h = makeHarness(gate: gate)
            h.controller.nowForTesting = { now }
            h.controller.instructedReplyCompletionForTesting = { request, onPartial in
                partials.set(onPartial)
                return await gate.wait(replyID: request.replyID)
            }
            var phases: [WritingPhase] = []
            let phaseSignal = SignalBox()
            h.controller.onInstructedReplyPhaseForTesting = { phases.append($0); phaseSignal.signal() }
            let ticks = SignalBox()
            h.controller.onInstructedReplySpinnerTickForTesting = { ticks.signal() }
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            partials.send(.progress(.reading, opportunityID: replyID))
            await phaseSignal.wait(count: 1)
            adoptSounds()
            partials.send(.progress(.notes, opportunityID: UUID().uuidString))
            partials.send(.progress(.reading, opportunityID: replyID))
            partials.send(.progress(.notes, opportunityID: replyID))
            await phaseSignal.wait(count: 2)
            adoptSounds()
            #expect(phases == [.reading, .notes])
            // Drafting right away: no .wait cue.
            partials.send(.progress(.drafting, opportunityID: replyID))
            await phaseSignal.wait(count: 3)
            adoptSounds()
            #expect(phases == [.reading, .notes, .drafting])
            #expect(!h.cues().contains(.wait))
            // The three launch frames, then the loom says drafting.
            await fireWaitingTicks(h, ticks, from: 1, through: 4)
            #expect(h.client.markedText.contains(WritingPhase.drafting.verb))
            now = now.addingTimeInterval(9)
            await fireWaitingTicks(h, ticks, from: 5, through: 5)
            #expect(h.client.markedText.contains(WritingPhase.stillDrafting.verb))
            #expect(h.controller.instructedReplyPhaseForTesting == .stillDrafting)
            partials.send(.progress(.reading, opportunityID: replyID))
            for _ in 0..<20 { await Task.yield() }
            #expect(phases == [.reading, .notes, .drafting])
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")
            // A progress line after the reply never touches anything.
            let marks = h.client.setMarkedTextCalls.count
            partials.send(.progress(.drafting, opportunityID: replyID))
            for _ in 0..<20 { await Task.yield() }
            #expect(h.client.setMarkedTextCalls.count == marks)
        }

        // 3. Entering drafting after a real wait plays .wait exactly once.
        try await withSounds {
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let gate = InstructedReplyGate()
            let partials = PartialBox()
            let h = makeHarness(gate: gate)
            h.controller.nowForTesting = { now }
            h.controller.instructedReplyCompletionForTesting = { request, onPartial in
                partials.set(onPartial)
                return await gate.wait(replyID: request.replyID)
            }
            let phaseSignal = SignalBox()
            h.controller.onInstructedReplyPhaseForTesting = { _ in phaseSignal.signal() }
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            now = now.addingTimeInterval(1)
            partials.send(.progress(.drafting, opportunityID: replyID))
            await phaseSignal.wait(count: 1)
            adoptSounds()
            #expect(h.cues() == [.launch, .wait])
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.cues() == [.launch, .wait, .arrive])
        }
    }

    func arrowKeysFlipWhileLabelIsUp() async throws {
        let primary = "Thursday works, but I'll be a bit late!"
        let alternate = "Thursday's fine, I'll just be a little late."
        let twoTakes: @Sendable (String) -> GhostBrainResponse = { id in
            Self.stamped(GhostBrainResponse.suggestion(primary, register: .chat, source: .cloudPause, alternates: [alternate])
                .stamped(opportunityID: id, reason: .shown, generated: true))
        }
        let down = key("", keyCode: 125, modifiers: [.function, .numericPad])
        let up = key("", keyCode: 126, modifiers: [.function, .numericPad])
        try await withCloudPause {
            let h = makeHarness(reply: twoTakes)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await h.stages.waitFor { $0 == "flip-label" }
            readopt()
            #expect(h.controller.handle(down, client: h.client))
            #expect(h.client.insertTextCalls.last == alternate)
            #expect(h.controller.freshInstructedReplyTakeForTesting == alternate)
            #expect(h.controller.handle(up, client: h.client))
            #expect(h.controller.freshInstructedReplyTakeForTesting == primary)
            #expect(h.client.text == "Hey Maya, " + primary
                + InstructedReplyFeel.flipLabel(index: 0, count: 2, justFlipped: true, host: .native).text)
            // A typed key takes the label down; arrows are caret keys again.
            #expect(h.controller.handle(key("!", keyCode: 18), client: h.client))
            let insertsBefore = h.client.insertTextCalls.count
            #expect(!h.controller.handle(down, client: h.client))
            #expect(h.client.insertTextCalls.count == insertsBefore)
        }
    }

    func calmHostFlipInsertsAfterKeyDown() async throws {
        let primary = "Thursday works, but I'll be a bit late!"
        let alternate = "Thursday's fine, I'll just be a little late."
        let twoTakes: @Sendable (String) -> GhostBrainResponse = { id in
            Self.stamped(GhostBrainResponse.suggestion(primary, register: .chat, source: .cloudPause, alternates: [alternate])
                .stamped(opportunityID: id, reason: .shown, generated: true))
        }
        let down = key("", keyCode: 125, modifiers: [.function, .numericPad])
        try await withCloudPause {
            let h = makeHarness(bundle: "com.google.Chrome", reply: twoTakes)
            let verify = GhostInputController.instructedReplyAsyncPostInsertVerifyNanoseconds
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("reply inserted") { h.client.insertTextCalls.last == primary }
            await h.clock.waitForSleep(nanoseconds: verify)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == verify }) != nil)
            _ = await h.stages.waitFor { $0 == "flip-label" }
            readopt()
            let insertsBefore = h.client.insertTextCalls.count
            #expect(h.controller.handle(down, client: h.client))
            // Nothing was inserted while the host was handling the key.
            #expect(h.client.insertTextCalls.count == insertsBefore)
            await eventually("deferred flip insert") { h.client.insertTextCalls.last == alternate }
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: 10, length: (primary as NSString).length))
            await h.clock.waitForSleep(nanoseconds: verify)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == verify }) != nil)
            _ = await h.stages.waitFor { $0 == "flipped" }
            #expect(h.controller.freshInstructedReplyTakeForTesting == alternate)
        }
    }

    func lateAlternateEnablesFlip() async throws {
        let primary = "Thursday works, but I'll be a bit late!"
        let alternate = "Thursday's fine, I'll just be a little late."
        let ticket = UUID().uuidString
        let firstTake: @Sendable (String) -> GhostBrainResponse = { id in
            Self.stamped(GhostBrainResponse.suggestion(primary, register: .chat, source: .cloudPause, alternates: nil)
                .withAlternateTicket(ticket)
                .stamped(opportunityID: id, reason: .shown, generated: true))
        }
        try await withSounds {
            let feel = ManualSleepClock()
            let h = makeHarness(reply: firstTake, feelClock: feel)
            let fetched = InstructedCallRecorder()
            h.controller.instructedReplyAlternateForTesting = { asked in
                fetched.record(GhostInputController.InstructedReplyTestRequest(
                    draft: "", instruction: asked, refineText: nil, app: "", replyID: asked, streamResponses: false
                ))
                return alternate
            }
            #expect(h.controller.handle(returnKey, client: h.client))
            for _ in GhostInputController.instructedReplyRevealFrames(reply: primary, host: .native).indices {
                await feel.waitForSleeps(count: 1)
                adoptSounds()
                #expect(feel.fireNext() != nil)
            }
            _ = await h.stages.waitFor { $0 == "inserted" }
            _ = await h.stages.waitFor { $0 == "late-alternate" }
            adoptSounds()
            #expect(fetched.calls.map(\.instruction) == [ticket])
            await eventually("flip label") {
                h.client.markedText == InstructedReplyFeel.flipLabel(index: 0, count: 2, justFlipped: false, host: .native).text
            }
            adoptSounds()
            #expect(h.controller.handle(optionTabKey, client: h.client))
            #expect(h.client.insertTextCalls.last == alternate)
            #expect(h.controller.freshInstructedReplyTakeForTesting == alternate)
        }
    }

    func optionTabFlip() async throws {
        let primary = "Thursday works, but I'll be a bit late!"
        let alternate = "Thursday's fine, I'll just be a little late."
        let twoTakes: @Sendable (String) -> GhostBrainResponse = { id in
            Self.stamped(GhostBrainResponse.suggestion(primary, register: .chat, source: .cloudPause, alternates: [alternate])
                .stamped(opportunityID: id, reason: .shown, generated: true))
        }
        func label(_ index: Int, flipped: Bool) -> String {
            InstructedReplyFeel.flipLabel(index: index, count: 2, justFlipped: flipped, host: .native).text
        }

        try await withSounds {
            let feel = ManualSleepClock()
            let h = makeHarness(reply: twoTakes, feelClock: feel)
            #expect(h.controller.handle(returnKey, client: h.client))
            let reveal = GhostInputController.instructedReplyRevealFrames(reply: primary, host: .native)
            for _ in reveal.indices {
                await feel.waitForSleeps(count: 1)
                adoptSounds()
                #expect(feel.fireNext() != nil)
            }
            _ = await h.stages.waitFor { $0 == "flip-label" }
            adoptSounds()
            #expect(h.client.markedText == label(0, flipped: false))
            #expect(h.client.text == "Hey Maya, " + primary + label(0, flipped: false))
            #expect(h.client.selection == NSRange(location: ("Hey Maya, " + primary as NSString).length, length: 0))
            #expect(h.controller.freshInstructedReplyTakeForTesting == primary)

            // ⌥Tab: the other take replaces the visible one in a single insert.
            #expect(h.controller.handle(optionTabKey, client: h.client))
            #expect(h.client.insertTextCalls.last == alternate)
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: 10, length: (primary as NSString).length))
            #expect(h.client.markedText == label(1, flipped: true))
            #expect(h.client.text == "Hey Maya, " + alternate + label(1, flipped: true))
            #expect(h.stages.stages.contains("flipped"))
            #expect(h.controller.freshInstructedReplyTakeForTesting == alternate)
            #expect(h.cues().last == .cycle)
            // The just-flipped label dims after a beat.
            await feel.waitForSleep(nanoseconds: GhostInputController.instructedReplyFlipDimNanoseconds)
            adoptSounds()
            #expect(feel.fireNext() != nil)
            await eventually("label dims") { h.client.markedText == label(1, flipped: false) }
            // ⌥Tab again flips back with the upward cue.
            #expect(h.controller.handle(optionTabKey, client: h.client))
            #expect(h.client.text == "Hey Maya, " + primary + label(0, flipped: true))
            #expect(h.cues().last == .cycleUp)
            #expect(h.controller.freshInstructedReplyTakeForTesting == primary)
            // Any other key clears the label and types; nothing of the label lands.
            #expect(h.controller.handle(key("!", keyCode: 18), client: h.client))
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.text == "Hey Maya, " + primary + "!")
            // Once edited, ⌥Tab is the host's again.
            let insertsBefore = h.client.insertTextCalls.count
            #expect(!h.controller.handle(optionTabKey, client: h.client))
            #expect(h.client.insertTextCalls.count == insertsBefore)
            // Reply Lab still names the one served reply.
            #expect(h.events().map(\.kind) == [.shown, .acceptedAll])
        }

        // The label expires; a still-fresh reply with the caret at its end flips anyway.
        try await withCloudPause {
            let h = makeHarness(reply: twoTakes)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await h.stages.waitFor { $0 == "flip-label" }
            readopt()
            let lifetime = h.controller.instructedReplyFlipLabelNanoseconds
            await h.clock.waitForSleep(nanoseconds: lifetime)
            readopt()
            #expect(h.clock.fireFirst(where: { $0 == lifetime }) != nil)
            await eventually("label expires") { h.controller.instructedReplyFlipLabelTextForTesting == nil }
            #expect(h.client.markedText.isEmpty)
            #expect(h.client.text == "Hey Maya, " + primary)
            #expect(h.controller.handle(optionTabKey, client: h.client))
            #expect(h.client.text == "Hey Maya, " + alternate + label(1, flipped: true))
        }

        // A host that ignores replacementRange: logged, reported, and flips stop.
        try await withCloudPause {
            let h = makeHarness(reply: twoTakes)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await h.stages.waitFor { $0 == "flip-label" }
            readopt()
            h.client.honorsReplacementRange = false
            #expect(h.controller.handle(optionTabKey, client: h.client))
            #expect(h.stages.stages.last == "replacement-ignored")
            #expect(h.replyEvents() == [InstructedReplyEvent(kind: .failed, reason: .replacementIgnored)])
            #expect(h.controller.freshInstructedReplyTakeForTesting == nil)
            let inserts = h.client.insertTextCalls.count
            #expect(!h.controller.handle(optionTabKey, client: h.client))
            #expect(h.client.insertTextCalls.count == inserts)
        }

        // A one-take reply never shows a label, and ⌥Tab stays the host's.
        try await withCloudPause {
            let h = makeHarness()
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.client.markedText.isEmpty)
            #expect(h.controller.instructedReplyFlipLabelTextForTesting == nil)
            #expect(!h.controller.handle(optionTabKey, client: h.client))
        }
    }

    @Test("Append to steer: ` @@ shorter` right after a fresh reply rewrites it, replacing reply and command in one verified insert")
    func appendToSteer() async throws {
        let primary = "Thursday works, but I'll be a bit late!"
        let refined = "Thursday works, running late!"
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            let calls = CallCounter()
            let h = makeHarness(reply: { id in
                let text = calls.next() == 0 ? primary : refined
                return Self.stamped(GhostBrainResponse.suggestion(
                    text,
                    register: .chat,
                    source: .cloudPause,
                    alternates: ["A different take entirely."]
                ).stamped(opportunityID: id, reason: .shown, generated: true))
            }, recorder: recorder)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await h.stages.waitFor { $0 == "inserted" }
            readopt()
            type(" @@ shorter", h)
            #expect(h.client.text == "Hey Maya, " + primary + " @@ shorter" + h.client.markedText)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.client.markedText == InstructedReplyFeel.launchFrames(host: .native, refine: true)[0].text)
            #expect(h.controller.instructedReplyPhaseForTesting == .refining)
            await eventually("refine inserted") { h.stages.stages.filter { $0 == "inserted" }.count == 2 }
            readopt()
            #expect(recorder.calls.count == 2)
            #expect(recorder.calls.first?.refineText == nil)
            let call = try #require(recorder.calls.last)
            #expect(call.refineText == primary)
            #expect(call.instruction == "shorter")
            #expect(call.draft == "Hey Maya, ")
            #expect(call.streamResponses)
            #expect(h.client.text == "Hey Maya, " + refined)
            #expect(h.client.insertTextCalls.last == refined)
            #expect(h.client.insertTextReplacementRanges.last == NSRange(
                location: 10,
                length: (primary + " @@ shorter" as NSString).length
            ))
            // A rewrite is one take: no flip label, and it stays fresh to steer again.
            #expect(h.client.markedText.isEmpty)
            #expect(h.controller.instructedReplyFlipLabelTextForTesting == nil)
            #expect(h.controller.freshInstructedReplyTakeForTesting == refined)
        }

        // An edited reply is not steered: the command is an ordinary `@@`.
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(recorder: recorder)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            readopt()
            type("! @@ shorter", h)
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("second inserted") { h.stages.stages.filter { $0 == "inserted" }.count == 2 }
            #expect(recorder.calls.count == 2)
            #expect(recorder.calls.last?.refineText == nil)
            #expect(recorder.calls.last?.draft == "Hey Maya, " + primary + "! ")
        }
    }

    @Test("On a calm host whose reads keep the pre-send text, the next key in the same field still confirms the send; a click cancels it")
    func calmHostSendConfirmedByNextKey() async throws {
        for clicks in [false, true] {
            try await withSounds {
                let h = makeHarness(bundle: "com.google.Chrome")
                let verify = GhostInputController.instructedReplyAsyncPostInsertVerifyNanoseconds
                #expect(h.controller.handle(returnKey, client: h.client))
                await eventually("reply inserted") { h.client.insertTextCalls.count == 1 }
                await h.clock.waitForSleep(nanoseconds: verify)
                adoptSounds()
                #expect(h.clock.fireFirst(where: { $0 == verify }) != nil)
                await eventually("verified") { h.stages.stages.contains("inserted") }
                adoptSounds()
                h.client.readsLagMutations = true
                #expect(!h.controller.handle(returnKey, client: h.client))
                // The page cleared the composer, but reads still show the old text
                // past every shared commit-clear check.
                h.client.text = ""
                h.client.selection = NSRange(location: 0, length: 0)
                try await Task.sleep(nanoseconds: 700_000_000)
                #expect(h.replyEvents().isEmpty, "clicks=\(clicks)")
                if clicks { h.controller.handleMouseDown(client: h.client) }
                // Like Chromium, the first key's own read is still the old text;
                // the composer only reads as cleared once that key landed.
                _ = h.controller.handle(key("o", keyCode: 31), client: h.client)
                #expect(h.replyEvents().isEmpty, "clicks=\(clicks)")
                h.client.settle()
                _ = h.controller.handle(key("k", keyCode: 40), client: h.client)
                if clicks {
                    #expect(h.replyEvents().isEmpty)
                } else {
                    #expect(h.replyEvents() == [InstructedReplyEvent(kind: .sent)])
                    #expect(h.cues().last == .send)
                }
            }
        }
    }

    @Test("The menu bar hears sent and failed @@ outcomes, text-free and fire-and-forget, and nothing without Cloud Pause or a fresh reply")
    func menuBarEvents() async throws {
        // 1. Sent: a plain Return that clears a field holding a fresh reply,
        //    with Reply Lab on or off.
        for replyLab in [true, false] {
            try await withSounds(replyLab: replyLab) {
                let h = makeHarness()
                #expect(h.controller.handle(returnKey, client: h.client))
                #expect(await waitUntilDone(h) == "inserted")
                adoptSounds(replyLab: replyLab)
                #expect(!h.controller.handle(returnKey, client: h.client))
                h.client.setText("")
                #expect(h.controller.handle(key("a", keyCode: 0), client: h.client))
                #expect(h.replyEvents() == [InstructedReplyEvent(kind: .sent)], "replyLab=\(replyLab)")
                #expect(h.cues().last == .send, "replyLab=\(replyLab)")
                #expect(h.stages.stages.contains("sent"), "replyLab=\(replyLab)")
                #expect(h.controller.freshInstructedReplyTakeForTesting == nil)
            }
        }

        // 2. A Return that only adds a newline never reports sent.
        try await withCloudPause {
            let h = makeHarness()
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            readopt()
            #expect(!h.controller.handle(returnKey, client: h.client))
            _ = h.controller.handle(key("a", keyCode: 0), client: h.client)
            #expect(h.replyEvents().isEmpty)
        }

        // 3. No fresh reply, or Cloud Pause off: zero events.
        try await withCloudPause {
            let h = makeHarness(text: "Hey Maya, see you soon")
            #expect(!h.controller.handle(returnKey, client: h.client))
            h.client.setText("")
            _ = h.controller.handle(key("a", keyCode: 0), client: h.client)
            #expect(h.replyEvents().isEmpty)
        }
        try await withCloudPause {
            let h = makeHarness()
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            ServedConfiguration.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false, replyLabEnabled: false))
            #expect(!h.controller.handle(returnKey, client: h.client))
            h.client.setText("")
            _ = h.controller.handle(key("a", keyCode: 0), client: h.client)
            #expect(h.replyEvents().isEmpty)
        }

        // 4. Failures carry a fixed reason and how long the writer waited.
        let failures: [(InstructedReplyEvent.Reason, FeelSoundCue?, @Sendable (String) -> GhostBrainResponse)] = [
            (.declined, .declined, { id in
                Self.stamped(GhostBrainResponse.silence(reason: .emptyOutput, opportunityID: id, generated: true))
            }),
            (.unreachable, .fail, { _ in Self.stamped(.unavailable) }),
        ]
        for (reason, cue, reply) in failures {
            try await withSounds {
                let h = makeHarness(reply: reply)
                #expect(h.controller.handle(returnKey, client: h.client))
                _ = await waitUntilDone(h)
                let event = try #require(h.replyEvents().first)
                #expect(h.replyEvents().count == 1)
                #expect(event.kind == .failed)
                #expect(event.reason == reason)
                #expect(event.elapsedMilliseconds != nil)
                #expect(event.isValid)
                #expect(h.cues().last == cue)
            }
        }
        // Timeout.
        try await withSounds {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            h.controller.instructedReplyTimeoutSeconds = 20
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            let timeoutNS = UInt64(20 * 1_000_000_000)
            await h.clock.waitForSleep(nanoseconds: timeoutNS)
            adoptSounds()
            #expect(h.clock.fireFirst(where: { $0 == timeoutNS }) != nil)
            #expect(await waitUntilDone(h) == "unreachable-note")
            #expect(h.replyEvents().map(\.reason) == [.timeout])
            #expect(h.cues() == [.launch, .fail])
        }
        // Lost: the draft changed underneath.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            let replyID = await waitForStart(gate)
            h.client.text = "Hey Alex, " + command + Self.firstFrame
            gate.release(with: defaultSuccessResponse(replyID: replyID))
            #expect(await waitUntilDone(h) == "lost")
            #expect(h.replyEvents().map(\.reason) == [.lost])
        }
        // Replacement ignored.
        try await withCloudPause {
            let h = makeHarness()
            h.client.honorsReplacementRange = false
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "replacement-ignored")
            #expect(h.replyEvents().map(\.reason) == [.replacementIgnored])
        }
        // User aborts are not failures.
        try await withCloudPause {
            let gate = InstructedReplyGate()
            let h = makeHarness(gate: gate)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await waitForStart(gate)
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(h.replyEvents().isEmpty)
        }
    }

    @Test("Cues follow the flow through the seam, and never play with sounds off, under Secure Input, or for ghosts")
    func cueGating() async throws {
        // Sounds on: the whole flow, in order, with one haptic on launch.
        try await withSounds {
            let h = makeHarness(text: "")
            type("@@ tell her ", h)
            type("yes", h)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.cues() == [.arm, .tick, .tick, .launch, .arrive])
            #expect(h.haptics() == 1)
        }
        // Sounds off (never stamped on): silent.
        try await withCloudPause {
            let h = makeHarness(text: "")
            type("@@ tell her yes", h)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(await waitUntilDone(h) == "inserted")
            #expect(h.cues().isEmpty)
        }
        // A stale sounds flag never outlives Cloud Pause.
        try await withSounds {
            ServedConfiguration.adopt(GhostBrainResponse.recorded.stamped(cloudPauseEnabled: false))
            #expect(!ServedConfiguration.instructedReplySounds)
        }
        // Ghost suggestions never cue, even with @@ sounds on.
        try await withSounds {
            let h = makeHarness(text: "Hey Maya")
            h.controller.presentGhostForTesting(" see you soon", client: h.client)
            #expect(h.controller.handle(tabKey, client: h.client))
            #expect(h.controller.handle(backtickKey, client: h.client))
            #expect(h.cues().isEmpty)
            #expect(h.haptics() == 0)
        }
        // Secure Input: no hint and no cue.
        try await withSounds {
            let h = makeHarness(text: "")
            h.controller.secureEventInputOverrideForTesting = { true }
            type("@@", h)
            #expect(h.cues().isEmpty)
            #expect(h.client.markedText.isEmpty)
        }
    }

    @Test("Feel frames map to marked-text attributes: ink keeps the host color, underlines map, calm hosts always underline")
    func feelAttributes() {
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.gray,
        ]
        let ink = FeelMarkedText.attributes(for: .plain("Hi", .ink), base: base, calm: false)
        #expect(ink[.foregroundColor] == nil)
        #expect(ink[.font] != nil)
        #expect(ink[.underlineStyle] == nil)
        let accent = FeelMarkedText.attributes(for: FeelRun.plain("⏎", .accent, alpha: 0.5).underlined(.dotted), base: base, calm: false)
        let color = try? #require(accent[.foregroundColor] as? NSColor)
        #expect(color.map { abs($0.alphaComponent - 0.5) < 0.001 } == true)
        #expect(accent[.underlineStyle] as? Int == NSUnderlineStyle([.single, .patternDot]).rawValue)
        #expect(accent[.underlineColor] != nil)
        let calmPlain = FeelMarkedText.attributes(for: .plain("x", .ghost), base: base, calm: true)
        #expect(calmPlain[.underlineStyle] != nil)
        let frame = FeelFrame(runs: [.plain("a", .ghost), .plain("", .accent), .plain("b", .ink)])
        #expect(FeelMarkedText.attributedString(frame, base: base, calm: false).string == "ab")
    }

    @Test("Only a streaming @@ request hears progress lines; text partials still flow for every kind")
    func clientForwardsProgressOnlyForStreamingInstructedReplies() {
        let streaming = GhostBrainRequest(
            context: "", app: "com.example.chat", requestKind: .instructedReply,
            instruction: "say yes", streamResponses: true
        )
        let quiet = GhostBrainRequest(
            context: "", app: "com.example.chat", requestKind: .instructedReply, instruction: "say yes"
        )
        let standard = GhostBrainRequest(context: "Hey", app: "com.example.chat")
        #expect(GhostBrainClient.forwardsProgress(for: streaming))
        #expect(!GhostBrainClient.forwardsProgress(for: quiet))
        #expect(!GhostBrainClient.forwardsProgress(for: standard))
        let progress = GhostBrainResponse.progress(.drafting)
        #expect(GhostBrainClient.forwardsPartial(progress, forwardsProgress: true))
        #expect(!GhostBrainClient.forwardsPartial(progress, forwardsProgress: false))
        #expect(GhostBrainClient.forwardsPartial(.partial("see"), forwardsProgress: false))
        #expect(!GhostBrainClient.forwardsPartial(.suggestion("final"), forwardsProgress: true))
    }

    // MARK: - Talk to @@ (the voice option)

    private func withVoice(_ body: () async throws -> Void) async rethrows {
        readoptVoice()
        defer {
            ServedConfiguration.adopt(GhostBrainResponse.recorded.stamped(
                cloudPauseEnabled: false,
                replyLabEnabled: false,
                instructedReplyVoice: false
            ))
        }
        try await body()
    }

    private func readoptVoice() {
        ServedConfiguration.adopt(GhostBrainResponse.recorded.stamped(
            cloudPauseEnabled: true,
            replyLabEnabled: true,
            instructedReplyVoice: true
        ))
    }

    private func attachVoice(_ h: Harness, _ voice: VoiceListenGate) {
        h.controller.voiceListenForTesting = { sessionID, app, onPartial in
            await voice.listen(sessionID: sessionID, app: app, onPartial: onPartial)
        }
        h.controller.onVoiceFinishForTesting = { voice.noteFinish($0) }
    }

    @Test("Talk to @@: a bare @@ + Return listens, shows the words live, and Return sends the transcript as a spoken instruction over the untouched @@")
    func voiceListensThenWritesFromTranscript() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "", recorder: recorder)
            let voice = VoiceListenGate()
            attachVoice(h, voice)
            type("Hey Maya, @@", h)
            // The armed hint says Return talks.
            let voiceHint = InstructedReplyFeel.armedHintFrame(host: .native, cloudPauseEnabled: true, voiceEnabled: true).text
            await eventually("voice hint") { h.client.markedText == voiceHint }

            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(!h.controller.isInstructedReplyWritingForTesting)
            #expect(recorder.calls.isEmpty)
            let start = InstructedReplyFeel.listeningStartFrame(host: .native)
            #expect(h.client.markedText == start.text)
            #expect(h.client.text == "Hey Maya, @@" + start.text)
            #expect(h.stages.stages.contains("listening"))
            let sessionID = await voice.waitForListen()
            readoptVoice()
            #expect(voice.app == chat)

            voice.send(.listening(tail: "so he wants thursday", elapsedMilliseconds: 1_200))
            await eventually("live words") { h.client.markedText.contains("so he wants thursday") }
            readoptVoice()
            #expect((h.client.text ?? "").hasPrefix("Hey Maya, @@"))

            // Return asks the app to stop and send; nothing is written yet.
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(voice.finishedSessionIDs == [sessionID])
            #expect(h.client.markedText.hasSuffix(InstructedReplyFeel.voiceMeter(levels: [], elapsedMilliseconds: 0).text))
            #expect(!h.client.markedText.contains("⏎"))
            #expect(recorder.calls.isEmpty)

            let transcript = "so um he wants thursday, I can't, offer next week and say the draft is almost done"
            voice.release(with: GhostBrainResponse.voiceTranscript(transcript, elapsedMilliseconds: 6_000)
                .stamped(cloudPauseEnabled: true, replyLabEnabled: true, instructedReplyVoice: true))
            #expect(await waitUntilDone(h) == "inserted")
            readoptVoice()

            let call = try #require(recorder.calls.first)
            #expect(call.instruction == transcript)
            #expect(call.instructionIsSpoken)
            #expect(call.draft == "Hey Maya, ")
            #expect(h.stages.stages.contains("writing-spoken"))
            // The speed scoreboard: one landed line, spoken, with the voice
            // step inside the total.
            let landed = try #require(h.landedEvents().first)
            #expect(landed.isValid)
            #expect(landed.spoken == true)
            #expect((landed.firstVisibleMilliseconds ?? -1) <= (landed.landedMilliseconds ?? -1))
            #expect(landed.voiceMilliseconds != nil)
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            #expect(h.client.insertTextReplacementRanges.last == NSRange(location: 10, length: 2))
            #expect(!h.controller.isVoiceListeningForTesting)
        }
    }

    @Test("Talk to @@: Escape cancels listening, keeps the @@, sends nothing, and closes the listen connection")
    func voiceEscapeCancels() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "Hey Maya, @@", recorder: recorder)
            h.client.selection = NSRange(location: ("Hey Maya, @@" as NSString).length, length: 0)
            let voice = VoiceListenGate()
            attachVoice(h, voice)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(h.controller.isVoiceListeningForTesting)

            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(h.client.text == "Hey Maya, @@")
            #expect(h.client.markedText.isEmpty)
            #expect(voice.finishedSessionIDs.isEmpty)
            await voice.waitForCancel()
            readoptVoice()
            #expect(recorder.calls.isEmpty)
            #expect(h.stages.stages.contains("listening-cancelled"))
        }
    }

    @Test("Talk to @@: any other key cancels listening first, then types normally")
    func voiceTypingCancels() async throws {
        try await withVoice {
            let h = makeHarness(text: "Hey Maya, @@")
            h.client.selection = NSRange(location: ("Hey Maya, @@" as NSString).length, length: 0)
            let voice = VoiceListenGate()
            attachVoice(h, voice)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            _ = h.controller.handle(key("x", keyCode: 7), client: h.client)
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(!Self.hasAnimationArtifact(h.client.text))
            #expect(!h.client.markedText.contains("●"))
            await voice.waitForCancel()
            readoptVoice()
        }
    }

    @Test("Talk to @@: nothing heard shows a brief note after the @@; it is never inserted and nothing is sent")
    func voiceNoSpeechNote() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "@@", recorder: recorder)
            h.client.selection = NSRange(location: 2, length: 0)
            let voice = VoiceListenGate()
            attachVoice(h, voice)
            #expect(h.controller.handle(returnKey, client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(h.controller.handle(returnKey, client: h.client))
            voice.release(with: GhostBrainResponse.voiceTranscript("   ", elapsedMilliseconds: 900)
                .stamped(cloudPauseEnabled: true, replyLabEnabled: true, instructedReplyVoice: true))
            await eventually("no-speech note") { h.client.markedText == GhostInputController.voiceNoSpeechGhostNote }
            readoptVoice()
            #expect(h.client.text == "@@" + GhostInputController.voiceNoSpeechGhostNote)
            #expect(h.controller.isInstructedReplyDeclinedNoteVisibleForTesting)
            #expect(recorder.calls.isEmpty)
            #expect(!h.client.insertTextCalls.contains { $0.contains("didn't catch") })
            #expect(h.stages.stages.contains("listening-no-speech"))
        }
    }

    @Test("Talk to @@ off: a bare @@ + Return keeps today's armed hint and never listens")
    func voiceOffKeepsArmedHint() async throws {
        try await withCloudPause {
            let h = makeHarness(text: "@@")
            h.client.selection = NSRange(location: 2, length: 0)
            let voice = VoiceListenGate()
            attachVoice(h, voice)
            #expect(h.controller.handle(returnKey, client: h.client))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(voice.listenCount == 0)
            #expect(h.stages.stages.contains("armed-return"))
        }
    }

    @Test("Listening frames: everything heard, then the meter where the next word lands, a countdown only in the last 30 s, hold vs hands-free, and a calm-host underline")
    func listeningFrames() {
        let early = InstructedReplyFeel.listeningFrame(tail: "", elapsedMilliseconds: 1_000, host: .native)
        #expect(early.text == " ▁ listening… talk, then ⏎  ⏎")
        let held = InstructedReplyFeel.listeningFrame(tail: "", elapsedMilliseconds: 0, host: .native, mode: .hold)
        #expect(held.text == " ▁ listening…")
        // The meter trails the words, at the loudest band's height.
        let words = InstructedReplyFeel.listeningFrame(tail: "tell him thursday", elapsedMilliseconds: 10_000, levels: [8, 4, 1], host: .native, mode: .hold)
        #expect(words.text == " tell him thursday █")
        #expect(words.runs.last?.hueDegrees != nil)
        let soft = InstructedReplyFeel.listeningFrame(tail: "tell him", elapsedMilliseconds: 10_000, levels: [3, 5, 2], host: .native, mode: .hold)
        #expect(soft.text == " tell him ▅")
        let late = InstructedReplyFeel.listeningFrame(tail: "ok", elapsedMilliseconds: 275_500, levels: [8], host: .native)
        #expect(late.text == " ok █ 0:25  ⏎")
        // Everything heard shows; nothing is cut.
        let said = String(repeating: "and then I said ", count: 20)
        let long = InstructedReplyFeel.listeningFrame(tail: said, elapsedMilliseconds: 0, host: .native, mode: .hold)
        #expect(long.text == " " + said.trimmingCharacters(in: .whitespaces) + " ▁")
        #expect(!long.text.contains("…"))
        let calm = InstructedReplyFeel.listeningFrame(tail: "hi", elapsedMilliseconds: 0, levels: [8, 4, 1], host: .calm)
        #expect(calm.runs.allSatisfy { $0.underline == .dotted })
        #expect(calm.text == InstructedReplyFeel.listeningFrame(tail: "hi", elapsedMilliseconds: 0, levels: [8, 4, 1], host: .native).text)
        #expect(InstructedReplyFeel.listeningStartFrame(host: .native).cue == .arm)
        let finishing = InstructedReplyFeel.listeningFinishingFrame(tail: "ok", host: .native)
        #expect(finishing.text == " ok ▁")
        #expect(finishing.runs.last?.alpha == 0.3)
        #expect(InstructedReplyFeel.listeningFinishingFrame(tail: "", host: .native).text == " ▁")
        // The level scale: the room stays at the baseline; ordinary speech reaches the top.
        #expect(VoiceInstructionPolicy.level(forRMS: 0) == 0)
        #expect(VoiceInstructionPolicy.level(forRMS: 0.002) == 0)
        #expect(VoiceInstructionPolicy.level(forRMS: 0.01) == 5)
        #expect(VoiceInstructionPolicy.level(forRMS: 0.02) >= 7)
        #expect(VoiceInstructionPolicy.level(forRMS: 1) == 8)
        #expect(VoiceInstructionPolicy.validLevels([0, 9]) == nil)
        #expect(VoiceInstructionPolicy.validLevels([0, 8]) == [0, 8])
    }

    private func spaceEvent(_ type: NSEvent.EventType, isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: isARepeat,
            keyCode: 49
        )!
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// A harness with Talk to @@ wired to fakes, typed up to a bare `@@`
    /// with the hold-to-talk hint showing.
    private func holdHarness(
        _ typed: String,
        recorder: InstructedCallRecorder = InstructedCallRecorder(),
        spaceDown: SpaceKeyState = SpaceKeyState(),
        timer: HoldTimer = HoldTimer(),
        voice: VoiceListenGate = VoiceListenGate(),
        bundle: String? = nil
    ) async -> Harness {
        let h = makeHarness(text: "", bundle: bundle, recorder: recorder)
        attachVoice(h, voice)
        h.controller.spaceKeyIsDownForTesting = { spaceDown.isDown }
        h.controller.voiceHoldSleepForTesting = { _ in await timer.wait() }
        type(typed, h)
        let voiceHint = InstructedReplyFeel.armedHintFrame(host: bundle == nil ? .native : .calm, cloudPauseEnabled: true, voiceEnabled: true).text
        await eventually("hold hint") { h.client.markedText == voiceHint }
        readoptVoice()
        return h
    }

    @Test("Talk to @@: hold Space after a bare @@ to talk (its first repeat starts listening); the dot strip and words show live, and the repeats stopping sends the transcript")
    func holdSpaceListensAndLetGoSends() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            // Key ups never reach an input method and the window server
            // says Space is up: only repeats tell a hold from a tap.
            let h = await holdHarness("Hey Maya, @@", recorder: recorder, voice: voice)
            h.controller.voiceUptimeForTesting = { clock.now }

            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect((h.client.text ?? "").hasPrefix("Hey Maya, @@  hold space"))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(h.stages.stages.contains("listening-hold"))
            #expect(h.client.markedText == InstructedReplyFeel.listeningStartFrame(host: .native, mode: .hold).text)
            // The listen carries the reply's draft and field, so the app can
            // start writing it the moment the transcript is final.
            #expect(h.controller.voiceListenRequestForTesting?.replyDraft == "Hey Maya, ")
            #expect(h.controller.voiceListenRequestForTesting?.fieldSessionIdentifier.map { UUID(uuidString: $0) != nil } == true)
            let sessionID = await voice.waitForListen()
            readoptVoice()

            clock.now += 0.03
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            voice.send(.listening(tail: "tell her thursday", elapsedMilliseconds: 900, levels: [8, 4, 1]))
            await eventually("voice meter") { h.client.markedText == " tell her thursday █" }
            readoptVoice()
            #expect(!h.client.markedText.contains("⏎"))
            #expect(voice.finishedSessionIDs.isEmpty)

            // The repeats stop: Space was let go.
            clock.now += GhostInputController.voiceHoldReleaseGap + 0.05
            voice.send(.listening(tail: "tell her thursday works", elapsedMilliseconds: 1_400, levels: [2]))
            await eventually("finish") { voice.finishedSessionIDs == [sessionID] }
            readoptVoice()
            #expect(h.client.markedText.hasSuffix(InstructedReplyFeel.voiceMeter(levels: [], elapsedMilliseconds: 0).text))
            #expect(!h.client.markedText.contains("⏎"))

            let transcript = "tell her thursday works but not before two"
            voice.release(with: GhostBrainResponse.voiceTranscript(transcript, elapsedMilliseconds: 3_000)
                .stamped(cloudPauseEnabled: true, replyLabEnabled: true, instructedReplyVoice: true))
            #expect(await waitUntilDone(h) == "inserted")
            readoptVoice()
            let call = try #require(recorder.calls.first)
            #expect(call.instruction == transcript)
            #expect(call.instructionIsSpoken)
            #expect(call.draft == "Hey Maya, ")
        }
    }

    @Test("Drawn meter: the line reserves a gap after the pencil, the meter is shown over where the host says the gap is, and it goes away when listening ends")
    func drawnMeterFollowsTheGap() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await holdHarness("Hey Maya, @@", recorder: recorder, voice: voice)
            h.controller.voiceUptimeForTesting = { clock.now }
            h.controller.voiceMeterPresenterForTesting = meter
            h.controller.voiceMeterScreensForTesting = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
            let gap = InstructedReplyFeel.voiceMeterGapText
            h.client.firstRectResult = NSRect(x: 300, y: 400, width: 48, height: 20)

            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            // The gap stands where the text meter would, and nothing else changes.
            #expect(h.client.markedText == gap + " listening…")
            #expect(meter.shown.count == 1)
            // Just clear of the caret at the gap's left edge.
            let first = try #require(meter.shown.last?.rect)
            #expect(abs(first.minX - 302.4) < 0.001 && abs(first.width - 45.6) < 0.001)
            #expect(first.minY == 400 && first.height == 20)
            #expect(meter.shown.last?.loudness == 0)
            #expect(h.stages.stages.contains("meter-drawn"))
            // The host was asked about exactly the gap's characters.
            let marked = h.client.markedRange()
            #expect(h.client.firstRectRanges.last == NSRange(location: marked.location, length: (gap as NSString).length))
            let sessionID = await voice.waitForListen()
            readoptVoice()

            clock.now += 0.03
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            h.client.firstRectResult = NSRect(x: 420, y: 400, width: 48, height: 20)
            voice.send(.listening(tail: "tell her thursday", elapsedMilliseconds: 900, levels: [8, 4, 1]))
            await eventually("drawn meter line") { h.client.markedText == gap + " tell her thursday" }
            readoptVoice()
            #expect(abs((meter.shown.last?.rect.origin.x ?? 0) - 422.4) < 0.001)
            #expect(meter.shown.last?.loudness == 1)
            #expect(meter.isVisible)

            // Letting go: the meter rests, then leaves with the listening line.
            clock.now += GhostInputController.voiceHoldReleaseGap + 0.05
            voice.send(.listening(tail: "tell her thursday works", elapsedMilliseconds: 1_400, levels: [6]))
            await eventually("finish") { voice.finishedSessionIDs == [sessionID] }
            readoptVoice()
            #expect(h.client.markedText == gap + " tell her thursday works")
            #expect(meter.shown.last?.loudness == 0)
            voice.release(with: GhostBrainResponse.voiceTranscript("tell her thursday works", elapsedMilliseconds: 3_000)
                .stamped(cloudPauseEnabled: true, replyLabEnabled: true, instructedReplyVoice: true))
            #expect(await waitUntilDone(h) == "inserted")
            readoptVoice()
            #expect(!meter.isVisible)
            #expect(!(h.client.text ?? "").contains(gap))
        }
    }

    @Test("Drawn meter: a host that never says where the gap is gets the text meter after four lines and a second, and Escape always hides the drawn one")
    func drawnMeterFallsBackToText() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await holdHarness("Hey Maya, @@", recorder: InstructedCallRecorder(), voice: voice)
            h.controller.voiceUptimeForTesting = { clock.now }
            h.controller.voiceMeterPresenterForTesting = meter
            h.controller.voiceMeterScreensForTesting = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
            let gap = InstructedReplyFeel.voiceMeterGapText
            // A caret-thin rectangle is not a place for the meter.
            h.client.firstRectResult = NSRect(x: 300, y: 400, width: 0, height: 20)

            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(meter.shown.isEmpty)
            // A host gets a second to lay the line out before misses count.
            for step in 1...3 {
                #expect(!h.stages.stages.contains("meter-text"))
                clock.now += 0.4
                #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
                let tail = String(repeating: "word ", count: step)
                voice.send(.listening(tail: tail, elapsedMilliseconds: 300 * step, levels: [6]))
                await eventually("line \(step)") { h.client.markedText == gap + " " + tail.trimmingCharacters(in: .whitespaces) }
                readoptVoice()
            }
            #expect(h.stages.stages.contains("meter-text"))
            #expect(meter.shown.isEmpty)
            clock.now += 0.03
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            voice.send(.listening(tail: "tell her thursday", elapsedMilliseconds: 1_500, levels: [8]))
            await eventually("text meter") { h.client.markedText == " tell her thursday █" }
            readoptVoice()
            #expect(!h.client.markedText.contains(gap))

            let hidesBefore = meter.hides
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(meter.hides > hidesBefore)
        }
    }

    /// Answers like a Chromium host for the marked line `client` shows,
    /// which starts at x 216: figure spaces are `figure` wide, the end
    /// mark nothing, spaces 7, other characters 12. Characters are counted
    /// from the start of the marked line (or of the whole field, with
    /// `fromFieldStart`); `lead` 0 is a character's near edge, 1 its far
    /// edge.
    private func chromiumCharacterRects(
        _ client: FakeIMKTextInputClient,
        lead: Int,
        fromFieldStart: Bool = false,
        figure: CGFloat = 15,
        other: CGFloat = 12
    ) -> (Int) -> NSRect {
        { [unowned client] index in
            let marked = client.markedRange()
            let offset = fromFieldStart ? index - marked.location : index
            guard marked.location != NSNotFound, offset >= 0, offset < marked.length else { return .zero }
            let characters = Array(client.markedText.utf16.prefix(offset + lead))
            let x = characters.reduce(CGFloat(216)) { $0 + ($1 == 0x2007 ? figure : $1 == 0x2060 ? 0 : $1 == 0x20 ? 7 : other) }
            return NSRect(x: x, y: 534, width: 1, height: 30)
        }
    }

    private func chromiumHarness(voice: VoiceListenGate, clock: UptimeBox, meter: VoiceMeterRecorder) async -> Harness {
        let h = await holdHarness("Hey Maya, @@", recorder: InstructedCallRecorder(), voice: voice, bundle: "com.google.Chrome")
        h.controller.voiceUptimeForTesting = { clock.now }
        h.controller.voiceMeterPresenterForTesting = meter
        h.controller.voiceMeterScreensForTesting = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
        // A range question would cost this host its marked line.
        h.client.firstRectResult = NSRect(x: 0, y: 368_663, width: 0, height: 1)
        return h
    }

    /// One more listening line; `mark` is whether it should carry the
    /// invisible refresh mark.
    private func sendLine(_ h: Harness, _ voice: VoiceListenGate, _ clock: UptimeBox, tail: String, mark: Bool? = nil, step: TimeInterval = 0.03) async {
        clock.now += step
        #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
        voice.send(.listening(tail: tail, elapsedMilliseconds: 900, levels: [8, 4, 1]))
        let plain = InstructedReplyFeel.voiceMeterGapText + " " + tail
        let marked = plain + InstructedReplyFeel.voiceMeterRefreshMark
        // `mark` nil: either (once placed, the mark comes and goes every few lines).
        await eventually("line \(tail)") {
            mark == nil ? [plain, marked].contains(h.client.markedText) : h.client.markedText == (mark == true ? marked : plain)
        }
        readoptVoice()
    }

    @Test("Drawn meter on a Chromium host: it is asked one character at a time, never for a range, and the meter covers the gap whichever edge the host answers with")
    func drawnMeterOnAChromiumHost() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await chromiumHarness(voice: voice, clock: clock, meter: meter)
            let gap = InstructedReplyFeel.voiceMeterGapText
            h.client.characterRect = chromiumCharacterRects(h.client, lead: 0)

            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(h.client.markedText == gap + " listening…")
            // The whole gap (216...276), just clear of the caret at its left edge.
            let first = try #require(meter.shown.last?.rect)
            #expect(abs(first.minX - 219.6) < 0.001 && abs(first.maxX - 276) < 0.001)
            #expect(first.minY == 534 && first.height == 30)
            #expect(h.stages.stages.contains("meter-drawn"))
            // Asked about the gap's four figure spaces, its end mark, and
            // the space after, counted from the start of the marked line
            // (the draft before it is not counted).
            #expect(h.client.markedRange().location > 6)
            #expect(Array(h.client.attributesIndexes.suffix(6)) == Array(0..<6))
            _ = await voice.waitForListen()
            readoptVoice()

            // The same host answering with the far edge, or two ahead: same place.
            for lead in [1, 2] {
                h.client.characterRect = chromiumCharacterRects(h.client, lead: lead)
                await sendLine(h, voice, clock, tail: "tell her thursday \(lead)")
                let rect = try #require(meter.shown.last?.rect)
                #expect(abs(rect.minX - 219.6) < 0.001 && abs(rect.maxX - 276) < 0.001, "lead \(lead)")
                #expect(meter.isVisible && meter.shown.last?.loudness == 1)
            }

            // Measured twice and unmoved: from then on a line asks only two questions.
            await sendLine(h, voice, clock, tail: "tell her thursday works")
            let before = h.client.attributesIndexes.count
            await sendLine(h, voice, clock, tail: "tell her thursday works but")
            #expect(h.client.attributesIndexes.count == before + 2)
            #expect(meter.isVisible)
            // The text scrolling moves the gap: measured in full again, and followed.
            let still = chromiumCharacterRects(h.client, lead: 2)
            h.client.characterRect = { index in still(index).offsetBy(dx: 0, dy: 40) }
            await sendLine(h, voice, clock, tail: "tell her thursday works but not")
            #expect(h.client.attributesIndexes.count == before + 2 + 2 + 6)
            #expect(meter.shown.last?.rect.minY == 574 && meter.isVisible)
            #expect(h.client.firstRectRanges.isEmpty)

            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(!meter.isVisible)
            // The scoreboard line: this app got the dots.
            let report = try #require(h.meterReports().last)
            #expect(report.app == "com.google.Chrome" && report.outcome == .drawn && report.chromium)
            #expect(report.lines == 6 && report.drawnLines == 6)
            #expect(report.lead == 2 && report.figureWidth == 15 && report.lineHeight == 30)
            #expect(InstructedReplyEvent(kind: .meter, meter: report).isValid)
            #expect(Set(meter.owners).count == 1)
        }
    }

    @Test("Drawn meter on a Chromium host: nothing is drawn from answers that do not show the gap on this very line (another text, every index alike, a wrapped gap, a place outside the app's windows), and the dots come back when they do")
    func drawnMeterIsNeverDrawnOnAGuess() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await chromiumHarness(voice: voice, clock: clock, meter: meter)
            let mark = InstructedReplyFeel.voiceMeterRefreshMark
            let good = chromiumCharacterRects(h.client, lead: 1)
            // The host still answers for the text it showed before (as
            // measured on a real one): no figure steps, no end mark.
            let stale: [CGFloat] = [221.3, 232.3, 238.2, 252.3, 266.2, 272.3]
            h.client.characterRect = { index in
                index < stale.count ? NSRect(x: stale[index], y: 534, width: 1, height: 30) : .zero
            }
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(meter.shown.isEmpty)
            // Until the meter has its place every line differs by the
            // invisible mark, so a real host catches up; five such lines
            // inside the first second cost nothing.
            for step in 1...5 {
                await sendLine(h, voice, clock, tail: "word \(step)", mark: step % 2 == 1)
            }
            #expect(meter.shown.isEmpty && !h.stages.stages.contains("meter-text"))

            // It catches up: drawn, and the mark is gone from then on.
            h.client.characterRect = good
            await sendLine(h, voice, clock, tail: "tell her", mark: false)
            #expect(meter.isVisible && h.stages.stages.contains("meter-drawn"))
            // Placed: the mark now comes and goes only every few lines.
            var texts: [String] = []
            for step in 1...6 {
                await sendLine(h, voice, clock, tail: "tell her \(step)")
                texts.append(h.client.markedText)
            }
            let withMark = texts.filter { $0.hasSuffix(InstructedReplyFeel.voiceMeterRefreshMark) }.count
            #expect(withMark >= 1 && withMark <= 5 && meter.isVisible)
            await sendLine(h, voice, clock, tail: "tell her thursday")
            await sendLine(h, voice, clock, tail: "tell her thursday works")
            #expect(meter.isVisible)

            // Every index answered alike (the caret): the old measurement
            // is not trusted, and nothing is drawn over the pencil.
            let shown = meter.shown.count
            h.client.characterRect = { _ in NSRect(x: 216, y: 534, width: 1, height: 30) }
            await sendLine(h, voice, clock, tail: "tell her thursday works but")
            #expect(!meter.isVisible && meter.shown.count == shown)
            // The gap wrapped onto two lines.
            h.client.characterRect = { index in
                var answer = good(index)
                if index >= 2 { answer.origin.y -= 30 }
                return answer
            }
            await sendLine(h, voice, clock, tail: "tell her thursday works but not")
            #expect(!meter.isVisible && meter.shown.count == shown)
            // A place outside every window of the app.
            h.client.characterRect = good
            h.controller.voiceMeterWindowsForTesting = { _ in [NSRect(x: 600, y: 0, width: 600, height: 700)] }
            await sendLine(h, voice, clock, tail: "tell her thursday works but not before")
            #expect(!meter.isVisible && meter.shown.count == shown)
            #expect(!h.stages.stages.contains("meter-text"))
            // Inside one: back at once.
            h.controller.voiceMeterWindowsForTesting = { bundle in
                bundle == "com.google.Chrome" ? [NSRect(x: 100, y: 300, width: 900, height: 400)] : []
            }
            await sendLine(h, voice, clock, tail: "tell her thursday works but not before two")
            #expect(meter.isVisible && meter.shown.count == shown + 1)
            #expect(h.client.firstRectRanges.isEmpty)
            #expect(h.controller.handle(escapeKey, client: h.client))
        }
    }

    @Test("Drawn meter on a host that counts characters from the start of the whole field: the first way of asking shows no gap, the other does, and it is asked first from then on")
    func drawnMeterOnAHostThatCountsFromTheFieldStart() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await chromiumHarness(voice: voice, clock: clock, meter: meter)
            h.client.characterRect = chromiumCharacterRects(h.client, lead: 0, fromFieldStart: true)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            let start = h.client.markedRange().location
            #expect(start > 6)
            #expect(Array(h.client.attributesIndexes.suffix(12)) == Array(0..<6) + Array(start..<start + 6))
            let first = try #require(meter.shown.last?.rect)
            #expect(abs(first.minX - 219.6) < 0.001 && abs(first.maxX - 276) < 0.001)
            // Asked the way that worked, first.
            await sendLine(h, voice, clock, tail: "tell her")
            #expect(Array(h.client.attributesIndexes.suffix(6)) == Array(start..<start + 6))
            await sendLine(h, voice, clock, tail: "tell her thursday")
            #expect(Array(h.client.attributesIndexes.suffix(2)) == [start, start + 1])
            #expect(meter.isVisible && meter.shown.count == 3)
            #expect(h.client.firstRectRanges.isEmpty)
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(h.meterReports().last?.outcome == .drawn)
        }
    }

    @Test("Drawn meter on a Chromium host that gives no place: nothing is drawn on a guess, the text meter takes over after four lines and a second, and the host is still never asked for a range")
    func drawnMeterOnASilentChromiumHost() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await chromiumHarness(voice: voice, clock: clock, meter: meter)
            let gap = InstructedReplyFeel.voiceMeterGapText

            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(meter.shown.isEmpty)
            _ = await voice.waitForListen()
            readoptVoice()
            for step in 1...3 {
                #expect(!h.stages.stages.contains("meter-text"))
                await sendLine(h, voice, clock, tail: "word \(step)", mark: step % 2 == 1, step: 0.4)
            }
            #expect(h.stages.stages.contains("meter-text"))
            clock.now += 0.03
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            voice.send(.listening(tail: "tell her thursday", elapsedMilliseconds: 1_500, levels: [8]))
            await eventually("text meter") { h.client.markedText.hasPrefix(" tell her thursday") }
            readoptVoice()
            #expect(!h.client.markedText.contains(gap))
            #expect(!h.client.markedText.contains(InstructedReplyFeel.voiceMeterRefreshMark))
            #expect(meter.shown.isEmpty)
            #expect(h.client.firstRectRanges.isEmpty)
            // The scoreboard line: this app got the text meter.
            #expect(h.controller.handle(escapeKey, client: h.client))
            let report = try #require(h.meterReports().last)
            #expect(report.app == "com.google.Chrome" && report.outcome == .text && report.chromium)
            #expect(report.lines == 4 && report.drawnLines == 0 && report.lead == nil)
        }
    }

    @Test("Drawn meter on a native host: a rectangle for some other stretch of text, or one far wider than the gap, is not a place; a session that ends before any place reports neither meter")
    func drawnMeterOnANativeHostChecksTheAnswer() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await holdHarness("Hey Maya, @@", recorder: InstructedCallRecorder(), voice: voice)
            h.controller.voiceUptimeForTesting = { clock.now }
            h.controller.voiceMeterPresenterForTesting = meter
            h.controller.voiceMeterScreensForTesting = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
            let gap = InstructedReplyFeel.voiceMeterGapText
            // The host answers for the whole marked line.
            h.client.firstRectResult = NSRect(x: 300, y: 400, width: 48, height: 20)
            h.client.firstRectActualRange = NSRange(location: 0, length: 40)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(meter.shown.isEmpty)
            // No refresh mark on a native host.
            #expect(h.client.markedText == gap + " listening…")
            // A rectangle as wide as the line.
            h.client.firstRectActualRange = nil
            h.client.firstRectResult = NSRect(x: 300, y: 400, width: 260, height: 20)
            await sendLine(h, voice, clock, tail: "tell her")
            #expect(meter.shown.isEmpty)
            // The gap itself.
            h.client.firstRectResult = NSRect(x: 300, y: 400, width: 48, height: 20)
            h.client.firstRectActualRange = NSRange(location: h.client.markedRange().location, length: (gap as NSString).length)
            await sendLine(h, voice, clock, tail: "tell her thursday")
            #expect(meter.isVisible)
            #expect(h.controller.handle(escapeKey, client: h.client))
            let report = try #require(h.meterReports().last)
            #expect(report.outcome == .drawn && !report.chromium && report.lines == 3 && report.drawnLines == 1)
            #expect(report.lead == nil && report.figureWidth == 12 && report.lineHeight == 20)
        }
        try await withVoice {
            let voice = VoiceListenGate()
            let meter = VoiceMeterRecorder()
            let h = await holdHarness("Hey Maya, @@", recorder: InstructedCallRecorder(), voice: voice)
            h.controller.voiceMeterPresenterForTesting = meter
            h.controller.voiceMeterScreensForTesting = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(h.controller.handle(escapeKey, client: h.client))
            let report = try #require(h.meterReports().last)
            #expect(report.outcome == .unplaced && report.lines == 1 && report.drawnLines == 0)
        }
        // The line the gap is on is the answer that stands where the gap
        // starts, whichever way the host counts; answers that are all
        // somewhere else leave the gap empty.
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let meter = VoiceMeterRecorder()
            let h = await holdHarness("Hey Maya, @@", recorder: InstructedCallRecorder(), voice: voice)
            h.controller.voiceUptimeForTesting = { clock.now }
            h.controller.voiceMeterPresenterForTesting = meter
            h.controller.voiceMeterScreensForTesting = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
            h.client.firstRectResult = NSRect(x: 300, y: 380, width: 48, height: 18)
            let elsewhere = NSRect(x: 80, y: 600, width: 1, height: 22)
            h.client.characterRect = { index in
                index == h.client.markedRange().location ? NSRect(x: 300, y: 420, width: 1, height: 22) : elsewhere
            }
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            let placed = try #require(meter.shown.last?.rect)
            #expect(placed.minY == 420 && placed.height == 22 && abs(placed.minX - 302.64) < 0.001)
            let start = h.client.markedRange().location
            #expect(Array(h.client.attributesIndexes.suffix(2)) == [0, start])
            // Asked the way that worked, first.
            await sendLine(h, voice, clock, tail: "tell her")
            #expect(h.client.attributesIndexes.last == start && meter.shown.count == 2)
            h.client.characterRect = { _ in elsewhere }
            await sendLine(h, voice, clock, tail: "tell her thursday")
            #expect(!meter.isVisible && meter.shown.count == 2)
            #expect(h.controller.handle(escapeKey, client: h.client))
        }
    }

    @Test("A place for the drawn meter must be a real gap on a screen")
    func voiceMeterRects() throws {
        let screens = [NSRect(x: 0, y: 0, width: 1_280, height: 800)]
        func answers(_ xs: [CGFloat], y: CGFloat = 534) -> [NSRect] {
            xs.map { NSRect(x: $0, y: y, width: 1, height: 30) }
        }
        // A Chromium text box answers with each character's far edge: four
        // figure spaces 15 wide from 216, the end mark (no width), a space.
        let farEdge = answers([231, 246, 261, 276, 276, 283])
        let measured = try #require(GhostInputController.voiceMeterCalibration(answers: farEdge, figures: 4))
        #expect(measured == .init(figureWidth: 15, lead: 1))
        // The place is the whole gap, just clear of the caret at its left
        // edge, so the dots end before the space and the first word.
        let placed = try #require(GhostInputController.voiceMeterRect(firstAnswer: farEdge[0], calibration: measured, figures: 4, screens: screens))
        #expect(abs(placed.minX - 219.6) < 0.001 && placed.minY == 534)
        #expect(abs(placed.maxX - 276) < 0.001 && placed.height == 30)
        // A host that answers with the near edge, or two characters ahead,
        // is measured as that and lands on the same place.
        let nearEdge = answers([216, 231, 246, 261, 276, 276])
        let near = try #require(GhostInputController.voiceMeterCalibration(answers: nearEdge, figures: 4))
        #expect(near == .init(figureWidth: 15, lead: 0))
        #expect(GhostInputController.voiceMeterRect(firstAnswer: nearEdge[0], calibration: near, figures: 4, screens: screens) == placed)
        let twoAhead = answers([246, 261, 276, 276, 283, 295])
        let far = try #require(GhostInputController.voiceMeterCalibration(answers: twoAhead, figures: 4))
        #expect(far == .init(figureWidth: 15, lead: 2))
        #expect(GhostInputController.voiceMeterRect(firstAnswer: twoAhead[0], calibration: far, figures: 4, screens: screens) == placed)
        // A fixed-width font (every character 15 wide) measures the same:
        // the end mark has no width in any font.
        #expect(GhostInputController.voiceMeterCalibration(answers: answers([231, 246, 261, 276, 276, 291]), figures: 4) == measured)
        #expect(GhostInputController.voiceMeterCalibration(answers: answers([216, 231, 246, 261, 276, 276]), figures: 4) == near)
        // An editor that answers for the gap's first character with where
        // the caret was a while ago (as a real one did): the rest still
        // shows the gap, and it is placed from the second answer.
        let staleCaret = [NSRect(x: 451, y: 687, width: 1, height: 30)] + answers([822, 838, 854, 870, 870, 876], y: 718).dropFirst(0)
        let skipped = try #require(GhostInputController.voiceMeterCalibration(answers: Array(staleCaret.prefix(6)), figures: 4))
        #expect(skipped == .init(figureWidth: 16, lead: 1, anchor: 1))
        let skippedPlace = try #require(GhostInputController.voiceMeterRect(firstAnswer: staleCaret[1], calibration: skipped, figures: 4, screens: screens))
        #expect(abs(skippedPlace.minX - 809.6) < 0.001 && abs(skippedPlace.maxX - 870) < 0.001 && skippedPlace.minY == 718)
        // Hosts answer in whole points: figure spaces 7.7 wide land 8, 7, 8
        // apart, and the width is their average.
        let rounded = try #require(GhostInputController.voiceMeterCalibration(answers: answers([224, 231, 239, 247, 247, 251]), figures: 4))
        #expect(rounded.lead == 1 && abs(rounded.figureWidth - 23.0 / 3) < 0.001)
        // Not the gap: another text (as a real host answered before it
        // caught up), three ahead, every step alike, an odd step that is
        // not the end mark, another line, out of order, too few.
        var wrapped = farEdge
        wrapped[3] = NSRect(x: 276, y: 500, width: 1, height: 30)
        let notTheGap: [[NSRect]] = [
            answers([221.3, 232.3, 238.2, 252.3, 266.2, 272.3]),
            answers([261, 276, 276, 283, 295, 307]),
            answers([231, 246, 261, 276, 291, 306]),
            answers([231, 246, 261, 276, 283, 295]),
            wrapped,
            answers([231, 246, 240, 276, 276, 283]),
            answers([231, 231, 231, 231, 231, 231]),
            answers([231, 600, 615, 630, 645, 650]),
            Array(farEdge.prefix(5)),
            Array(repeating: .zero, count: 6),
        ]
        for (index, wrong) in notTheGap.enumerated() {
            #expect(GhostInputController.voiceMeterCalibration(answers: wrong, figures: 4) == nil, "case \(index)")
        }
        // Once measured, two answers confirm it: same place, one figure apart.
        #expect(GhostInputController.voiceMeterStillStands(first: farEdge[0], second: farEdge[1], settledFirst: farEdge[0], calibration: measured))
        #expect(!GhostInputController.voiceMeterStillStands(first: farEdge[0], second: farEdge[0], settledFirst: farEdge[0], calibration: measured))
        #expect(!GhostInputController.voiceMeterStillStands(first: farEdge[0].offsetBy(dx: 0, dy: 20), second: farEdge[1].offsetBy(dx: 0, dy: 20), settledFirst: farEdge[0], calibration: measured))
        #expect(!GhostInputController.voiceMeterStillStands(first: farEdge[0], second: wrapped[3], settledFirst: farEdge[0], calibration: measured))
        #expect(GhostInputController.voiceMeterRect(firstAnswer: .zero, calibration: measured, figures: 4, screens: screens) == nil)
        #expect(GhostInputController.voiceMeterRect(firstAnswer: NSRect(x: 0, y: 368_663, width: 0, height: 1), calibration: measured, figures: 4, screens: screens) == nil)
        #expect(GhostInputController.voiceMeterRect(firstAnswer: NSRect(x: 9_000, y: 534, width: 1, height: 30), calibration: measured, figures: 4, screens: screens) == nil)
        #expect(GhostInputController.voiceMeterRect(firstAnswer: NSRect(x: 216, y: 534, width: 300, height: 30), calibration: measured, figures: 4, screens: screens) == nil)
        // A native host's line for the gap is the answer standing where the gap starts.
        let gapRect = NSRect(x: 300, y: 380, width: 48, height: 18)
        #expect(GhostInputController.voiceMeterLine(NSRect(x: 300, y: 400, width: 1, height: 20), startsWith: gapRect, figures: 4))
        #expect(GhostInputController.voiceMeterLine(NSRect(x: 310, y: 400, width: 1, height: 20), startsWith: gapRect, figures: 4))
        #expect(!GhostInputController.voiceMeterLine(NSRect(x: 80, y: 520, width: 1, height: 20), startsWith: gapRect, figures: 4))
        #expect(!GhostInputController.voiceMeterLine(.zero, startsWith: gapRect, figures: 4))
        // A native host is believed only for the range it was asked about.
        let asked = NSRange(location: 12, length: 5)
        #expect(GhostInputController.voiceMeterAnswerCovers(asked, actual: asked))
        #expect(GhostInputController.voiceMeterAnswerCovers(asked, actual: NSRange(location: NSNotFound, length: 0)))
        #expect(!GhostInputController.voiceMeterAnswerCovers(asked, actual: NSRange(location: 12, length: 40)))
        #expect(!GhostInputController.voiceMeterAnswerCovers(asked, actual: NSRange(location: 0, length: 5)))
        // Only inside a window of the app being typed in.
        let windows = [NSRect(x: 100, y: 300, width: 900, height: 400)]
        #expect(GhostInputController.voiceMeterRect(placed, isInsideOneOf: windows))
        #expect(!GhostInputController.voiceMeterRect(placed, isInsideOneOf: [NSRect(x: 240, y: 300, width: 900, height: 400)]))
        #expect(!GhostInputController.voiceMeterRect(placed, isInsideOneOf: []))
        // A gap cut short, far wider than a gap, or hanging off the screen's edge, is no place for the dots.
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 300, y: 400, width: 10, height: 20), screens: screens))
        // A font whose figure space is a sliver (as a real rich-text view's was): no room for dots.
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 154.5, y: 758, width: 13.3, height: 14), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 300, y: 400, width: 70, height: 20), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 1_260, y: 400, width: 48, height: 20), screens: screens))
        // Dots are never left behind: a meter nobody re-placed takes itself down,
        // and a session that ends late cannot take down a newer session's meter.
        #expect(!VoiceMeterOverlay.isStale(lastShown: 100, now: 100 + VoiceMeterOverlay.staleSeconds))
        #expect(VoiceMeterOverlay.isStale(lastShown: 100, now: 100.1 + VoiceMeterOverlay.staleSeconds))
        #expect(VoiceMeterOverlay.isStale(lastShown: 100, now: 50))
        #expect(VoiceMeterOverlay.mayHide(shownFor: "a", askedBy: "a") && VoiceMeterOverlay.mayHide(shownFor: nil, askedBy: "a"))
        #expect(!VoiceMeterOverlay.mayHide(shownFor: "b", askedBy: "a"))
        #expect(GhostInputController.isUsableVoiceMeterRect(NSRect(x: 300, y: 400, width: 48, height: 20), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(.zero, screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 300, y: 400, width: 1, height: 20), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 300, y: 400, width: 48, height: 2), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 5_000, y: 400, width: 48, height: 20), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: 300, y: 400, width: 900, height: 20), screens: screens))
        #expect(!GhostInputController.isUsableVoiceMeterRect(NSRect(x: CGFloat.nan, y: 400, width: 48, height: 20), screens: screens))
    }

    @Test("Talk to @@: letting go sends the moment the repeat gap ends, without waiting for the app's next listening line")
    func holdReleaseTimerSends() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let clock = UptimeBox()
            let waits = UptimeBox()
            let h = await holdHarness("@@", voice: voice)
            h.controller.voiceUptimeForTesting = { clock.now }
            // The timer's sleep moves the fake clock by what it asked for.
            h.controller.voiceReleaseSleepForTesting = { nanoseconds in
                let seconds = Double(nanoseconds) / 1_000_000_000
                waits.now = seconds
                clock.now += seconds
            }
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            let sessionID = await voice.waitForListen()
            readoptVoice()
            // No listening line ever arrives: the timer alone notices.
            await eventually("finish") { voice.finishedSessionIDs == [sessionID] }
            readoptVoice()
            #expect(abs(waits.now - (GhostInputController.voiceHoldReleaseGap + 0.002)) < 0.001)
        }
    }

    @Test("Talk to @@: where a host does deliver Space's key up, letting go sends at once")
    func holdKeyUpSends() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", voice: voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            let sessionID = await voice.waitForListen()
            readoptVoice()
            #expect(h.controller.handle(spaceEvent(.keyUp), client: h.client))
            #expect(voice.finishedSessionIDs == [sessionID])
        }
    }

    @Test("Talk to @@: a quick tap of Space after @@ types the space and never listens")
    func tapSpaceTypesSpace() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", voice: voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyUp), client: h.client))
            #expect((h.client.text ?? "").hasPrefix("@@ "))
            #expect(h.stages.stages.contains("hold-tap"))
            #expect(!h.controller.isVoiceListeningForTesting)
            type("say yes", h)
            readoptVoice()
            #expect((h.client.text ?? "").hasPrefix("@@ say yes"))
            // The runway (Return protection on calm hosts) survives the tap.
            #expect(h.client.markedText == InstructedReplyFeel.runwayRestFrame(host: .native).text)
            #expect(voice.listenCount == 0)
            // Other key ups always go to the host.
            #expect(!h.controller.handle(spaceEvent(.keyUp), client: h.client))
        }
    }

    @Test("Talk to @@: rolling into the next key before letting go of Space types the space, then the key")
    func rolloverTypesSpaceThenKey() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", voice: voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            type("h", h)
            readoptVoice()
            #expect((h.client.text ?? "").hasPrefix("@@ h"))
            #expect(!h.controller.handle(spaceEvent(.keyUp), client: h.client))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(voice.listenCount == 0)
        }
    }

    @Test("Talk to @@: with no key up ever seen and Space not down when the wait ends, the Space was a tap")
    func holdWithoutEvidenceIsTap() async throws {
        try await withVoice {
            let timer = HoldTimer()
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", timer: timer, voice: voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            timer.fire()
            await eventually("tap") { h.stages.stages.contains("hold-tap") }
            readoptVoice()
            #expect((h.client.text ?? "").hasPrefix("@@ "))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(voice.listenCount == 0)
        }
    }

    @Test("Talk to @@: if the key up never arrives, Space read as released still sends")
    func holdLetGoWithoutKeyUp() async throws {
        try await withVoice {
            let spaceDown = SpaceKeyState()
            let timer = HoldTimer()
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", spaceDown: spaceDown, timer: timer, voice: voice)
            spaceDown.isDown = true
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            timer.fire()
            let sessionID = await voice.waitForListen()
            readoptVoice()
            spaceDown.isDown = false
            voice.send(.listening(tail: "yes", elapsedMilliseconds: 700, levels: [4]))
            await eventually("finish") { voice.finishedSessionIDs == [sessionID] }
            readoptVoice()
        }
    }

    @Test("Talk to @@: Escape that IMKit delivers while a listening frame is being marked stays cancelled; the next line never brings listening back")
    func reentrantEscapeDuringListeningFrame() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", recorder: recorder, voice: voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            h.client.duringSetMarkedTextHook = { [controller = h.controller] client, _ in
                _ = controller.handle(self.escapeKey, client: client)
            }
            voice.send(.listening(tail: "say yes", elapsedMilliseconds: 400, levels: [6, 3, 1]))
            await eventually("cancelled mid-mark") { !h.controller.isVoiceListeningForTesting }
            readoptVoice()
            voice.send(.listening(tail: "say yes please", elapsedMilliseconds: 450, levels: [6, 3, 1]))
            await voice.waitForCancel()
            readoptVoice()
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(h.client.text == "@@")
            #expect(voice.finishedSessionIDs.isEmpty)
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("Speculative @@: a pause while typing the instruction sends one speculation built exactly like the real request")
    func typedPauseSpeculatesMatchingRequest() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let speculations = InstructedCallRecorder()
            let h = makeHarness(text: "", recorder: recorder)
            h.controller.speculationSleepForTesting = { _ in }
            h.controller.onInstructedReplySpeculationForTesting = { speculations.record($0) }
            type("Hey Maya, @@ tell her thursday works", h)
            await eventually("speculation") { speculations.calls.count == 1 }
            readoptVoice()
            let ahead = try #require(speculations.calls.first)
            #expect(ahead.instruction == "tell her thursday works")
            #expect(ahead.draft == "Hey Maya, ")
            #expect(!ahead.instructionIsSpoken)
            #expect(h.stages.stages.contains("speculate"))
            // The same instruction again is never re-sent.
            type(" ", h)
            await settle()
            #expect(speculations.calls.count == 1)
            // The real request carries the same draft and instruction.
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("real request") { recorder.calls.count == 1 }
            readoptVoice()
            let real = try #require(recorder.calls.first)
            #expect(real.instruction == ahead.instruction)
            #expect(real.draft == ahead.draft)
            #expect(real.instructionIsSpoken == ahead.instructionIsSpoken)
            #expect(real.replyID != ahead.replyID)
        }
    }

    @Test("Chrome-like host: a typing pause in an @@ instruction never lets autocomplete replace the runway, and Return still starts the reply")
    func calmHostPauseKeepsRunwayAndReturn() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let speculations = InstructedCallRecorder()
            let ghostCalls = InstructedCallRecorder()
            let h = makeHarness(text: "", bundle: "com.google.Chrome", recorder: recorder)
            h.controller.speculationSleepForTesting = { _ in }
            h.controller.onInstructedReplySpeculationForTesting = { speculations.record($0) }
            h.controller.localCompletionForTesting = { context, _, _, _, _, _ in
                ghostCalls.record(GhostInputController.InstructedReplyTestRequest(
                    draft: context, instruction: "", refineText: nil, app: "", replyID: "", streamResponses: false
                ))
                return GhostBrainResponse.suggestion(" sure", register: .chat, source: .baseModel)
            }
            type(Self.calmPauseTyped, h)
            readoptVoice()
            // The writer pauses: speculation and any pending suggestion work fire.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            readoptVoice()
            #expect(speculations.calls.count == 1)
            #expect(ghostCalls.calls.isEmpty)
            let runway = InstructedReplyFeel.runwayRestFrame(host: .calm).text
            #expect(h.client.markedText == runway)
            // Return is caught by Tilde and starts the reply.
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("reply requested") { recorder.calls.count == 1 }
            readoptVoice()
            #expect(recorder.calls.first?.instruction == Self.calmPauseInstruction)
        }
    }

    @Test("Chrome-like host: a suggestion that arrives mid-command never covers the @@ runway; Return still starts the reply")
    func calmHostSuggestionNeverCoversRunway() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "", bundle: "com.google.Chrome", recorder: recorder)
            type("@@ tell her thursday works", h)
            readoptVoice()
            let runway = InstructedReplyFeel.runwayRestFrame(host: .calm).text
            #expect(h.client.markedText == runway)
            // A suggestion lands (as one did live) while the command is typed.
            h.controller.presentGhostForTesting(" for me", client: h.client)
            #expect(!h.controller.isGhostVisibleForTesting)
            #expect(h.client.markedText == runway)
            // Typing on keeps the runway, and Return is caught.
            type(" but not before two", h)
            readoptVoice()
            #expect(h.client.markedText == runway)
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("reply requested") { recorder.calls.count == 1 }
            readoptVoice()
            #expect(recorder.calls.first?.instruction == "tell her thursday works but not before two")
        }
    }

    static let calmPauseInstruction = "I am trying this right now, help me tell this system what I think of it?"
    static let calmPauseTyped = "@@" + calmPauseInstruction

    // MARK: - Space in an empty box summons @@

    @Test("Space in an empty box: Tilde types the pencil; a tap arms the command, and typing + Return writes the reply")
    func spaceSummonsTapThenType() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let voice = VoiceListenGate()
            let h = makeHarness(text: "", recorder: recorder)
            attachVoice(h, voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect((h.client.text ?? "").hasPrefix("✎"))
            #expect(h.stages.stages.contains("summon"))
            #expect(h.client.markedText == InstructedReplyFeel.armedHintFrame(host: .native, cloudPauseEnabled: true, voiceEnabled: true).text)
            // Letting go quickly is a tap: command mode.
            #expect(h.controller.handle(spaceEvent(.keyUp), client: h.client))
            #expect((h.client.text ?? "").hasPrefix("✎ "))
            type("tell her thursday works", h)
            readoptVoice()
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("reply requested") { recorder.calls.count == 1 }
            readoptVoice()
            let call = try #require(recorder.calls.first)
            #expect(call.instruction == "tell her thursday works")
            #expect(call.draft == "")
            #expect(voice.listenCount == 0)
        }
    }

    @Test("Space held in an empty box: Tilde types the pencil and listens")
    func spaceSummonsHoldTalks() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let h = makeHarness(text: "")
            attachVoice(h, voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(h.stages.stages.contains("listening-hold"))
            #expect((h.client.text ?? "").hasPrefix("✎"))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(h.controller.handle(escapeKey, client: h.client))
            await voice.waitForCancel()
            readoptVoice()
        }
    }

    @Test("Holding Space from the very first press listens even when the first repeat arrives after the tap wait ran out")
    func holdFromFirstPressSurvivesLateRepeat() async throws {
        try await withVoice {
            let voice = VoiceListenGate()
            let timer = HoldTimer()
            let h = makeHarness(text: "")
            attachVoice(h, voice)
            h.controller.spaceKeyIsDownForTesting = { false }
            h.controller.voiceHoldSleepForTesting = { _ in await timer.wait() }
            // First press in an empty box: the pencil appears and the tap wait starts.
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.stages.stages.contains("summon"))
            // A slow host: the wait runs out before any repeat arrives, so it looks like a tap.
            timer.fire()
            await eventually("tap") { h.stages.stages.contains("hold-tap") }
            readoptVoice()
            #expect((h.client.text ?? "").hasPrefix("✎ "))
            #expect(!h.controller.isVoiceListeningForTesting)
            // The held Space's repeat finally arrives: that is a hold.
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(h.stages.stages.contains("hold-late-repeat"))
            // The repeat typed nothing: only the pencil and its one space are real text.
            #expect(h.client.text == "✎ " + h.client.markedText)
            _ = await voice.waitForListen()
            readoptVoice()
            // Further repeats keep it listening and type nothing.
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            #expect(h.controller.isVoiceListeningForTesting)
            #expect(h.controller.handle(escapeKey, client: h.client))
            await voice.waitForCancel()
            readoptVoice()
        }
    }

    @Test("With Talk off, a repeating Space after the pencil still types spaces")
    func repeatWithoutVoiceTypesSpaces() async throws {
        try await withCloudPause {
            let h = makeHarness(text: "")
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            _ = h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client)
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(!h.stages.stages.contains("hold-late-repeat"))
        }
    }

    @Test("Space in an empty box with Talk to @@ off arms the command at once; one Backspace takes it all back")
    func spaceSummonsWithoutVoiceAndBackspaceUndoes() async throws {
        try await withCloudPause {
            let h = makeHarness(text: "")
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect((h.client.text ?? "").hasPrefix("✎ "))
            #expect(h.client.markedText == InstructedReplyFeel.armedHintFrame(host: .native, cloudPauseEnabled: true).text)
            #expect(h.controller.handle(backspaceKey, client: h.client))
            #expect(h.client.text == "")
            #expect(h.client.markedText.isEmpty)
            #expect(h.stages.stages.contains("summon-removed"))
            // A second Backspace is the host's own.
            #expect(!h.controller.handle(backspaceKey, client: h.client))
        }
    }

    @Test("Space never summons in a box with text, with Cloud Pause off, or in code editors and terminals")
    func spaceSummonsOnlyWhereItShould() async throws {
        try await withCloudPause {
            let typed = makeHarness(text: "")
            type("Hey", typed)
            _ = typed.controller.handle(spaceEvent(.keyDown), client: typed.client)
            #expect(!(typed.client.text ?? "").contains("@@"))
            #expect(!typed.stages.stages.contains("summon"))

            let editor = makeHarness(text: "", bundle: "com.apple.dt.Xcode")
            _ = editor.controller.handle(spaceEvent(.keyDown), client: editor.client)
            #expect(!(editor.client.text ?? "").contains("@@"))
            #expect(!editor.stages.stages.contains("summon"))
        }
        try await withCloudPause(false) {
            let off = makeHarness(text: "")
            _ = off.controller.handle(spaceEvent(.keyDown), client: off.client)
            #expect(!(off.client.text ?? "").contains("@@"))
        }
        #expect(InstructedReplySummonPolicy.allowsSummon(bundleIdentifier: "com.apple.MobileSMS"))
        #expect(InstructedReplySummonPolicy.allowsSummon(bundleIdentifier: "com.tinyspeck.slackmacgap"))
        #expect(!InstructedReplySummonPolicy.allowsSummon(bundleIdentifier: "com.jetbrains.intellij"))
        #expect(!InstructedReplySummonPolicy.allowsSummon(bundleIdentifier: "com.apple.Terminal"))
        #expect(!InstructedReplySummonPolicy.allowsSummon(bundleIdentifier: ""))
    }

    @Test("Chrome-like host: Space in an empty box summons, the runway follows the typing, and Return starts the reply")
    func spaceSummonsOnCalmHost() async throws {
        try await withCloudPause {
            let recorder = InstructedCallRecorder()
            let h = makeHarness(text: "", bundle: "com.google.Chrome", recorder: recorder)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect((h.client.text ?? "").hasPrefix("✎ "))
            type("say thursday works for me", h)
            #expect(h.client.markedText == InstructedReplyFeel.runwayRestFrame(host: .calm).text)
            #expect(h.controller.handle(returnKey, client: h.client))
            await eventually("reply requested") { recorder.calls.count == 1 }
            #expect(recorder.calls.first?.instruction == "say thursday works for me")
        }
    }

    @Test("After a reply lands, a check follows it, fades, and removes itself; it is never part of the message")
    func landedCheckFadesAndClears() async throws {
        try await withCloudPause {
            let feel = ManualSleepClock()
            let h = makeHarness(feelClock: feel)
            h.controller.showsInstructedReplyLandedCheck = true
            #expect(h.controller.handle(returnKey, client: h.client))
            // The tinted arrival frame holds for a beat, then the reply lands.
            await feel.waitForSleeps(count: 1)
            readopt()
            #expect(h.client.markedText.hasSuffix("Thursday works, but I'll be a bit late!"))
            #expect(feel.fireNext() != nil)
            _ = await h.stages.waitFor { $0 == "landed-check" }
            readopt()
            #expect(h.client.markedText == " ✓")
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late! ✓")
            // It dims twice and then clears itself.
            for _ in 0..<3 {
                await feel.waitForSleeps(count: 1)
                readopt()
                #expect(feel.fireNext() != nil)
            }
            await eventually("check cleared") { h.client.markedText.isEmpty }
            #expect(h.client.text == "Hey Maya, Thursday works, but I'll be a bit late!")
            #expect(!h.client.insertTextCalls.contains { $0.contains("✓") })
        }
    }

    @Test("A key pressed while the check is up clears it first; the check is never typed into the box")
    func landedCheckClearsOnKey() async throws {
        try await withCloudPause {
            let feel = ManualSleepClock()
            let h = makeHarness(feelClock: feel)
            h.controller.showsInstructedReplyLandedCheck = true
            #expect(h.controller.handle(returnKey, client: h.client))
            await feel.waitForSleeps(count: 1)
            readopt()
            #expect(feel.fireNext() != nil)
            _ = await h.stages.waitFor { $0 == "landed-check" }
            readopt()
            _ = h.controller.handle(key("!", keyCode: 18), client: h.client)
            #expect(!h.client.markedText.contains("✓"))
            #expect(!(h.client.text ?? "").contains("✓"))
        }
    }

    @Test("The pencil is a command marker: text after it is the instruction, and the reply replaces the whole command")
    func pencilCommandParses() throws {
        let command = try #require(GhostInputController.instructedReplyCommand(
            textBeforeCaret: "✎ tell her thursday works",
            caretLocation: 25
        ))
        #expect(command.instruction == "tell her thursday works")
        #expect(command.draft == "")
        #expect(command.commandRange == NSRange(location: 0, length: 25))
        let pending = try #require(GhostInputController.pendingInstructedReplyCommand(textBeforeCaret: "✎", caretLocation: 1))
        #expect(pending.instruction.isEmpty && pending.commandLocation == 0)
        #expect(GhostInputController.pendingInstructedReplyCommandSuffix("✎ say") == "✎ say")
        // A pencil mid-word is not a command; the typed @@ still works as a fallback.
        #expect(GhostInputController.instructedReplyCommand(textBeforeCaret: "a✎ say yes", caretLocation: 10) == nil)
        #expect(GhostInputController.instructedReplyCommand(textBeforeCaret: "@@ say yes", caretLocation: 10)?.instruction == "say yes")
        #expect(GhostInputController.instructedReplyBody(ofCommand: "✎ say yes") == " say yes")
        #expect(GhostInputController.instructedReplyBody(ofCommand: "@@ say yes") == " say yes")
    }

    @Test("Speculative @@: short instructions never speculate")
    func shortInstructionDoesNotSpeculate() async throws {
        try await withVoice {
            let speculations = InstructedCallRecorder()
            let h = makeHarness(text: "")
            h.controller.speculationSleepForTesting = { _ in }
            h.controller.onInstructedReplySpeculationForTesting = { speculations.record($0) }
            type("@@ say yes", h)
            await settle()
            readoptVoice()
            #expect(speculations.calls.isEmpty)
        }
    }

    @Test("Speculative @@: while talking, words that hold still send one spoken speculation")
    func spokenPauseSpeculates() async throws {
        try await withVoice {
            let speculations = InstructedCallRecorder()
            let voice = VoiceListenGate()
            let h = await holdHarness("Hey Maya, @@", voice: voice)
            h.controller.onInstructedReplySpeculationForTesting = { speculations.record($0) }
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            voice.send(.listening(tail: "tell her thursday works", elapsedMilliseconds: 300, levels: [4]))
            await eventually("live words") { h.client.markedText.contains("tell her thursday works") }
            readoptVoice()
            #expect(speculations.calls.isEmpty)
            voice.send(.listening(tail: "tell her thursday works", elapsedMilliseconds: 750, levels: [1]))
            await eventually("spoken speculation") { speculations.calls.count == 1 }
            readoptVoice()
            let ahead = try #require(speculations.calls.first)
            #expect(ahead.instruction == "tell her thursday works")
            #expect(ahead.instructionIsSpoken)
            #expect(ahead.draft == "Hey Maya, ")
        }
    }

    @Test("Talk to @@: Escape while holding Space cancels and sends nothing")
    func holdEscapeCancels() async throws {
        try await withVoice {
            let recorder = InstructedCallRecorder()
            let spaceDown = SpaceKeyState()
            let timer = HoldTimer()
            let voice = VoiceListenGate()
            let h = await holdHarness("@@", recorder: recorder, spaceDown: spaceDown, timer: timer, voice: voice)
            #expect(h.controller.handle(spaceEvent(.keyDown), client: h.client))
            #expect(h.controller.handle(spaceEvent(.keyDown, isARepeat: true), client: h.client))
            _ = await voice.waitForListen()
            readoptVoice()
            #expect(h.controller.handle(escapeKey, client: h.client))
            #expect(!h.controller.isVoiceListeningForTesting)
            #expect(h.client.text == "@@")
            spaceDown.isDown = false
            #expect(!h.controller.handle(spaceEvent(.keyUp), client: h.client))
            await voice.waitForCancel()
            readoptVoice()
            #expect(voice.finishedSessionIDs.isEmpty)
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("Only a voice listen connection forwards live listening lines")
    func clientForwardsListeningLinesOnlyWhenListening() {
        let line = GhostBrainResponse.listening(tail: "", elapsedMilliseconds: 500)
        #expect(GhostBrainClient.forwardsPartial(line, forwardsProgress: false, forwardsListening: true))
        #expect(!GhostBrainClient.forwardsPartial(line, forwardsProgress: true, forwardsListening: false))
        let words = GhostBrainResponse.listening(tail: "hello", elapsedMilliseconds: 500)
        #expect(!GhostBrainClient.forwardsPartial(words, forwardsProgress: false))
    }
}
}

/// A settable clock for timing Space repeats.
private final class UptimeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Whether Space is "physically" down, for hold-to-talk tests.
private final class SpaceKeyState: @unchecked Sendable {
    private let lock = NSLock()
    private var down = false
    var isDown: Bool {
        get { lock.withLock { down } }
        set { lock.withLock { down = newValue } }
    }
}

/// The tap-or-hold wait, ended only when a test says so.
private final class HoldTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if fired { return true }
                waiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func fire() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            fired = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }
}

/// Deterministic stand-in for the app's listen connection in `@@` voice
/// tests: records the session, forwards live lines on demand, and returns
/// the terminal line only when released (or `.voiceStopped(.failed)` once
/// the keyboard cancels the task).
private final class VoiceListenGate: @unchecked Sendable {
    private let lock = NSLock()
    private var onPartial: (@Sendable (GhostBrainResponse) -> Void)?
    private var sessionID: String?
    private(set) var app: String?
    private var listens = 0
    private var finished: [String] = []
    private var cancelled = false
    private var startWaiters: [CheckedContinuation<String, Never>] = []
    private var cancelWaiters: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<GhostBrainResponse, Never>?
    private var queued: GhostBrainResponse?

    var listenCount: Int { lock.withLock { listens } }
    var finishedSessionIDs: [String] { lock.withLock { finished } }

    func noteFinish(_ id: String) {
        lock.withLock { finished.append(id) }
    }

    func listen(
        sessionID: String,
        app: String,
        onPartial: @escaping @Sendable (GhostBrainResponse) -> Void
    ) async -> GhostBrainResponse {
        let waiters: [CheckedContinuation<String, Never>] = lock.withLock {
            self.sessionID = sessionID
            self.app = app
            self.onPartial = onPartial
            listens += 1
            defer { startWaiters = [] }
            return startWaiters
        }
        waiters.forEach { $0.resume(returning: sessionID) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready: GhostBrainResponse? = lock.withLock {
                    if let queued { return queued }
                    if cancelled { return .voiceStopped(.failed) }
                    release = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let (pending, waiters) = lock.withLock { () -> (CheckedContinuation<GhostBrainResponse, Never>?, [CheckedContinuation<Void, Never>]) in
                cancelled = true
                defer { release = nil; cancelWaiters = [] }
                return (release, cancelWaiters)
            }
            pending?.resume(returning: .voiceStopped(.failed))
            waiters.forEach { $0.resume() }
        }
    }

    func waitForListen() async -> String {
        await withCheckedContinuation { continuation in
            let id: String? = lock.withLock {
                if let sessionID { return sessionID }
                startWaiters.append(continuation)
                return nil
            }
            if let id { continuation.resume(returning: id) }
        }
    }

    func waitForCancel() async {
        await withCheckedContinuation { continuation in
            let done: Bool = lock.withLock {
                if cancelled { return true }
                cancelWaiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    func send(_ line: GhostBrainResponse) {
        let handler = lock.withLock { onPartial }
        handler?(line)
    }

    func release(with response: GhostBrainResponse) {
        let pending: CheckedContinuation<GhostBrainResponse, Never>? = lock.withLock {
            guard let release else {
                queued = response
                return nil
            }
            self.release = nil
            return release
        }
        pending?.resume(returning: response)
    }
}
