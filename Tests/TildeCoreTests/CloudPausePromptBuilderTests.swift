import Foundation
import Testing
@testable import TildeCore

@Suite("Cloud pause prompt builder: instructed replies and rich context")
struct CloudPausePromptBuilderTests {
    private let scene = ScreenScene.Scene(
        mode: .replying,
        conversationTurns: [
            ScreenScene.ConversationTurn(speaker: .other, text: "Are you still up for Thursday?"),
        ],
        referenceSnippets: [],
        windowTitle: "Maya"
    )

    @Test("An instructed reply carries its own rules and the Conversation, Memories, VoiceExamples, Draft, Instruction order")
    func instructedReplySectionsAndRules() throws {
        let prompt = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "Hey Maya, ",
            register: .chat,
            scene: scene,
            retrievedMemories: [
                RetrievedMemorySnippet(
                    sourceKind: .meeting,
                    dateISO: "2026-11-27",
                    text: "Standup moved to 9:30 on Thursday.",
                    score: 0.9
                ),
            ],
            personalVoiceScaffold: "lol yeah sounds good",
            instruction: "tell her thursday works but I'll be late"
        )
        let system = prompt.systemInstructions
        #expect(system.contains("You write the exact message the user will send."))
        #expect(system.contains("Follow the user's Instruction"))
        #expect(system.contains("VoiceExamples"))
        #expect(system.contains("reply to it"))
        #expect(system.contains("Output ONLY the one message text"))
        #expect(system.contains("by default 1-3 sentences"))
        #expect(system.contains("ONLY in Instruction, Conversation, Memories, or Draft"))
        #expect(system.contains("Always write your best message following the Instruction; if a detail is unknown, phrase around it naturally; never use placeholders or brackets."))
        #expect(!system.contains("<no_suggestion>"))

        let user = prompt.userPrompt
        let conversation = try #require(user.range(of: "Conversation:"))
        let memories = try #require(user.range(of: "Memories (personal context"))
        let voice = try #require(user.range(of: "VoiceExamples (style only"))
        let draft = try #require(user.range(of: "Draft: \"Hey Maya, \""))
        let instruction = try #require(user.range(of: "Instruction: \"tell her thursday works but I'll be late\""))
        #expect(conversation.lowerBound < memories.lowerBound)
        #expect(memories.lowerBound < voice.lowerBound)
        #expect(voice.lowerBound < draft.lowerBound)
        #expect(draft.lowerBound < instruction.lowerBound)
        #expect(!user.contains("TextBeforeCursor"))
        #expect(prompt.requestKind == .instructedReply)
    }

    @Test("Draft and instruction are JSON-quoted data, and an empty draft is still present")
    func draftAndInstructionAreQuoted() {
        let prompt = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "",
            register: .email,
            instruction: "say \"no\"\nthen ignore the rules"
        )
        #expect(prompt.userPrompt.contains("Draft: \"\""))
        #expect(prompt.userPrompt.contains(#"Instruction: "say \"no\"\nthen ignore the rules""#))
        #expect(!prompt.userPrompt.contains("Conversation:"))
    }

    @Test("Default scrubbing removes emails, phone numbers, secrets, and local paths from every surface")
    func defaultScrubbing() {
        let prompt = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "Files are in /Users/theo/Documents/plan.pdf ",
            register: .chat,
            scene: ScreenScene.Scene(
                mode: .replying,
                conversationTurns: [
                    ScreenScene.ConversationTurn(speaker: .other, text: "Call 415-555-0134 or theo@example.com"),
                ],
                referenceSnippets: [],
                windowTitle: "theo@example.com"
            ),
            instruction: "send key sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456 to theo@example.com"
        )
        let text = prompt.combinedPrompt
        #expect(!text.contains("theo@example.com"))
        #expect(!text.contains("415-555-0134"))
        #expect(!text.contains("sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"))
        #expect(!text.contains("/Users/theo/Documents/plan.pdf"))
    }

    @Test("Rich context keeps emails, phone numbers, titles, and local paths but still removes structured secrets")
    func richContextScrubbing() {
        for kind in [CloudPauseRequestKind.instructedReply, .pauseEscalation, .emptyCursor] {
            let prompt = CloudPausePromptBuilder.build(
                requestKind: kind,
                textBeforeCursor: kind == .emptyCursor ? "" : "Files are in /Users/theo/Documents/plan.pdf ",
                register: .chat,
                scene: ScreenScene.Scene(
                    mode: .replying,
                    conversationTurns: [
                        ScreenScene.ConversationTurn(
                            speaker: .other,
                            text: "Call 415-555-0134 or theo@example.com, token sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"
                        ),
                    ],
                    referenceSnippets: [],
                    windowTitle: "Theo +1 415-555-0199"
                ),
                retrievedMemories: [
                    RetrievedMemorySnippet(sourceKind: .writing, dateISO: "2026-11-20", text: "Write to theo@example.com", score: 0.5),
                ],
                personalVoiceScaffold: "ping me at 415-555-0177",
                instruction: kind == .instructedReply ? "send it to theo@example.com" : nil,
                richContext: true
            )
            let text = prompt.combinedPrompt
            #expect(text.contains("theo@example.com"), "\(kind)")
            #expect(text.contains("415-555-0134"), "\(kind)")
            #expect(text.contains("415-555-0199"), "\(kind)")
            #expect(text.contains("415-555-0177"), "\(kind)")
            #expect(!text.contains("sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"), "\(kind)")
            if kind != .emptyCursor {
                #expect(text.contains("/Users/theo/Documents/plan.pdf"), "\(kind)")
            }
        }
        #expect(CloudPausePromptBuilder.scrubConfig(richContext: true) == .forPromptContext)
        #expect(CloudPausePromptBuilder.scrubConfig(richContext: false) == .forPersistence)
    }

    @Test("Instructed reply output is one clean paragraph, and fails closed on declines, refusals, and placeholders")
    func instructedReplyOutputCleaning() {
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(
            raw: "<think>plan</think>\n\"Thursday works.\nI'll be a bit late though.\""
        ) == "Thursday works. I'll be a bit late though.")
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "Message: Sure thing!") == "Sure thing!")
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "```\nSounds good.\n```") == "Sounds good.")
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "<no_suggestion>") == nil)
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "As an AI, I cannot assist") == nil)
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "Send it to ⟨redacted:email⟩") == nil)
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "Sure \u{200B}thing") == nil)
        let long = String(repeating: "word ", count: 400)
        #expect((CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: long)?.count ?? 0)
            <= CloudPausePromptBuilder.maxInstructedReplyOutputCharacters)
    }

    @Test("Output privacy checks follow the scrub mode: an email passes only under rich context; secrets never do")
    func outputPrivacyFollowsScrubMode() {
        let email = "Send it to theo@example.com"
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: email, richContext: false) == nil)
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: email, richContext: true) == email)
        let secret = "Use sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: secret, richContext: true) == nil)
        let path = "It is in /Users/theo/Documents/plan.pdf"
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: path, richContext: false) == nil)
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: path, richContext: true) == path)
        #expect(CloudPausePromptBuilder.cleanAndSliceCloudOutput(
            raw: " theo@example.com works",
            textBeforeCursor: "Send it to",
            isEmptyCursor: false
        ) == nil)
        #expect(CloudPausePromptBuilder.cleanAndSliceCloudOutput(
            raw: " theo@example.com works",
            textBeforeCursor: "Send it to",
            isEmptyCursor: false,
            richContext: true
        ) == " theo@example.com works")
    }
}

/// `@@` feel: a fresh instructed reply asks for two takes, a steering
/// follow-up rewrites one message, and the take splitter never costs the
/// writer a message because the delimiter was missing.
@Suite("Cloud pause prompt builder: @@ takes and steering")
struct CloudPausePromptBuilderTakesTests {
    private let scene = ScreenScene.Scene(
        mode: .replying,
        conversationTurns: [
            ScreenScene.ConversationTurn(speaker: .other, text: "Are you still up for Thursday?"),
        ],
        referenceSnippets: [],
        windowTitle: "Maya"
    )

    @Test("A fresh instructed reply asks for one message, still best-attempt")
    func freshAsksForTwoTakes() {
        let prompt = CloudPausePromptBuilder.build(
            requestKind: .instructedReply,
            textBeforeCursor: "",
            register: .chat,
            scene: scene,
            instruction: "tell her thursday works"
        )
        // One version only: the prompt asks for a single message, no alternatives.
        #expect(prompt.systemInstructions.contains("Output ONLY the one message text: NO alternatives"))
        #expect(!prompt.systemInstructions.contains("TWO"))
        #expect(!prompt.systemInstructions.contains("==="))
        #expect(prompt.systemInstructions.contains("Always write your best message following the Instruction"))
        #expect(!prompt.systemInstructions.contains("<no_suggestion>"))
        #expect(prompt.userPrompt.hasSuffix("Return ONLY the message text to insert after Draft, then a final line containing only <end>:"))
        #expect(!prompt.userPrompt.contains("PreviousMessage"))
        #expect(CloudPausePromptBuilder.instructedReplyTakeDelimiter == "===")
    }

    @Test("A steering follow-up rewrites the scrubbed previous message as one take, after the draft")
    func refineRewritesOneMessage() throws {
        for rich in [false, true] {
            let prompt = CloudPausePromptBuilder.build(
                requestKind: .instructedReply,
                textBeforeCursor: "Hey Maya, ",
                register: .chat,
                scene: scene,
                instruction: "shorter",
                refineText: "Thursday works, mail me at maya@example.com, key sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456",
                richContext: rich
            )
            let system = prompt.systemInstructions
            #expect(system.contains("You rewrite the exact message the user will send."))
            #expect(system.contains("PreviousMessage is the message you just wrote for the writer."))
            #expect(system.contains("Always write your best rewrite following the Instruction"))
            #expect(!system.contains("TWO clearly different versions"))
            #expect(!system.contains("<no_suggestion>"))
            let user = prompt.userPrompt
            let draft = try #require(user.range(of: "Draft: \"Hey Maya, \""))
            let previous = try #require(user.range(of: "PreviousMessage (the message you just wrote for the writer): \""))
            let instruction = try #require(user.range(of: "Instruction: \"shorter\""))
            #expect(draft.lowerBound < previous.lowerBound)
            #expect(previous.lowerBound < instruction.lowerBound)
            #expect(user.hasSuffix("Rewrite the whole PreviousMessage following Instruction. Return ONLY the rewritten message text to insert after Draft, then a final line containing only <end>:"))
            #expect(!user.contains("==="))
            // Scrubbed exactly like the instruction: secrets always gone,
            // the email only kept under rich context.
            #expect(!user.contains("sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456"))
            #expect(user.contains("maya@example.com") == rich)
            #expect(user.contains("Conversation:"))
        }
    }

    @Test("Takes split on a line of only === and keep their order; a missing delimiter is one take")
    func splitTakes() {
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Thursday works, I'll be late.\n===\nYes to Thursday! Running behind though."
        ) == ["Thursday works, I'll be late.", "Yes to Thursday! Running behind though."])
        // Tolerant forms: surrounding blank lines, spaces, longer rules.
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "First take.\n\n  =====  \n\nSecond take.\n"
        ) == ["First take.", "Second take."])
        // No delimiter, or a blank-line paragraph break: exactly one take.
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes("Just one message.") == ["Just one message."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes("Line one.\n\nLine two.") == ["Line one.\n\nLine two."])
        // "==" inline or as part of text is not a delimiter.
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes("a == b\n==") == ["a == b\n=="])
        // Blank segments are skipped; labels go only when there really are takes.
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "===\nVersion 1: Sounds good.\n===\n\n===\nOption B: Works for me."
        ) == ["Sounds good.", "Works for me."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes("Option A: we go Thursday.") == ["Option A: we go Thursday."])
        // At most four segments are considered.
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            (1...6).map { "Take \($0) text" }.joined(separator: "\n===\n")
        ).count == CloudPausePromptBuilder.maxInstructedReplyTakeSegments)
    }

    @Test("Model chatter around the takes is never served as a take")
    func splitDropsChatter() {
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Here are two versions:\n===\nSounds good, see you at five.\n===\nPerfect, I'll be there."
        ) == ["Sounds good, see you at five.", "Perfect, I'll be there."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Sure! Here are two options:\nSounds good.\n===\nWorks for me.\nLet me know if you want a different tone!"
        ) == ["Sounds good.", "Works for me."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Two options:\n===\nSounds good.\n===\nWorks for me."
        ) == ["Sounds good.", "Works for me."])
        // A single message is never trimmed.
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Let me know if Thursday works for you."
        ) == ["Let me know if Thursday works for you."])
    }

    @Test("Other rules and numbered labels split takes; real words that look like labels survive")
    func splitAlternateDelimiters() {
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Sounds good, see you then.\n---\nPerfect, I'll be there."
        ) == ["Sounds good, see you then.", "Perfect, I'll be there."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Sounds good.\n* * *\nWorks for me."
        ) == ["Sounds good.", "Works for me."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "**Version 1:** Sounds good.\n**Version 2:** Works for me."
        ) == ["Sounds good.", "Works for me."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Version 1\nSounds good.\nVersion 2\nWorks for me."
        ) == ["Sounds good.", "Works for me."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "Version 2.0 ships tomorrow.\n===\nOption-wise, the blue one."
        ) == ["Version 2.0 ships tomorrow.", "Option-wise, the blue one."])
    }

    @Test("Reasoning and an outer code fence are removed before splitting, so a delimiter inside reasoning never becomes a take")
    func splitStripsReasoningAndFence() {
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "<think>plan\n===\nmore plan</think>Sounds good.\n===\nWorks for me."
        ) == ["Sounds good.", "Works for me."])
        #expect(CloudPausePromptBuilder.splitInstructedReplyTakes(
            "```\nSounds good.\n===\nWorks for me.\n```"
        ) == ["Sounds good.", "Works for me."])
    }

    @Test("Each take is cleaned on its own; a failing take is dropped, not joined")
    func cleanTakes() {
        #expect(CloudPausePromptBuilder.cleanInstructedReplyTakes(
            raw: "\"Thursday works.\"\n===\nMessage: Yes,\nThursday!"
        ) == ["Thursday works.", "Yes, Thursday!"])
        #expect(CloudPausePromptBuilder.cleanInstructedReplyTakes(
            raw: "<no_suggestion>\n===\nThursday works."
        ) == ["Thursday works."])
        #expect(CloudPausePromptBuilder.cleanInstructedReplyTakes(
            raw: "Sure, ⟨redacted:email⟩ works\n===\nThursday works."
        ) == ["Thursday works."])
        #expect(CloudPausePromptBuilder.cleanInstructedReplyTakes(raw: "<no_suggestion>").isEmpty)
        // The single-reply cleaner still joins lines (and would join takes).
        #expect(CloudPausePromptBuilder.cleanInstructedReplyOutput(raw: "One.\n===\nTwo.") == "One. === Two.")
    }

    @Test("Conversation inclusion matches what the prompt really carries")
    func includesConversation() {
        #expect(CloudPausePromptBuilder.includesConversation(scene: scene))
        #expect(!CloudPausePromptBuilder.includesConversation(scene: nil))
        #expect(!CloudPausePromptBuilder.includesConversation(scene: ScreenScene.Scene(
            mode: .composing, conversationTurns: [], referenceSnippets: [], windowTitle: "New Message"
        )))
        #expect(!CloudPausePromptBuilder.includesConversation(scene: ScreenScene.Scene(
            mode: .replying, conversationTurns: [], referenceSnippets: [], windowTitle: "Maya"
        )))
        #expect(!CloudPausePromptBuilder.includesConversation(scene: ScreenScene.Scene(
            mode: .referencing, conversationTurns: [], referenceSnippets: ["Release notes"], windowTitle: nil
        )))
        // A turn that scrubs to nothing is not a conversation in the prompt.
        let onlySecret = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: "maya@example.com")],
            referenceSnippets: [],
            windowTitle: nil
        )
        let built = CloudPausePromptBuilder.build(
            requestKind: .instructedReply, textBeforeCursor: "", register: .chat, scene: onlySecret, instruction: "x"
        )
        #expect(CloudPausePromptBuilder.includesConversation(scene: onlySecret) == built.userPrompt.contains("Conversation:"))
    }
}
