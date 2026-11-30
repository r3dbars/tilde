import Foundation

/// Which suggestion tier a completion request asks the app to run.
/// Older input methods omit this field; `GhostBrainRequest.effectiveKind`
/// defaults absent values to `.standard` for full backward compatibility.
public enum GhostBrainRequestKind: String, Codable, Equatable, Sendable {
    case standard
    case emptyCursor = "empty-cursor"
    case pauseEscalation = "pause-escalation"
    /// The writer typed `@@ <instruction>` and pressed Return: an explicit,
    /// user-invoked Cloud Pause request to write the whole message. Only
    /// valid with a non-empty `GhostBrainRequest.instruction`.
    case instructedReply = "instructed-reply"
}

/// The only messages exchanged between Tilde and its input method.
/// Completion context remains memory-only. Personal History events are the
/// explicit local-persistence payload and are never sent off-device.
public struct GhostBrainRequest: Codable, Equatable, Sendable {
    public static let version = 1
    public static let maximumWireBytes = 16_384
    /// Bounds for `.instructedReply`: the instruction after `@@`, and the
    /// draft text already typed before it (sent as `context`).
    public static let maximumInstructionCharacters = 1_000
    public static let maximumContextCharacters = 3_000
    /// Bound for `.instructedReply`'s `refineText`: the previous fresh `@@`
    /// reply the writer is steering with a follow-up like `@@ shorter`.
    public static let maximumRefineCharacters = 1_000
    /// Bound for a spoken `@@` instruction (`instructionIsSpoken == true`):
    /// about five minutes of talking. Typed instructions keep
    /// `maximumInstructionCharacters`.
    public static let maximumSpokenInstructionCharacters = VoiceInstructionPolicy.maximumTranscriptCharacters

    public let v: Int
    public let context: String
    public let app: String?
    public let personalHistoryEvents: [PersonalHistoryEvent]?
    public let screenMemoryEvent: ScreenMemoryInputEvent?
    /// Capability negotiation keeps version-1 peers compatible in both
    /// directions. Older apps ignore this field; older input methods omit it
    /// and therefore receive only the terminal response from a newer app.
    public let streamResponses: Bool?
    /// The IMKit controller that owns this completion. The app combines it
    /// with the current PID/window number so context and response delivery
    /// can be bound to the exact field/window, not merely an app bundle.
    public let fieldSessionIdentifier: String?
    /// H01 block-randomization arm (`a` or `b`) for the input method's current
    /// typing session. Omitted — and therefore ignored by the app — unless the
    /// disabled-by-default Model Preview harness is on. Only the arm identity
    /// travels: the visible-word cap is looked up from `H01Arm` inside the
    /// app, so no wire value can set a length directly.
    public let experimentArm: String?
    /// Random identifier the keyboard minted for this opportunity. The app
    /// echoes it on every response line so a receipt can be matched to the
    /// opportunity it answers; it carries no meaning beyond identity.
    public let opportunityID: String?
    /// Tier selector for hybrid pause completion (`nil` means `.standard` so
    /// older peers remain 100% wire-compatible).
    public let requestKind: GhostBrainRequestKind?
    /// Owner-approved Reply Lab outcome for a served cloud reply (what the
    /// writer did with it). Local IPC only; the app drops it unless Reply
    /// Lab capture is on. `nil` for every other request.
    public let replyOutcomeEvent: ReplyOutcomeEvent?
    /// `.instructedReply` only: what the writer asked for after `@@`
    /// (memory-only; scrubbed by the app before any cloud prompt). Every
    /// other request kind must omit it.
    public let instruction: String?
    /// `.instructedReply` only: the previous fresh `@@` reply the writer is
    /// steering with a follow-up instruction (memory-only; scrubbed by the
    /// app with the instruction's scrub config before any cloud prompt).
    /// Every other request kind must omit it.
    public let refineText: String?
    /// Text-free `@@` lifecycle pulse for the menu bar (sent or failed, with
    /// a fixed reason token and a duration). Local IPC only; the app drops it
    /// unless Cloud Pause is on. `nil` for every other request.
    public let instructedReplyEvent: InstructedReplyEvent?
    /// `.instructedReply` only: `true` when `instruction` is an on-device
    /// transcript of the writer talking (the `@@` voice option) rather than
    /// typed text. It allows up to `maximumSpokenInstructionCharacters` and
    /// tells the prompt to take intent and facts, not wording. Every other
    /// request kind must omit it.
    public let instructionIsSpoken: Bool?
    /// `.instructedReply` only: `true` asks the app to start writing this
    /// reply ahead of the writer's send (while they pause typing or keep
    /// talking) and keep the result in memory; the app answers at once.
    /// The real request is served from it only when it matches exactly.
    /// Absent (never `false`) otherwise.
    public let speculative: Bool?
    /// The `@@` voice option's listen/finish control message. Local IPC only;
    /// carries no audio and no text. `nil` for every other request.
    public let voiceInstruction: VoiceInstructionCommand?
    /// Asks for the second take of an `@@` reply that landed with its first
    /// take while the second was still being written (`GhostBrainResponse
    /// .alternateTicket`). Local IPC only; every other field is empty.
    public let alternateTicket: String?

    public var supportsStreamingResponses: Bool { streamResponses == true }
    public var effectiveKind: GhostBrainRequestKind { requestKind ?? .standard }

    public init(
        context: String,
        app: String?,
        fieldSessionIdentifier: String? = nil,
        experimentArm: String? = nil,
        opportunityID: String? = nil,
        requestKind: GhostBrainRequestKind? = nil,
        instruction: String? = nil,
        refineText: String? = nil,
        streamResponses: Bool? = nil,
        instructionIsSpoken: Bool? = nil,
        speculative: Bool? = nil
    ) {
        self.v = Self.version
        self.context = context
        self.app = app
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = nil
        // Standard completions stream by default. Tier-2 kinds stay
        // final-only unless the caller opts in; an `.instructedReply` that
        // passes `streamResponses: true` receives text-free progress lines
        // before its terminal line.
        self.streamResponses = streamResponses ?? (requestKind == nil || requestKind == .standard)
        self.fieldSessionIdentifier = fieldSessionIdentifier
        self.experimentArm = experimentArm
        self.opportunityID = opportunityID
        self.requestKind = requestKind
        self.replyOutcomeEvent = nil
        self.instruction = instruction
        self.refineText = refineText
        self.instructedReplyEvent = nil
        self.instructionIsSpoken = instructionIsSpoken
        self.speculative = speculative
        self.voiceInstruction = nil
        self.alternateTicket = nil
    }

    /// The instruction bound for this request: spoken instructions get room
    /// for a few minutes of talking.
    public var maximumInstructionCharactersForRequest: Int {
        instructionIsSpoken == true ? Self.maximumSpokenInstructionCharacters : Self.maximumInstructionCharacters
    }

    /// Wire validity of the `instruction` field: present, non-blank, and at
    /// most `maximumInstructionCharacters` exactly when the request is an
    /// `.instructedReply`; absent for every other kind.
    public var hasValidInstructionForKind: Bool {
        guard effectiveKind == .instructedReply else {
            return instruction == nil && instructionIsSpoken == nil && speculative == nil
        }
        // `instructionIsSpoken` and `speculative` are either absent or
        // `true`; `false` is not a separate wire state.
        guard instructionIsSpoken != false,
              speculative != false,
              let instruction,
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              instruction.count <= maximumInstructionCharactersForRequest else {
            return false
        }
        return true
    }

    /// Wire validity of the `refineText` field: absent for every kind other
    /// than `.instructedReply`; when present, non-blank and at most
    /// `maximumRefineCharacters`.
    public var hasValidRefineTextForKind: Bool {
        guard let refineText else { return true }
        guard effectiveKind == .instructedReply,
              !refineText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              refineText.count <= Self.maximumRefineCharacters else {
            return false
        }
        return true
    }

    /// Caps the draft context sent with an `.instructedReply` so both the
    /// character limit (`maximumContextCharacters`) and the JSON wire frame
    /// (`maximumWireBytes`, including the trailing newline) stay within bounds
    /// even for multibyte text. Trims from the front at a word boundary when
    /// one exists in the remaining suffix. `refineText` (a steering
    /// follow-up's previous reply) and `streamResponses` are counted in the
    /// frame exactly as they will be sent, so the draft gives way first.
    public static func fittedInstructedReplyDraft(
        _ draft: String,
        instruction: String,
        app: String?,
        fieldSessionIdentifier: String? = nil,
        opportunityID: String? = nil,
        refineText: String? = nil,
        streamResponses: Bool? = nil,
        instructionIsSpoken: Bool? = nil
    ) -> String {
        func fits(_ candidate: String) -> Bool {
            guard candidate.count <= maximumContextCharacters else { return false }
            let request = GhostBrainRequest(
                context: candidate,
                app: app,
                fieldSessionIdentifier: fieldSessionIdentifier,
                opportunityID: opportunityID,
                requestKind: .instructedReply,
                instruction: instruction,
                refineText: refineText,
                streamResponses: streamResponses,
                instructionIsSpoken: instructionIsSpoken,
                // Always counted, so a speculative request and the real one
                // fit the draft identically and can match.
                speculative: true
            )
            guard let data = try? JSONEncoder().encode(request) else { return false }
            return data.count + 1 <= maximumWireBytes
        }

        if fits(draft) { return draft }
        guard !draft.isEmpty, fits("") else { return "" }

        let chars = Array(draft)
        var lo = max(0, chars.count - maximumContextCharacters)
        var hi = chars.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if fits(String(chars[mid...])) {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        guard lo < chars.count else { return "" }

        var start = lo
        if start > 0 {
            if chars[start - 1].isWhitespace || chars[start].isWhitespace {
                while start < chars.count, chars[start].isWhitespace {
                    start += 1
                }
            } else if let wsIndex = chars[start...].firstIndex(where: { $0.isWhitespace }) {
                var afterWS = wsIndex
                while afterWS < chars.count, chars[afterWS].isWhitespace {
                    afterWS += 1
                }
                if afterWS < chars.count {
                    start = afterWS
                }
            }
        }
        return start < chars.count ? String(chars[start...]) : String(chars[lo...])
    }

    public init(personalHistoryEvents: [PersonalHistoryEvent]) {
        self.v = Self.version
        self.context = ""
        self.app = nil
        self.personalHistoryEvents = personalHistoryEvents
        self.screenMemoryEvent = nil
        self.streamResponses = nil
        self.fieldSessionIdentifier = nil
        self.experimentArm = nil
        self.opportunityID = nil
        self.requestKind = nil
        self.replyOutcomeEvent = nil
        self.instruction = nil
        self.refineText = nil
        self.instructedReplyEvent = nil
        self.instructionIsSpoken = nil
        self.speculative = nil
        self.voiceInstruction = nil
        self.alternateTicket = nil
    }

    public init(replyOutcomeEvent: ReplyOutcomeEvent) {
        self.v = Self.version
        self.context = ""
        self.app = nil
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = nil
        self.streamResponses = nil
        self.fieldSessionIdentifier = nil
        self.experimentArm = nil
        self.opportunityID = nil
        self.requestKind = nil
        self.replyOutcomeEvent = replyOutcomeEvent
        self.instruction = nil
        self.refineText = nil
        self.instructedReplyEvent = nil
        self.instructionIsSpoken = nil
        self.speculative = nil
        self.voiceInstruction = nil
        self.alternateTicket = nil
    }

    public init(instructedReplyEvent: InstructedReplyEvent) {
        self.v = Self.version
        self.context = ""
        self.app = nil
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = nil
        self.streamResponses = nil
        self.fieldSessionIdentifier = nil
        self.experimentArm = nil
        self.opportunityID = nil
        self.requestKind = nil
        self.replyOutcomeEvent = nil
        self.instruction = nil
        self.refineText = nil
        self.instructedReplyEvent = instructedReplyEvent
        self.instructionIsSpoken = nil
        self.speculative = nil
        self.voiceInstruction = nil
        self.alternateTicket = nil
    }

    public init(screenMemoryEvent: ScreenMemoryInputEvent) {
        self.v = Self.version
        self.context = ""
        self.app = nil
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = screenMemoryEvent
        self.streamResponses = nil
        self.fieldSessionIdentifier = nil
        self.experimentArm = nil
        self.opportunityID = nil
        self.requestKind = nil
        self.replyOutcomeEvent = nil
        self.instruction = nil
        self.refineText = nil
        self.instructedReplyEvent = nil
        self.instructionIsSpoken = nil
        self.speculative = nil
        self.voiceInstruction = nil
        self.alternateTicket = nil
    }

    /// The `@@` voice option's control message. `app` is the host the
    /// writer is talking into (checked against the excluded apps on
    /// `.listen`); `.finish` carries none.
    public init(voiceInstruction: VoiceInstructionCommand, app: String? = nil) {
        self.v = Self.version
        self.context = ""
        self.app = voiceInstruction.action == .listen ? app : nil
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = nil
        self.streamResponses = voiceInstruction.action == .listen ? true : nil
        self.fieldSessionIdentifier = nil
        self.experimentArm = nil
        self.opportunityID = nil
        self.requestKind = nil
        self.replyOutcomeEvent = nil
        self.instruction = nil
        self.refineText = nil
        self.instructedReplyEvent = nil
        self.instructionIsSpoken = nil
        self.speculative = nil
        self.voiceInstruction = voiceInstruction
        self.alternateTicket = nil
    }

    /// The second take of a landed `@@` reply, by its ticket.
    public init(alternateTicket: String) {
        self.v = Self.version
        self.context = ""
        self.app = nil
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = nil
        self.streamResponses = nil
        self.fieldSessionIdentifier = nil
        self.experimentArm = nil
        self.opportunityID = nil
        self.requestKind = nil
        self.replyOutcomeEvent = nil
        self.instruction = nil
        self.refineText = nil
        self.instructedReplyEvent = nil
        self.instructionIsSpoken = nil
        self.speculative = nil
        self.voiceInstruction = nil
        self.alternateTicket = alternateTicket
    }
}

/// The `@@` voice option's control message from the input method to the
/// app. `.listen` opens one streaming connection: the app turns the
/// microphone on, transcribes on-device, and answers with non-final
/// listening lines and one terminal transcript line. `.finish` (a separate,
/// one-shot connection naming the same session) asks the app to stop
/// listening and send what it heard. Closing the `.listen` connection
/// cancels: the microphone stops and nothing is kept.
public struct VoiceInstructionCommand: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case listen
        case finish
    }

    public let action: Action
    /// Random UUID the keyboard minted for this listening session.
    public let sessionID: String
    /// `.listen` only: the text before the `@@` exactly as the keyboard will
    /// send it as the reply's draft once the transcript arrives. Present
    /// (even empty) asks the app to start writing that same reply the
    /// moment the transcript is final, so the keyboard's request is served
    /// from it; absent means the keyboard will not ask for a plain reply
    /// (a steering follow-up) and nothing is written ahead. Memory only.
    public let replyDraft: String?
    /// `.listen` with `replyDraft` only: the field the reply is for.
    public let fieldSessionIdentifier: String?

    public init(
        action: Action,
        sessionID: String,
        replyDraft: String? = nil,
        fieldSessionIdentifier: String? = nil
    ) {
        self.action = action
        self.sessionID = sessionID
        self.replyDraft = action == .listen ? replyDraft : nil
        self.fieldSessionIdentifier = action == .listen && replyDraft != nil ? fieldSessionIdentifier : nil
    }

    public var isValid: Bool {
        guard UUID(uuidString: sessionID) != nil else { return false }
        guard let replyDraft else { return fieldSessionIdentifier == nil }
        return action == .listen
            && replyDraft.count <= GhostBrainRequest.maximumContextCharacters
            && (fieldSessionIdentifier.map { UUID(uuidString: $0) != nil } ?? true)
    }
}

/// Fixed bounds for the `@@` voice option, shared by the app and the input
/// method.
public enum VoiceInstructionPolicy {
    /// A safety net, not a budget: listening stops on its own after five
    /// minutes and sends what it heard.
    public static let maximumListeningMilliseconds = 300_000
    /// The input method shows a countdown in the last 30 seconds.
    public static let countdownMilliseconds = 30_000
    /// About five minutes of talking.
    public static let maximumTranscriptCharacters = 6_000
    /// The terminal transcript line must fit the input method's 8 KB line,
    /// so a long multibyte transcript keeps its first 7,000 UTF-8 bytes.
    public static let maximumTranscriptUTF8Bytes = 7_000
    /// Live listening lines carry everything heard so far, up to this many
    /// UTF-8 bytes (about five minutes of talking), leaving room in the
    /// 8 KB line for the dot strip and stamps; past it, the newest words.
    public static let maximumLiveTextUTF8Bytes = 6_000
    /// The most levels a listening line may carry (older keyboards drew a
    /// scrolling history this wide).
    public static let levelColumns = 28
    /// The dot strip's speech bands, low to high: the app sends one level
    /// per band, already smoothed, on every listening line.
    public static let levelBands = 5
    /// Levels run 0 (silence) through 8 (loud).
    public static let maximumLevel = 8

    /// `levels` when it is a dot strip this keyboard can draw; `nil`
    /// otherwise, so a malformed strip never costs the listening line.
    public static func validLevels(_ levels: [Int]?) -> [Int]? {
        guard let levels, levels.count <= levelColumns,
              levels.allSatisfy({ (0...maximumLevel).contains($0) }) else { return nil }
        return levels
    }

    /// Quieter than this is the room, not the writer: level 0.
    public static let levelFloorDecibels: Float = -55
    /// Ordinary speech at laptop distance reaches the top (level 8) here.
    public static let levelCeilingDecibels: Float = -30

    /// One microphone RMS level (0...1) as a dot-strip level: the room is
    /// 0, ordinary speech fills most of the strip, raised speech tops it.
    public static func level(forRMS rms: Float) -> Int {
        Int((levelFraction(forRMS: rms) * Float(maximumLevel)).rounded())
    }

    /// The same scale as a fraction, 0...1, before rounding.
    public static func levelFraction(forRMS rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        let fraction = (decibels - levelFloorDecibels) / (levelCeilingDecibels - levelFloorDecibels)
        return min(1, max(0, fraction))
    }

    /// Why listening ended without a transcript. Fixed tokens.
    public enum StopReason: String, Codable, Sendable, CaseIterable {
        /// The voice option or Cloud Pause is off.
        case off
        /// Secure Input is on, or the app is excluded.
        case blocked
        /// Microphone access was denied or is restricted.
        case microphoneDenied = "microphone-denied"
        /// On-device speech recognition is unavailable for this language.
        case speechUnavailable = "speech-unavailable"
        /// Another listening session is already running.
        case busy
        /// Listening ended with nothing heard.
        case noSpeech = "no-speech"
        /// The audio engine or recognizer failed.
        case failed
    }

    /// `text` bounded to `maximumTranscriptCharacters` and
    /// `maximumTranscriptUTF8Bytes`, keeping its beginning and never
    /// splitting a character.
    public static func boundedTranscript(_ text: String) -> String {
        var bounded = String(text.prefix(maximumTranscriptCharacters))
        while bounded.utf8.count > maximumTranscriptUTF8Bytes {
            bounded.removeLast()
        }
        return bounded
    }

    /// Everything heard so far, for the live listening line: the whole
    /// transcript while it fits `maximumLiveTextUTF8Bytes`, else its newest
    /// part after a leading ellipsis, starting at a word boundary.
    public static func liveText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count > maximumLiveTextUTF8Bytes else { return trimmed }
        var tail = Substring(trimmed)
        while tail.utf8.count > maximumLiveTextUTF8Bytes - 3 {
            tail = tail.dropFirst()
        }
        if let space = tail.firstIndex(where: { $0.isWhitespace }) {
            let afterSpace = tail[tail.index(after: space)...]
            if !afterSpace.isEmpty { tail = afterSpace }
        }
        return "…" + tail
    }
}

/// What became of one `@@` instructed reply, as a text-free pulse from the
/// input method to the app's menu bar: `.sent` when the finished message
/// replaced the command, `.failed` with a fixed reason token otherwise.
/// Carries no message, instruction, or draft text, and the app writes none
/// of it to disk.
public struct InstructedReplyEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case sent
        case failed
        /// A reply landed in the field: carries only how long the writer
        /// waited (the speed scoreboard). No text, ever.
        case landed
        /// A listening session ended: carries only how the drawn voice
        /// meter fared in that app (`meter`). No text, ever.
        case meter
    }

    public enum Reason: String, Codable, Sendable {
        case timeout
        case declined
        case unreachable
        case lost
        case replacementIgnored = "replacement-ignored"
    }

    public static let maximumElapsedMilliseconds = 600_000

    public let kind: Kind
    /// `.failed` only (required there): why nothing was inserted.
    public let reason: Reason?
    /// `.failed` only (optional): how long the writer waited, in
    /// 0...`maximumElapsedMilliseconds`.
    public let elapsedMilliseconds: Int?
    /// `.landed` only: from the writer's send (Return, or letting go of a
    /// held Space) to the first character of the reply on screen.
    public let firstVisibleMilliseconds: Int?
    /// `.landed` only: from the send to the reply landing as real text.
    public let landedMilliseconds: Int?
    /// `.landed` only: whether the instruction was spoken.
    public let spoken: Bool?
    /// `.landed`, spoken only: from letting go of Space (or Return) to the
    /// transcript arriving and the reply starting — what the voice step
    /// adds. `landedMilliseconds` already runs from that same release.
    public let voiceMilliseconds: Int?
    /// `.meter` only (required there): the session's meter report.
    public let meter: VoiceMeterReport?

    public init(
        kind: Kind,
        reason: Reason? = nil,
        elapsedMilliseconds: Int? = nil,
        firstVisibleMilliseconds: Int? = nil,
        landedMilliseconds: Int? = nil,
        spoken: Bool? = nil,
        voiceMilliseconds: Int? = nil,
        meter: VoiceMeterReport? = nil
    ) {
        let clamp: (Int) -> Int = { min(max(0, $0), Self.maximumElapsedMilliseconds) }
        self.kind = kind
        self.reason = reason
        self.elapsedMilliseconds = elapsedMilliseconds.map(clamp)
        self.firstVisibleMilliseconds = firstVisibleMilliseconds.map(clamp)
        self.landedMilliseconds = landedMilliseconds.map(clamp)
        self.spoken = spoken
        self.voiceMilliseconds = voiceMilliseconds.map(clamp)
        self.meter = meter
    }

    /// The speed scoreboard line for one landed reply.
    public static func landed(
        firstVisibleMilliseconds: Int,
        landedMilliseconds: Int,
        spoken: Bool,
        voiceMilliseconds: Int? = nil
    ) -> Self {
        Self(
            kind: .landed,
            firstVisibleMilliseconds: firstVisibleMilliseconds,
            landedMilliseconds: max(firstVisibleMilliseconds, landedMilliseconds),
            spoken: spoken,
            voiceMilliseconds: spoken ? voiceMilliseconds.map { min($0, firstVisibleMilliseconds) } : nil
        )
    }

    /// Wire validity: `.sent` carries neither a reason nor a duration;
    /// `.failed` carries a reason and, optionally, a duration within
    /// 0...`maximumElapsedMilliseconds`.
    public var isValid: Bool {
        let timed = firstVisibleMilliseconds != nil || landedMilliseconds != nil || spoken != nil
            || voiceMilliseconds != nil
        if kind == .meter {
            return reason == nil && elapsedMilliseconds == nil && !timed && meter?.isValid == true
        }
        guard meter == nil else { return false }
        switch kind {
        case .meter:
            return false
        case .sent:
            return reason == nil && elapsedMilliseconds == nil && !timed
        case .landed:
            guard reason == nil, elapsedMilliseconds == nil, let spoken,
                  let firstVisibleMilliseconds, let landedMilliseconds else { return false }
            if let voiceMilliseconds {
                guard spoken, voiceMilliseconds >= 0, voiceMilliseconds <= firstVisibleMilliseconds else { return false }
            }
            return firstVisibleMilliseconds >= 0
                && firstVisibleMilliseconds <= landedMilliseconds
                && landedMilliseconds <= Self.maximumElapsedMilliseconds
        case .failed:
            guard !timed, reason != nil else { return false }
            guard let elapsedMilliseconds else { return true }
            return elapsedMilliseconds >= 0 && elapsedMilliseconds <= Self.maximumElapsedMilliseconds
        }
    }
}

/// How the drawn voice meter fared in one listening session, for the
/// per-app scoreboard in the diagnostics log (`voice-meter`). An app's
/// bundle identifier, fixed tokens, and whole numbers only: no text, no
/// audio, no position on screen.
public struct VoiceMeterReport: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        /// The dots were drawn for the whole session.
        case drawn
        /// The host gave no usable place: the text meter stood in.
        case text
        /// The session ended before the host gave a place and before the
        /// text meter took over: neither was shown.
        case unplaced
    }

    public static let maximumLines = 100_000
    public static let maximumPoints = 400

    /// The app the writer was typing in (its bundle identifier).
    public let app: String
    public let outcome: Outcome
    /// Whether the app is a Chromium or Electron host (asked one
    /// character at a time) or a native one (asked for the gap).
    public let chromium: Bool
    /// Listening lines on which a place for the meter was looked for, and
    /// on how many of them the host gave one.
    public let lines: Int
    public let drawnLines: Int
    /// Chromium and Electron only: how many characters ahead the host
    /// answers, as measured.
    public let lead: Int?
    /// The last placement's figure-space width and line height, in whole
    /// points.
    public let figureWidth: Int?
    public let lineHeight: Int?

    public init(
        app: String,
        outcome: Outcome,
        chromium: Bool,
        lines: Int,
        drawnLines: Int,
        lead: Int? = nil,
        figureWidth: Int? = nil,
        lineHeight: Int? = nil
    ) {
        self.app = app
        self.outcome = outcome
        self.chromium = chromium
        self.lines = min(max(0, lines), Self.maximumLines)
        self.drawnLines = min(max(0, drawnLines), self.lines)
        self.lead = lead
        self.figureWidth = figureWidth.map { min(max(0, $0), Self.maximumPoints) }
        self.lineHeight = lineHeight.map { min(max(0, $0), Self.maximumPoints) }
    }

    /// Wire validity: a plain bundle identifier and numbers in range.
    public var isValid: Bool {
        guard app.utf8.count <= 128,
              app.range(
                  of: #"[A-Za-z0-9][A-Za-z0-9-]*(?:\.[A-Za-z0-9][A-Za-z0-9-]*)+"#,
                  options: .regularExpression
              ) == app.startIndex..<app.endIndex,
              (0...Self.maximumLines).contains(lines), (0...lines).contains(drawnLines) else { return false }
        if let lead, !(0...8).contains(lead) { return false }
        if let figureWidth, !(0...Self.maximumPoints).contains(figureWidth) { return false }
        if let lineHeight, !(0...Self.maximumPoints).contains(lineHeight) { return false }
        return true
    }
}

/// The fixed, text-free progress tokens a streaming `.instructedReply` may
/// receive on non-final lines, in the only order the app emits them. Each is
/// sent only when true: `reading` when a conversation will be in the prompt,
/// `notes` when on-device memory snippets will be, and `drafting` when the
/// cloud turn actually starts.
public enum InstructedReplyProgress: String, Codable, Equatable, Sendable, CaseIterable {
    case reading
    case notes
    case drafting

    /// Position in the emission order (`reading` < `notes` < `drafting`).
    public var order: Int {
        switch self {
        case .reading: 0
        case .notes: 1
        case .drafting: 2
        }
    }
}

/// What the writer did with one served reply (Tier-2 cloud or Tier-1 local),
/// keyed by the random `replyID` the keyboard minted as the request's
/// `opportunityID`, plus `.message`: one message the writer actually sent,
/// with or without help. Feeds the owner-approved, local-only Reply Lab answer
/// key; never sent off-device.
public struct ReplyOutcomeEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// The served reply actually became visible on screen.
        case shown
        /// Tab accepted the next word.
        case acceptedWord = "accepted-word"
        /// The tilde/backtick key accepted the whole visible reply.
        case acceptedAll = "accepted-all"
        /// Escape dismissed the visible reply.
        case dismissed
        /// The writer typed something other than the reply.
        case typedPast = "typed-past"
        /// The writer sent a message after a cloud reply was shown; `sentText`
        /// is the field as it stood just before the host handled Return.
        case sent
        /// The writer sent a message (confirmed by the field clearing after a
        /// plain Return), whether or not any suggestion helped. `replyID` is a
        /// fresh message ID; `linkedReplyIDs` names the replies accepted while
        /// writing it, and `app` the host it was sent from.
        case message
        /// A provisional attribution (e.g., an async instructed reply whose
        /// early verification was inconclusive) was later found not to have
        /// replaced the command (`replacement-ignored`). Text-free correction
        /// so the answer key is not left with a false `.acceptedAll`.
        case retracted
    }

    public static let maximumAcceptedCharacters = 2_000
    public static let maximumSentCharacters = 2_000
    public static let maximumLinkedReplyIDs = 32
    public static let maximumLatencyMilliseconds = 3_600_000

    public let replyID: String
    public let kind: Kind
    public let acceptedCharacters: Int?
    public let sentText: String?
    /// Milliseconds since the reply first became visible (outcome kinds other
    /// than `.shown`), or since the message started (`.message`).
    public let latencyMilliseconds: Int?
    /// `.message` only: the host app the message was sent from.
    public let app: String?
    /// `.message` only: replies accepted (word or all) while writing it.
    public let linkedReplyIDs: [String]?
    /// `.message` only: the keyboard's field session identifier, so the app can
    /// resolve the scene bound to that field/session.
    public let fieldSessionIdentifier: String?

    public init(
        replyID: String,
        kind: Kind,
        acceptedCharacters: Int? = nil,
        sentText: String? = nil,
        latencyMilliseconds: Int? = nil,
        app: String? = nil,
        linkedReplyIDs: [String]? = nil,
        fieldSessionIdentifier: String? = nil
    ) {
        self.replyID = replyID
        self.kind = kind
        self.acceptedCharacters = acceptedCharacters
        self.sentText = sentText.map { String($0.suffix(Self.maximumSentCharacters)) }
        self.latencyMilliseconds = latencyMilliseconds.map {
            min(max(0, $0), Self.maximumLatencyMilliseconds)
        }
        self.app = app
        self.linkedReplyIDs = linkedReplyIDs.map { Array($0.suffix(Self.maximumLinkedReplyIDs)) }
        self.fieldSessionIdentifier = fieldSessionIdentifier
    }

    /// Wire validity: a UUID reply id; accepted count only on accept events
    /// (0...2_000); non-empty sent text required on `.sent`/`.message` and
    /// forbidden everywhere else; `app`, `linkedReplyIDs`, and
    /// `fieldSessionIdentifier` only on `.message` (a valid bundle identifier,
    /// at most 32 UUIDs, and an optional UUID session identifier); latency
    /// within 0...3_600_000 and never on `.shown`.
    public var isValid: Bool {
        guard UUID(uuidString: replyID) != nil else { return false }
        if let acceptedCharacters {
            guard kind == .acceptedWord || kind == .acceptedAll,
                  acceptedCharacters >= 0,
                  acceptedCharacters <= Self.maximumAcceptedCharacters else {
                return false
            }
        }
        if kind == .sent || kind == .message {
            guard let sentText,
                  !sentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sentText.count <= Self.maximumSentCharacters else {
                return false
            }
        } else if sentText != nil {
            return false
        }
        if let latencyMilliseconds {
            guard kind != .shown,
                  latencyMilliseconds >= 0,
                  latencyMilliseconds <= Self.maximumLatencyMilliseconds else {
                return false
            }
        }
        if kind == .message {
            guard let app, PersonalHistoryEvent.validBundleIdentifier(app) else { return false }
            if let linkedReplyIDs {
                guard linkedReplyIDs.count <= Self.maximumLinkedReplyIDs,
                      linkedReplyIDs.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                    return false
                }
            }
            if let fieldSessionIdentifier {
                guard UUID(uuidString: fieldSessionIdentifier) != nil else { return false }
            }
        } else if app != nil || linkedReplyIDs != nil || fieldSessionIdentifier != nil {
            return false
        }
        return true
    }
}

/// A content-free lifecycle pulse from the input method to Screen Memory.
/// The session identifier prevents a late blur from an old IMKit controller
/// from cancelling capture for the newly focused field. No typed or screen
/// text crosses this message boundary.
public struct ScreenMemoryInputEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case textFieldFocused
        case typingPaused
        case textFieldBlurred
        /// The text around the caret changed wholesale — a different
        /// conversation in the same window. The old snapshot is now the
        /// wrong conversation and must not be served again.
        case contentReset
    }

    public let kind: Kind
    public let sessionIdentifier: String

    public init(kind: Kind, sessionIdentifier: String) {
        self.kind = kind
        self.sessionIdentifier = sessionIdentifier
    }
}

public struct GhostBrainResponse: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case suggestion
        case silence
        case unavailable
        case error
        case timeout
        case invalidRequest = "invalid_request"
        case recorded
    }

    public let outcome: Outcome
    public let suggestion: String?
    /// Every socket line is an event. `final == false` is a stable streamed
    /// prefix; the terminal line always carries `final == true`.
    public let final: Bool
    /// The register the generator actually composed with
    /// (`ContinuationRegister` raw value). The input method records it on
    /// the outcome event instead of re-deriving one from the host bundle,
    /// which disagrees whenever Screen Memory routes a browser reply to
    /// the chat register. Absent from a pre-receipt app.
    public let register: String?
    /// `TextFreeCandidateSource` raw value for the served text. Absent from
    /// a pre-receipt app and from partial lines that precede arbitration.
    public let source: String?
    /// The decision receipt, on terminal lines: the request's opportunity
    /// id echoed back, the `SuggestionDecisionReason` the app reached,
    /// whether the model produced any text, and the model timings. Every
    /// field is an identifier, a fixed word, a boolean, or a count.
    public let opportunityID: String?
    public let reason: String?
    public let generated: Bool?
    public let generatorMilliseconds: Int?
    public let firstStableWordMilliseconds: Int?
    /// `TildeEffectiveConfiguration.digestSHA256` of the configuration that
    /// produced this line, and the interaction policy the keyboard should
    /// run under it. On every line the app writes, so the keyboard is never
    /// more than one response behind the app's actual configuration.
    public let configurationDigest: String?
    public let interaction: InteractionPolicy?
    /// Whether the app currently has Tier-2 Cloud Pause active. Stamped on
    /// responses so the keyboard skips speculative Tier-2 socket handshakes
    /// completely when Cloud Pause is OFF. Absent from older apps (`nil`).
    public let cloudPauseEnabled: Bool?
    /// Whether the app currently has Reply Lab capture active (both Reply Lab
    /// capture and Cloud Pause are on). Stamped on responses so the keyboard
    /// sends zero reply-outcome IPC when Reply Lab is OFF. Absent from older
    /// apps (`nil`, treated as off).
    public let replyLabEnabled: Bool?
    /// Terminal `.instructedReply` suggestion lines only: at most
    /// `maximumAlternates` extra take of the same message (the A/B flip),
    /// already through every filter the primary passed. Absent otherwise.
    public let alternates: [String]?
    /// Non-final `.instructedReply` lines only: an `InstructedReplyProgress`
    /// raw value. A progress line carries no text (`outcome == .silence`,
    /// `suggestion == nil`, `final == false`).
    public let progress: String?
    /// Whether the keyboard should play the `@@` workflow's sound effects:
    /// true only while both the `InstructedReplySoundsEnabled` setting and
    /// Cloud Pause are on. Stamped on every line like `cloudPauseEnabled`.
    /// Absent from older apps (`nil`, treated as off). Ghost-suggestion
    /// accept sounds remain banned; this covers only `@@`.
    public let instructedReplySounds: Bool?
    /// `@@` voice option lines only: how long the app has been listening.
    /// A non-final line with this set is a live listening line (its
    /// `suggestion` is the transcript's tail, or `nil` before any words);
    /// the terminal line carries the whole transcript. Absent otherwise.
    public let listeningMilliseconds: Int?
    /// Whether an empty `@@` + Return should start listening: true only
    /// while the `InstructedReplyVoiceEnabled` setting and Cloud Pause are
    /// both on. Stamped on every line like `instructedReplySounds`. Absent
    /// from older apps (`nil`, treated as off).
    public let instructedReplyVoice: Bool?
    /// Live `@@` listening lines only: the dot strip's current level per
    /// speech band (`VoiceInstructionPolicy.levelBands`, low to high, each
    /// 0...8). Never text or audio. Absent otherwise.
    public let listeningLevels: [Int]?
    /// Terminal `@@` lines only: the first take landed before the second
    /// was finished; the keyboard asks for the second with this ticket
    /// (`GhostBrainRequest(alternateTicket:)`). A random token, never text.
    public let alternateTicket: String?

    /// At most one alternate take rides on a terminal instructed reply.
    public static let maximumAlternates = 1
    /// The longest response line (including its newline) the input method
    /// reads. The app drops an alternate rather than exceed it.
    public static let maximumLineBytes = 8_192

    public init(
        outcome: Outcome,
        suggestion: String?,
        final: Bool = true,
        register: String? = nil,
        source: String? = nil,
        opportunityID: String? = nil,
        reason: String? = nil,
        generated: Bool? = nil,
        generatorMilliseconds: Int? = nil,
        firstStableWordMilliseconds: Int? = nil,
        configurationDigest: String? = nil,
        interaction: InteractionPolicy? = nil,
        cloudPauseEnabled: Bool? = nil,
        replyLabEnabled: Bool? = nil,
        alternates: [String]? = nil,
        progress: String? = nil,
        instructedReplySounds: Bool? = nil,
        listeningMilliseconds: Int? = nil,
        instructedReplyVoice: Bool? = nil,
        listeningLevels: [Int]? = nil,
        alternateTicket: String? = nil
    ) {
        self.outcome = outcome
        self.suggestion = suggestion
        self.final = final
        self.register = register
        self.source = source
        self.opportunityID = opportunityID
        self.reason = reason
        self.generated = generated
        self.generatorMilliseconds = generatorMilliseconds
        self.firstStableWordMilliseconds = firstStableWordMilliseconds
        self.configurationDigest = configurationDigest
        self.interaction = interaction
        self.cloudPauseEnabled = cloudPauseEnabled
        self.replyLabEnabled = replyLabEnabled
        self.alternates = alternates
        self.progress = progress
        self.instructedReplySounds = instructedReplySounds
        self.listeningMilliseconds = listeningMilliseconds
        self.instructedReplyVoice = instructedReplyVoice
        self.listeningLevels = listeningLevels
        self.alternateTicket = alternateTicket
    }

    private enum CodingKeys: String, CodingKey {
        case outcome, suggestion, final, register, source
        case opportunityID, reason, generated, generatorMilliseconds, firstStableWordMilliseconds
        case configurationDigest, interaction, cloudPauseEnabled, replyLabEnabled
        case alternates, progress, instructedReplySounds, listeningMilliseconds
        case instructedReplyVoice, listeningLevels, alternateTicket
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outcome = try container.decode(Outcome.self, forKey: .outcome)
        suggestion = try container.decodeIfPresent(String.self, forKey: .suggestion)
        // A response from the pre-stream protocol was necessarily terminal.
        final = try container.decodeIfPresent(Bool.self, forKey: .final) ?? true
        register = try container.decodeIfPresent(String.self, forKey: .register)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        opportunityID = try container.decodeIfPresent(String.self, forKey: .opportunityID)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        generated = try container.decodeIfPresent(Bool.self, forKey: .generated)
        generatorMilliseconds = try container.decodeIfPresent(Int.self, forKey: .generatorMilliseconds)
        firstStableWordMilliseconds = try container.decodeIfPresent(Int.self, forKey: .firstStableWordMilliseconds)
        configurationDigest = try container.decodeIfPresent(String.self, forKey: .configurationDigest)
        // A policy or feature flag this keyboard cannot read is one it does not
        // adopt; it must never cost the writer the suggestion on the same line.
        interaction = try? container.decodeIfPresent(InteractionPolicy.self, forKey: .interaction)
        cloudPauseEnabled = try? container.decodeIfPresent(Bool.self, forKey: .cloudPauseEnabled)
        replyLabEnabled = try? container.decodeIfPresent(Bool.self, forKey: .replyLabEnabled)
        alternates = try? container.decodeIfPresent([String].self, forKey: .alternates)
        progress = try? container.decodeIfPresent(String.self, forKey: .progress)
        instructedReplySounds = try? container.decodeIfPresent(Bool.self, forKey: .instructedReplySounds)
        listeningMilliseconds = try? container.decodeIfPresent(Int.self, forKey: .listeningMilliseconds)
        instructedReplyVoice = try? container.decodeIfPresent(Bool.self, forKey: .instructedReplyVoice)
        listeningLevels = VoiceInstructionPolicy.validLevels(
            try? container.decodeIfPresent([Int].self, forKey: .listeningLevels)
        )
        alternateTicket = (try? container.decodeIfPresent(String.self, forKey: .alternateTicket))
            .flatMap { $0.flatMap { UUID(uuidString: $0) == nil ? nil : $0 } }
    }

    /// A live `@@` listening line: everything heard so far (empty before
    /// any words), how long the app has been listening, and the
    /// microphone's recent levels. `nil` for every other line.
    public var voiceListening: (tail: String, elapsedMilliseconds: Int, levels: [Int])? {
        guard !final, let listeningMilliseconds else { return nil }
        return (suggestion ?? "", listeningMilliseconds, listeningLevels ?? [])
    }

    /// The progress token on a non-final, text-free line; `nil` for every
    /// other line, including an unknown token from a newer app.
    public var instructedReplyProgress: InstructedReplyProgress? {
        guard !final, suggestion == nil, let progress else { return nil }
        return InstructedReplyProgress(rawValue: progress)
    }

    /// The one alternate take worth offering: a terminal suggestion line's
    /// first non-blank alternate that differs from the primary (ignoring
    /// surrounding whitespace and case). `nil` otherwise.
    public var usableAlternate: String? {
        guard final, outcome == .suggestion,
              let primary = suggestion,
              let alternates, alternates.count <= Self.maximumAlternates,
              let alternate = alternates.first else { return nil }
        let folded: (String) -> String = {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive], locale: nil)
        }
        guard !folded(alternate).isEmpty, folded(alternate) != folded(primary) else { return nil }
        return alternate
    }

    /// One copy of this line with any subset of fields replaced; every
    /// stamping and factory below goes through it so no field is dropped.
    private func with(
        opportunityID: String?? = nil,
        reason: String?? = nil,
        generated: Bool?? = nil,
        generatorMilliseconds: Int?? = nil,
        firstStableWordMilliseconds: Int?? = nil,
        configurationDigest: String?? = nil,
        interaction: InteractionPolicy?? = nil,
        cloudPauseEnabled: Bool?? = nil,
        replyLabEnabled: Bool?? = nil,
        alternates: [String]?? = nil,
        instructedReplySounds: Bool?? = nil,
        instructedReplyVoice: Bool?? = nil,
        alternateTicket: String?? = nil
    ) -> Self {
        Self(
            outcome: outcome,
            suggestion: suggestion,
            final: final,
            register: register,
            source: source,
            opportunityID: opportunityID ?? self.opportunityID,
            reason: reason ?? self.reason,
            generated: generated ?? self.generated,
            generatorMilliseconds: generatorMilliseconds ?? self.generatorMilliseconds,
            firstStableWordMilliseconds: firstStableWordMilliseconds ?? self.firstStableWordMilliseconds,
            configurationDigest: configurationDigest ?? self.configurationDigest,
            interaction: interaction ?? self.interaction,
            cloudPauseEnabled: cloudPauseEnabled ?? self.cloudPauseEnabled,
            replyLabEnabled: replyLabEnabled ?? self.replyLabEnabled,
            alternates: alternates ?? self.alternates,
            progress: progress,
            instructedReplySounds: instructedReplySounds ?? self.instructedReplySounds,
            listeningMilliseconds: listeningMilliseconds,
            instructedReplyVoice: instructedReplyVoice ?? self.instructedReplyVoice,
            listeningLevels: listeningLevels,
            alternateTicket: alternateTicket ?? self.alternateTicket
        )
    }

    /// The same line naming the configuration that produced it. Applied by
    /// the app to every line it writes.
    public func stamped(
        configuration: TildeEffectiveConfiguration,
        cloudPauseEnabled: Bool? = nil,
        replyLabEnabled: Bool? = nil,
        instructedReplySounds: Bool? = nil,
        instructedReplyVoice: Bool? = nil
    ) -> Self {
        with(
            configurationDigest: .some(configuration.digestSHA256),
            interaction: .some(configuration.interaction),
            cloudPauseEnabled: cloudPauseEnabled.map { .some($0) },
            replyLabEnabled: replyLabEnabled.map { .some($0) },
            instructedReplySounds: instructedReplySounds.map { .some($0) },
            instructedReplyVoice: instructedReplyVoice.map { .some($0) }
        )
    }

    /// The same line stamped with whether Tier-2 Cloud Pause (and optionally
    /// Reply Lab capture and the `@@` sounds) is active.
    public func stamped(
        cloudPauseEnabled: Bool,
        replyLabEnabled: Bool? = nil,
        instructedReplySounds: Bool? = nil,
        instructedReplyVoice: Bool? = nil
    ) -> Self {
        with(
            cloudPauseEnabled: .some(cloudPauseEnabled),
            replyLabEnabled: replyLabEnabled.map { .some($0) },
            instructedReplySounds: instructedReplySounds.map { .some($0) },
            instructedReplyVoice: instructedReplyVoice.map { .some($0) }
        )
    }

    /// The same line answering a different request: a speculative `@@`
    /// reply served to the real request carries that request's ID.
    public func withOpportunityID(_ opportunityID: String?) -> Self {
        with(opportunityID: .some(opportunityID))
    }

    /// The same terminal line promising a second take by `ticket`.
    public func withAlternateTicket(_ ticket: String?) -> Self {
        with(alternateTicket: .some(ticket))
    }

    /// The same line with the decision receipt attached. Terminal lines
    /// only; a partial never carries a reason.
    public func stamped(
        opportunityID: String?,
        reason: SuggestionDecisionReason,
        generated: Bool,
        generatorMilliseconds: Int? = nil,
        firstStableWordMilliseconds: Int? = nil
    ) -> Self {
        with(
            opportunityID: .some(opportunityID),
            reason: .some(reason.rawValue),
            generated: .some(generated),
            generatorMilliseconds: .some(generatorMilliseconds),
            firstStableWordMilliseconds: .some(firstStableWordMilliseconds)
        )
    }

    /// The same line carrying `alternates` (`nil` or empty removes them).
    public func withAlternates(_ alternates: [String]?) -> Self {
        let kept = alternates.flatMap { $0.isEmpty ? nil : Array($0.prefix(Self.maximumAlternates)) }
        return with(alternates: .some(kept))
    }

    /// Silence with its reason, for the app's pre- and post-inference gates.
    public static func silence(
        reason: SuggestionDecisionReason,
        opportunityID: String?,
        register: ContinuationRegister? = nil,
        generated: Bool = false,
        generatorMilliseconds: Int? = nil,
        firstStableWordMilliseconds: Int? = nil
    ) -> Self {
        Self(
            outcome: .silence,
            suggestion: nil,
            register: register?.rawValue,
            opportunityID: opportunityID,
            reason: reason.rawValue,
            generated: generated,
            generatorMilliseconds: generatorMilliseconds,
            firstStableWordMilliseconds: firstStableWordMilliseconds
        )
    }

    public static func suggestion(
        _ text: String,
        register: ContinuationRegister? = nil,
        source: TextFreeCandidateSource? = nil,
        alternates: [String]? = nil
    ) -> Self {
        text.isEmpty
            ? .silence
            : Self(
                outcome: .suggestion,
                suggestion: text,
                register: register?.rawValue,
                source: source?.rawValue
            ).withAlternates(alternates)
    }

    /// A text-free, non-final `.instructedReply` progress line.
    public static func progress(
        _ step: InstructedReplyProgress,
        opportunityID: String? = nil
    ) -> Self {
        Self(
            outcome: .silence,
            suggestion: nil,
            final: false,
            opportunityID: opportunityID,
            progress: step.rawValue
        )
    }

    /// Streamed prefixes precede personal arbitration, and a stream is only
    /// ever enabled when personal serving is off, so a partial is always the
    /// base model's own text.
    public static func partial(
        _ text: String,
        register: ContinuationRegister? = nil,
        opportunityID: String? = nil,
        firstStableWordMilliseconds: Int? = nil
    ) -> Self {
        Self(
            outcome: .suggestion,
            suggestion: text,
            final: false,
            register: register?.rawValue,
            source: register == nil ? nil : TextFreeCandidateSource.baseModel.rawValue,
            opportunityID: opportunityID,
            firstStableWordMilliseconds: firstStableWordMilliseconds
        )
    }

    /// A non-final `@@` listening line carrying everything heard so far
    /// and the dot strip's levels.
    public static func listening(tail: String, elapsedMilliseconds: Int, levels: [Int] = []) -> Self {
        let bounded = VoiceInstructionPolicy.liveText(tail)
        let strip = levels.prefix(VoiceInstructionPolicy.levelColumns)
            .map { min(VoiceInstructionPolicy.maximumLevel, max(0, $0)) }
        return Self(
            outcome: .suggestion,
            suggestion: bounded.isEmpty ? nil : bounded,
            final: false,
            listeningMilliseconds: max(0, elapsedMilliseconds),
            listeningLevels: strip.isEmpty ? nil : strip
        )
    }

    /// The terminal `@@` listening line: the whole bounded transcript, or
    /// silence with a fixed `VoiceInstructionPolicy.StopReason` when there
    /// is nothing to send.
    public static func voiceTranscript(_ transcript: String, elapsedMilliseconds: Int) -> Self {
        let bounded = VoiceInstructionPolicy.boundedTranscript(
            transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !bounded.isEmpty else {
            return voiceStopped(.noSpeech, elapsedMilliseconds: elapsedMilliseconds)
        }
        return Self(
            outcome: .suggestion,
            suggestion: bounded,
            final: true,
            listeningMilliseconds: max(0, elapsedMilliseconds)
        )
    }

    public static func voiceStopped(
        _ reason: VoiceInstructionPolicy.StopReason,
        elapsedMilliseconds: Int? = nil
    ) -> Self {
        Self(
            outcome: .silence,
            suggestion: nil,
            final: true,
            reason: reason.rawValue,
            listeningMilliseconds: elapsedMilliseconds.map { max(0, $0) }
        )
    }

    /// The stop reason on a terminal voice line without a transcript.
    public var voiceStopReason: VoiceInstructionPolicy.StopReason? {
        guard final, outcome != .suggestion, let reason else { return nil }
        return VoiceInstructionPolicy.StopReason(rawValue: reason)
    }

    public static let silence = Self(outcome: .silence, suggestion: nil)
    public static let unavailable = Self(outcome: .unavailable, suggestion: nil)
    public static let error = Self(outcome: .error, suggestion: nil)
    public static let timeout = Self(outcome: .timeout, suggestion: nil)
    public static let invalidRequest = Self(outcome: .invalidRequest, suggestion: nil)
    public static let recorded = Self(outcome: .recorded, suggestion: nil)

    /// A response from an authenticated peer that does not match this protocol
    /// is a runtime error, not an unavailable app.
    public static func decode(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? .error
    }
}
