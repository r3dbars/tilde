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
            at(", Today 9:41 AM", x: 0.42, width: 0.16),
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
        let channels = [
            "# general", "# random", "# design", "# eng", "# product", "# launch",
            "Dana Park", "Sam Lee", "Ops Team", "Alex Chen", "Maya Patel", "Chris Wu",
        ]
        let sidebarBlocks = channels.enumerated().map { idx, name in
            at(name, x: 0.02, y: 0.10 + Double(idx) * 0.04, width: 0.12)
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

    // MARK: - Review round 2 regressions

    private func fullHeightMessagesSidebar(
        rows: Int = 13,
        sensitiveRow: Int? = nil,
        wrappedSensitiveRow: Int? = nil,
        frame: ScreenScene.NormalizedRect = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
    ) -> [ScreenScene.OCRBlock] {
        var out: [ScreenScene.OCRBlock] = []
        for i in 0..<rows {
            let y = 0.08 + Double(i) * 0.065
            out.append(line("Contact \(i)", x: 0.05, y: y, width: 0.12, height: 0.02, frame: frame))
            out.append(line("9:0\(i % 10) AM", x: 0.24, y: y, width: 0.05, height: 0.02, frame: frame))
            if wrappedSensitiveRow == i {
                out.append(line("my dad passed", x: 0.05, y: y + 0.022, width: 0.22, height: 0.02, frame: frame))
                out.append(line("away this morning", x: 0.05, y: y + 0.042, width: 0.22, height: 0.02, frame: frame))
            } else {
                let preview = (sensitiveRow == i)
                    ? "the funeral is on friday at noon"
                    : "see you at the thing later \(i)"
                out.append(line(preview, x: 0.05, y: y + 0.022, width: 0.24, height: 0.02, frame: frame))
                out.append(line("ok sounds good to me then", x: 0.05, y: y + 0.042, width: 0.22, height: 0.02, frame: frame))
            }
        }
        return out
    }

    @Test("Full-height 52-block sidebar with a 3-bubble sparse transcript splits cleanly")
    func fullHeightSidebarWithSparseTranscriptSplitsCleanly() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let sidebarBlocks = fullHeightMessagesSidebar(rows: 13, frame: fullWindow)
        #expect(sidebarBlocks.count == 52)
        let sparseTranscript = [
            line("are we still on for dinner tonight?", x: 0.34, y: 0.55, width: 0.28, frame: fullWindow),
            line("yes! 7pm at the usual place", x: 0.70, y: 0.63, width: 0.25, frame: fullWindow),
            line("perfect, should I book a table for 7?", x: 0.34, y: 0.71, width: 0.28, frame: fullWindow),
        ]
        let kept = ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + sparseTranscript)
        #expect(kept.count == sparseTranscript.count)

        let scene = ScreenScene.classify(
            blocks: sidebarBlocks + sparseTranscript,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.map(\.text) == [
            "are we still on for dinner tonight?",
            "yes! 7pm at the usual place",
            "perfect, should I book a table for 7?",
        ])
        #expect(scene.conversationTurns.map(\.speaker) == [.other, .selfSpeaker, .other])
        let newestIncoming = scene.conversationTurns.last { $0.speaker != .selfSpeaker }
        #expect(newestIncoming?.text == "perfect, should I book a table for 7?")
        #expect(SceneSuggestionPolicy.suppressionReason(scene: scene, textBeforeCursor: "") == nil)
    }

    @Test("Full-height 52-block sidebar with a 10-bubble transcript splits cleanly")
    func fullHeightSidebarWithTenBubbleTranscriptSplitsCleanly() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let sidebarBlocks = fullHeightMessagesSidebar(rows: 13, frame: fullWindow)
        var denseTranscript: [ScreenScene.OCRBlock] = []
        for i in 0..<10 {
            let y = 0.12 + Double(i) * 0.075
            if i.isMultiple(of: 2) {
                denseTranscript.append(line("incoming message number \(i) here", x: 0.34, y: y, width: 0.28, frame: fullWindow))
            } else {
                denseTranscript.append(line("my reply number \(i) ok", x: 0.72, y: y, width: 0.24, frame: fullWindow))
            }
        }
        let scene = ScreenScene.classify(
            blocks: sidebarBlocks + denseTranscript,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(scene.conversationTurns.count == ScreenScene.maxTurns)
        #expect(scene.conversationTurns.first?.text == "incoming message number 2 here")
        #expect(scene.conversationTurns.last?.text == "my reply number 9 ok")
        #expect(scene.conversationTurns.map(\.speaker) == [
            .other, .selfSpeaker, .other, .selfSpeaker, .other, .selfSpeaker, .other, .selfSpeaker,
        ])
    }

    @Test("IDE window with a TERMINAL panel tab is not marked sensitive")
    func ideWindowWithTerminalTabIsNotSensitive() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let ideApp = "com.example.codeeditor"
        func at(_ text: String, x: Double, y: Double, width: Double) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, app: ideApp, frame: fullWindow)
        }
        var ideBlocks: [ScreenScene.OCRBlock] = []
        for (i, name) in ["EXPLORER", "Sources", "main.swift", "Package.swift", "README.md", "Tests"].enumerated() {
            ideBlocks.append(at(name, x: 0.02, y: 0.06 + Double(i) * 0.04, width: 0.10))
        }
        for i in 0..<14 {
            ideBlocks.append(at("    let value\(i) = compute(input: items[\(i)], scale: 2.0)", x: 0.20, y: 0.06 + Double(i) * 0.035, width: 0.45))
        }
        ideBlocks += [
            at("PROBLEMS", x: 0.20, y: 0.70, width: 0.06),
            at("OUTPUT", x: 0.28, y: 0.70, width: 0.05),
            at("TERMINAL", x: 0.35, y: 0.70, width: 0.06),
            at("$ swift build", x: 0.20, y: 0.74, width: 0.12),
            at("Build complete!", x: 0.20, y: 0.78, width: 0.14),
        ]
        let scene = ScreenScene.classify(
            blocks: ideBlocks,
            frontmostBundleID: ideApp,
            targetWindowIdentifier: 42,
            fieldText: "// compute the "
        )
        #expect(!SensitiveScenePolicy.isSensitive(scene: scene))
        #expect(scene.referenceSnippets.isEmpty)
    }

    @Test("Own compose draft containing 'funeral' is not made sensitive by pre-split check")
    func ownComposeDraftContainingFuneralIsNotMadeSensitive() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double, width: Double) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, frame: fullWindow)
        }
        let draft = "I can't saturday, I have to go to a funeral"
        let singleColumnChat = [
            at("hey are you free saturday?", x: 0.03, y: 0.20, width: 0.30),
            at("probably, what's up", x: 0.72, y: 0.28, width: 0.25),
            at("want to help me move?", x: 0.03, y: 0.36, width: 0.28),
            at(draft, x: 0.03, y: 0.93, width: 0.45),
        ]
        let singleScene = ScreenScene.classify(
            blocks: singleColumnChat,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: draft
        )
        #expect(singleScene.mode == .replying)
        #expect(!SensitiveScenePolicy.isSensitive(scene: singleScene))
        #expect(singleScene.conversationTurns.map(\.text) == [
            "hey are you free saturday?",
            "probably, what's up",
            "want to help me move?",
        ])

        // Also verify in a split-view window when a dropped sidebar block
        // sits below the compose floor or duplicates the user's draft.
        let splitBlocks = fullHeightMessagesSidebar(rows: 13, frame: fullWindow) + [
            line(draft, x: 0.05, y: 0.94, width: 0.24, height: 0.02, frame: fullWindow),
            line("are we still on for dinner tonight?", x: 0.34, y: 0.55, width: 0.28, frame: fullWindow),
            line("yes! 7pm at the usual place", x: 0.70, y: 0.63, width: 0.25, frame: fullWindow),
            line("perfect, I'll book a table", x: 0.34, y: 0.71, width: 0.24, frame: fullWindow),
            line(draft, x: 0.34, y: 0.92, width: 0.45, frame: fullWindow),
        ]
        let splitScene = ScreenScene.classify(
            blocks: splitBlocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: draft
        )
        #expect(splitScene.mode == .replying)
        #expect(!SensitiveScenePolicy.isSensitive(scene: splitScene))
    }

    @Test("Older visible line beyond maxTurns and non-chat windows match pre-change base behavior")
    func olderLineAndNonChatWindowsMatchPreChangeBase() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        func at(_ text: String, x: Double, y: Double, width: Double, app: String = messages) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, app: app, frame: fullWindow)
        }

        // Single-column long chat: old line beyond maxTurns (8) is not forced sensitive.
        var longChat = [at("rip my weekend plans lol", x: 0.03, y: 0.04, width: 0.25)]
        for i in 0..<12 {
            let y = 0.10 + Double(i) * 0.065
            if i.isMultiple(of: 2) {
                longChat.append(at("short incoming message \(i)", x: 0.03, y: y, width: 0.26))
            } else {
                longChat.append(at("short reply \(i) from me", x: 0.72, y: y, width: 0.25))
            }
        }
        let longScene = ScreenScene.classify(
            blocks: longChat,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(longScene.mode == .replying)
        #expect(longScene.conversationTurns.count == ScreenScene.maxTurns)
        #expect(!SensitiveScenePolicy.isSensitive(scene: longScene))

        // Non-chat full-bleed document window (not a message list): does not
        // fabricate a `.referencing` scene from own-window text.
        let notesApp = "com.apple.Notes"
        let docBlocks = [
            at("Q3 notes: terminal release checklist and final sign-off items for engineering", x: 0.02, y: 0.10, width: 0.94, app: notesApp),
            at("Action items: verify installer build and archive release logs", x: 0.02, y: 0.45, width: 0.94, app: notesApp),
        ]
        let docScene = ScreenScene.classify(
            blocks: docBlocks,
            frontmostBundleID: notesApp,
            targetWindowIdentifier: 42,
            fieldText: "Remember to "
        )
        #expect(docScene.mode == .composing)
        #expect(docScene.referenceSnippets.isEmpty)
        #expect(!SensitiveScenePolicy.isSensitive(scene: docScene))
    }

    @Test("Sensitive phrase wrapped across two dropped list lines fails closed")
    func wrappedSensitivePhraseInDroppedListFailsClosed() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let sidebarBlocks = fullHeightMessagesSidebar(rows: 13, wrappedSensitiveRow: 3, frame: fullWindow)
        let sparseTranscript = [
            line("are we still on for dinner tonight?", x: 0.34, y: 0.55, width: 0.28, frame: fullWindow),
            line("yes! 7pm at the usual place", x: 0.70, y: 0.63, width: 0.25, frame: fullWindow),
            line("perfect, I'll book a table", x: 0.34, y: 0.71, width: 0.24, frame: fullWindow),
        ]
        let split = ScreenScene.transcriptPaneSplit(of: sidebarBlocks + sparseTranscript)
        #expect(split.kept.count == sparseTranscript.count)
        #expect(split.dropped.count == sidebarBlocks.count)

        let scene = ScreenScene.classify(
            blocks: sidebarBlocks + sparseTranscript,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(scene.mode == .replying)
        #expect(SensitiveScenePolicy.isSensitive(scene: scene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: scene) == .bereavement)
    }

    @Test("Left-docked chat panel does not split in typed or empty-field IDE layouts")
    func leftDockedChatPanelDoesNotSplitInIDE() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let ideApp = "com.example.codeeditor"
        func at(_ text: String, x: Double, y: Double, width: Double) -> ScreenScene.OCRBlock {
            line(text, x: x, y: y, width: width, app: ideApp, frame: fullWindow)
        }

        // Dense left-docked chat column (0.02...0.28) beside a wider editor
        // column (0.33...0.83).
        var leftChat: [ScreenScene.OCRBlock] = []
        let chatLines = [
            "Assistant",
            "I updated the parser to handle",
            "nested quotes correctly now.",
            "Can you also add tests for it?",
            "Sure, adding three test cases",
            "for the edge cases you listed.",
            "Let me know if you want more.",
            "Also check escape sequences.",
            "Done, added escape coverage.",
            "Looks great, one more tweak.",
            "What should we change next?",
            "please make sure it handles escapes",
        ]
        for (i, text) in chatLines.enumerated() {
            leftChat.append(at(text, x: 0.02, y: 0.12 + Double(i) * 0.06, width: 0.26))
        }
        var editorLines: [ScreenScene.OCRBlock] = []
        for i in 0..<12 {
            editorLines.append(at("func parse\(i)(_ input: String) -> Token { tokenize(input) }", x: 0.33, y: 0.12 + Double(i) * 0.06, width: 0.50))
        }
        let allBlocks = leftChat + editorLines

        // Typed compose text in the left column suppresses splitting.
        let withComposeInLeft = ScreenScene.transcriptPaneBlocks(
            of: allBlocks,
            normalizedField: "please make sure it handles escapes"
        )
        #expect(withComposeInLeft.count == allBlocks.count)

        let typedScene = ScreenScene.classify(
            blocks: allBlocks,
            frontmostBundleID: ideApp,
            targetWindowIdentifier: 42,
            fieldText: "please make sure it handles escapes"
        )
        #expect(typedScene.conversationTurns.contains { $0.text.contains("What should we change next?") })

        // Empty-field IDE probe (and typed-but-not-yet-OCR'd field): must not
        // split onto the code editor or misclassify code as `.other`.
        let emptyFieldKept = ScreenScene.transcriptPaneBlocks(of: allBlocks)
        #expect(emptyFieldKept.count == allBlocks.count)
        let emptyFieldScene = ScreenScene.classify(
            blocks: allBlocks,
            frontmostBundleID: ideApp,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(emptyFieldScene.conversationTurns.last?.speaker != .other)

        let unocrdTypedScene = ScreenScene.classify(
            blocks: allBlocks,
            frontmostBundleID: ideApp,
            targetWindowIdentifier: 42,
            fieldText: "can you refactor this"
        )
        #expect(unocrdTypedScene.conversationTurns.last?.speaker != .other)
    }

    // MARK: - Review round 3 regressions

    @Test("Reaction notice quoting sensitive text stays sensitive when original message is off-screen")
    func reactionNoticeQuotingSensitiveTextStaysSensitive() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let sidebarBlocks = fullHeightMessagesSidebar(rows: 13, frame: fullWindow)
        var pane: [ScreenScene.OCRBlock] = []
        for i in 0..<8 {
            let y = 0.20 + Double(i) * 0.07
            if i.isMultiple(of: 2) {
                pane.append(line("incoming message number \(i) here", x: 0.35, y: y, width: 0.26, frame: fullWindow))
            } else {
                pane.append(line("my reply number \(i) ok", x: 0.72, y: y, width: 0.24, frame: fullWindow))
            }
        }
        pane.append(line("Loved “so sorry, the funeral is friday”", x: 0.35, y: 0.85, width: 0.30, frame: fullWindow))
        pane.append(line("iMessage", x: 0.36, y: 0.95, width: 0.10, frame: fullWindow))

        // Split-view Messages window
        let splitScene = ScreenScene.classify(
            blocks: sidebarBlocks + pane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: splitScene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: splitScene) == .bereavement)

        // Single-column (collapsed sidebar) window with the same reaction notice
        let singleColumn = [
            line("hey checking in on you", x: 0.04, y: 0.30, width: 0.30, frame: fullWindow),
            line("thanks for reaching out", x: 0.65, y: 0.45, width: 0.30, frame: fullWindow),
            line("Loved “so sorry, the funeral is friday”", x: 0.04, y: 0.60, width: 0.40, frame: fullWindow),
        ]
        let singleScene = ScreenScene.classify(
            blocks: singleColumn,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: singleScene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: singleScene) == .bereavement)
    }

    @Test("Sensitive sidebar fails closed even when split pane has mostly chrome and no message list")
    func paneWithoutMessageListAndSensitiveSidebarFailsClosed() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let sensitiveSidebar = fullHeightMessagesSidebar(rows: 13, sensitiveRow: 4, frame: fullWindow)
        let compose = line("iMessage", x: 0.36, y: 0.95, width: 0.10, frame: fullWindow)

        // Pane with a timestamp, two reaction notices, and one bubble
        let paneWithOneBubble = [
            line("Today 9:41 AM", x: 0.55, y: 0.30, width: 0.15, frame: fullWindow),
            line("Loved “see you soon”", x: 0.35, y: 0.50, width: 0.22, frame: fullWindow),
            line("Liked “ok then”", x: 0.35, y: 0.60, width: 0.22, frame: fullWindow),
            line("are you coming tonight?", x: 0.35, y: 0.70, width: 0.24, frame: fullWindow),
            compose,
        ]
        let sceneWithOneBubble = ScreenScene.classify(
            blocks: sensitiveSidebar + paneWithOneBubble,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: sceneWithOneBubble))
        #expect(SensitiveScenePolicy.matchedCategory(scene: sceneWithOneBubble) == .bereavement)

        // Pane with chrome only (no surviving bubbles after chrome filtering)
        let chromeOnlyPane = [
            line("Today 9:41 AM", x: 0.55, y: 0.30, width: 0.15, frame: fullWindow),
            line("Loved “see you soon”", x: 0.35, y: 0.50, width: 0.22, frame: fullWindow),
            line("Liked “ok then”", x: 0.35, y: 0.60, width: 0.22, frame: fullWindow),
            compose,
        ]
        let chromeOnlyScene = ScreenScene.classify(
            blocks: sensitiveSidebar + chromeOnlyPane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: chromeOnlyScene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: chromeOnlyScene) == .bereavement)
    }

    @Test("Bottom sidebar row sensitivity with empty vs typed compose field matches base behavior")
    func bottomSidebarRowSensitivityMatchesBase() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        var sidebarBlocks: [ScreenScene.OCRBlock] = []
        for i in 0..<13 {
            let y = 0.10 + Double(i) * 0.065
            sidebarBlocks.append(line("Contact \(i)", x: 0.06, y: y, width: 0.12, height: 0.018, frame: fullWindow))
            sidebarBlocks.append(line("9:0\(i % 10) AM", x: 0.25, y: y, width: 0.05, height: 0.018, frame: fullWindow))
            let preview = (i == 12) ? "my dad passed away" : "see you later \(i)"
            sidebarBlocks.append(line(preview, x: 0.06, y: y + 0.02, width: 0.24, height: 0.018, frame: fullWindow))
            sidebarBlocks.append(line("ok sounds good to me then", x: 0.06, y: y + 0.04, width: 0.22, height: 0.018, frame: fullWindow))
        }
        var paneBubbles: [ScreenScene.OCRBlock] = []
        for i in 0..<6 {
            let y = 0.30 + Double(i) * 0.07
            if i.isMultiple(of: 2) {
                paneBubbles.append(line("incoming message number \(i) here", x: 0.35, y: y, width: 0.26, height: 0.022, frame: fullWindow))
            } else {
                paneBubbles.append(line("my reply number \(i) ok", x: 0.72, y: y, width: 0.24, height: 0.022, frame: fullWindow))
            }
        }

        // Empty compose field: bottom sidebar row is visible above any floor → sensitive (matches base).
        let emptyScene = ScreenScene.classify(
            blocks: sidebarBlocks + paneBubbles + [line("iMessage", x: 0.36, y: 0.95, width: 0.10, height: 0.022, frame: fullWindow)],
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: emptyScene))

        // Typed compose field above row 12's preview (y = 0.89 < 0.90): matches base (not sensitive),
        // and returns the clean split transcript.
        let typed = "heading out now see ya"
        let typedScene = ScreenScene.classify(
            blocks: sidebarBlocks + paneBubbles + [line(typed, x: 0.36, y: 0.89, width: 0.20, height: 0.022, frame: fullWindow)],
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: typed
        )
        #expect(!SensitiveScenePolicy.isSensitive(scene: typedScene))
        #expect(typedScene.mode == .replying)
        #expect(typedScene.conversationTurns.last?.text == "my reply number 5 ok")
    }

    @Test("Messages thread with 1 or 2 visible bubbles and centered header splits and reads the real bubble as newest incoming")
    func sparseOneAndTwoBubbleMessagesThreadsSplitCleanly() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let sidebarBlocks = fullHeightMessagesSidebar(rows: 13, frame: fullWindow)
        let compose = line("iMessage", x: 0.36, y: 0.95, width: 0.10, frame: fullWindow)
        let header = [
            line("iMessage", x: 0.60, y: 0.40, width: 0.06, height: 0.015, frame: fullWindow),
            line("Today 9:41 AM", x: 0.58, y: 0.42, width: 0.10, height: 0.015, frame: fullWindow),
        ]

        // N1: 1 visible incoming bubble under centered "iMessage" + "Today 9:41 AM" header
        let oneBubblePane = header + [
            line("are you still coming over at 7?", x: 0.35, y: 0.47, width: 0.28, height: 0.022, frame: fullWindow),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + oneBubblePane).count == oneBubblePane.count)
        let oneBubbleScene = ScreenScene.classify(
            blocks: sidebarBlocks + oneBubblePane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(oneBubbleScene.mode == .replying)
        #expect(oneBubbleScene.conversationTurns.map(\.text) == ["are you still coming over at 7?"])
        let newestOne = oneBubbleScene.conversationTurns.last { $0.speaker != .selfSpeaker }
        #expect(newestOne?.speaker == .other)
        #expect(newestOne?.text == "are you still coming over at 7?")

        // N2: 2 visible bubbles (incoming + outgoing) with header + "Delivered" receipt
        let twoBubblePane = header + [
            line("hey did you grab the tickets?", x: 0.35, y: 0.47, width: 0.26, height: 0.022, frame: fullWindow),
            line("yep got two seats in row 5", x: 0.72, y: 0.53, width: 0.24, height: 0.022, frame: fullWindow),
            line("Delivered", x: 0.86, y: 0.56, width: 0.06, height: 0.014, frame: fullWindow),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + twoBubblePane).count == twoBubblePane.count)
        let twoBubbleScene = ScreenScene.classify(
            blocks: sidebarBlocks + twoBubblePane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(twoBubbleScene.mode == .replying)
        #expect(twoBubbleScene.conversationTurns.map(\.text) == [
            "hey did you grab the tickets?",
            "yep got two seats in row 5",
        ])
        let newestTwo = twoBubbleScene.conversationTurns.last { $0.speaker != .selfSpeaker }
        #expect(newestTwo?.speaker == .other)
        #expect(newestTwo?.text == "hey did you grab the tickets?")
    }

    @Test("Discord-like and Slack-like short-channel-list layouts split cleanly across scroll shifts")
    func discordAndSlackShortChannelListsSplitAcrossScrollShifts() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)

        func slackShortLayout(paneShift: Double) -> (sidebar: [ScreenScene.OCRBlock], pane: [ScreenScene.OCRBlock]) {
            let app = "com.example.teamchat"
            let side = (0..<16).map { i in
                line("# channel-\(i)", x: 0.03, y: 0.10 + Double(i) * 0.03, width: 0.12, height: 0.018, app: app, frame: fullWindow)
            }
            var pane: [ScreenScene.OCRBlock] = []
            for i in 0..<9 {
                let y = 0.12 + paneShift + Double(i) * 0.085
                pane.append(line("Person \(i)  10:\(10 + i) AM", x: 0.25, y: y, width: 0.18, height: 0.018, app: app, frame: fullWindow))
                pane.append(line("here is a fairly long paragraph line of message \(i) text", x: 0.25, y: y + 0.022, width: 0.55, height: 0.018, app: app, frame: fullWindow))
                pane.append(line("and its wrapped continuation onto the next line", x: 0.25, y: y + 0.044, width: 0.45, height: 0.018, app: app, frame: fullWindow))
            }
            pane.append(line("Message #general", x: 0.25, y: 0.93, width: 0.20, height: 0.022, app: app, frame: fullWindow))
            return (side, pane)
        }

        func discordLayout(paneShift: Double) -> (sidebar: [ScreenScene.OCRBlock], pane: [ScreenScene.OCRBlock]) {
            let app = "com.example.guildchat"
            let side = (0..<12).map { i in
                line("general-\(i)", x: 0.07, y: 0.10 + Double(i) * 0.035, width: 0.12, height: 0.018, app: app, frame: fullWindow)
            }
            var pane: [ScreenScene.OCRBlock] = []
            for i in 0..<10 {
                let y = 0.12 + paneShift + Double(i) * 0.075
                pane.append(line("User\(i) Today at 9:\(10 + i) AM", x: 0.27, y: y, width: 0.20, height: 0.018, app: app, frame: fullWindow))
                pane.append(line("message body number \(i) talking about stuff", x: 0.27, y: y + 0.024, width: 0.40, height: 0.018, app: app, frame: fullWindow))
            }
            return (side, pane)
        }

        for shift in [0.0, 0.005, 0.010, 0.015, 0.020, 0.025] {
            let slack = slackShortLayout(paneShift: shift)
            let slackKept = ScreenScene.transcriptPaneBlocks(of: slack.sidebar + slack.pane)
            #expect(slackKept.count == slack.pane.count, "Slack shift \(shift) failed to split")
            let slackScene = ScreenScene.classify(
                blocks: slack.sidebar + slack.pane,
                frontmostBundleID: "com.example.teamchat",
                targetWindowIdentifier: 42,
                fieldText: ""
            )
            #expect(slackScene.mode == .replying)
            #expect(!slackScene.conversationTurns.contains { $0.text.contains("# channel-") })

            let discord = discordLayout(paneShift: shift)
            let discordKept = ScreenScene.transcriptPaneBlocks(of: discord.sidebar + discord.pane)
            #expect(discordKept.count == discord.pane.count, "Discord shift \(shift) failed to split")
            let discordScene = ScreenScene.classify(
                blocks: discord.sidebar + discord.pane,
                frontmostBundleID: "com.example.guildchat",
                targetWindowIdentifier: 42,
                fieldText: ""
            )
            #expect(discordScene.mode == .replying)
            #expect(!discordScene.conversationTurns.contains { $0.text.contains("general-") })
            #expect(discordScene.conversationTurns.last?.text.contains("message body number 9") == true)
        }
    }

    @Test("Single-column chats including timed, compact, and group layouts never false-split")
    func singleColumnTimedCompactAndGroupChatsNeverSplit() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)

        // Incoming bubbles with a right-hand time column + outgoing replies
        var timed: [ScreenScene.OCRBlock] = []
        for i in 0..<10 {
            let y = 0.12 + Double(i) * 0.075
            if i % 3 != 2 {
                timed.append(line("incoming text \(i) ok", x: 0.03, y: y, width: 0.24, height: 0.022, frame: fullWindow))
                timed.append(line("9:4\(i) AM", x: 0.30, y: y, width: 0.06, height: 0.022, frame: fullWindow))
            } else {
                timed.append(line("my outgoing reply \(i) here", x: 0.65, y: y, width: 0.30, height: 0.022, frame: fullWindow))
            }
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: timed) == timed)
        let timedScene = ScreenScene.classify(blocks: timed, frontmostBundleID: messages, targetWindowIdentifier: 42, fieldText: "")
        #expect(timedScene.conversationTurns.last?.text == "incoming text 9 ok")
        #expect(timedScene.conversationTurns.last?.speaker == .other)

        // Compact IRC-style sender-name column + messages
        var compact: [ScreenScene.OCRBlock] = []
        for i in 0..<14 {
            let y = 0.08 + Double(i) * 0.055
            compact.append(line("Name\(i % 3)", x: 0.02, y: y, width: 0.10, height: 0.022, frame: fullWindow))
            compact.append(line("compact mode message number \(i) with some words", x: 0.16, y: y, width: 0.50, height: 0.022, frame: fullWindow))
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: compact) == compact)

        // Group chat with avatar initials left and sender names above
        var group: [ScreenScene.OCRBlock] = []
        for i in 0..<8 {
            let y = 0.10 + Double(i) * 0.10
            if i.isMultiple(of: 2) {
                group.append(line("Sam", x: 0.08, y: y, width: 0.05, height: 0.015, frame: fullWindow))
                group.append(line("AB", x: 0.02, y: y + 0.02, width: 0.03, height: 0.022, frame: fullWindow))
                group.append(line("group incoming \(i) text here", x: 0.08, y: y + 0.02, width: 0.30, height: 0.022, frame: fullWindow))
            } else {
                group.append(line("my group reply \(i)", x: 0.70, y: y + 0.02, width: 0.25, height: 0.022, frame: fullWindow))
            }
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: group) == group)
    }

    @Test("Performance guard: combined sensitivity regexes and split classify stays within 4x of same-size baseline")
    func performanceGuardForLargeWindowAndCombinedPatterns() {
        #expect(SensitiveScenePolicy.compiledPatternCount == SensitiveScenePolicy.Category.allCases.count)

        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let singleColumnBlocks = (0..<1_000).map { i in
            line(
                "line \(i) of some long document text that goes on for a while",
                x: 0.05 + Double(i % 3) * 0.01,
                y: Double(i) / 1_000.0,
                width: 0.50,
                height: 0.0008,
                frame: fullWindow
            )
        }
        var splitBlocks: [ScreenScene.OCRBlock] = []
        splitBlocks.reserveCapacity(1_000)
        for i in 0..<500 {
            splitBlocks.append(line("list entry \(i) text", x: 0.02, y: 0.05 + Double(i) / 560.0, width: 0.24, height: 0.0012, frame: fullWindow))
        }
        for i in 0..<500 {
            splitBlocks.append(line("transcript line \(i) with words", x: i.isMultiple(of: 2) ? 0.35 : 0.68, y: 0.05 + Double(i) / 560.0, width: 0.26, height: 0.0012, frame: fullWindow))
        }

        // Warm up both paths once before timing.
        let baselineWarm = ScreenScene.classify(
            blocks: singleColumnBlocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: "hello there"
        )
        let splitWarm = ScreenScene.classify(
            blocks: splitBlocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: "hello there"
        )
        #expect(baselineWarm.mode == .replying)
        #expect(splitWarm.mode == .replying)

        // Interleave iterations to cancel transient scheduling jitter.
        let iterations = 5
        var baselineTotal = Duration.zero
        var splitTotal = Duration.zero
        for _ in 0..<iterations {
            let t0 = ContinuousClock.now
            _ = ScreenScene.classify(
                blocks: singleColumnBlocks,
                frontmostBundleID: messages,
                targetWindowIdentifier: 42,
                fieldText: "hello there"
            )
            let t1 = ContinuousClock.now
            _ = ScreenScene.classify(
                blocks: splitBlocks,
                frontmostBundleID: messages,
                targetWindowIdentifier: 42,
                fieldText: "hello there"
            )
            let t2 = ContinuousClock.now
            baselineTotal += (t1 - t0)
            splitTotal += (t2 - t1)
        }

        #expect(splitTotal < baselineTotal * 4)
        #expect(splitTotal < .seconds(2))
    }

    // MARK: - Review round 4 regressions

    @Test("Split panes preserve base-equivalent cross-window sensitive referencing (R1b and R2b)")
    func splitPanesPreserveBaseEquivalentSensitiveReferencing() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        let chatApp = "com.example.guildchat"
        let docApp = "com.example.docviewer"
        let docWindow = ScreenScene.NormalizedRect(x: 0.0, y: 0.0, width: 0.3, height: 1.0)
        let sensitiveOtherWindowBlock = ScreenScene.OCRBlock(
            text: "the memorial service meeting is at noon, she passed away",
            boundingBox: ScreenScene.NormalizedRect(x: 0.01, y: 0.5, width: 0.25, height: 0.02),
            windowOwnerBundleID: docApp,
            windowIdentifier: 9,
            windowTitle: "Notes",
            windowFrame: docWindow
        )

        let narrowSidebar = (0..<14).map { i in
            line("chan\(i)", x: 0.05, y: 0.10 + Double(i) * 0.055, width: 0.06, height: 0.02, app: chatApp, frame: fullWindow)
        }

        // R1 / R1b: Discord-like narrow sidebar + 1 bubble in pane.
        let r1Blocks = narrowSidebar + [
            line("hey can we reschedule the meeting with grandma", x: 0.30, y: 0.43, width: 0.40, height: 0.02, app: chatApp, frame: fullWindow),
        ]
        let r1NoOther = ScreenScene.classify(
            blocks: r1Blocks,
            frontmostBundleID: chatApp,
            targetWindowIdentifier: 42,
            fieldText: "sure, the meeting"
        )
        #expect(r1NoOther.mode == .replying)
        #expect(!SensitiveScenePolicy.isSensitive(scene: r1NoOther))

        let r1bScene = ScreenScene.classify(
            blocks: r1Blocks + [sensitiveOtherWindowBlock],
            frontmostBundleID: chatApp,
            targetWindowIdentifier: 42,
            fieldText: "sure, the meeting"
        )
        #expect(r1bScene.mode == .referencing)
        #expect(SensitiveScenePolicy.isSensitive(scene: r1bScene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: r1bScene) == .bereavement)

        // R2 / R2b: Discord-like narrow sidebar + short bubbles narrow against
        // the full window (< 0.12) but bubble-sized against the split pane.
        var r2Blocks = narrowSidebar
        for i in 0..<6 {
            let text = i.isMultiple(of: 2) ? "ok sure \(i)" : "lol yes \(i)"
            let x = i.isMultiple(of: 2) ? 0.30 : 0.85
            r2Blocks.append(line(text, x: x, y: 0.10 + Double(i) * 0.11, width: 0.10, height: 0.02, app: chatApp, frame: fullWindow))
        }
        let r2NoOther = ScreenScene.classify(
            blocks: r2Blocks,
            frontmostBundleID: chatApp,
            targetWindowIdentifier: 42,
            fieldText: "sure, the meeting"
        )
        #expect(r2NoOther.mode == .replying)
        #expect(r2NoOther.conversationTurns.count == 6)
        #expect(!SensitiveScenePolicy.isSensitive(scene: r2NoOther))

        let r2bScene = ScreenScene.classify(
            blocks: r2Blocks + [sensitiveOtherWindowBlock],
            frontmostBundleID: chatApp,
            targetWindowIdentifier: 42,
            fieldText: "sure, the meeting"
        )
        #expect(r2bScene.mode == .referencing)
        #expect(SensitiveScenePolicy.isSensitive(scene: r2bScene))
        #expect(SensitiveScenePolicy.matchedCategory(scene: r2bScene) == .bereavement)

        // When chrome filtering empties `paneScene`, fall back to `baseScene`
        // rather than opening a new `.referencing` path base would not take.
        let otherWindowNonSensitive = ScreenScene.OCRBlock(
            text: "schedule checklist for the conference next tuesday",
            boundingBox: ScreenScene.NormalizedRect(x: 0.01, y: 0.5, width: 0.25, height: 0.02),
            windowOwnerBundleID: docApp,
            windowIdentifier: 9,
            windowTitle: "Notes",
            windowFrame: docWindow
        )
        let chromeOnlySingleColumn = [
            line("Today 9:41 AM", x: 0.42, y: 0.30, width: 0.16, frame: fullWindow),
            line("Liked “see you at the conference”", x: 0.05, y: 0.50, width: 0.35, frame: fullWindow),
            otherWindowNonSensitive,
        ]
        let chromeOnlyFallback = ScreenScene.classify(
            blocks: chromeOnlySingleColumn,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: "checking the conference"
        )
        #expect(chromeOnlyFallback.mode == .replying)
        #expect(chromeOnlyFallback.referenceSnippets.isEmpty)
    }

    @Test("Link-heavy threads (U1, U2) and lowercase keyword chat split cleanly while code panes stay unsplit (SC1)")
    func urlHeavyAndKeywordChatSplitWhileCodePanesStayUnsplit() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        var sidebarBlocks: [ScreenScene.OCRBlock] = []
        for i in 0..<13 {
            let y = 0.10 + Double(i) * 0.065
            sidebarBlocks.append(line("Contact \(i)", x: 0.06, y: y, width: 0.12, height: 0.018, frame: fullWindow))
            sidebarBlocks.append(line("9:0\(i % 10) AM", x: 0.25, y: y, width: 0.05, height: 0.018, frame: fullWindow))
            sidebarBlocks.append(line("see you at the thing later \(i)", x: 0.06, y: y + 0.02, width: 0.24, height: 0.018, frame: fullWindow))
            sidebarBlocks.append(line("ok sounds good to me then", x: 0.06, y: y + 0.04, width: 0.22, height: 0.018, frame: fullWindow))
        }
        let compose = line("iMessage", x: 0.36, y: 0.95, width: 0.10, height: 0.022, frame: fullWindow)

        // U1: 3 bubbles, 2 with URLs
        let u1Pane = [
            line("check this https://example.com/a", x: 0.35, y: 0.60, width: 0.26, height: 0.022, frame: fullWindow),
            line("lol ok", x: 0.80, y: 0.67, width: 0.12, height: 0.022, frame: fullWindow),
            line("also https://example.org/b", x: 0.35, y: 0.74, width: 0.24, height: 0.022, frame: fullWindow),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + u1Pane).count == u1Pane.count)
        let u1Scene = ScreenScene.classify(
            blocks: sidebarBlocks + u1Pane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(u1Scene.mode == .replying)
        #expect(u1Scene.conversationTurns.map(\.text) == [
            "check this https://example.com/a",
            "lol ok",
            "also https://example.org/b",
        ])
        #expect(u1Scene.conversationTurns.last?.speaker == .other)

        // U2: 2 bubbles, 1 with URL
        let u2Pane = [
            line("look https://example.com/x", x: 0.35, y: 0.70, width: 0.24, height: 0.022, frame: fullWindow),
            line("nice one haha", x: 0.78, y: 0.78, width: 0.14, height: 0.022, frame: fullWindow),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + u2Pane).count == u2Pane.count)
        let u2Scene = ScreenScene.classify(
            blocks: sidebarBlocks + u2Pane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(u2Scene.mode == .replying)
        #expect(u2Scene.conversationTurns.map(\.text) == [
            "look https://example.com/x",
            "nice one haha",
        ])

        // U3: lowercase chat lines starting with code keywords
        let u3Pane = [
            line("return it tmrw?", x: 0.35, y: 0.30, width: 0.16, height: 0.022, frame: fullWindow),
            line("class got cancelled lol", x: 0.75, y: 0.38, width: 0.20, height: 0.022, frame: fullWindow),
            line("import fees were wild", x: 0.35, y: 0.46, width: 0.20, height: 0.022, frame: fullWindow),
            line("public pool opens at 9", x: 0.75, y: 0.54, width: 0.20, height: 0.022, frame: fullWindow),
            line("see https://pool.example.com", x: 0.35, y: 0.62, width: 0.25, height: 0.022, frame: fullWindow),
            line("ok sounds good", x: 0.75, y: 0.70, width: 0.18, height: 0.022, frame: fullWindow),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + u3Pane).count == u3Pane.count)
        let u3Scene = ScreenScene.classify(
            blocks: sidebarBlocks + u3Pane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(u3Scene.mode == .replying)
        #expect(u3Scene.conversationTurns.count == 6)
        #expect(u3Scene.conversationTurns.first?.text == "return it tmrw?")
        #expect(u3Scene.conversationTurns.last?.text == "ok sounds good")

        // SC1: Slack-like sidebar with >= half code lines stays unsplit.
        let teamChatApp = "com.example.teamchat"
        let channelSidebar = (0..<16).map { i in
            line("# channel-\(i)", x: 0.03, y: 0.10 + Double(i) * 0.03, width: 0.12, height: 0.018, app: teamChatApp, frame: fullWindow)
        }
        let sc1Messages = [
            "if (user != null) {",
            "  return user.id;",
            "}",
            "can you check why this fails?",
            "try `a == b` instead",
            "x => x * 2 works for me",
            "// TODO fix later",
            "ok thanks!",
        ]
        let sc1Pane = sc1Messages.enumerated().map { idx, text in
            line(text, x: 0.25, y: 0.12 + Double(idx) * 0.06, width: max(0.10, Double(text.count) * 0.012), height: 0.018, app: teamChatApp, frame: fullWindow)
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: channelSidebar + sc1Pane) == channelSidebar + sc1Pane)

        // Real code pane using keyword + code punctuation lines stays unsplit.
        let ideApp = "com.example.codeeditor"
        let explorerSidebar = (0..<16).map { i in
            line("module_\(i).swift", x: 0.02, y: 0.08 + Double(i) * 0.04, width: 0.12, height: 0.018, app: ideApp, frame: fullWindow)
        }
        let codeLines = [
            "public final class TokenParser {",
            "const limit = 128",
            "func nextToken(at index: Int) -> Token",
            "return parse(index)",
            "// skip whitespace before scanning",
            "def validate(items):",
            "public var count = 0",
            "}",
        ]
        let codePane = codeLines.enumerated().map { idx, text in
            line(text, x: 0.22, y: 0.12 + Double(idx) * 0.045, width: max(0.14, Double(text.count) * 0.012), height: 0.018, app: ideApp, frame: fullWindow)
        }
        #expect(ScreenScene.transcriptPaneBlocks(of: explorerSidebar + codePane) == explorerSidebar + codePane)
    }

    // MARK: - Review round 5 regressions

    private func editorBlocks(
        _ lines: [String],
        x0: Double,
        pitch: Double = 0.026,
        y0: Double = 0.08,
        app: String = "com.example.codeeditor",
        frame: ScreenScene.NormalizedRect = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
    ) -> [ScreenScene.OCRBlock] {
        var out: [ScreenScene.OCRBlock] = []
        for (index, raw) in lines.enumerated() where !raw.isEmpty {
            let indent = Double(raw.prefix(while: { $0 == " " }).count) * 0.008
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            out.append(
                line(
                    trimmed,
                    x: x0 + indent,
                    y: y0 + Double(index) * pitch,
                    width: max(0.10, Double(trimmed.count) * 0.011),
                    height: 0.02,
                    app: app,
                    frame: frame
                )
            )
        }
        return out
    }

    private func z1MixedSpeakerSensitiveFixture() -> [ScreenScene.OCRBlock] {
        let frame = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        let longLine = "this is a fairly long line of ordinary paragraph prose about the weekend plans and errands"
        let shortLine = "short wrapped tail line here ok"
        var blocks: [ScreenScene.OCRBlock] = []
        for i in 0..<34 {
            let y = 0.04 + Double(i) * 0.024
            let isLong = i.isMultiple(of: 2)
            var text = isLong ? "\(longLine) \(i)" : "\(shortLine) \(i)"
            if i == 33 { text = "and then her funeral is friday" }
            blocks.append(line(text, x: 0.05, y: y, width: isLong ? 0.8 : 0.3, height: 0.02, frame: frame))
        }
        blocks.append(line("\(longLine) B1", x: 0.05, y: 0.90, width: 0.8, height: 0.02, frame: frame))
        blocks.append(line("\(shortLine) B2", x: 0.05, y: 0.924, width: 0.3, height: 0.02, frame: frame))
        return blocks
    }

    private func z2ParagraphSensitiveTailFixture() -> [ScreenScene.OCRBlock] {
        let frame = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        let longLine = "this is a fairly long line of ordinary paragraph prose about the weekend plans and errands"
        var blocks: [ScreenScene.OCRBlock] = []
        for i in 0..<25 {
            blocks.append(line("\(longLine) \(i)", x: 0.05, y: 0.04 + Double(i) * 0.024, width: 0.8, height: 0.02, frame: frame))
        }
        blocks.append(line("my dad passed away.", x: 0.05, y: 0.04 + 25 * 0.024, width: 0.2, height: 0.02, frame: frame))
        blocks.append(line("Talk soon, call me when you can", x: 0.05, y: 0.75, width: 0.3, height: 0.02, frame: frame))
        blocks.append(line("Love, Sam", x: 0.05, y: 0.80, width: 0.15, height: 0.02, frame: frame))
        return blocks
    }

    @Test("Single-column mixed-speaker wrapped paragraphs preserve base-equivalent sensitivity (Z1 and Z2)")
    func singleColumnMixedSpeakerParagraphsPreserveBaseSensitivity() {
        let z1Blocks = z1MixedSpeakerSensitiveFixture()
        let z1Base = ScreenScene.classifyBaseEquivalent(
            blocks: z1Blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        let z1Head = ScreenScene.classify(
            blocks: z1Blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: z1Base))
        #expect(SensitiveScenePolicy.isSensitive(scene: z1Head))
        #expect(SensitiveScenePolicy.matchedCategory(scene: z1Head) == .bereavement)

        let z2Blocks = z2ParagraphSensitiveTailFixture()
        let z2Base = ScreenScene.classifyBaseEquivalent(
            blocks: z2Blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        let z2Head = ScreenScene.classify(
            blocks: z2Blocks,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(SensitiveScenePolicy.isSensitive(scene: z2Base))
        #expect(SensitiveScenePolicy.isSensitive(scene: z2Head))
        #expect(SensitiveScenePolicy.matchedCategory(scene: z2Head) == .bereavement)
    }

    @Test("File explorer beside Python and Swift editors does not split (P1, P1c, P2, P3)")
    func explorerBesidePythonAndSwiftEditorsDoesNotSplit() {
        let frame = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        let ideApp = "com.example.codeeditor"
        let explorer = (0..<25).map { i in
            line("file_\(i).py", x: 0.02, y: 0.06 + Double(i) * 0.033, width: 0.12, height: 0.02, app: ideApp, frame: frame)
        }

        let pythonFile = [
            "import os",
            "import sys",
            "import json",
            "from pathlib import Path",
            "",
            "class Loader:",
            "    \"\"\"Loads config files.\"\"\"",
            "",
            "    def __init__(self, root):",
            "        self.root = root",
            "",
            "    def load(self, name):",
            "        path = self.root / name",
            "        with open(path) as fh:",
            "            data = json.load(fh)",
            "        return data",
            "",
            "    def names(self):",
            "        return sorted(os.listdir(self.root))",
            "",
            "def main():",
            "    loader = Loader(Path(sys.argv[1]))",
            "    print(loader.names())",
            "    return 0",
        ]
        // P1: pitch 0.026
        let p1Blocks = explorer + editorBlocks(pythonFile, x0: 0.22, pitch: 0.026, y0: 0.08, app: ideApp, frame: frame)
        #expect(ScreenScene.transcriptPaneBlocks(of: p1Blocks) == p1Blocks)
        // P1c: half-offset pitch 0.0165
        let p1cBlocks = explorer + editorBlocks(pythonFile, x0: 0.22, pitch: 0.0165, y0: 0.0685, app: ideApp, frame: frame)
        #expect(ScreenScene.transcriptPaneBlocks(of: p1cBlocks) == p1cBlocks)

        // P2: Python imports, type annotations, class/def/return self.name
        let pythonImportsAndAnnotations = [
            "import os",
            "import sys",
            "import json",
            "import re",
            "import time",
            "import logging",
            "",
            "from typing import Any",
            "",
            "log = logging.getLogger(__name__)",
            "",
            "class Config:",
            "    name: str",
            "    path: str",
            "    retries: int",
            "",
            "    def describe(self):",
            "        return self.name",
            "",
            "class Runner:",
            "    pass",
        ]
        let p2Blocks = explorer + editorBlocks(pythonImportsAndAnnotations, x0: 0.22, pitch: 0.026, y0: 0.08, app: ideApp, frame: frame)
        #expect(ScreenScene.transcriptPaneBlocks(of: p2Blocks) == p2Blocks)

        // P3: Swift file with braces dropped by OCR
        let swiftWithoutBraces = [
            "import Foundation",
            "import SwiftUI",
            "import Combine",
            "",
            "struct Settings: Codable",
            "    public var name: String",
            "    public var count: Int",
            "    private let id: UUID",
            "    internal var tags: [String]",
            "",
            "    public init(name: String, count: Int)",
            "        self.name = name",
            "        self.count = count",
            "        self.id = UUID()",
            "        self.tags = []",
            "",
            "    func describe() -> String",
            "        return name",
            "",
            "enum Mode",
            "    case fast",
            "    case slow",
        ]
        let p3Blocks = explorer + editorBlocks(swiftWithoutBraces, x0: 0.22, pitch: 0.026, y0: 0.08, app: ideApp, frame: frame)
        #expect(ScreenScene.transcriptPaneBlocks(of: p3Blocks) == p3Blocks)

        // Unconditional `let`/`var` bindings with `:` or `=` mark code even
        // when non-code lines outnumber them, while English "let me know..."
        // in chat still splits cleanly.
        let bindingCode = [
            "let title: String",
            "var count = 0",
            "let enabled = true",
            "title",
            "count",
            "enabled",
            "done",
            "ready",
        ]
        let bindingBlocks = explorer + editorBlocks(bindingCode, x0: 0.22, pitch: 0.04, y0: 0.12, app: ideApp, frame: frame)
        #expect(ScreenScene.transcriptPaneBlocks(of: bindingBlocks) == bindingBlocks)

        let chatSidebar = fullHeightMessagesSidebar(rows: 13, frame: frame)
        let letEnglishChat = [
            line("let me know if you want more", x: 0.35, y: 0.35, width: 0.26, height: 0.022, frame: frame),
            line("let us grab lunch at noon", x: 0.72, y: 0.43, width: 0.24, height: 0.022, frame: frame),
            line("let him bring the snacks", x: 0.35, y: 0.51, width: 0.24, height: 0.022, frame: frame),
            line("sounds good!", x: 0.78, y: 0.59, width: 0.16, height: 0.022, frame: frame),
            line("iMessage", x: 0.36, y: 0.95, width: 0.10, height: 0.022, frame: frame),
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: chatSidebar + letEnglishChat).count == letEnglishChat.count)
    }

    @Test("file:/// URLs in chat bubbles are not treated as // code comments (U4)")
    func fileSchemeURLsInChatBubblesStillSplit() {
        let frame = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        let sidebarBlocks = fullHeightMessagesSidebar(rows: 13, frame: frame)
        let compose = line("iMessage", x: 0.36, y: 0.95, width: 0.10, height: 0.022, frame: frame)

        // U4: 3 bubbles with a file:/// URL
        let u4Pane = [
            line("open file:///example/project/notes.txt", x: 0.35, y: 0.60, width: 0.28, height: 0.022, frame: frame),
            line("ok cool", x: 0.80, y: 0.67, width: 0.12, height: 0.022, frame: frame),
            line("thanks", x: 0.35, y: 0.74, width: 0.12, height: 0.022, frame: frame),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + u4Pane).count == u4Pane.count)
        let u4Scene = ScreenScene.classify(
            blocks: sidebarBlocks + u4Pane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(u4Scene.mode == .replying)
        #expect(u4Scene.conversationTurns.map(\.text) == [
            "open file:///example/project/notes.txt",
            "ok cool",
            "thanks",
        ])

        // 2-bubble thread with a file:/// URL (1 of 2 bubbles would trip >=50%
        // code detection if "file:///" were misread as a "//" comment).
        let u4TwoBubblePane = [
            line("open file:///example/project/notes.txt", x: 0.35, y: 0.68, width: 0.28, height: 0.022, frame: frame),
            line("ok cool", x: 0.80, y: 0.76, width: 0.12, height: 0.022, frame: frame),
            compose,
        ]
        #expect(ScreenScene.transcriptPaneBlocks(of: sidebarBlocks + u4TwoBubblePane).count == u4TwoBubblePane.count)

        // A real "//" comment later on the same line after "file:///" is still code.
        let ideApp = "com.example.codeeditor"
        let explorer = (0..<25).map { i in
            line("file_\(i).swift", x: 0.02, y: 0.06 + Double(i) * 0.033, width: 0.12, height: 0.02, app: ideApp, frame: frame)
        }
        let commentPane = [
            "file:///example/a.txt // local fixture",
            "file:///example/b.txt // second fixture",
            "plain text line one",
            "plain text line two",
        ]
        let commentBlocks = explorer + editorBlocks(commentPane, x0: 0.22, pitch: 0.05, y0: 0.20, app: ideApp, frame: frame)
        #expect(ScreenScene.transcriptPaneBlocks(of: commentBlocks) == commentBlocks)
    }

    @Test("Chat slang, emoticons, and parentheticals in Messages pane still split while code panes do not")
    func chatSlangEmoticonsAndParentheticalsStillSplit() {
        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let fullSidebar = fullHeightMessagesSidebar(rows: 13, frame: fullWindow)
        let compose = line("iMessage", x: 0.36, y: 0.95, width: 0.10, height: 0.022, frame: fullWindow)

        let slangBubbles: [(text: String, isSelf: Bool)] = [
            ("def going tonight", false),
            ("def not lol", true),
            ("enum lol", false),
            ("class got cancelled :(", true),
            ("import fees were wild (ugh)", false),
            ("func at 8?", true),
            ("return the book (blue one) pls", false),
            ("sounds good :)", true),
            ("see you there!", false),
            ("on my way", true),
        ]
        var slangPane: [ScreenScene.OCRBlock] = slangBubbles.enumerated().map { index, item in
            let x = item.isSelf ? 0.72 : 0.35
            let width = item.isSelf ? 0.24 : 0.28
            return line(item.text, x: x, y: 0.14 + Double(index) * 0.068, width: width, height: 0.022, frame: fullWindow)
        }
        slangPane.append(compose)

        #expect(ScreenScene.transcriptPaneBlocks(of: fullSidebar + slangPane).count == slangPane.count)
        let slangScene = ScreenScene.classify(
            blocks: fullSidebar + slangPane,
            frontmostBundleID: messages,
            targetWindowIdentifier: 42,
            fieldText: ""
        )
        #expect(slangScene.mode == .replying)
        #expect(slangScene.conversationTurns.map(\.text) == Array(slangBubbles.map(\.text).suffix(ScreenScene.maxTurns)))
        #expect(slangScene.conversationTurns.map(\.speaker) == [.other, .selfSpeaker, .other, .selfSpeaker, .other, .selfSpeaker, .other, .selfSpeaker])

        // Relative keyword-line threshold (>=3 AND >=25% of body bubbles):
        // 3 keyword-led lines in a 13-bubble chat (23% < 25%) still split,
        // while 3 keyword-led lines in a 12-bubble pane (25%) stay unsplit.
        let thirteenBubbleChat = (0..<13).map { index in
            let text = index < 3 ? "enum topic \(index) lol" : "ordinary chat line \(index)"
            let x = index.isMultiple(of: 2) ? 0.35 : 0.72
            return line(text, x: x, y: 0.12 + Double(index) * 0.055, width: 0.24, height: 0.022, frame: fullWindow)
        } + [compose]
        #expect(ScreenScene.transcriptPaneBlocks(of: fullSidebar + thirteenBubbleChat).count == thirteenBubbleChat.count)

        let twelveBubbleKeywordPane = (0..<12).map { index in
            let text = index < 3 ? "enum Mode\(index)" : "ordinary chat line \(index)"
            let x = index.isMultiple(of: 2) ? 0.35 : 0.72
            return line(text, x: x, y: 0.12 + Double(index) * 0.055, width: 0.24, height: 0.022, frame: fullWindow)
        } + [compose]
        #expect(ScreenScene.transcriptPaneBlocks(of: fullSidebar + twelveBubbleKeywordPane) == fullSidebar + twelveBubbleKeywordPane)
    }

    @Test("Sensitivity invariant: whenever pinned 925f10f1~1 base is sensitive, HEAD classification is also sensitive")
    func sensitivityNeverWeakerThanBaseAcrossAllSceneFixtures() {
        struct Fixture {
            let name: String
            let blocks: [ScreenScene.OCRBlock]
            let app: String?
            let windowID: UInt32?
            let fieldText: String
            /// Pinned oracle obtained by running the real pre-change `925f10f1~1`
            /// `ScreenScene.classify` + `SensitiveScenePolicy.isSensitive` so this
            /// test guards both `classify` and `classifyBaseEquivalent` against drift.
            let expectedBaseSensitive: Bool
        }

        let fullWindow = ScreenScene.NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        let nonFullWindow = ScreenScene.NormalizedRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        let docApp = "com.example.docviewer"
        let docWindow = ScreenScene.NormalizedRect(x: 0.0, y: 0.0, width: 0.3, height: 1.0)
        let sensitiveOtherWindow = ScreenScene.OCRBlock(
            text: "the memorial service meeting is at noon, she passed away",
            boundingBox: ScreenScene.NormalizedRect(x: 0.01, y: 0.5, width: 0.25, height: 0.02),
            windowOwnerBundleID: docApp,
            windowIdentifier: 9,
            windowTitle: "Notes",
            windowFrame: docWindow
        )

        let fullSidebar = fullHeightMessagesSidebar(rows: 13, frame: fullWindow)
        let sensitiveSidebar = fullHeightMessagesSidebar(rows: 13, sensitiveRow: 4, frame: fullWindow)
        let wrappedSensitiveSidebar = fullHeightMessagesSidebar(rows: 13, wrappedSensitiveRow: 3, frame: fullWindow)
        let compose = line("iMessage", x: 0.36, y: 0.95, width: 0.10, frame: fullWindow)

        let sparseTranscript = [
            line("are we still on for dinner tonight?", x: 0.34, y: 0.55, width: 0.28, frame: fullWindow),
            line("yes! 7pm at the usual place", x: 0.70, y: 0.63, width: 0.25, frame: fullWindow),
            line("perfect, should I book a table for 7?", x: 0.34, y: 0.71, width: 0.28, frame: fullWindow),
        ]

        let singleSensitiveChat = [
            line("Mom", x: 0.03, y: 0.02, width: 0.10, frame: fullWindow),
            line("FaceTime", x: 0.85, y: 0.02, width: 0.12, frame: fullWindow),
            line("funeral is friday", x: 0.03, y: 0.15, width: 0.22, frame: fullWindow),
            line("ok", x: 0.86, y: 0.22, width: 0.05, frame: fullWindow),
            line("can you drive?", x: 0.03, y: 0.30, width: 0.20, frame: fullWindow),
            line("yes I can drive", x: 0.72, y: 0.38, width: 0.23, frame: fullWindow),
            line("Type a message", x: 0.03, y: 0.95, width: 0.20, frame: fullWindow),
            line("Send", x: 0.90, y: 0.95, width: 0.06, frame: fullWindow),
        ]

        let reactionSensitiveSingleColumn = [
            line("hey checking in on you", x: 0.04, y: 0.30, width: 0.30, frame: fullWindow),
            line("thanks for reaching out", x: 0.65, y: 0.45, width: 0.30, frame: fullWindow),
            line("Loved “so sorry, the funeral is friday”", x: 0.04, y: 0.60, width: 0.40, frame: fullWindow),
        ]

        var reactionSensitiveSplitPane: [ScreenScene.OCRBlock] = []
        for i in 0..<8 {
            let y = 0.20 + Double(i) * 0.07
            if i.isMultiple(of: 2) {
                reactionSensitiveSplitPane.append(line("incoming message number \(i) here", x: 0.35, y: y, width: 0.26, frame: fullWindow))
            } else {
                reactionSensitiveSplitPane.append(line("my reply number \(i) ok", x: 0.72, y: y, width: 0.24, frame: fullWindow))
            }
        }
        reactionSensitiveSplitPane.append(line("Loved “so sorry, the funeral is friday”", x: 0.35, y: 0.85, width: 0.30, frame: fullWindow))
        reactionSensitiveSplitPane.append(compose)

        let chromeOnlyPane = [
            line("Today 9:41 AM", x: 0.55, y: 0.30, width: 0.15, frame: fullWindow),
            line("Loved “see you soon”", x: 0.35, y: 0.50, width: 0.22, frame: fullWindow),
            line("Liked “ok then”", x: 0.35, y: 0.60, width: 0.22, frame: fullWindow),
            compose,
        ]

        let narrowSidebar = (0..<14).map { i in
            line("chan\(i)", x: 0.05, y: 0.10 + Double(i) * 0.055, width: 0.06, height: 0.02, app: "com.example.guildchat", frame: nonFullWindow)
        }
        let r1Blocks = narrowSidebar + [
            line("hey can we reschedule the meeting with grandma", x: 0.30, y: 0.43, width: 0.40, height: 0.02, app: "com.example.guildchat", frame: nonFullWindow),
        ]
        var r2Blocks = narrowSidebar
        for i in 0..<6 {
            let text = i.isMultiple(of: 2) ? "ok sure \(i)" : "lol yes \(i)"
            let x = i.isMultiple(of: 2) ? 0.30 : 0.85
            r2Blocks.append(line(text, x: x, y: 0.10 + Double(i) * 0.11, width: 0.10, height: 0.02, app: "com.example.guildchat", frame: nonFullWindow))
        }

        let draft = "I can't saturday, I have to go to a funeral"
        let composeDraftChat = [
            line("hey are you free saturday?", x: 0.03, y: 0.20, width: 0.30, frame: fullWindow),
            line("probably, what's up", x: 0.72, y: 0.28, width: 0.25, frame: fullWindow),
            line("want to help me move?", x: 0.03, y: 0.36, width: 0.28, frame: fullWindow),
            line(draft, x: 0.03, y: 0.93, width: 0.45, frame: fullWindow),
        ]

        var bottomRowSensitiveSidebar: [ScreenScene.OCRBlock] = []
        for i in 0..<13 {
            let y = 0.10 + Double(i) * 0.065
            bottomRowSensitiveSidebar.append(line("Contact \(i)", x: 0.06, y: y, width: 0.12, height: 0.018, frame: fullWindow))
            bottomRowSensitiveSidebar.append(line("9:0\(i % 10) AM", x: 0.25, y: y, width: 0.05, height: 0.018, frame: fullWindow))
            let preview = (i == 12) ? "my dad passed away" : "see you later \(i)"
            bottomRowSensitiveSidebar.append(line(preview, x: 0.06, y: y + 0.02, width: 0.24, height: 0.018, frame: fullWindow))
            bottomRowSensitiveSidebar.append(line("ok sounds good to me then", x: 0.06, y: y + 0.04, width: 0.22, height: 0.018, frame: fullWindow))
        }

        let newThreadHeader = [
            line("iMessage", x: 0.57, y: 0.38, width: 0.08, height: 0.016, frame: fullWindow),
            line("Today 9:41 AM", x: 0.55, y: 0.41, width: 0.12, height: 0.016, frame: fullWindow),
        ]

        let u3Pane = [
            line("return it tmrw?", x: 0.35, y: 0.30, width: 0.16, height: 0.022, frame: fullWindow),
            line("class got cancelled lol", x: 0.75, y: 0.38, width: 0.20, height: 0.022, frame: fullWindow),
            line("import fees were wild", x: 0.35, y: 0.46, width: 0.20, height: 0.022, frame: fullWindow),
            line("public pool opens at 9", x: 0.75, y: 0.54, width: 0.20, height: 0.022, frame: fullWindow),
            line("see https://pool.example.com", x: 0.35, y: 0.62, width: 0.25, height: 0.022, frame: fullWindow),
            line("ok sounds good", x: 0.75, y: 0.70, width: 0.18, height: 0.022, frame: fullWindow),
            compose,
        ]

        let u4Pane = [
            line("open file:///example/project/notes.txt", x: 0.35, y: 0.60, width: 0.28, height: 0.022, frame: fullWindow),
            line("ok cool", x: 0.80, y: 0.67, width: 0.12, height: 0.022, frame: fullWindow),
            line("thanks", x: 0.35, y: 0.74, width: 0.12, height: 0.022, frame: fullWindow),
            compose,
        ]

        let fixtures: [Fixture] = [
            Fixture(name: "standard split messages", blocks: sidebar + transcript, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: false),
            Fixture(name: "dropped sidebar sensitive", blocks: sidebar + [line("funeral is friday", x: 0.08, y: 0.68, width: 0.18)] + transcript, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "single-column sensitive chat", blocks: singleSensitiveChat, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "sparse transcript", blocks: fullSidebar + sparseTranscript, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: false),
            Fixture(name: "wrapped sensitive sidebar", blocks: wrappedSensitiveSidebar + sparseTranscript, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "sensitive reaction single column", blocks: reactionSensitiveSingleColumn, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "sensitive reaction split pane", blocks: fullSidebar + reactionSensitiveSplitPane, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "sensitive sidebar chrome-only pane", blocks: sensitiveSidebar + chromeOnlyPane, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "sensitive sidebar 1-bubble pane", blocks: sensitiveSidebar + [line("are you coming tonight?", x: 0.35, y: 0.70, width: 0.24, frame: fullWindow), compose], app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "bottom sidebar sensitive empty field", blocks: bottomRowSensitiveSidebar + sparseTranscript + [compose], app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "bottom sidebar sensitive typed field", blocks: bottomRowSensitiveSidebar + sparseTranscript + [line("heading out now see ya", x: 0.36, y: 0.89, width: 0.20, frame: fullWindow)], app: messages, windowID: 42, fieldText: "heading out now see ya", expectedBaseSensitive: false),
            Fixture(name: "N1s new thread sidebar sensitive", blocks: sensitiveSidebar + newThreadHeader + [line("hey are you free saturday", x: 0.35, y: 0.47, width: 0.22, frame: fullWindow), compose], app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "N1p new thread bubble sensitive", blocks: fullSidebar + newThreadHeader + [line("so sorry, the funeral is friday", x: 0.35, y: 0.47, width: 0.25, frame: fullWindow), compose], app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "N1r new thread reaction sensitive", blocks: fullSidebar + newThreadHeader + [line("hey are you free saturday", x: 0.35, y: 0.47, width: 0.22, frame: fullWindow), line("Loved “the funeral is friday”", x: 0.35, y: 0.55, width: 0.25, frame: fullWindow), compose], app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "R1 sparse no other window", blocks: r1Blocks, app: "com.example.guildchat", windowID: 42, fieldText: "sure, the meeting", expectedBaseSensitive: false),
            Fixture(name: "R1b sparse other-window sensitive", blocks: r1Blocks + [sensitiveOtherWindow], app: "com.example.guildchat", windowID: 42, fieldText: "sure, the meeting", expectedBaseSensitive: true),
            Fixture(name: "R2 narrow bubbles no other window", blocks: r2Blocks, app: "com.example.guildchat", windowID: 42, fieldText: "sure, the meeting", expectedBaseSensitive: false),
            Fixture(name: "R2b narrow bubbles other-window sensitive", blocks: r2Blocks + [sensitiveOtherWindow], app: "com.example.guildchat", windowID: 42, fieldText: "sure, the meeting", expectedBaseSensitive: true),
            Fixture(name: "compose draft funeral", blocks: composeDraftChat, app: messages, windowID: 42, fieldText: draft, expectedBaseSensitive: false),
            Fixture(name: "U3 keyword chat", blocks: fullSidebar + u3Pane, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: false),
            Fixture(name: "U4 file url chat", blocks: fullSidebar + u4Pane, app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: false),
            Fixture(name: "Z1 mixed-speaker paragraph sensitive tail", blocks: z1MixedSpeakerSensitiveFixture(), app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "Z2 long paragraph short sensitive last line", blocks: z2ParagraphSensitiveTailFixture(), app: messages, windowID: 42, fieldText: "", expectedBaseSensitive: true),
            Fixture(name: "nil frontmost bundle", blocks: singleSensitiveChat, app: nil, windowID: nil, fieldText: "", expectedBaseSensitive: false),
        ]

        var baseSensitiveCount = 0
        for fixture in fixtures {
            let baseScene = ScreenScene.classifyBaseEquivalent(
                blocks: fixture.blocks,
                frontmostBundleID: fixture.app,
                targetWindowIdentifier: fixture.windowID,
                fieldText: fixture.fieldText
            )
            let headScene = ScreenScene.classify(
                blocks: fixture.blocks,
                frontmostBundleID: fixture.app,
                targetWindowIdentifier: fixture.windowID,
                fieldText: fixture.fieldText
            )
            #expect(
                SensitiveScenePolicy.isSensitive(scene: baseScene) == fixture.expectedBaseSensitive,
                "classifyBaseEquivalent drifted from pinned 925f10f1~1 base oracle on fixture '\(fixture.name)'"
            )
            if fixture.expectedBaseSensitive {
                baseSensitiveCount += 1
                #expect(
                    SensitiveScenePolicy.isSensitive(scene: headScene),
                    "HEAD weakened sensitivity vs pinned 925f10f1~1 base on fixture '\(fixture.name)'"
                )
            }
        }
        #expect(baseSensitiveCount == 15)
    }
}
