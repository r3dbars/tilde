import Testing
@testable import TildeCore

/// Synthetic OCR fixtures for a split-view chat window: a conversation list
/// on the left and the open transcript on the right, as Messages draws it.
/// Every name and line is fictional. Coordinates are given relative to the
/// window and mapped into display space through a non-fullscreen window
/// frame, the way `ScreenCaptureService` stamps real blocks.
private let messages = "com.apple.MobileSMS"
private let window = ScreenScene.NormalizedRect(x: 0.1, y: 0.1, width: 0.6, height: 0.8)

private func line(
    _ text: String,
    x: Double,
    y: Double,
    width: Double,
    height: Double = 0.025,
    app: String = messages,
    frame: ScreenScene.NormalizedRect = window
) -> ScreenScene.OCRBlock {
    ScreenScene.OCRBlock(
        text: text,
        boundingBox: ScreenScene.NormalizedRect(
            x: frame.x + x * frame.width,
            y: frame.y + y * frame.height,
            width: width * frame.width,
            height: height * frame.height
        ),
        windowOwnerBundleID: app,
        windowIdentifier: 42,
        windowTitle: "Messages",
        windowFrame: frame
    )
}

/// The conversation list: one name line (with its timestamp) and one
/// preview line per row, every row left of x = 0.28.
private let sidebar: [ScreenScene.OCRBlock] = [
    line("Weekend Crew, Riley & An... Yesterday", x: 0.08, y: 0.08, width: 0.20),
    line("Riley: who has the cooler", x: 0.08, y: 0.11, width: 0.18),
    line("Harbor Outfitters", x: 0.08, y: 0.18, width: 0.12),
    line("Yesterday", x: 0.23, y: 0.18, width: 0.05),
    line("spend $75+ and a free mystery tote ($30 value) is automa...", x: 0.08, y: 0.21, width: 0.20),
    line("55512 Tuesday", x: 0.08, y: 0.28, width: 0.20),
    line("Your Brightlane verification code is 4821", x: 0.08, y: 0.31, width: 0.20),
    line("Jordan Pike 11/20/26", x: 0.08, y: 0.38, width: 0.20),
    line("Jordan reacted ♥ to “see you there”", x: 0.08, y: 0.41, width: 0.20),
    line("Morgan Ellis 10:02 AM", x: 0.08, y: 0.48, width: 0.20),
    line("Can you send me the address again?", x: 0.08, y: 0.51, width: 0.20),
    line("Casey Rowe Monday", x: 0.08, y: 0.58, width: 0.20),
    line("ok sounds good", x: 0.08, y: 0.61, width: 0.12),
]

/// The open transcript, x = 0.32...0.97: a centered header and day
/// separators, incoming bubbles hugging the pane's left edge, outgoing ones
/// hugging the window's right edge, receipts under them, a reaction
/// notice, and the compose field's service placeholder.
private let transcript: [ScreenScene.OCRBlock] = [
    line("Avery Quinn", x: 0.61, y: 0.03, width: 0.07),
    line("iMessage", x: 0.62, y: 0.12, width: 0.06),
    line("Today 9:12 AM", x: 0.58, y: 0.15, width: 0.12),
    line("hey are you still coming to the picnic on saturday?", x: 0.32, y: 0.22, width: 0.36),
    line("yes! what should I bring", x: 0.70, y: 0.30, width: 0.27),
    line("Delivered", x: 0.90, y: 0.335, width: 0.07, height: 0.016),
    line("could you grab some lemonade and cups", x: 0.32, y: 0.42, width: 0.33),
    line("sure thing", x: 0.85, y: 0.50, width: 0.12),
    line("Read 9:21 AM", x: 0.86, y: 0.535, width: 0.11),
    line("Today 10:04 AM", x: 0.58, y: 0.60, width: 0.14),
    line("Liked “sure thing”", x: 0.32, y: 0.65, width: 0.20),
    line("also what time should we get there?", x: 0.32, y: 0.72, width: 0.32),
    line("Text Message • RCS", x: 0.36, y: 0.92, width: 0.15),
]

@Suite("Screen scene split-view transcript pane")
struct ScreenSceneSplitViewTests {
    @Test("A split-view chat window reads only its transcript pane, with correct speakers")
    func messagesWindowReadsTranscriptPaneOnly() {
        let scene = ScreenScene.classify(
            blocks: sidebar + transcript,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.map(\.text) == [
            "hey are you still coming to the picnic on saturday?",
            "yes! what should I bring",
            "could you grab some lemonade and cups",
            "sure thing",
            "also what time should we get there?",
        ])
        #expect(scene.conversationTurns.map(\.speaker) == [.other, .selfSpeaker, .other, .selfSpeaker, .other])
    }

    @Test("No conversation-list text or window chrome survives into the turns")
    func noSidebarOrChromeInTurns() {
        let scene = ScreenScene.classify(
            blocks: sidebar + transcript,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        let sidebarText = Set(sidebar.map(\.text))
        #expect(!scene.conversationTurns.contains { sidebarText.contains($0.text) })
        let leaks = ["Yesterday", "verification", "mystery", "reacted", "Weekend Crew", "address again",
                     "iMessage", "Text Message", "RCS", "Delivered", "Read 9", "Today", "Liked"]
        for leak in leaks {
            #expect(!scene.conversationTurns.contains { $0.text.contains(leak) }, "leaked \(leak)")
        }
        #expect(!scene.conversationTurns.contains { $0.speaker == .unknown })
    }

    @Test("The newest incoming turn is the transcript's newest message and the scene is actionable")
    func newestIncomingIsTheRealNewestMessage() {
        let scene = ScreenScene.classify(
            blocks: sidebar + transcript,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        let newestIncoming = scene.conversationTurns.last { $0.speaker != .selfSpeaker }
        #expect(newestIncoming?.speaker == .other)
        #expect(newestIncoming?.text == "also what time should we get there?")
        #expect(scene.conversationTurns.last?.text == "also what time should we get there?")
        #expect(SceneSuggestionPolicy.suppressionReason(scene: scene, textBeforeCursor: "") == nil)
    }

    @Test("Block order in the capture does not change the pane read")
    func inputOrderIsIrrelevant() {
        let forward = ScreenScene.classify(
            blocks: sidebar + transcript, frontmostBundleID: messages, fieldText: ""
        )
        let shuffled = ScreenScene.classify(
            blocks: (transcript + sidebar).reversed(), frontmostBundleID: messages, fieldText: ""
        )
        #expect(forward == shuffled)
    }

    @Test("Typed text in the pane's compose field still sets the conversation floor")
    func composeFloorStillAppliesInsideThePane() {
        let typed = line("what time works for you", x: 0.36, y: 0.92, width: 0.20)
        let blocks = sidebar + transcript.filter { $0.text != "Text Message • RCS" } + [typed]
        let scene = ScreenScene.classify(
            blocks: blocks, frontmostBundleID: messages, fieldText: "what time works for you"
        )
        #expect(scene.conversationTurns.last?.text == "also what time should we get there?")
        #expect(!scene.conversationTurns.contains { $0.text.contains("works for you") })
    }

    // MARK: - Single-column windows are untouched

    @Test("A single-column chat with a wide empty middle is not mistaken for a split view")
    func singleColumnChatWithCenterGapIsUnchanged() {
        // Short incoming bubbles end by x = 0.30 and short outgoing ones
        // start after x = 0.70, leaving the whole middle empty. Incoming and
        // outgoing never share a row, so no list column is detected and
        // every bubble keeps its place and speaker.
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let blocks = [
            line("you up?", x: 0.03, y: 0.10, width: 0.14, frame: fullWindow),
            line("barely lol", x: 0.75, y: 0.18, width: 0.20, frame: fullWindow),
            line("coffee later?", x: 0.03, y: 0.26, width: 0.20, frame: fullWindow),
            line("sure, 3pm?", x: 0.74, y: 0.34, width: 0.21, frame: fullWindow),
            line("perfect see you", x: 0.03, y: 0.42, width: 0.25, frame: fullWindow),
            line("bring the book", x: 0.03, y: 0.50, width: 0.24, frame: fullWindow),
            line("will do", x: 0.80, y: 0.58, width: 0.15, frame: fullWindow),
            line("thanks!", x: 0.03, y: 0.66, width: 0.14, frame: fullWindow),
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: blocks) == blocks)
        let scene = ScreenScene.classify(blocks: blocks, frontmostBundleID: messages, fieldText: "")
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.count == 8)
        #expect(scene.conversationTurns.map(\.speaker) == [
            .other, .selfSpeaker, .other, .selfSpeaker, .other, .other, .selfSpeaker, .other,
        ])
    }

    @Test("The same transcript with the list hidden reads identically to the split view")
    func hiddenSidebarReadsTheSameConversation() {
        // Messages with its conversation list collapsed: the transcript
        // fills the window, which is the pre-existing single-column path.
        let paneOnly = ScreenScene.NormalizedRect(x: 0.1 + 0.30 * 0.6, y: 0.1, width: 0.6 * 0.70, height: 0.8)
        let blocks = transcript.map { block in
            ScreenScene.OCRBlock(
                text: block.text,
                boundingBox: block.boundingBox,
                windowOwnerBundleID: block.windowOwnerBundleID,
                windowIdentifier: block.windowIdentifier,
                windowTitle: block.windowTitle,
                windowFrame: paneOnly
            )
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: blocks) == blocks)
        let collapsed = ScreenScene.classify(blocks: blocks, frontmostBundleID: messages, fieldText: "")
        let split = ScreenScene.classify(blocks: sidebar + transcript, frontmostBundleID: messages, fieldText: "")
        #expect(collapsed.conversationTurns.map(\.text) == split.conversationTurns.map(\.text))
        #expect(collapsed.conversationTurns.map(\.speaker) == split.conversationTurns.map(\.speaker))
    }

    @Test("Blocks without a window frame pass through the pane step untouched")
    func framelessBlocksPassThrough() {
        let blocks = (sidebar + transcript).map { block in
            ScreenScene.OCRBlock(
                text: block.text,
                boundingBox: block.boundingBox,
                windowOwnerBundleID: block.windowOwnerBundleID,
                windowFrame: nil
            )
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: blocks) == blocks)
    }

    // MARK: - Chrome lines

    @Test("Service labels, receipts, centered separators and reaction notices are chrome")
    func chromeLinesAreRecognized() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double = 0.5, width: Double = 0.2) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, frame: fullWindow)
        }
        let chrome = [
            at("iMessage", x: 0.45, width: 0.1),
            at("Text Message • RCS", x: 0.05),
            at("Text Message", x: 0.05, y: 0.92),
            at("SMS", x: 0.05, y: 0.92, width: 0.05),
            at("SMS", x: 0.47, width: 0.06),
            at("Delivered 9:41 AM", x: 0.80, width: 0.15),
            at("Read 9:41 AM", x: 0.80, width: 0.15),
            at("Read Yesterday", x: 0.05, width: 0.15),
            at("Seen 10:02 PM", x: 0.80, width: 0.15),
            at("Today 9:41 AM", x: 0.42, width: 0.16),
            at("Yesterday", x: 0.45, width: 0.10),
            at("Tue, Nov 24 at 3:10 PM", x: 0.40, width: 0.20),
            at("Liked “see you at 6”", x: 0.05),
            at("Laughed at “nice try”", x: 0.05),
            at("Riley reacted ♥ to “see you there”", x: 0.05, width: 0.3),
        ]
        for block in chrome {
            #expect(ScreenScene.isConversationChrome(block), "\(block.text)")
        }
    }

    @Test("Real short messages that look like chrome words are kept")
    func realShortMessagesAreNotChrome() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double = 0.5, width: Double = 0.2) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, frame: fullWindow)
        }
        let messagesThatStay = [
            at("Read", x: 0.05, width: 0.06), // incoming reply, not a receipt
            at("Sent", x: 0.82, width: 0.13), // bare self reply without receipt geometry
            at("Delivered", x: 0.82, width: 0.13), // bare self reply without receipt geometry
            at("Yesterday", x: 0.05, width: 0.10), // incoming answer to "when?"
            at("tuesday at 3:00", x: 0.80, width: 0.15), // outgoing answer
            at("at 5", x: 0.05, width: 0.06),
            at("loved it", x: 0.05, width: 0.08),
            at("Loved “Dune” honestly", x: 0.05, width: 0.30),
            at("she reacted badly to that", x: 0.05),
            at("lol she reacted 😂 to my text", x: 0.05, width: 0.35),
            at("reacted with shock tbh", x: 0.05, width: 0.30),
            at("SMS", x: 0.03, width: 0.14), // bare service label on incoming side in middle band
            at("iMessage", x: 0.03, width: 0.16), // bare service label on incoming side in middle band
            at("Text Message", x: 0.03, width: 0.18), // bare service label on incoming side in middle band
            at("text message me later", x: 0.80, width: 0.15),
            at("sent you the file", x: 0.80, width: 0.15),
            at("ok", x: 0.05, width: 0.04),
        ]
        for block in messagesThatStay {
            #expect(!ScreenScene.isConversationChrome(block), "\(block.text)")
        }
    }

    // MARK: - Review round 1 regressions

    @Test("Sidebar plus paragraph-width multi-line messages keep complete turns")
    func sidebarWithParagraphWidthMessagesKeepsCompleteTurns() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let slackApp = "com.example.teamchat"
        func at(_ text: String, x: Double, y: Double, width: Double) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, app: slackApp, frame: fullWindow)
        }
        let channels = ["# general", "# random", "# design", "Dana Park", "Sam Lee", "Ops Team"]
        let sidebarBlocks = channels.enumerated().map { idx, name in
            at(name, x: 0.02, y: 0.10 + Double(idx) * 0.08, width: 0.12)
        }
        // Lines spanning x = 0.22...0.96 (0.74 window width, >0.90 of the
        // 0.82 pane) must pass the max-width banner gate against the original
        // window frame rather than being discarded against the pane.
        let paneBlocks = [
            at("Dana Park  10:02 AM", x: 0.22, y: 0.10, width: 0.18),
            at("can someone review the deck before standup, I want to make sure the numbers in the", x: 0.22, y: 0.13, width: 0.74),
            at("appendix match the finance sheet", x: 0.22, y: 0.16, width: 0.30),
            at("Sam Lee  10:05 AM", x: 0.22, y: 0.34, width: 0.16),
            at("on it, give me ten minutes and I will send notes on the appendix and the summary", x: 0.22, y: 0.37, width: 0.74),
            at("slide too", x: 0.22, y: 0.40, width: 0.13),
            at("Dana Park  10:12 AM", x: 0.22, y: 0.50, width: 0.18),
            at("thanks, I will hold off on sharing the slide deck until you have had a quick look", x: 0.22, y: 0.53, width: 0.74),
        ]
        let blocks = sidebarBlocks + paneBlocks
        let kept = ScreenScene.transcriptPaneBlocks(of: blocks)
        #expect(kept.count == paneBlocks.count)
        let scene = ScreenScene.classify(
            blocks: blocks,
            frontmostBundleID: slackApp,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.count == 3)
        #expect(scene.conversationTurns[0].text.contains("can someone review the deck before standup"))
        #expect(scene.conversationTurns[0].text.contains("appendix match the finance sheet"))
        #expect(scene.conversationTurns[1].text.contains("on it, give me ten minutes"))
        #expect(scene.conversationTurns[1].text.contains("slide too"))
        #expect(scene.conversationTurns[2].text.contains("thanks, I will hold off on sharing"))
    }

    @Test("Single-column sensitive chat with header and compose chrome does not false-split and preserves sensitivity")
    func singleColumnSensitiveChatDoesNotSplitAndPreservesSensitivity() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double, width: Double) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, frame: fullWindow)
        }
        let blocks = [
            at("Mom", x: 0.03, y: 0.02, width: 0.10),
            at("FaceTime", x: 0.85, y: 0.02, width: 0.12),
            at("funeral is friday", x: 0.03, y: 0.15, width: 0.22),
            at("ok", x: 0.86, y: 0.22, width: 0.05),
            at("can you drive?", x: 0.03, y: 0.30, width: 0.20),
            at("yes I can drive", x: 0.72, y: 0.38, width: 0.23),
            at("thank you", x: 0.03, y: 0.46, width: 0.15),
            at("of course, love you", x: 0.70, y: 0.54, width: 0.25),
            at("Type a message", x: 0.03, y: 0.95, width: 0.20),
            at("Send", x: 0.90, y: 0.95, width: 0.06),
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: blocks) == blocks)
        let scene = ScreenScene.classify(
            blocks: blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.contains { $0.text == "funeral is friday" })
        #expect(SensitiveScenePolicy.isSensitive(scene: scene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: scene) == .bereavement)
    }

    @Test("Defense in depth: sensitive text in a dropped split-view column still fails closed as sensitive")
    func sensitiveTextInDroppedColumnFailsClosed() {
        let sensitiveSidebar = sidebar + [
            line("funeral is friday", x: 0.08, y: 0.68, width: 0.18),
        ]
        let blocks = sensitiveSidebar + transcript
        #expect(ScreenScene.transcriptPaneBlocks(of: blocks).count == transcript.count)
        let scene = ScreenScene.classify(
            blocks: blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: scene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: scene) == .bereavement)
    }

    @Test("A bare self reply 'Sent' at message height stays and remains the newest turn")
    func bareSelfReplySentStaysAsNewestTurn() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double, width: Double, height: Double = 0.025) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, height: height, frame: fullWindow)
        }
        let blocks = [
            at("did you send the invoice yet?", x: 0.03, y: 0.40, width: 0.35),
            at("ok thanks, also can you cc Dana on the next one?", x: 0.03, y: 0.48, width: 0.45),
            at("Sent", x: 0.82, y: 0.60, width: 0.13),
        ]
        let scene = ScreenScene.classify(
            blocks: blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.last == ScreenScene.ConversationTurn(speaker: .selfSpeaker, text: "Sent"))
    }

    @Test("A smaller-height bare receipt directly below a self bubble is still filtered out")
    func smallerHeightBareReceiptBelowSelfBubbleIsFiltered() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double, width: Double, height: Double = 0.025) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, height: height, frame: fullWindow)
        }
        let blocks = [
            at("did you send the invoice yet?", x: 0.03, y: 0.30, width: 0.35),
            at("yes just sent it over", x: 0.72, y: 0.40, width: 0.24),
            // Smaller receipt font directly beneath the self bubble, wide enough
            // to otherwise pass bubbleMinWidth.
            at("Delivered", x: 0.82, y: 0.435, width: 0.14, height: 0.016),
            at("awesome thank you!", x: 0.03, y: 0.54, width: 0.26),
        ]
        let scene = ScreenScene.classify(
            blocks: blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.conversationTurns.map(\.text) == [
            "did you send the invoice yet?",
            "yes just sent it over",
            "awesome thank you!",
        ])
    }

    @Test("Wrapped continuation line 'Tuesday at 3pm' is kept and merged instead of dropped as a timestamp")
    func wrappedContinuationTimestampLineIsKeptAndMerged() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double, width: Double) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, frame: fullWindow)
        }
        var side: [ScreenScene.OCRBlock] = []
        for i in 0..<5 {
            side.append(at("Contact \(i) 9:0\(i) AM", x: 0.03, y: 0.10 + Double(i) * 0.10, width: 0.22))
            side.append(at("preview line number \(i)", x: 0.03, y: 0.13 + Double(i) * 0.10, width: 0.22))
        }
        let pane = [
            at("when works for the dentist thing?", x: 0.32, y: 0.10, width: 0.30),
            at("i can do the appointment on", x: 0.55, y: 0.20, width: 0.40),
            at("Tuesday at 3pm", x: 0.55, y: 0.23, width: 0.13),
            at("great see you then", x: 0.32, y: 0.40, width: 0.20),
            at("sounds good, thanks!", x: 0.68, y: 0.50, width: 0.25),
        ]
        let blocks = side + pane
        #expect(ScreenScene.transcriptPaneBlocks(of: blocks).count == pane.count)
        let scene = ScreenScene.classify(
            blocks: blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.map(\.text) == [
            "when works for the dentist thing?",
            "i can do the appointment on Tuesday at 3pm",
            "great see you then",
            "sounds good, thanks!",
        ])
        #expect(scene.conversationTurns.map(\.speaker) == [.other, .selfSpeaker, .other, .selfSpeaker])
    }
}
