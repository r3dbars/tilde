import Foundation
import Testing
@testable import TildeCore

@Suite("Transcripted semantic memory chunker, ranker, and cloud pause prompt")
struct TranscriptedMemoryTests {
    // MARK: - TranscriptedMemoryChunker

    @Test("Strips YAML frontmatter, extracts ISO date and channel, and never leaks metadata keys")
    func frontmatterStrippingAndMetadataExtraction() {
        let markdown = """
        ---
        title: Weekly Engineering Sync
        date: 2026-11-18T15:30:00Z
        kind: meeting
        channel: Zoom
        ---

        ## Summary
        We agreed to move the search rollout to Thursday afternoon once the latency regression tests pass in continuous integration.
        """

        let chunks = TranscriptedMemoryChunker.chunk(
            markdown: markdown,
            sourceKind: nil,
            documentIdentifier: "meetings/weekly-sync.md"
        )

        #expect(chunks.count == 1)
        let first = chunks[0]
        #expect(first.sourceKind == .meeting)
        #expect(first.dateISO == "2026-11-18")
        #expect(first.channel == "zoom")
        #expect(!first.text.contains("title:"))
        #expect(!first.text.contains("Weekly Engineering Sync"))
        #expect(first.text.contains("Thursday afternoon"))
        #expect(first.salientTerms.contains("thursday"))
        #expect(first.salientTerms.contains("latency"))
    }

    @Test("Preserves speaker turn boundaries inside ## Transcript sections within 200-400 char chunks")
    func meetingTranscriptPreservesSpeakerTurns() {
        let markdown = """
        ---
        date: 2026-11-20
        ---

        ## Transcript
        [00:01:02] Maya: Did we finalize the rollout schedule for the mobile beta release next Thursday afternoon?
        [00:01:18] Jordan: Yes, engineering is freezing builds Wednesday night and publishing the TestFlight beta Thursday at two.
        [00:01:40] Maya: Great, let's make sure the onboarding checklist mentions local permissions and offline fallback behavior clearly.
        [00:02:05] Jordan: Agreed, I will update the release checklist and send the final staging link before the afternoon standup.
        [00:02:30] Maya: Also check whether the telemetry dashboard stays completely disabled in offline builds so privacy checks pass.
        """

        let chunks = TranscriptedMemoryChunker.chunk(
            markdown: markdown,
            sourceKind: .meeting,
            documentIdentifier: "meetings/2026-11-20-beta.md"
        )

        #expect(chunks.count >= 2)
        for chunk in chunks {
            #expect(chunk.sourceKind == .meeting)
            #expect(chunk.dateISO == "2026-11-20")
            #expect(chunk.text.count <= TranscriptedMemoryChunker.defaultTargetMaxCharacters)
            // Every line in a transcript chunk should start cleanly on a speaker turn boundary.
            for line in chunk.text.split(separator: "\n") {
                #expect(line.hasPrefix("[00:"))
            }
        }
    }

    @Test("Preserves ## dictation entry boundaries and per-entry dates without merging across headings")
    func dictationPreservesEntryBoundaries() {
        let markdown = """
        ---
        date: 2026-11-10
        ---

        ## 2026-11-11 09:15 — Dentist reminder
        Remember to confirm the Friday morning dental cleaning appointment before leaving for Austin.

        ## 2026-11-12 16:40 — Compiler note
        Investigate why Swift strict concurrency warnings spiked when refactoring the actor queue.
        """

        let chunks = TranscriptedMemoryChunker.chunk(
            markdown: markdown,
            sourceKind: .dictation,
            documentIdentifier: "dictations/notes.md"
        )

        #expect(chunks.count == 2)
        #expect(chunks[0].sourceKind == .dictation)
        #expect(chunks[0].dateISO == "2026-11-11")
        #expect(chunks[0].text.contains("dental cleaning"))
        #expect(!chunks[0].text.contains("Swift strict concurrency"))

        #expect(chunks[1].dateISO == "2026-11-12")
        #expect(chunks[1].text.contains("Swift strict concurrency"))
        #expect(!chunks[1].text.contains("dental cleaning"))
    }

    @Test("Drops empty, divider-only, and trivial chunks")
    func dropsEmptyAndTrivialChunks() {
        let markdown = """
        ---
        date: 2026-11-21
        ---

        ## Empty

        ---

        ok

        This is a substantive paragraph discussing the distributed cache invalidation strategy for desktop clients.
        """

        let chunks = TranscriptedMemoryChunker.chunk(
            markdown: markdown,
            sourceKind: .writing,
            documentIdentifier: "writing/cache-notes.md"
        )

        #expect(chunks.count == 1)
        #expect(chunks[0].text.contains("distributed cache invalidation"))
    }

    @Test("Scrubs API keys, emails, phone numbers, cards, SSNs, and PEM blocks from chunks and salient terms")
    func chunkerScrubsSecretsAndPII() {
        let markdown = """
        ---
        date: 2026-11-22
        channel: alice@example.com
        ---

        ## Notes
        Send the deployment credentials AKIAIOSFODNN7EXAMPLE and sk-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP1234 to alice@example.com or call 415-555-2671 about the Thursday migration.

        Also never store SSN 212-34-5678 or card 4111 1111 1111 1111 in the migration checklist notes.
        """

        let chunks = TranscriptedMemoryChunker.chunk(
            markdown: markdown,
            sourceKind: .writing,
            documentIdentifier: "writing/migration.md"
        )

        #expect(!chunks.isEmpty)
        let joined = chunks.map(\.text).joined(separator: "\n")
        #expect(!joined.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!joined.contains("sk-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP1234"))
        #expect(!joined.contains("alice@example.com"))
        #expect(!joined.contains("415-555-2671"))
        #expect(!joined.contains("212-34-5678"))
        #expect(!joined.contains("4111 1111 1111 1111"))
        #expect(joined.contains("\u{27E8}redacted:api-key\u{27E9}"))
        #expect(joined.contains("\u{27E8}redacted:email\u{27E9}"))
        #expect(joined.contains("\u{27E8}redacted:phone\u{27E9}"))

        for chunk in chunks {
            // Channel carrying an email must be dropped fail-closed.
            #expect(chunk.channel == nil)
            #expect(!chunk.salientTerms.contains("redacted"))
            #expect(!chunk.salientTerms.contains("alice"))
        }
    }

    @Test("Deterministic chunk IDs remain identical across repeated parses")
    func deterministicChunkIDs() {
        let md = "We decided to ship the offline indexing milestone before the holiday code freeze."
        let first = TranscriptedMemoryChunker.chunk(
            markdown: md,
            sourceKind: .writing,
            documentIdentifier: "writing/2026-11-22-milestone.md"
        )
        let second = TranscriptedMemoryChunker.chunk(
            markdown: md,
            sourceKind: .writing,
            documentIdentifier: "writing/2026-11-22-milestone.md"
        )

        #expect(first == second)
        #expect(first.first?.dateISO == "2026-11-22")
    }

    // MARK: - SemanticMemoryRanker

    @Test("Hybrid ranker prefers high cosine similarity and boosts fresher memories via 30-day decay")
    func hybridCosineAndRecencyRanking() {
        let olderMatch = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "old",
                sourceKind: .meeting,
                dateISO: "2026-08-01",
                text: "Quarterly budget review confirmed cloud infrastructure limits for the autumn release.",
                salientTerms: ["quarterly", "budget", "cloud", "infrastructure", "autumn", "release"]
            ),
            embedding: SemanticMemoryRanker.l2Normalize([0.95, 0.05, 0.0])
        )
        let fresherMatch = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "fresh",
                sourceKind: .meeting,
                dateISO: "2026-11-26",
                text: "Infrastructure team approved the updated cloud rollout window for Thursday afternoon.",
                salientTerms: ["infrastructure", "approved", "cloud", "rollout", "thursday", "afternoon"]
            ),
            embedding: SemanticMemoryRanker.l2Normalize([0.95, 0.05, 0.0])
        )
        let unrelated = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "unrelated",
                sourceKind: .dictation,
                dateISO: "2026-11-27",
                text: "Pick up sourdough bread, olive oil, and espresso beans from the market.",
                salientTerms: ["sourdough", "bread", "olive", "espresso", "beans", "market"]
            ),
            embedding: SemanticMemoryRanker.l2Normalize([0.0, 1.0, 0.0])
        )

        let queryEmbedding = SemanticMemoryRanker.l2Normalize([1.0, 0.0, 0.0])
        let results = SemanticMemoryRanker.rank(
            query: "cloud rollout timing",
            queryEmbedding: queryEmbedding,
            candidates: [unrelated, olderMatch, fresherMatch],
            referenceDateISO: "2026-11-27"
        )

        #expect(results.count == 2)
        #expect(results[0].text == fresherMatch.chunk.text)
        #expect(results[1].text == olderMatch.chunk.text)
        #expect(results[0].score > results[1].score)
    }

    @Test("Falls back cleanly to fast BM25 + recency when embeddings are unavailable")
    func lexicalFallbackWhenEmbeddingsUnavailable() {
        let candidates: [IndexedMemoryChunk] = [
            IndexedMemoryChunk(
                chunk: TranscriptedMemoryChunk(
                    id: "c1",
                    sourceKind: .dictation,
                    dateISO: "2026-11-25",
                    text: "Remember to book the Austin flight for the conference next Thursday.",
                    salientTerms: ["remember", "book", "austin", "flight", "conference", "thursday"]
                ),
                embedding: nil
            ),
            IndexedMemoryChunk(
                chunk: TranscriptedMemoryChunk(
                    id: "c2",
                    sourceKind: .meeting,
                    dateISO: "2026-11-26",
                    text: "Database schema migration uses a blue-green replica strategy on Postgres.",
                    salientTerms: ["database", "schema", "migration", "replica", "strategy", "postgres"]
                ),
                embedding: nil
            ),
            IndexedMemoryChunk(
                chunk: TranscriptedMemoryChunk(
                    id: "c3",
                    sourceKind: .writing,
                    dateISO: "2026-10-01",
                    text: "Austin hotel reservations are refundable until forty-eight hours prior.",
                    salientTerms: ["austin", "hotel", "reservations", "refundable", "hours", "prior"]
                ),
                embedding: nil
            ),
        ]

        let results = SemanticMemoryRanker.rank(
            query: "austin flight conference",
            queryEmbedding: nil,
            candidates: candidates,
            referenceDateISO: "2026-11-27"
        )

        #expect(results.count == 2)
        #expect(results[0].text.contains("Austin flight"))
        #expect(results[1].text.contains("Austin hotel"))
    }

    @Test("Deduplicates near-identical chunks, enforces top-K and character budget, and re-scrubs fail-closed")
    func deduplicationBudgetAndFailClosedReScrubbing() {
        let secretChunk = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "secret",
                sourceKind: .writing,
                dateISO: "2026-11-27",
                text: "Deploy token AKIAIOSFODNN7EXAMPLE and contact ops@example.com for the Kubernetes upgrade.",
                salientTerms: ["deploy", "token", "contact", "kubernetes", "upgrade"]
            ),
            embedding: nil
        )
        let dupChunk = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "dup",
                sourceKind: .writing,
                dateISO: "2026-11-26",
                text: "Deploy token AKIAIOSFODNN7EXAMPLE and contact ops@example.com for the Kubernetes upgrade.",
                salientTerms: ["deploy", "token", "contact", "kubernetes", "upgrade"]
            ),
            embedding: nil
        )
        let extraChunks = (1...6).map { index in
            IndexedMemoryChunk(
                chunk: TranscriptedMemoryChunk(
                    id: "extra-\(index)",
                    sourceKind: .meeting,
                    dateISO: "2026-11-2\(min(index, 7))",
                    text: "Kubernetes upgrade checklist item \(index): verify cluster node pool autoscaling, ingress certificates, and rollout rollback thresholds before maintenance window \(index) begins.",
                    salientTerms: ["kubernetes", "upgrade", "checklist", "item\(index)", "cluster", "autoscaling", "maintenance"]
                ),
                embedding: nil
            )
        }

        let distractors = [
            IndexedMemoryChunk(
                chunk: TranscriptedMemoryChunk(
                    id: "distractor-1",
                    sourceKind: .dictation,
                    dateISO: "2026-11-27",
                    text: "Pick up fresh sourdough bread, olive oil, and espresso beans from the corner market.",
                    salientTerms: ["sourdough", "bread", "olive", "espresso", "beans", "corner", "market"]
                ),
                embedding: nil
            ),
            IndexedMemoryChunk(
                chunk: TranscriptedMemoryChunk(
                    id: "distractor-2",
                    sourceKind: .dictation,
                    dateISO: "2026-11-26",
                    text: "Confirm the Friday afternoon dental cleaning appointment and parking validation ticket.",
                    salientTerms: ["confirm", "friday", "afternoon", "dental", "cleaning", "appointment", "parking"]
                ),
                embedding: nil
            ),
        ]

        let results = SemanticMemoryRanker.rank(
            query: "kubernetes upgrade checklist",
            queryEmbedding: nil,
            candidates: [secretChunk, dupChunk] + extraChunks + distractors,
            referenceDateISO: "2026-11-27",
            policy: SemanticMemoryRanker.Policy(topK: 4, maxTotalCharacters: 420)
        )

        #expect(results.count <= 4)
        let totalChars = results.reduce(0) { $0 + $1.text.count }
        #expect(totalChars <= 420)

        let combined = results.map(\.text).joined(separator: "\n")
        #expect(!combined.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!combined.contains("ops@example.com"))

        // Near-duplicate of the first secret chunk must not appear twice.
        let upgradeMentions = results.filter { $0.text.contains("Deploy token") }.count
        #expect(upgradeMentions <= 1)
    }

    @Test("Recency decay hits 0.5 at exactly 30 days")
    func recencyDecayHalfLife() {
        let sameDay = SemanticMemoryRanker.recencyScore(
            dateISO: "2026-11-27",
            referenceDateISO: "2026-11-27",
            halfLifeDays: 30.0
        )
        let thirtyDaysOld = SemanticMemoryRanker.recencyScore(
            dateISO: "2026-10-28",
            referenceDateISO: "2026-11-27",
            halfLifeDays: 30.0
        )
        let undated = SemanticMemoryRanker.recencyScore(
            dateISO: "",
            referenceDateISO: "2026-11-27",
            halfLifeDays: 30.0
        )

        #expect(abs(sameDay - 1.0) < 1e-6)
        #expect(abs(thirtyDaysOld - 0.5) < 1e-6)
        #expect(undated > 0 && undated < 0.25)
    }

    @Test("Relevance floor drops unrelated distractors below 0.36 cosine similarity")
    func relevanceFloorDropsUnrelatedDistractors() {
        // Cosine with [1, 0, 0] is ~0.25 (below 0.36 floor, would have slipped past old 0.15 floor).
        let weakDistractor = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "weak",
                sourceKind: .dictation,
                dateISO: "2026-11-27",
                text: "Picked up roasted coffee beans and oat milk after dropping off dry cleaning.",
                salientTerms: ["picked", "roasted", "coffee", "beans", "milk", "dry", "cleaning"]
            ),
            embedding: SemanticMemoryRanker.l2Normalize([0.25, 0.968, 0.0])
        )
        let queryEmbedding = SemanticMemoryRanker.l2Normalize([1.0, 0.0, 0.0])

        // When nothing is relevant, ranker returns empty so unrelated transcripts are never sent to cloud.
        let emptyResults = SemanticMemoryRanker.rank(
            query: "quarterly infrastructure rollout",
            queryEmbedding: queryEmbedding,
            candidates: [weakDistractor],
            referenceDateISO: "2026-11-27"
        )
        #expect(emptyResults.isEmpty)

        // Relevant match (cosine >= 0.40) passes while weak distractor (< 0.30) is excluded.
        let strongMatch = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "strong",
                sourceKind: .meeting,
                dateISO: "2026-11-26",
                text: "Confirmed quarterly infrastructure rollout schedule with engineering leads.",
                salientTerms: ["confirmed", "quarterly", "infrastructure", "rollout", "schedule", "leads"]
            ),
            embedding: SemanticMemoryRanker.l2Normalize([0.85, 0.527, 0.0])
        )
        let matchedResults = SemanticMemoryRanker.rank(
            query: "quarterly infrastructure rollout",
            queryEmbedding: queryEmbedding,
            candidates: [weakDistractor, strongMatch],
            referenceDateISO: "2026-11-27"
        )
        #expect(matchedResults.count == 1)
        #expect(matchedResults[0].text == strongMatch.chunk.text)
    }

    @Test("Mixed embedded and unembedded chunks use consistent hybrid scale when query embedding is present")
    func mixedEmbeddedAndUnembeddedChunksUseHybridScale() {
        let queryEmbedding = SemanticMemoryRanker.l2Normalize([1.0, 0.0, 0.0])

        let semanticMatch = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "embedded-match",
                sourceKind: .meeting,
                dateISO: "2026-11-26",
                text: "Confirmed quarterly rollout timeline for cluster infrastructure upgrades next week.",
                salientTerms: ["confirmed", "quarterly", "rollout", "timeline", "cluster", "infrastructure", "upgrades"]
            ),
            embedding: SemanticMemoryRanker.l2Normalize([0.85, 0.527, 0.0])
        )
        let unembeddedStrongLexical = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "unembedded-strong",
                sourceKind: .writing,
                dateISO: "2026-11-27",
                text: "Kubernetes staging deployment rollout checklist with load test verification and rollback thresholds.",
                salientTerms: ["kubernetes", "staging", "deployment", "rollout", "checklist", "load", "test", "verification", "rollback"]
            ),
            embedding: nil
        )
        let unembeddedWeakLexical = IndexedMemoryChunk(
            chunk: TranscriptedMemoryChunk(
                id: "unembedded-weak",
                sourceKind: .dictation,
                dateISO: "2026-11-27",
                text: "General weekly notes mentioning rollout alongside unrelated grocery items and errands.",
                salientTerms: ["general", "weekly", "notes", "mentioning", "rollout", "alongside", "grocery", "errands"]
            ),
            embedding: nil
        )

        let results = SemanticMemoryRanker.rank(
            query: "kubernetes staging deployment rollout checklist",
            queryEmbedding: queryEmbedding,
            candidates: [unembeddedStrongLexical, unembeddedWeakLexical, semanticMatch],
            referenceDateISO: "2026-11-27"
        )

        // The real semantic match must outrank the partially backfilled unembedded chunk
        // (semantic=0 on hybrid scale caps unembedded score below lexicalWeight + recencyWeight = 0.28).
        #expect(!results.isEmpty)
        #expect(results[0].text == semanticMatch.chunk.text)
        #expect(!results.contains(where: { $0.text == unembeddedWeakLexical.chunk.text }))
        for item in results where item.text == unembeddedStrongLexical.chunk.text {
            #expect(item.score < results[0].score)
        }
    }

    // MARK: - CloudPausePromptBuilder

    @Test("Builds scrubbed empty-cursor and pause-escalation prompts targeting gpt-6.2-sol")
    func buildsScrubbedCloudPausePrompts() {
        let scene = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [
                ScreenScene.ConversationTurn(
                    speaker: .other,
                    text: "Can we still meet Thursday? My number is 415-555-2671 and key is AKIAIOSFODNN7EXAMPLE."
                ),
            ],
            referenceSnippets: [],
            windowTitle: "DM with alex@example.com"
        )
        let memories = [
            RetrievedMemorySnippet(
                sourceKind: .meeting,
                dateISO: "2026-11-25",
                text: "Confirmed Thursday at 2pm works; email alex@example.com if anything shifts.",
                score: 0.91
            ),
        ]

        let emptyPrompt = CloudPausePromptBuilder.build(
            requestKind: .emptyCursor,
            textBeforeCursor: "",
            register: .chat,
            scene: scene,
            retrievedMemories: memories,
            personalVoiceScaffold: "Text: sounds good\nContinuation: let's do Thursday afternoon"
        )

        #expect(emptyPrompt.targetModel == "gpt-6.2-sol")
        #expect(emptyPrompt.includedMemoryCount == 1)
        #expect(emptyPrompt.systemInstructions.contains("1-2 sentence reply"))
        #expect(emptyPrompt.systemInstructions.contains("10-30 words"))
        #expect(emptyPrompt.systemInstructions.contains("NO quotes"))
        #expect(emptyPrompt.systemInstructions.contains("Never output \u{27E8}redacted:...\u{27E9} placeholders"))
        #expect(emptyPrompt.systemInstructions.contains("Begin with a single space if starting a new word; no space if completing the current word."))
        #expect(emptyPrompt.userPrompt.contains("CursorState: empty_cursor"))
        #expect(emptyPrompt.userPrompt.contains("Memories"))
        // Secrets and PII must be scrubbed across scene, windowTitle, and memories.
        #expect(!emptyPrompt.combinedPrompt.contains("415-555-2671"))
        #expect(!emptyPrompt.combinedPrompt.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!emptyPrompt.combinedPrompt.contains("alex@example.com"))

        let pausePrompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: "yeah I can do Thursday, ping me at bob@example.com if ",
            register: .chat,
            scene: scene,
            retrievedMemories: memories
        )
        #expect(pausePrompt.systemInstructions.contains("3-8 words"))
        #expect(pausePrompt.userPrompt.contains("3-8 word continuation"))
        #expect(pausePrompt.userPrompt.contains("CursorState: pause_escalation"))
        #expect(!pausePrompt.combinedPrompt.contains("bob@example.com"))
    }

    @Test("cleanAndSliceCloudOutput strips quotes, backticks, code fences, think blocks, and labels")
    func cleansQuotesBackticksAndLabels() {
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "\"Yeah Thursday works for me\"",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "Yeah Thursday works for me"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "`Reply: yeah Thursday at two works`",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "yeah Thursday at two works"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "<think>considering schedule</think>\nContinuation: \"Thursday afternoon works for me\"",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "Thursday afternoon works for me"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "```text\nReply: sounds good, see you Thursday\n```",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "sounds good, see you Thursday"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "<no_suggestion>",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "As an AI language model I cannot assist with that.",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        // Rejects structured secrets in model output fail-closed.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "use AKIAIOSFODNN7EXAMPLE for staging",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
    }

    @Test("cleanAndSliceCloudOutput handles speculative prefix slicing for matching and divergent typing")
    func speculativePrefixSlicing() {
        // Empty cursor request: user typed "Yeah " while cloud call returned "Yeah Thursday works".
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Yeah Thursday works",
                textBeforeCursor: "Yeah ",
                isEmptyCursor: true
            ) == "Thursday works"
        )

        // Case-insensitive match + partial word typed in flight.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Yeah Thursday works",
                textBeforeCursor: "yeah thu",
                isEmptyCursor: true
            ) == "rsday works"
        )

        // User typed first word without space yet; leading space before next word stays intact.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Yeah Thursday works",
                textBeforeCursor: "Yeah",
                isEmptyCursor: true
            ) == " Thursday works"
        )

        // Divergent typing while in flight returns nil.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Yeah Thursday works",
                textBeforeCursor: "Actually Friday ",
                isEmptyCursor: true
            ) == nil
        )

        // User already typed the full suggestion -> nothing left to offer.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Yeah Thursday works",
                textBeforeCursor: "Yeah Thursday works",
                isEmptyCursor: true
            ) == nil
        )

        // Pause escalation: strips accidental tail echo from model output.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "we could meet on Thursday afternoon",
                textBeforeCursor: "I was thinking we could ",
                isEmptyCursor: false
            ) == "meet on Thursday afternoon"
        )

        // Pause escalation with baseline speculative slicing: matching vs divergent.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "on Thursday afternoon",
                textBeforeCursor: "Let's meet on ",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "Let's meet "
            ) == "Thursday afternoon"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "on Thursday afternoon",
                textBeforeCursor: "Let's meet next ",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "Let's meet "
            ) == nil
        )
    }

    @Test("Scrubs secrets straddling truncation boundaries BEFORE truncating and trims partial redaction markers")
    func scrubsBeforeTruncationAcrossBoundaries() {
        // 1. Secret straddling the 1,200-char suffix boundary in textBeforeCursor.
        let secretKey = "AKIAIOSFODNN7EXAMPLE"
        let trailingFiller = String(repeating: "a", count: CloudPausePromptBuilder.maxTypedPrefixCharacters - 10)
        let prefixWithStraddlingSecret = "prefix " + secretKey + " " + trailingFiller

        let prompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: prefixWithStraddlingSecret,
            register: .prose
        )
        #expect(!prompt.combinedPrompt.contains("AKIA"))
        #expect(!prompt.combinedPrompt.contains("EXAMPLE"))
        #expect(!prompt.combinedPrompt.contains("FODNN7"))
        // Verify no half-cut redaction marker (balanced ⟨ and ⟩).
        #expect(
            prompt.combinedPrompt.filter({ $0 == "\u{27E8}" }).count
                == prompt.combinedPrompt.filter({ $0 == "\u{27E9}" }).count
        )

        // 2. Secret straddling the 1,000-char prefix boundary in personalVoiceScaffold.
        let voiceLeading = String(repeating: "w", count: CloudPausePromptBuilder.maxVoiceScaffoldCharacters - 8)
        let voiceScaffold = voiceLeading + " " + "sk-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP1234" + " trailing"
        let voicePrompt = CloudPausePromptBuilder.build(
            requestKind: .emptyCursor,
            textBeforeCursor: "",
            register: .chat,
            personalVoiceScaffold: voiceScaffold
        )
        #expect(!voicePrompt.combinedPrompt.contains("sk-abc"))
        #expect(!voicePrompt.combinedPrompt.contains("MNOP1234"))
        #expect(
            voicePrompt.combinedPrompt.filter({ $0 == "\u{27E8}" }).count
                == voicePrompt.combinedPrompt.filter({ $0 == "\u{27E9}" }).count
        )

        // 3. Secret straddling the 120-char windowTitle boundary and 1,500-char reference boundary.
        let longTitle = String(repeating: "t", count: 112) + " alice@example.com notes"
        let sceneReplying = ScreenScene.Scene(
            mode: .replying,
            conversationTurns: [ScreenScene.ConversationTurn(speaker: .other, text: "Ping me when ready")],
            referenceSnippets: [],
            windowTitle: longTitle
        )
        let titlePrompt = CloudPausePromptBuilder.build(
            requestKind: .emptyCursor,
            textBeforeCursor: "",
            register: .chat,
            scene: sceneReplying
        )
        #expect(!titlePrompt.combinedPrompt.contains("alice@"))
        #expect(!titlePrompt.combinedPrompt.contains("example.com"))

        let longRef = String(repeating: "r", count: CloudPausePromptBuilder.maxSceneCharacters - 6)
            + " " + secretKey + " end"
        let sceneRef = ScreenScene.Scene(
            mode: .referencing,
            conversationTurns: [],
            referenceSnippets: [longRef],
            windowTitle: nil
        )
        let refPrompt = CloudPausePromptBuilder.build(
            requestKind: .emptyCursor,
            textBeforeCursor: "",
            register: .prose,
            scene: sceneRef
        )
        #expect(!refPrompt.combinedPrompt.contains("AKIA"))
        #expect(!refPrompt.combinedPrompt.contains("EXAMPLE"))
    }

    @Test("Scrubs local POSIX user file paths to ⟨redacted:path⟩ and rejects PII/paths/placeholders in model output")
    func scrubsLocalPathsAndRejectsOutputPII() {
        let prompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: "Open /Users/alice/secret/project, /System/Volumes/Data/Users/alice/vault.txt, /Volumes/Macintosh/Users/bob/notes.md, /users/charlie/private.md, and /home/bob/.config/keys.json but keep https://example.com/home/docs ",
            register: .prose
        )
        #expect(!prompt.combinedPrompt.contains("/Users/alice"))
        #expect(!prompt.combinedPrompt.contains("secret/project"))
        #expect(!prompt.combinedPrompt.contains("/System/Volumes/Data/Users/alice"))
        #expect(!prompt.combinedPrompt.contains("vault.txt"))
        #expect(!prompt.combinedPrompt.contains("/Volumes/Macintosh/Users/bob"))
        #expect(!prompt.combinedPrompt.contains("/users/charlie"))
        #expect(!prompt.combinedPrompt.contains("/home/bob"))
        #expect(prompt.combinedPrompt.contains("\u{27E8}redacted:path\u{27E9}"))
        #expect(prompt.combinedPrompt.contains("https://example.com/home/docs"))

        // Model output checks use strict `.forPersistence`: emails, phones, local paths, and redaction placeholders fail closed.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "email me at alice@example.com tomorrow",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "call 415-555-2671 when you land",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "check /Users/alice/secret/project for the notes",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "check /System/Volumes/Data/Users/alice/notes.md",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "check /Volumes/Macintosh/Users/alice/notes.md",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "check /users/alice/notes.md",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        // Redaction placeholders echoed by the model must NEVER become ghost text.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "send it to \u{27E8}redacted:email\u{27E9}",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "[REDACTED:path]",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "use (redacted) or <redacted> or {redacted} here",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        // Normal English usage of the word "redacted" without placeholder delimiters stays allowed.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "the redacted report looks ready",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "the redacted report looks ready"
        )
    }

    @Test("Scrubs macOS /Volumes paths with spaces and escaped spaces without over-capturing or false-redacting URLs")
    func scrubsMacOSVolumesWithSpacesWithoutFalsePositives() {
        // 1. Prompt scrubbing: space-bearing /Volumes/Macintosh HD/... becomes a single ⟨redacted:path⟩.
        let spacePrompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: "see /Volumes/Macintosh HD/Users/jane/notes.txt",
            register: .prose
        )
        #expect(spacePrompt.userPrompt.contains(#"TextBeforeCursor: "see ⟨redacted:path⟩""#))
        #expect(!spacePrompt.combinedPrompt.contains("/Volumes/Macintosh HD"))
        #expect(!spacePrompt.combinedPrompt.contains("/Users/jane"))
        #expect(!spacePrompt.combinedPrompt.contains("notes.txt"))

        // 2. Prompt scrubbing: shell-escaped space /Volumes/Macintosh\ HD/Users/jane becomes ⟨redacted:path⟩.
        let escapedSpacePrompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: "open /Volumes/Macintosh\\ HD/Users/jane and check /Volumes/Macintosh HD - Data/Users/jane/doc.md",
            register: .prose
        )
        #expect(escapedSpacePrompt.userPrompt.contains(#"TextBeforeCursor: "open ⟨redacted:path⟩ and check ⟨redacted:path⟩""#))
        #expect(!escapedSpacePrompt.combinedPrompt.contains("Macintosh"))
        #expect(!escapedSpacePrompt.combinedPrompt.contains("jane"))

        // 3. Prompt scrubbing: does NOT over-capture across prose between /Volumes/foo and /Users/jane.
        let prosePrompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: "check /Volumes/foo and then /Users/jane",
            register: .prose
        )
        #expect(prosePrompt.userPrompt.contains(#"TextBeforeCursor: "check /Volumes/foo and then ⟨redacted:path⟩""#))
        #expect(!prosePrompt.combinedPrompt.contains("/Users/jane"))

        // 4. Prompt scrubbing: HTTPS URL containing /Users/jane is NOT falsely redacted.
        let urlPrompt = CloudPausePromptBuilder.build(
            requestKind: .pauseEscalation,
            textBeforeCursor: "visit https://example.com/Users/jane",
            register: .prose
        )
        #expect(urlPrompt.userPrompt.contains(#"TextBeforeCursor: "visit https://example.com/Users/jane""#))
        #expect(!urlPrompt.userPrompt.contains("\u{27E8}redacted:path\u{27E9}"))

        // 5. Model output rejection: space-bearing and escaped-space /Volumes paths fail closed (`nil`).
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "see /Volumes/Macintosh HD/Users/jane/notes.txt",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "/Volumes/Macintosh\\ HD/Users/jane",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "open /Volumes/Macintosh\\ HD/Users/jane/notes.txt next",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )

        // 6. Model output acceptance: HTTPS URL containing /Users/jane is NOT falsely rejected.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "visit https://example.com/Users/jane",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "visit https://example.com/Users/jane"
        )
    }

    @Test("Handles whitespace-only typed deltas without double space and mid-word continuations without bogus spaces")
    func whitespaceDeltaAndMidWordContinuations() {
        // Whitespace-only delta (" " and "  ") must consume leading space instead of emitting double space.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: " on Thursday",
                textBeforeCursor: "Let's meet ",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "Let's meet"
            ) == "on Thursday"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: " on Thursday",
                textBeforeCursor: "Let's meet  ",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "Let's meet"
            ) == "on Thursday"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "See you Thursday",
                textBeforeCursor: "Sounds good. ",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "Sounds good."
            ) == "See you Thursday"
        )

        // Mid-word continuation must NOT inject a bogus space.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "row at noon",
                textBeforeCursor: "tomor",
                isEmptyCursor: false
            ) == "row at noon"
        )

        // Explicit model-emitted leading space is preserved when cursor has no trailing space.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: " on Thursday",
                textBeforeCursor: "Let's meet",
                isEmptyCursor: false
            ) == " on Thursday"
        )

        // Sentence punctuation boundary adds space if model omitted it.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "See you Thursday",
                textBeforeCursor: "Sounds good.",
                isEmptyCursor: false
            ) == " See you Thursday"
        )

        // Leading-whitespace disagreement in speculative prefix slicing must return nil.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "row at noon",
                textBeforeCursor: "tomor ",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "tomor"
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: " tomorrow",
                textBeforeCursor: "see yout",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "see you"
            ) == nil
        )
        // Matching leading whitespace + partial word still slices cleanly.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: " tomorrow",
                textBeforeCursor: "see you t",
                isEmptyCursor: false,
                baselineTextBeforeCursor: "see you"
            ) == "omorrow"
        )
    }

    @Test("Preserves balanced internal quotes, word-boundary refusal detection, and drops unterminated <think> blocks")
    func quotesRefusalWordBoundariesAndUnterminatedThink() {
        // Outer wrapper quotes ARE stripped.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "\"sounds good\"",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "sounds good"
        )
        // Balanced internal quotes are NEVER stripped.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "said \"hello\"",
                textBeforeCursor: "He ",
                isEmptyCursor: false
            ) == "said \"hello\""
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "I'll say \"yes\"",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "I'll say \"yes\""
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "\"hello\" and \"world\"",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "\"hello\" and \"world\""
        )

        // Refusal markers require word boundaries: "has an airy room" must NOT be rejected.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "has an airy room upstairs",
                textBeforeCursor: "The house ",
                isEmptyCursor: false
            ) == "has an airy room upstairs"
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "As an AI language model I cannot continue",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )

        // Unterminated <think> drops everything from <think> to end of output.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "<think>The user is writing about Thursday afternoon",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "<THINK>truncated multiline\nchain of thought",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == nil
        )
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Sure thing<think>maybe add a time",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "Sure thing"
        )

        // Full 2-sentence empty-cursor replies up to 240 chars survive intact (even past the 180-char pause cap).
        let longTwoSentenceReply = "Staging Redis moved to port 6380 in us-west after the cluster migration yesterday. Let's hold the production release until Tuesday morning after QA finishes—Dana already updated the deploy checklist."
        #expect(longTwoSentenceReply.count > CloudPausePromptBuilder.maxCleanedOutputCharacters)
        #expect(longTwoSentenceReply.count <= CloudPausePromptBuilder.maxEmptyCursorOutputCharacters)
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: longTwoSentenceReply,
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == longTwoSentenceReply
        )

        // Two clean lines ending with sentence punctuation join cleanly for empty-cursor replies.
        #expect(
            CloudPausePromptBuilder.cleanAndSliceCloudOutput(
                raw: "Staging Redis moved to port 6380 in us-west.\nLet's hold the release until Tuesday morning.",
                textBeforeCursor: "",
                isEmptyCursor: true
            ) == "Staging Redis moved to port 6380 in us-west. Let's hold the release until Tuesday morning."
        )
    }
}
