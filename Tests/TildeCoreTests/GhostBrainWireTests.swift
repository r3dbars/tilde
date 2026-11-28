import Foundation
import Testing
@testable import TildeCore

@Suite("Ghost brain wire")
struct GhostBrainWireTests {
    @Test("Request carries an explicit version")
    func requestVersion() throws {
        let request = GhostBrainRequest(context: "hello ", app: "com.apple.TextEdit")
        let decoded = try JSONDecoder().decode(
            GhostBrainRequest.self,
            from: JSONEncoder().encode(request)
        )
        #expect(decoded == request)
        #expect(decoded.v == 1)
        #expect(decoded.supportsStreamingResponses)
    }

    @Test("Completion requests carry the exact field session across the wire")
    func completionCarriesFieldSession() throws {
        let session = UUID().uuidString
        let request = GhostBrainRequest(
            context: "hello ",
            app: "com.google.Chrome",
            fieldSessionIdentifier: session
        )
        let decoded = try JSONDecoder().decode(
            GhostBrainRequest.self,
            from: JSONEncoder().encode(request)
        )
        #expect(decoded.fieldSessionIdentifier == session)
        #expect(decoded == request)
    }

    @Test("Requests without the stream flag remain final-only")
    func legacyRequestIsFinalOnly() throws {
        let current = GhostBrainRequest(context: "hello ", app: "com.apple.TextEdit")
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any]
        )
        object.removeValue(forKey: "streamResponses")
        let legacy = try JSONDecoder().decode(
            GhostBrainRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(legacy.v == GhostBrainRequest.version)
        #expect(!legacy.supportsStreamingResponses)
    }

    @Test("Streamed response lines carry a terminal marker")
    func streamedResponseMarker() throws {
        let partial = GhostBrainResponse.partial(" world")
        let decodedPartial = try JSONDecoder().decode(
            GhostBrainResponse.self,
            from: JSONEncoder().encode(partial)
        )
        #expect(decodedPartial.final == false)
        #expect(decodedPartial.suggestion == " world")

        let final = GhostBrainResponse.suggestion(" world again")
        let decodedFinal = try JSONDecoder().decode(
            GhostBrainResponse.self,
            from: JSONEncoder().encode(final)
        )
        #expect(decodedFinal.final)
        // Lines from a pre-stream app have no marker and are terminal.
        #expect(GhostBrainResponse.decode(Data(#"{"outcome":"silence"}"#.utf8)).final)
    }

    @Test("Responses carry the generator's register and the candidate's source as a receipt")
    func responseReceipt() throws {
        let final = GhostBrainResponse.suggestion("world", register: .chat, source: .basePersonalAgreement)
        let decodedFinal = try JSONDecoder().decode(GhostBrainResponse.self, from: JSONEncoder().encode(final))
        #expect(decodedFinal.register == "chat")
        #expect(decodedFinal.source == "base-personal-agreement")
        #expect(decodedFinal.final)

        // A partial precedes arbitration and can only be the base model's.
        let partial = GhostBrainResponse.partial("wor", register: .email)
        let decodedPartial = try JSONDecoder().decode(GhostBrainResponse.self, from: JSONEncoder().encode(partial))
        #expect(decodedPartial.register == "email")
        #expect(decodedPartial.source == "base-model")
        #expect(!decodedPartial.final)

        // A pre-receipt app sends neither field; nothing is invented.
        let legacy = GhostBrainResponse.decode(Data(#"{"outcome":"suggestion","suggestion":"x"}"#.utf8))
        #expect(legacy.register == nil)
        #expect(legacy.source == nil)
        #expect(GhostBrainResponse.partial("x").source == nil)
    }

    @Test("Screen Memory field events carry lifecycle only, never text")
    func screenMemoryLifecycleRequest() throws {
        let event = ScreenMemoryInputEvent(
            kind: .typingPaused,
            sessionIdentifier: UUID().uuidString
        )
        let request = GhostBrainRequest(screenMemoryEvent: event)
        let decoded = try JSONDecoder().decode(
            GhostBrainRequest.self,
            from: JSONEncoder().encode(request)
        )
        #expect(decoded == request)
        #expect(decoded.context.isEmpty)
        #expect(decoded.app == nil)
        #expect(decoded.personalHistoryEvents == nil)
        #expect(decoded.screenMemoryEvent == event)
    }

    @Test("Silence and failure are distinct from a suggestion")
    func outcomesAreDistinct() throws {
        let outcomes: [GhostBrainResponse] = [
            .suggestion("next words"), .silence, .unavailable, .error, .timeout, .invalidRequest,
            .recorded,
        ]
        for outcome in outcomes {
            let decoded = try JSONDecoder().decode(
                GhostBrainResponse.self,
                from: JSONEncoder().encode(outcome)
            )
            #expect(decoded == outcome)
        }
        #expect(GhostBrainResponse.suggestion("") == .silence)
        #expect(GhostBrainResponse.silence != .unavailable)
        #expect(GhostBrainResponse.decode(Data("not-json".utf8)) == .error)
    }
}

extension GhostBrainWireTests {
    @Test("An instructed reply carries its instruction across the wire and never streams")
    func instructedReplyRoundTrip() throws {
        let request = GhostBrainRequest(
            context: "Hey Maya, ",
            app: "com.apple.MobileSMS",
            opportunityID: UUID().uuidString,
            requestKind: .instructedReply,
            instruction: "say thursday works"
        )
        let decoded = try JSONDecoder().decode(GhostBrainRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(decoded.instruction == "say thursday works")
        #expect(decoded.effectiveKind == .instructedReply)
        #expect(!decoded.supportsStreamingResponses)
        #expect(decoded.hasValidInstructionForKind)
        #expect(GhostBrainRequestKind.instructedReply.rawValue == "instructed-reply")
    }

    @Test("An instruction is valid only on instructed replies, non-blank and bounded")
    func instructionValidity() {
        func request(_ kind: GhostBrainRequestKind?, _ instruction: String?) -> GhostBrainRequest {
            GhostBrainRequest(context: "", app: "com.apple.MobileSMS", requestKind: kind, instruction: instruction)
        }
        #expect(request(.instructedReply, "ok").hasValidInstructionForKind)
        #expect(request(.instructedReply, String(repeating: "a", count: GhostBrainRequest.maximumInstructionCharacters)).hasValidInstructionForKind)
        #expect(!request(.instructedReply, String(repeating: "a", count: GhostBrainRequest.maximumInstructionCharacters + 1)).hasValidInstructionForKind)
        #expect(!request(.instructedReply, nil).hasValidInstructionForKind)
        #expect(!request(.instructedReply, " \n ").hasValidInstructionForKind)
        for kind in [nil, GhostBrainRequestKind.standard, .emptyCursor, .pauseEscalation] {
            #expect(request(kind, nil).hasValidInstructionForKind)
            #expect(!request(kind, "ok").hasValidInstructionForKind)
        }
        #expect(GhostBrainRequest(personalHistoryEvents: []).instruction == nil)
    }

    @Test("Requests from an older keyboard decode with no instruction")
    func legacyRequestHasNoInstruction() throws {
        let legacy = #"{"v":1,"context":"hello ","app":"com.apple.TextEdit","requestKind":"pause-escalation"}"#
        let decoded = try JSONDecoder().decode(GhostBrainRequest.self, from: Data(legacy.utf8))
        #expect(decoded.instruction == nil)
        #expect(decoded.hasValidInstructionForKind)
    }

    @Test("Instructed-reply draft cap keeps multibyte requests under maximumWireBytes and trims at a word boundary")
    func fittedInstructedReplyDraftMultibyteCap() throws {
        let app = "com.apple.MobileSMS"
        let session = UUID().uuidString
        let replyID = UUID().uuidString

        // Short draft passes through untouched.
        let short = GhostBrainRequest.fittedInstructedReplyDraft(
            "Hey Maya, ",
            instruction: "say thursday works",
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: replyID
        )
        #expect(short == "Hey Maya, ")

        // Heavy multibyte draft (multi-scalar family emoji = 25 UTF-8 bytes per
        // Character) + multibyte instruction: raw JSON exceeds 16 KiB even
        // though character count <= 3,000.
        let word = "👨‍👩‍👧‍👦計画 " // 4 Characters, 32 UTF-8 bytes per word
        let heavyDraft = String(repeating: word, count: 600) + "tailnote "
        #expect(heavyDraft.count <= GhostBrainRequest.maximumContextCharacters)
        let heavyInstruction = String(repeating: "返信テスト🌟", count: 140)
        #expect(heavyInstruction.count <= GhostBrainRequest.maximumInstructionCharacters)

        let rawRequest = GhostBrainRequest(
            context: heavyDraft,
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: replyID,
            requestKind: .instructedReply,
            instruction: heavyInstruction
        )
        let rawBytes = try JSONEncoder().encode(rawRequest).count + 1
        #expect(rawBytes > GhostBrainRequest.maximumWireBytes)

        let fitted = GhostBrainRequest.fittedInstructedReplyDraft(
            heavyDraft,
            instruction: heavyInstruction,
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: replyID
        )
        #expect(!fitted.isEmpty)
        #expect(fitted.hasSuffix("tailnote "))
        // Trimmed from the front at a word boundary (starts with full word, never mid-word).
        #expect(fitted.hasPrefix(word) || fitted == "tailnote ")
        #expect(fitted.count <= GhostBrainRequest.maximumContextCharacters)

        let fittedRequest = GhostBrainRequest(
            context: fitted,
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: replyID,
            requestKind: .instructedReply,
            instruction: heavyInstruction
        )
        let fittedBytes = try JSONEncoder().encode(fittedRequest).count + 1
        #expect(fittedBytes <= GhostBrainRequest.maximumWireBytes)

        // Unspaced multibyte draft (continuous multi-scalar emoji) still trims cleanly without going empty.
        let unspaced = String(repeating: "👨‍👩‍👧‍👦", count: 800)
        let fittedUnspaced = GhostBrainRequest.fittedInstructedReplyDraft(
            unspaced,
            instruction: heavyInstruction,
            app: app,
            fieldSessionIdentifier: session,
            opportunityID: replyID
        )
        #expect(!fittedUnspaced.isEmpty)
        #expect(unspaced.hasSuffix(fittedUnspaced))
        let unspacedBytes = try JSONEncoder().encode(
            GhostBrainRequest(
                context: fittedUnspaced,
                app: app,
                fieldSessionIdentifier: session,
                opportunityID: replyID,
                requestKind: .instructedReply,
                instruction: heavyInstruction
            )
        ).count + 1
        #expect(unspacedBytes <= GhostBrainRequest.maximumWireBytes)
    }
}

/// The `@@` feel's wire additions: steering (`refineText`), the text-free
/// lifecycle event, two takes (`alternates`), progress lines, and the sounds
/// stamp. All optional and backward-compatible in both directions.
@Suite("Ghost brain wire: @@ feel")
struct GhostBrainWireInstructedReplyFeelTests {
    private let app = "com.apple.MobileSMS"

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test("refineText round-trips and is valid only on a non-blank, bounded instructed reply")
    func refineTextValidity() throws {
        let refine = GhostBrainRequest(
            context: "Hey Maya, ",
            app: app,
            requestKind: .instructedReply,
            instruction: "shorter",
            refineText: "Thursday works, but I'll be a little late."
        )
        let decoded = try roundTrip(refine)
        #expect(decoded == refine)
        #expect(decoded.refineText == "Thursday works, but I'll be a little late.")
        #expect(decoded.hasValidRefineTextForKind)
        #expect(decoded.hasValidInstructionForKind)

        let fresh = GhostBrainRequest(context: "", app: app, requestKind: .instructedReply, instruction: "say yes")
        #expect(fresh.refineText == nil)
        #expect(fresh.hasValidRefineTextForKind)

        let blank = GhostBrainRequest(
            context: "", app: app, requestKind: .instructedReply, instruction: "shorter", refineText: "  \n"
        )
        #expect(!blank.hasValidRefineTextForKind)
        let bounded = GhostBrainRequest(
            context: "", app: app, requestKind: .instructedReply, instruction: "shorter",
            refineText: String(repeating: "a", count: GhostBrainRequest.maximumRefineCharacters)
        )
        #expect(bounded.hasValidRefineTextForKind)
        let long = GhostBrainRequest(
            context: "", app: app, requestKind: .instructedReply, instruction: "shorter",
            refineText: String(repeating: "a", count: GhostBrainRequest.maximumRefineCharacters + 1)
        )
        #expect(!long.hasValidRefineTextForKind)
        for kind in [GhostBrainRequestKind.standard, .emptyCursor, .pauseEscalation] {
            let other = GhostBrainRequest(context: "hi ", app: app, requestKind: kind, refineText: "hello")
            #expect(!other.hasValidRefineTextForKind, "\(kind)")
        }
        // An older peer's request has no refineText at all.
        let legacy = try JSONDecoder().decode(
            GhostBrainRequest.self,
            from: Data(#"{"v":1,"context":"","app":"com.apple.MobileSMS","requestKind":"instructed-reply","instruction":"say yes"}"#.utf8)
        )
        #expect(legacy.refineText == nil)
        #expect(legacy.instructedReplyEvent == nil)
    }

    @Test("An instructed reply streams only when the caller opts in; standard defaults are unchanged")
    func instructedReplyStreamingOptIn() {
        #expect(GhostBrainRequest(context: "hi ", app: app).supportsStreamingResponses)
        #expect(!GhostBrainRequest(context: "", app: app, requestKind: .instructedReply, instruction: "x").supportsStreamingResponses)
        #expect(GhostBrainRequest(
            context: "", app: app, requestKind: .instructedReply, instruction: "x", streamResponses: true
        ).supportsStreamingResponses)
        #expect(!GhostBrainRequest(context: "", app: app, requestKind: .emptyCursor).supportsStreamingResponses)
    }

    @Test("The fitted draft leaves room for refineText and the stream flag")
    func fittedDraftCountsRefineText() throws {
        let refine = String(repeating: "👍🏽", count: GhostBrainRequest.maximumRefineCharacters)
        let instruction = String(repeating: "😀", count: GhostBrainRequest.maximumInstructionCharacters)
        let draft = String(repeating: "😀 ", count: 1_500)
        let fitted = GhostBrainRequest.fittedInstructedReplyDraft(
            draft,
            instruction: instruction,
            app: app,
            fieldSessionIdentifier: UUID().uuidString,
            opportunityID: UUID().uuidString,
            refineText: refine,
            streamResponses: true
        )
        let withoutRefine = GhostBrainRequest.fittedInstructedReplyDraft(
            draft,
            instruction: instruction,
            app: app,
            fieldSessionIdentifier: UUID().uuidString,
            opportunityID: UUID().uuidString
        )
        #expect(fitted.count < withoutRefine.count)
        #expect(draft.hasSuffix(fitted))
        let request = GhostBrainRequest(
            context: fitted,
            app: app,
            fieldSessionIdentifier: UUID().uuidString,
            opportunityID: UUID().uuidString,
            requestKind: .instructedReply,
            instruction: instruction,
            refineText: refine,
            streamResponses: true
        )
        #expect(try JSONEncoder().encode(request).count + 1 <= GhostBrainRequest.maximumWireBytes)
    }

    @Test("Instructed-reply events are text-free, round-trip, and validate their shape")
    func instructedReplyEventValidity() throws {
        let sent = InstructedReplyEvent(kind: .sent)
        let failed = InstructedReplyEvent(kind: .failed, reason: .replacementIgnored, elapsedMilliseconds: 4_200)
        for event in [sent, failed] {
            let request = GhostBrainRequest(instructedReplyEvent: event)
            let decoded = try roundTrip(request)
            #expect(decoded == request)
            #expect(decoded.instructedReplyEvent == event)
            #expect(decoded.context.isEmpty)
            #expect(decoded.app == nil)
            #expect(decoded.instruction == nil)
            #expect(decoded.refineText == nil)
            #expect(decoded.streamResponses == nil)
            #expect(event.isValid)
        }
        let json = String(decoding: try JSONEncoder().encode(failed), as: UTF8.self)
        #expect(json.contains("\"replacement-ignored\""))

        #expect(!InstructedReplyEvent(kind: .sent, reason: .timeout).isValid)
        #expect(!InstructedReplyEvent(kind: .sent, elapsedMilliseconds: 10).isValid)
        #expect(!InstructedReplyEvent(kind: .failed).isValid)
        #expect(InstructedReplyEvent(kind: .failed, reason: .lost).isValid)
        // The initializer clamps; a decoded out-of-range value is invalid.
        #expect(InstructedReplyEvent(kind: .failed, reason: .timeout, elapsedMilliseconds: 9_999_999)
            .elapsedMilliseconds == InstructedReplyEvent.maximumElapsedMilliseconds)
        let outOfRange = try JSONDecoder().decode(
            InstructedReplyEvent.self,
            from: Data(#"{"kind":"failed","reason":"timeout","elapsedMilliseconds":600001}"#.utf8)
        )
        #expect(!outOfRange.isValid)
        let negative = try JSONDecoder().decode(
            InstructedReplyEvent.self,
            from: Data(#"{"kind":"failed","reason":"timeout","elapsedMilliseconds":-1}"#.utf8)
        )
        #expect(!negative.isValid)
    }

    @Test("Progress lines are text-free, non-final, and carry a fixed token")
    func progressLines() throws {
        for step in InstructedReplyProgress.allCases {
            let line = GhostBrainResponse.progress(step, opportunityID: "id")
            let decoded = try roundTrip(line)
            #expect(decoded == line)
            #expect(decoded.outcome == .silence)
            #expect(decoded.suggestion == nil)
            #expect(!decoded.final)
            #expect(decoded.progress == step.rawValue)
            #expect(decoded.instructedReplyProgress == step)
            #expect(decoded.opportunityID == "id")
        }
        #expect(InstructedReplyProgress.reading.order < InstructedReplyProgress.notes.order)
        #expect(InstructedReplyProgress.notes.order < InstructedReplyProgress.drafting.order)
        // A token this keyboard does not know is no progress at all, and a
        // terminal or text-bearing line is never read as progress.
        let unknown = GhostBrainResponse.decode(Data(#"{"outcome":"silence","final":false,"progress":"pondering"}"#.utf8))
        #expect(unknown.instructedReplyProgress == nil)
        let terminal = GhostBrainResponse.decode(Data(#"{"outcome":"silence","final":true,"progress":"reading"}"#.utf8))
        #expect(terminal.instructedReplyProgress == nil)
    }

    @Test("Alternates round-trip on a terminal suggestion, bounded to one usable distinct take")
    func alternatesRoundTrip() throws {
        let line = GhostBrainResponse.suggestion(
            "Thursday works, I'll be late.",
            register: .chat,
            source: .cloudPause,
            alternates: ["Yes to Thursday! Running a bit behind though.", "A third take"]
        ).stamped(opportunityID: "id", reason: .shown, generated: true)
        #expect(line.alternates == ["Yes to Thursday! Running a bit behind though."])
        let decoded = try roundTrip(line)
        #expect(decoded == line)
        #expect(decoded.usableAlternate == "Yes to Thursday! Running a bit behind though.")

        #expect(GhostBrainResponse.suggestion("Hi", alternates: []).alternates == nil)
        #expect(GhostBrainResponse.suggestion("Hi").alternates == nil)
        #expect(GhostBrainResponse.suggestion("Hi", alternates: [" hi "]).usableAlternate == nil)
        #expect(GhostBrainResponse.suggestion("Hi", alternates: ["   "]).usableAlternate == nil)
        #expect(GhostBrainResponse.suggestion("Hi", alternates: ["Hey"]).withAlternates(nil).alternates == nil)
        // A malformed alternates field never costs the suggestion itself.
        let malformed = GhostBrainResponse.decode(Data(#"{"outcome":"suggestion","suggestion":"Hi","alternates":"oops","instructedReplySounds":"yes"}"#.utf8))
        #expect(malformed.suggestion == "Hi")
        #expect(malformed.alternates == nil)
        #expect(malformed.instructedReplySounds == nil)
    }

    @Test("Every stamping keeps the new fields, and the sounds stamp rides like cloudPauseEnabled")
    func stampingPreservesNewFields() throws {
        let configuration = TildeEffectiveConfiguration.resolve(
            build: .production, completionProfile: .production, modelIdentifier: "gemma-4-e2b-q4km"
        )
        let line = GhostBrainResponse.suggestion("Hi", alternates: ["Hey"])
            .stamped(opportunityID: "id", reason: .shown, generated: true, generatorMilliseconds: 12)
            .stamped(configuration: configuration, cloudPauseEnabled: true, replyLabEnabled: false, instructedReplySounds: true)
        #expect(line.alternates == ["Hey"])
        #expect(line.instructedReplySounds == true)
        #expect(line.cloudPauseEnabled == true)
        #expect(line.configurationDigest == configuration.digestSHA256)
        #expect(line.generatorMilliseconds == 12)
        // A later stamp without the flag keeps it.
        #expect(line.stamped(cloudPauseEnabled: true).instructedReplySounds == true)
        #expect(line.stamped(cloudPauseEnabled: false, instructedReplySounds: false).instructedReplySounds == false)
        let progress = GhostBrainResponse.progress(.drafting)
            .stamped(configuration: configuration, cloudPauseEnabled: true, instructedReplySounds: true)
        #expect(progress.progress == "drafting")
        #expect(!progress.final)
        #expect(progress.instructedReplySounds == true)
        let decoded = try roundTrip(line)
        #expect(decoded == line)
        // Absent from older apps: off.
        #expect(GhostBrainResponse.decode(Data(#"{"outcome":"recorded"}"#.utf8)).instructedReplySounds == nil)
    }
}
