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
    /// answers", used to match an empty-cursor read-ahead to the click that
    /// consumes it. Holds SHA-256 digests only, never raw text.
    ///
    /// The 2026-11-27 dogfood showed exact whole-scene hashing never matched
    /// live: window and display captures of the same thread disagree on
    /// older turns, reference snippets, and OCR punctuation. A reply is
    /// still the right reply as long as the newest incoming message in the
    /// same app is unchanged, so only that turn (normalized to lowercase
    /// letters and digits) keys the thread. The window title acts as a
    /// tiebreaker that blocks a match only when both sides captured one and
    /// they differ (two threads ending in the same short message).
    public struct EmptyCursorThreadSignature: Equatable, Sendable {
        public let threadDigest: String
        public let titleDigest: String?

        public init(threadDigest: String, titleDigest: String?) {
            self.threadDigest = threadDigest
            self.titleDigest = titleDigest
        }

        public func matches(_ other: EmptyCursorThreadSignature) -> Bool {
            guard threadDigest == other.threadDigest else { return false }
            guard let titleDigest, let otherTitle = other.titleDigest else { return true }
            return titleDigest == otherTitle
        }
    }

    /// Lowercased letters and digits separated by single spaces, so OCR
    /// punctuation, curly quotes, and whitespace jitter cannot split a key.
    static func normalizedSignatureText(_ text: String) -> String {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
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
    /// when the app is empty, the scene is not `.replying`, or the newest
    /// non-empty turn is not an incoming (`.other`) message.
    public static func emptyCursorThreadSignature(
        appBundleIdentifier: String,
        scene: ScreenScene.Scene
    ) -> EmptyCursorThreadSignature? {
        let normalizedApp = appBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedApp.isEmpty, scene.mode == .replying else {
            return nil
        }
        guard let newest = scene.conversationTurns.last(where: {
            !normalizedSignatureText($0.text).isEmpty
        }), newest.speaker == .other else {
            return nil
        }
        let threadDigest = sha256Hex(fields: [
            "thread-v2",
            normalizedApp,
            normalizedSignatureText(newest.text),
        ])
        let normalizedTitle = normalizedSignatureText(scene.windowTitle ?? "")
        let titleDigest = normalizedTitle.isEmpty
            ? nil
            : sha256Hex(fields: ["title-v2", normalizedApp, normalizedTitle])
        return EmptyCursorThreadSignature(threadDigest: threadDigest, titleDigest: titleDigest)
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
