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

            // 6. Real non-nil -> different non-nil fallbackOwner switch in the same app clears activeCloudReply.
            chatClient.setText("Sounds good")
            _ = presentReply()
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

private final class FakeIMKTextInputClient: NSObject, IMKTextInput {
    let clientBundleIdentifier: String
    var selection: NSRange
    var text: String?
    private(set) var selectedRangeCalls = 0
    private(set) var bundleIdentifierCalls = 0
    private(set) var attributedSubstringCalls = 0
    /// Every `setMarkedText` string and `insertText` string, in order.
    private(set) var setMarkedTextCalls: [String] = []
    private(set) var insertTextCalls: [String] = []
    /// Both kinds of call in one ordered log ("mark:…" / "insert:…").
    private(set) var hostCalls: [String] = []
    /// The marked text the host currently shows, if any.
    private(set) var markedText = ""
    /// A Chromium-style host applies `insertText` later; `settle()` applies it.
    var appliesInsertsImmediately = true
    private var pendingInserts: [String] = []

    init(bundleIdentifier: String, selection: NSRange, text: String? = nil) {
        self.clientBundleIdentifier = bundleIdentifier
        self.text = text
        if let text, selection.location == 0, selection.length == 0, !text.isEmpty {
            self.selection = NSRange(location: text.utf16.count, length: 0)
        } else {
            self.selection = selection
        }
    }

    func setText(_ newText: String) {
        text = newText
        selection = NSRange(location: newText.utf16.count, length: 0)
    }

    func resetCallCounts() {
        selectedRangeCalls = 0
        bundleIdentifierCalls = 0
        attributedSubstringCalls = 0
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        guard let inserted = (string as? String) ?? (string as? NSAttributedString)?.string else { return }
        insertTextCalls.append(inserted)
        hostCalls.append("insert:\(inserted)")
        // `insertText` replaces any marked text.
        markedText = ""
        if appliesInsertsImmediately {
            applyInsert(inserted)
        } else {
            pendingInserts.append(inserted)
        }
    }
    private func applyInsert(_ inserted: String) {
        if let current = text {
            text = current + inserted
            selection = NSRange(location: (current + inserted).utf16.count, length: 0)
        }
    }
    func settle() {
        let inserts = pendingInserts
        pendingInserts = []
        inserts.forEach(applyInsert)
    }
    /// The host finalizes its marked text into real text on its own, the way
    /// a click outside the composition does in many editors.
    func simulateHostUnmark() {
        let committed = markedText
        markedText = ""
        applyInsert(committed)
    }
    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        let marked = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        setMarkedTextCalls.append(marked)
        hostCalls.append("mark:\(marked)")
        markedText = marked
    }
    func selectedRange() -> NSRange {
        selectedRangeCalls += 1
        return selection
    }
    func markedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: selection.location, length: markedText.utf16.count)
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        attributedSubstringCalls += 1
        guard let text else { return nil }
        let ns = text as NSString
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              NSMaxRange(range) <= ns.length else {
            return nil
        }
        return NSAttributedString(string: ns.substring(with: range))
    }
    func length() -> Int { text?.utf16.count ?? 0 }
    func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! { nil }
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
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
}

/// Clicks never commit an unaccepted ghost, and type-through keeps a ghost
/// sticky while the writer's letters follow it.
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

    @Test("Composition endings never insert the ghost, and a host that already committed it only clears state")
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

        // The host finalized the marked text itself before Tilde heard about it.
        controller.presentGhostForTesting("so", client: client)
        client.simulateHostUnmark()
        let markedCalls = client.setMarkedTextCalls.count
        controller.commitComposition(client)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.setMarkedTextCalls.count == markedCalls)
        #expect(client.insertTextCalls.isEmpty)
        #expect(closes == [.commitComposition, .commitComposition])

        // Deactivation detects the same stale state.
        controller.presentGhostForTesting(" again", client: client)
        client.simulateHostUnmark()
        controller.handleDeactivateServer(client: client)
        #expect(!controller.isGhostVisibleForTesting)
        #expect(client.insertTextCalls.isEmpty)
        #expect(closes.last == .focusLost)
    }

    @Test("Typing through a native-host ghost inserts the writer's character and re-marks with no blank frame")
    func nativeTypeThroughHasNoBlankFrame() throws {
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "I "
        )
        controller.presentGhostForTesting("don\u{2019}t", client: client)
        #expect(client.hostCalls == ["mark:don\u{2019}t"])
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
        #expect(controller.visibleGhostTextForTesting == "t")
        #expect(client.text == "I Don'")

        // Typing the last character exhausts it: no typed-past, no refractory.
        #expect(controller.handle(try #require(key("t", keyCode: 17)), client: client))
        #expect(client.hostCalls.last == "insert:t")
        #expect(!controller.isGhostVisibleForTesting)
        #expect(closes == [.exhausted])
        #expect(controller.refractoryRejectStreakForTesting == 0)
    }

    @Test("A host still applying earlier inserts keeps the ghost instead of reading as a mismatch")
    func laggingHostStillSettles() throws {
        let controller = GhostInputController()
        var closes: [GhostCloseReason] = []
        controller.onGhostClosedForTesting = { closes.append($0) }
        let client = FakeIMKTextInputClient(
            bundleIdentifier: "com.example.editor",
            selection: NSRange(location: 0, length: 0),
            text: "he"
        )
        controller.presentGhostForTesting("llo there", client: client)
        client.appliesInsertsImmediately = false
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        // The field still reads "he": the host has not applied the first key.
        #expect(controller.handle(try #require(key("l", keyCode: 37)), client: client))
        #expect(controller.isGhostVisibleForTesting)
        #expect(controller.visibleGhostTextForTesting == "o there")
        client.settle()
        #expect(client.text == "hell")
        #expect(controller.handle(try #require(key("o", keyCode: 31)), client: client))
        #expect(controller.visibleGhostTextForTesting == " there")
        #expect(closes.isEmpty)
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
            bundleIdentifier: "com.example.editor",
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
