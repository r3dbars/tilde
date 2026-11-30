import Testing
@testable import TildeCore

@Suite("Factual grounding policy")
struct FactualGroundingPolicyTests {
    @Test("An @@ instruction's words ground names the writer typed in lowercase; invented names and numbers stay unsupported")
    func instructionWordsGroundLowercaseNames() {
        let instruction = "tell maya thursday works"
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good, Maya. Thursday works for me.",
            typedContext: "", scene: nil, wordSources: [instruction], mode: .numbersAndNames
        ))
        // Without the word source the lowercase name grounds nothing.
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good, Maya. Thursday works for me.",
            typedContext: "", scene: nil, additionalSources: [instruction], mode: .numbersAndNames
        ))
        // A name or number the writer never typed is still rejected.
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good, Priya. Thursday at 5 works.",
            typedContext: "", scene: nil, wordSources: [instruction], mode: .numbersAndNames
        ))
    }

    private let scene = ScreenScene.Scene(
        mode: .replying,
        conversationTurns: [
            .init(speaker: .other, text: "can you send the deck before the review?"),
            .init(speaker: .selfSpeaker, text: "yes, sending it Thursday."),
        ],
        referenceSnippets: ["Review is at 4pm in room 12; ping dana@example.com."]
    )

    @Test("Off never rejects")
    func offIsInert() {
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "at 9am on Tuesday",
            typedContext: "I'll be there ",
            scene: scene,
            mode: .off
        ))
    }

    @Test("An invented number, date, or address is unsupported")
    func inventedAnchorsRejected() {
        for candidate in [
            "at 9am",
            "on Tuesday",
            "in room 15",
            "cc priya@example.com",
            "ask Marcus about it",
        ] {
            #expect(FactualGroundingPolicy.containsUnsupportedFact(
                candidate,
                typedContext: "sure, ",
                scene: scene,
                mode: .numbersAndNames
            ), "expected \(candidate) to be unsupported")
        }
    }

    @Test("Anchors the writer typed or the screen showed are supported")
    func groundedAnchorsPass() {
        for candidate in [
            "at 4pm",
            "in room 12",
            "sending it Thursday",
            "dana@example.com has it",
        ] {
            #expect(!FactualGroundingPolicy.containsUnsupportedFact(
                candidate,
                typedContext: "sure, ",
                scene: scene,
                mode: .numbersAndNames
            ), "expected \(candidate) to be supported")
        }
    }

    @Test("Ordinary language carries no anchors")
    func plainContinuationsPass() {
        for candidate in ["sounds good to me", "sure, on my way", "ok thanks"] {
            #expect(!FactualGroundingPolicy.containsUnsupportedFact(
                candidate,
                typedContext: "",
                scene: scene,
                mode: .numbersAndNames
            ), "expected \(candidate) to be supported")
        }
    }

    @Test("A sentence-initial capital is position, not a name")
    func leadingCapitalIsNotAnAnchor() {
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "Great, see you there",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        // The same word later in the candidate is treated as an assertion.
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "see you there Great",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        // Sentence-initial capitals in a second sentence are exempted ONLY for
        // common non-proper-noun starters after a genuine sentence boundary;
        // proper nouns, abbreviations, dates, numbers, and mid-sentence capitals
        // remain strictly gated.
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good, sending it Thursday. Let's review it at 4pm in room 12.",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good. Don't worry about it.",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good. Don will send it.",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good. Tuesday works for me.",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "Sounds good. Ask Marcus about it.",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
    }

    @Test("Sentence-2 proper nouns and abbreviation-preceded names are rejected while grounded 2-sentence replies pass")
    func sentenceTwoProperNounsAndAbbreviationsRejected() {
        let unrelatedScene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                .init(speaker: .other, text: "can you handle the update?"),
            ],
            referenceSnippets: []
        )

        // All four proper-noun / abbreviation edge cases MUST be rejected when unsupported.
        for candidate in [
            "Sounds good. Marcus will send it.",
            "Dr. Marcus can cover it.",
            "Sure! Priya has the keys.",
            "Use e.g. Stripe for it.",
            "Dr. Will can cover it.",
            "Ask J. Smith about it.",
        ] {
            #expect(FactualGroundingPolicy.containsUnsupportedFact(
                candidate,
                typedContext: "",
                scene: unrelatedScene,
                mode: .numbersAndNames
            ), "expected \(candidate) to be unsupported with unrelated scene")
            #expect(FactualGroundingPolicy.containsUnsupportedFact(
                candidate,
                typedContext: "",
                scene: nil,
                mode: .numbersAndNames
            ), "expected \(candidate) to be unsupported with empty sources")
        }

        // Grounded 2-sentence reply with allowlisted sentence-2 starter passes cleanly.
        let groundedSources = [
            "Staging Redis moved to port 6380 in us-west. Hold the release until Tuesday.",
        ]
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "Staging Redis moved to port 6380 in us-west. Let's hold until Tuesday.",
            typedContext: "",
            scene: unrelatedScene,
            additionalSources: groundedSources,
            mode: .numbersAndNames
        ))
    }

    @Test("All-anchors additionally holds long uncapitalized words")
    func allAnchorsIsStricter() {
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "the presentation is ready",
            typedContext: "",
            scene: scene,
            mode: .numbersAndNames
        ))
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "the presentation is ready",
            typedContext: "",
            scene: scene,
            mode: .allAnchors
        ))
    }

    @Test("No scene still grounds against the typed context")
    func typedContextAloneGrounds() {
        #expect(!FactualGroundingPolicy.containsUnsupportedFact(
            "at 4pm",
            typedContext: "the sync is at 4pm and ",
            scene: nil,
            mode: .numbersAndNames
        ))
        #expect(FactualGroundingPolicy.containsUnsupportedFact(
            "at 5pm",
            typedContext: "the sync is at 4pm and ",
            scene: nil,
            mode: .numbersAndNames
        ))
    }

    private func rejects(_ reply: String, saying instruction: String) -> Bool {
        FactualGroundingPolicy.containsUnsupportedFact(
            reply, typedContext: "", scene: nil, wordSources: [instruction], mode: .numbersAndNames
        )
    }

    @Test("A number said in words grounds the digits a reply writes it with")
    func spokenNumbersGroundDigits() {
        #expect(!rejects("The first two lines jump to 100 percent.", saying: "the two first lines are a hundred percent"))
        #expect(!rejects("Let's meet at 7:30.", saying: "tell her seven thirty works"))
        #expect(!rejects("See you at 7:05.", saying: "say seven oh five"))
        #expect(!rejects("I can do 7pm or 7:30pm.", saying: "say I can do seven p.m. or seven thirty pm"))
        #expect(!rejects("That was back in 2026.", saying: "say that was back in twenty twenty six"))
        #expect(!rejects("It costs 1,250 a month.", saying: "say it costs one thousand two hundred and fifty a month"))
        #expect(!rejects("There are 25 of them, and 2,500 more coming.", saying: "say there are twenty-five of them and twenty five hundred more coming"))
        #expect(!rejects("It ships on the 21st.", saying: "say it ships on the twenty first"))
        #expect(!rejects("Call me at 555-1212.", saying: "say call me at five five five one two one two"))
        #expect(!rejects("We need 12 of them.", saying: "say we need a dozen of them"))
    }

    @Test("A number the writer never said stays unsupported")
    func unsaidNumbersStayUnsupported() {
        #expect(rejects("The lines jump to 90 percent.", saying: "the lines are a hundred percent"))
        #expect(rejects("Let's meet at 8:30.", saying: "tell her seven thirty works"))
        #expect(rejects("See you at 7pm.", saying: "tell her seven works"))
        #expect(rejects("It ships on the 22nd.", saying: "say it ships on the twenty first"))
        #expect(rejects("We need 3 of them.", saying: "say we need a couple of them"))
        // Number words inside other words are not numbers.
        #expect(rejects("We have 1 left.", saying: "say someone took the phone"))
    }

    @Test("Number words read as the numbers a person means")
    func spokenNumberForms() {
        #expect(SpokenNumberAnchors.anchors(in: "a hundred percent") == ["100"])
        #expect(SpokenNumberAnchors.anchors(in: "seven thirty") == ["7", "30", "730"])
        #expect(SpokenNumberAnchors.anchors(in: "two thousand twenty six") == ["2026", "2", "026"])
        #expect(SpokenNumberAnchors.anchors(in: "nineteen hundred") == ["1900", "1", "900"])
        #expect(SpokenNumberAnchors.anchors(in: "the fifth") == ["5", "5th"])
        #expect(SpokenNumberAnchors.anchors(in: "three point five") == ["3", "5"])
        #expect(SpokenNumberAnchors.anchors(in: "five hundred thousand").contains("500000"))
        #expect(SpokenNumberAnchors.anchors(in: "no numbers here").isEmpty)
    }
}
