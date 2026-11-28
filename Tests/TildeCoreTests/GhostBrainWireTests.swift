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
