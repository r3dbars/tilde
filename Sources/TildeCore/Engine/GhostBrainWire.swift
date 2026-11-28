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

    public var supportsStreamingResponses: Bool { streamResponses == true }
    public var effectiveKind: GhostBrainRequestKind { requestKind ?? .standard }

    public init(
        context: String,
        app: String?,
        fieldSessionIdentifier: String? = nil,
        experimentArm: String? = nil,
        opportunityID: String? = nil,
        requestKind: GhostBrainRequestKind? = nil,
        instruction: String? = nil
    ) {
        self.v = Self.version
        self.context = context
        self.app = app
        self.personalHistoryEvents = nil
        self.screenMemoryEvent = nil
        self.streamResponses = (requestKind == nil || requestKind == .standard)
        self.fieldSessionIdentifier = fieldSessionIdentifier
        self.experimentArm = experimentArm
        self.opportunityID = opportunityID
        self.requestKind = requestKind
        self.replyOutcomeEvent = nil
        self.instruction = instruction
    }

    /// Wire validity of the `instruction` field: present, non-blank, and at
    /// most `maximumInstructionCharacters` exactly when the request is an
    /// `.instructedReply`; absent for every other kind.
    public var hasValidInstructionForKind: Bool {
        guard effectiveKind == .instructedReply else { return instruction == nil }
        guard let instruction,
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              instruction.count <= Self.maximumInstructionCharacters else {
            return false
        }
        return true
    }

    /// Caps the draft context sent with an `.instructedReply` so both the
    /// character limit (`maximumContextCharacters`) and the JSON wire frame
    /// (`maximumWireBytes`, including the trailing newline) stay within bounds
    /// even for multibyte text. Trims from the front at a word boundary when
    /// one exists in the remaining suffix.
    public static func fittedInstructedReplyDraft(
        _ draft: String,
        instruction: String,
        app: String?,
        fieldSessionIdentifier: String? = nil,
        opportunityID: String? = nil
    ) -> String {
        func fits(_ candidate: String) -> Bool {
            guard candidate.count <= maximumContextCharacters else { return false }
            let request = GhostBrainRequest(
                context: candidate,
                app: app,
                fieldSessionIdentifier: fieldSessionIdentifier,
                opportunityID: opportunityID,
                requestKind: .instructedReply,
                instruction: instruction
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
        replyLabEnabled: Bool? = nil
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
    }

    private enum CodingKeys: String, CodingKey {
        case outcome, suggestion, final, register, source
        case opportunityID, reason, generated, generatorMilliseconds, firstStableWordMilliseconds
        case configurationDigest, interaction, cloudPauseEnabled, replyLabEnabled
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
    }

    /// The same line naming the configuration that produced it. Applied by
    /// the app to every line it writes.
    public func stamped(
        configuration: TildeEffectiveConfiguration,
        cloudPauseEnabled: Bool? = nil,
        replyLabEnabled: Bool? = nil
    ) -> Self {
        Self(
            outcome: outcome,
            suggestion: suggestion,
            final: final,
            register: register,
            source: source,
            opportunityID: opportunityID,
            reason: reason,
            generated: generated,
            generatorMilliseconds: generatorMilliseconds,
            firstStableWordMilliseconds: firstStableWordMilliseconds,
            configurationDigest: configuration.digestSHA256,
            interaction: configuration.interaction,
            cloudPauseEnabled: cloudPauseEnabled ?? self.cloudPauseEnabled,
            replyLabEnabled: replyLabEnabled ?? self.replyLabEnabled
        )
    }

    /// The same line stamped with whether Tier-2 Cloud Pause (and optionally
    /// Reply Lab capture) is active.
    public func stamped(
        cloudPauseEnabled: Bool,
        replyLabEnabled: Bool? = nil
    ) -> Self {
        Self(
            outcome: outcome,
            suggestion: suggestion,
            final: final,
            register: register,
            source: source,
            opportunityID: opportunityID,
            reason: reason,
            generated: generated,
            generatorMilliseconds: generatorMilliseconds,
            firstStableWordMilliseconds: firstStableWordMilliseconds,
            configurationDigest: configurationDigest,
            interaction: interaction,
            cloudPauseEnabled: cloudPauseEnabled,
            replyLabEnabled: replyLabEnabled ?? self.replyLabEnabled
        )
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
        Self(
            outcome: outcome,
            suggestion: suggestion,
            final: final,
            register: register,
            source: source,
            opportunityID: opportunityID,
            reason: reason.rawValue,
            generated: generated,
            generatorMilliseconds: generatorMilliseconds,
            firstStableWordMilliseconds: firstStableWordMilliseconds,
            configurationDigest: configurationDigest,
            interaction: interaction,
            cloudPauseEnabled: cloudPauseEnabled,
            replyLabEnabled: replyLabEnabled
        )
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
        source: TextFreeCandidateSource? = nil
    ) -> Self {
        text.isEmpty
            ? .silence
            : Self(
                outcome: .suggestion,
                suggestion: text,
                register: register?.rawValue,
                source: source?.rawValue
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
