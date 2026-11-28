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

        // Empty snapshot never yields send.
        #expect(!GhostInputController.didFieldClearAfterCommit(
            snapshot: "   ",
            postCommitContext: ""
        ))
    }

    @Test("Active cloud reply field matching rejects owner/caret/bundle changes on the same controller")
    func activeCloudReplyFieldMatching() {
        let owner = GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 24)
        #expect(GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            expectedOwner: owner,
            currentOwner: owner
        ))
        // Different caret in the same app (e.g. another channel or input box) fails closed.
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            expectedOwner: owner,
            currentOwner: GhostInputController.FallbackOwner(bundle: "com.example.chat", caret: 0)
        ))
        // Different app bundle fails closed.
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            expectedOwner: owner,
            currentOwner: GhostInputController.FallbackOwner(bundle: "com.apple.Notes", caret: 24)
        ))
        // Missing expected or current owner fails closed.
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            expectedOwner: nil,
            currentOwner: owner
        ))
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "com.example.chat",
            expectedOwner: owner,
            currentOwner: nil
        ))
        #expect(!GhostInputController.matchesActiveCloudReplyField(
            replyBundle: "",
            expectedOwner: GhostInputController.FallbackOwner(bundle: "", caret: 0),
            currentOwner: GhostInputController.FallbackOwner(bundle: "", caret: 0)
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

private final class FakeIMKTextInputClient: NSObject, IMKTextInput {
    let clientBundleIdentifier: String
    var selection: NSRange

    init(bundleIdentifier: String, selection: NSRange) {
        self.clientBundleIdentifier = bundleIdentifier
        self.selection = selection
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {}
    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {}
    func selectedRange() -> NSRange { selection }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! { nil }
    func length() -> Int { 0 }
    func characterIndex(for point: NSPoint, tracking mappingMode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
    func attributes(forCharacterIndex index: Int, lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! { nil }
    func validAttributesForMarkedText() -> [Any]! { [] }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
    func selectMode(_ modeIdentifier: String!) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String! { clientBundleIdentifier }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String! { "fake-client" }
    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { "" }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect { .zero }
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
