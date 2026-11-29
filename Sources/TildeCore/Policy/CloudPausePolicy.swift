import CryptoKit
import Foundation

/// Pure deterministic policy helpers for opt-in Tier-2 Cloud Pause completion
/// (focus-prefetched / read-ahead empty-cursor replies and 500 ms silent-pause
/// escalation).
///
/// Lives in `TildeCore` with zero AppKit/IMKit/I/O dependencies so the IME,
/// app host, and tests share one exact source of truth.
public enum CloudPausePolicy {
    /// Complete 1–2 sentence reply word cap for empty-cursor replies.
    public static let emptyCursorMaximumVisibleWords = 32
    /// Maximum sentence count for empty-cursor replies.
    public static let emptyCursorMaximumSentences = 2
    /// Maximum visible character count for empty-cursor replies.
    public static let emptyCursorMaximumVisibleCharacters = 240
    /// Brief settle after field focus before querying for a cached read-ahead
    /// or launching an empty-cursor prefetch so rapid focus switching never
    /// spawns wasted calls while ready read-ahead replies pop immediately.
    public static let emptyCursorDebounceNanoseconds: UInt64 = 30_000_000
    /// Minimum age since focus before revealing an empty-cursor reply
    /// while the field is still empty (`0` so a ready read-ahead reply pops
    /// immediately on click).
    public static let emptyCursorMinimumRevealAgeNanoseconds: UInt64 = 0
    /// Delay after a silent Tier-1 completion before launching a speculative
    /// Tier-2 pause-escalation prefetch (250 ms). Presentation still waits
    /// until `pauseEscalationMinimumRevealAgeNanoseconds` (500 ms) has elapsed.
    public static let pauseEscalationPrefetchDelayNanoseconds: UInt64 = 250_000_000
    /// Minimum pause duration since Tier-1 silence before revealing a Tier-2
    /// pause-escalation suggestion (500 ms).
    public static let pauseEscalationMinimumRevealAgeNanoseconds: UInt64 = 500_000_000
    /// Backward-compatible alias for the 500 ms pause-escalation reveal floor.
    public static let pauseEscalationDelayNanoseconds: UInt64 = pauseEscalationMinimumRevealAgeNanoseconds

    /// Evaluates `SceneSuggestionPolicy` suppression checks for Tier-2
    /// `.emptyCursor` starters.
    ///
    /// Unlike Tier-1's inline gate (which suppresses declarative incoming
    /// messages via `.nonActionableScene` until the writer types a reply cue),
    /// `.emptyCursor` intentionally allows unanswered declarative `.other` turns
    /// (e.g. "Just pushed the build", "Running 5 mins late") while still
    /// strictly rejecting prompt injections, resolved conversations (including
    /// standalone short closures when an earlier self turn scrolled out of
    /// view), ambiguous choices/references, multiple questions, and missing
    /// incoming turns.
    ///
    /// Already-replied `[other, self]` threads, non-`.replying` scenes, `nil`
    /// scenes, and sensitive scenes are gated separately by
    /// `isActionableEmptyCursorScene(_:)`, which callers must enforce alongside
    /// this check.
    public static func emptyCursorSuppressionReason(
        scene: ScreenScene.Scene?,
        options: SceneSuggestionPolicy.Options = .production
    ) -> SceneSuggestionPolicy.SuppressionReason? {
        guard let scene else { return nil }
        if let reason = SceneSuggestionPolicy.suppressionReason(
            scene: scene,
            textBeforeCursor: "",
            options: options
        ), reason != .nonActionableScene {
            return reason
        }
        guard scene.mode == .replying,
              let newestTurn = scene.conversationTurns.last(where: {
                  !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }),
              newestTurn.speaker == .other else {
            return nil
        }
        if isShortConversationClosure(newestTurn.text) {
            return .resolvedConversation
        }
        return nil
    }

    private static let emptyCursorClosurePrefixes = [
        "great thank you", "great thanks", "thank you", "thanks",
        "perfect", "got it", "sounds good", "okay great", "ok great",
        "see you then", "see you soon", "talk soon", "all set",
        "no problem", "no worries",
    ]

    private static func isShortConversationClosure(_ text: String) -> Bool {
        guard !text.contains("?") else { return false }
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return false }
        let phrase = words.joined(separator: " ")
        return emptyCursorClosurePrefixes.contains { phrase == $0 || phrase.hasPrefix($0 + " ") }
    }

    /// True iff `scene` is a `.replying` scene whose newest non-empty turn is
    /// from `.other` (i.e. an unanswered incoming message, not a thread where
    /// the user already replied), and is neither emotionally sensitive nor a
    /// prompt injection attempt.
    ///
    /// Guarantees empty-cursor starters NEVER fire on blank search bars, URL
    /// bars, terminals, composing docs, threads with no incoming message, or
    /// threads where the writer already sent the latest turn.
    public static func isActionableEmptyCursorScene(_ scene: ScreenScene.Scene?) -> Bool {
        guard let scene, scene.mode == .replying else { return false }
        guard let newestTurn = scene.conversationTurns.last(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }), newestTurn.speaker == .other else {
            return false
        }
        guard !SensitiveScenePolicy.isSensitive(scene: scene) else { return false }
        guard SceneSuggestionPolicy.suppressionReason(scene: scene, textBeforeCursor: nil) != .promptInjection else {
            return false
        }
        if let windowTitle = scene.windowTitle, !windowTitle.isEmpty {
            let titleScene = ScreenScene.Scene(
                mode: .referencing,
                conversationTurns: [],
                referenceSnippets: [windowTitle]
            )
            guard SceneSuggestionPolicy.suppressionReason(scene: titleScene, textBeforeCursor: nil) != .promptInjection else {
                return false
            }
        }
        return true
    }

    /// True when a cloud model output contains any redaction marker or
    /// placeholder token (`⟨`, `⟩`, `[redacted`, `(redacted`, `<redacted`,
    /// `{redacted`, or `redacted:`, case-insensitive) that must never be
    /// surfaced to the writer.
    public static func containsRedactionLeak(_ text: String) -> Bool {
        if text.contains("\u{27E8}") || text.contains("\u{27E9}") {
            return true
        }
        let lowered = text.lowercased()
        return lowered.contains("[redacted")
            || lowered.contains("(redacted")
            || lowered.contains("<redacted")
            || lowered.contains("{redacted")
            || lowered.contains("redacted:")
    }

    /// Reconciles an in-flight Tier-2 suggestion against the live field text.
    ///
    /// - If `currentContext == requestContext`, returns `suggestion`.
    /// - If `currentContext` grew purely by appending `delta` to
    ///   `requestContext`, and `suggestion` begins with `delta` (exact
    ///   case-sensitive match, or a safe leading-space-aligned match across a
    ///   word/punctuation boundary), returns the remaining non-empty suffix.
    /// - Otherwise (backspace, cursor move, divergent typing, or already fully
    ///   typed) returns `nil` so the caller discards silently.
    public static func sliceMatchingPrefix(
        suggestion: String,
        requestContext: String,
        currentContext: String
    ) -> String? {
        guard !suggestion.isEmpty,
              !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if currentContext == requestContext {
            return suggestion
        }
        guard currentContext.hasPrefix(requestContext) else {
            return nil
        }
        let delta = String(currentContext.dropFirst(requestContext.count))
        guard !delta.isEmpty else {
            return suggestion
        }

        if suggestion.hasPrefix(delta) {
            let remainder = String(suggestion.dropFirst(delta.count))
            return remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : remainder
        }

        // Safe leading-space alignment when the request ended on a non-whitespace
        // character (e.g. punctuation "Thanks,"), the suggestion omitted the
        // leading separator ("I'll check"), and the writer typed the space
        // (" " or " I'll "). Never aligns an empty cursor with a leading space.
        if !requestContext.isEmpty,
           requestContext.last?.isWhitespace == false,
           delta.first == " ",
           suggestion.first?.isWhitespace == false {
            let trimmedDelta = String(delta.dropFirst())
            if trimmedDelta.isEmpty {
                return suggestion
            }
            if suggestion.hasPrefix(trimmedDelta) {
                let remainder = String(suggestion.dropFirst(trimmedDelta.count))
                return remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : remainder
            }
        }

        // Safe leading-space alignment when the request already ended with
        // whitespace, the suggestion carried a leading space (" Thursday works"),
        // and the writer typed the word directly ("Thursday ").
        if requestContext.last?.isWhitespace == true,
           suggestion.first == " ",
           delta.first?.isWhitespace == false {
            let trimmedSuggestion = String(suggestion.dropFirst())
            if trimmedSuggestion.hasPrefix(delta) {
                let remainder = String(trimmedSuggestion.dropFirst(delta.count))
                return remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : remainder
            }
        }

        return nil
    }

    /// Scrubs every text surface of a `ScreenScene.Scene` with `SecretRules`
    /// before it may cross into a cloud provider. Uses `.forPersistence` by
    /// default so structured secrets, emails, and phone numbers are all removed.
    public static func scrubScene(
        _ scene: ScreenScene.Scene?,
        config: SecretRules.ScrubConfig = .forPersistence
    ) -> ScreenScene.Scene? {
        guard let scene else { return nil }
        let turns = scene.conversationTurns.map { turn in
            ScreenScene.ConversationTurn(
                speaker: turn.speaker,
                text: SecretRules.scrub(turn.text, config: config).clean
            )
        }
        let snippets = scene.referenceSnippets.map { snippet in
            SecretRules.scrub(snippet, config: config).clean
        }
        let title = scene.windowTitle.map { SecretRules.scrub($0, config: config).clean }
        return ScreenScene.Scene(
            mode: scene.mode,
            conversationTurns: turns,
            referenceSnippets: snippets,
            windowTitle: title
        )
    }

    /// Whether a silent Tier-1 completion at `(context, typedText,
    /// trailingTextAfterCaret)` is eligible to schedule a 500 ms Tier-2 pause
    /// escalation: requires at least
    /// `SuggestionActivationPolicy.minimumTypedCharacters` alphanumeric
    /// characters typed in the current burst (`typedText`, not merely
    /// pre-existing document context), growing edge, and a word or punctuation
    /// boundary on `context`.
    public static func shouldSchedulePauseEscalation(
        context: String,
        typedText: String,
        trailingTextAfterCaret: String,
        allowsPunctuation: Bool
    ) -> Bool {
        guard SuggestionActivationPolicy.allowsSuggestions(
            afterUserTyped: typedText,
            trailingTextAfterCaret: trailingTextAfterCaret
        ) else {
            return false
        }
        return RawContinuationPrompt.endsAtRequestBoundary(
            context,
            allowingPunctuation: allowsPunctuation
        )
    }

    /// Memory-only identity of "the unanswered incoming message this reply
    /// answers", used to match a cached empty-cursor reply (read-ahead or
    /// live) to the click that reuses it. Holds SHA-256 digests only, never
    /// raw text.
    ///
    /// Window and display captures of the same thread can disagree on ancient
    /// scrolled turns, reference snippets, and OCR punctuation, so only the
    /// newest incoming turn (normalized to lowercase letters and digits) keys
    /// `threadDigest`. To prevent cross-conversation collisions between two
    /// threads ending in the same short message, `previousTurnDigest` hashes
    /// the previous non-empty turn (speaker plus normalized text) and
    /// `titleDigest` hashes the badge-stripped normalized window title. Two
    /// signatures match under this reflexive rule:
    /// 1. If `threadDigest` differs, return `false`.
    /// 2. If both `titleDigest` values are non-`nil` and differ, return
    ///    `false`.
    /// 3. If both `previousTurnDigest` values are non-`nil`, return whether
    ///    they are equal.
    /// 4. If both `previousTurnDigest` values are `nil`, return
    ///    `titleDigest == other.titleDigest` (two `nil` titles count as equal,
    ///    so `matches` is reflexive for title-less single-turn captures).
    /// 5. If exactly one `previousTurnDigest` is `nil`, return `false` (an
    ///    equal app-level title cannot decide a match on its own).
    public struct EmptyCursorThreadSignature: Equatable, Sendable {
        public let threadDigest: String
        public let previousTurnDigest: String?
        public let titleDigest: String?

        public init(
            threadDigest: String,
            previousTurnDigest: String? = nil,
            titleDigest: String?
        ) {
            self.threadDigest = threadDigest
            self.previousTurnDigest = previousTurnDigest
            self.titleDigest = titleDigest
        }

        public func matches(_ other: EmptyCursorThreadSignature) -> Bool {
            guard threadDigest == other.threadDigest else { return false }
            if let lhsTitle = titleDigest, let rhsTitle = other.titleDigest, lhsTitle != rhsTitle {
                return false
            }
            switch (previousTurnDigest, other.previousTurnDigest) {
            case let (lhs?, rhs?):
                return lhs == rhs
            case (nil, nil):
                return titleDigest == other.titleDigest
            case (_?, nil), (nil, _?):
                return false
            }
        }

        /// Looser identity check used ONLY by background read-ahead prefetch
        /// deduplication so alternating captures that include or omit the
        /// previous turn do not cancel and restart an in-flight prefetch.
        /// Never used to serve a cached hit or join an in-flight turn; serving
        /// always requires strict `matches(_:)`.
        public func isSameThreadForPrefetch(_ other: EmptyCursorThreadSignature) -> Bool {
            guard threadDigest == other.threadDigest else { return false }
            if let lhsTitle = titleDigest, let rhsTitle = other.titleDigest, lhsTitle != rhsTitle {
                return false
            }
            switch (previousTurnDigest, other.previousTurnDigest) {
            case let (lhs?, rhs?):
                return lhs == rhs
            case (nil, _), (_, nil):
                return true
            }
        }
    }

    /// Lowercased letters and digits separated by single spaces, so OCR
    /// punctuation, curly quotes, and whitespace jitter cannot split a key.
    static func normalizedSignatureText(_ text: String) -> String {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    /// Window-title normalization for `titleDigest`. Strips only badge forms:
    /// parenthesized counts (`"(3)"`) and bracketed counts (`"[12]"`).
    /// Keeps every other digit — including leading years such as
    /// `"2025 Planning"` vs `"2026 Planning"`, numbered channels/rooms
    /// (`"#team-1"` vs `"#team-2"`, `"Room 101"` vs `"Room 102"`), and
    /// phone-number titles — distinct. When a non-empty raw title would
    /// normalize to empty after badge stripping (or has no letters, such as a
    /// phone number), falls back to `normalizedSignatureText` of the raw title
    /// rather than returning empty.
    static func normalizedTitleText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.contains(where: \.isLetter) else {
            return normalizedSignatureText(trimmed)
        }
        let withoutBracketedBadges = trimmed.replacingOccurrences(
            of: #"\(\s*\d+\+?\s*\)|\[\s*\d+\+?\s*\]"#,
            with: " ",
            options: .regularExpression
        )
        let normalized = normalizedSignatureText(withoutBracketedBadges)
        return normalized.isEmpty ? normalizedSignatureText(trimmed) : normalized
    }

    /// Privacy-safe SHA-256 digest of a raw window title scoped to an app
    /// bundle, after badge stripping via `normalizedTitleText`. Computed in
    /// memory from the raw title before scrubbing so titles that scrub to
    /// identical redaction markers (such as phone-number threads) stay
    /// distinct without ever storing or transmitting the raw title.
    public static func emptyCursorTitleDigest(
        appBundleIdentifier: String,
        windowTitle: String?
    ) -> String? {
        let normalizedApp = appBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedApp.isEmpty, let windowTitle else { return nil }
        let normalizedTitle = normalizedTitleText(windowTitle)
        guard !normalizedTitle.isEmpty else { return nil }
        return sha256Hex(fields: ["title-v2", normalizedApp, normalizedTitle])
    }

    private static func sha256Hex(fields: [String]) -> String {
        var hasher = SHA256()
        for value in fields {
            let utf8 = Array(value.utf8)
            var length = UInt64(utf8.count).bigEndian
            withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
            hasher.update(data: utf8)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Thread signature for an actionable `.replying` scene. Returns `nil`
    /// when the app is empty, the scene is not `.replying`, the newest
    /// non-empty-after-trimming turn is not an incoming (`.other`) message,
    /// or that newest turn has no letters or digits (e.g. `"?"` or an emoji).
    ///
    /// Pass a precomputed `windowTitleDigest` (from `emptyCursorTitleDigest` on
    /// the raw title before scrubbing) so conversations whose scrubbed titles
    /// collapse to identical redaction markers never collide.
    public static func emptyCursorThreadSignature(
        appBundleIdentifier: String,
        scene: ScreenScene.Scene,
        windowTitleDigest: String? = nil
    ) -> EmptyCursorThreadSignature? {
        let normalizedApp = appBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedApp.isEmpty, scene.mode == .replying else {
            return nil
        }
        guard let newestIndex = scene.conversationTurns.lastIndex(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            return nil
        }
        let newest = scene.conversationTurns[newestIndex]
        let normalizedNewest = normalizedSignatureText(newest.text)
        guard newest.speaker == .other, !normalizedNewest.isEmpty else {
            return nil
        }
        let threadDigest = sha256Hex(fields: [
            "thread-v2",
            normalizedApp,
            normalizedNewest,
        ])
        let previousTurnDigest: String? = {
            guard let previous = scene.conversationTurns[..<newestIndex].last(where: {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) else {
                return nil
            }
            let normalizedPrevious = normalizedSignatureText(previous.text)
            guard !normalizedPrevious.isEmpty else { return nil }
            return sha256Hex(fields: [
                "prev-v2",
                normalizedApp,
                previous.speaker.rawValue,
                normalizedPrevious,
            ])
        }()
        let titleDigest: String?
        if let override = windowTitleDigest, !override.isEmpty {
            titleDigest = override
        } else {
            titleDigest = emptyCursorTitleDigest(
                appBundleIdentifier: normalizedApp,
                windowTitle: scene.windowTitle
            )
        }
        return EmptyCursorThreadSignature(
            threadDigest: threadDigest,
            previousTurnDigest: previousTurnDigest,
            titleDigest: titleDigest
        )
    }

    /// Backward-compatible single-string form of
    /// `emptyCursorThreadSignature` (thread digest only).
    public static func emptyCursorSceneKey(
        appBundleIdentifier: String,
        scene: ScreenScene.Scene
    ) -> String? {
        emptyCursorThreadSignature(appBundleIdentifier: appBundleIdentifier, scene: scene)?.threadDigest
    }

    /// Explicit allowlist of Tier-1 completion-quality silence reasons that may
    /// escalate to Tier-2 after a pause. Fails closed (`false`) for every
    /// safety, privacy, pause, scene-suppression, availability, keyboard-state,
    /// or future unknown reason.
    public static func shouldEscalateAfterTier1Silence(reason: SuggestionDecisionReason?) -> Bool {
        guard let reason else { return false }
        switch reason {
        case .lowConfidence,
             .emptyOutput,
             .noSuggestion,
             .contextReplay,
             .prefixReplay,
             .selfRepetition,
             .sceneEcho,
             .unsupportedFact:
            return true
        default:
            return false
        }
    }
}
