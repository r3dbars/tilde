import Foundation

/// Pure deterministic policy helpers for opt-in Tier-2 Cloud Pause completion
/// (focus-prefetched empty-cursor reply starters and 500 ms silent-pause
/// escalation).
///
/// Lives in `TildeCore` with zero AppKit/IMKit/I/O dependencies so the IME,
/// app host, and tests share one exact source of truth.
public enum CloudPausePolicy {
    /// Multi-word opening reply cap for empty-cursor reply starters.
    public static let emptyCursorMaximumVisibleWords = 10
    /// Debounce after field focus before firing a background empty-cursor
    /// prefetch so rapid focus switching never spawns wasted calls.
    public static let emptyCursorDebounceNanoseconds: UInt64 = 120_000_000
    /// Minimum age since focus before revealing an empty-cursor reply starter
    /// while the field is still empty, keeping presentation calm and intentional.
    public static let emptyCursorMinimumRevealAgeNanoseconds: UInt64 = 400_000_000
    /// Delay after a silent Tier-1 completion before escalating to Tier-2.
    public static let pauseEscalationDelayNanoseconds: UInt64 = 500_000_000

    /// True iff `scene` is a `.replying` scene with at least one non-empty
    /// `.other` turn, and is neither emotionally sensitive nor a prompt
    /// injection attempt.
    ///
    /// Guarantees empty-cursor starters NEVER fire on blank search bars, URL
    /// bars, terminals, composing docs, or threads with no incoming message.
    public static func isActionableEmptyCursorScene(_ scene: ScreenScene.Scene?) -> Bool {
        guard let scene, scene.mode == .replying else { return false }
        let hasOtherTurn = scene.conversationTurns.contains { turn in
            turn.speaker == .other
                && !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard hasOtherTurn else { return false }
        guard !SensitiveScenePolicy.isSensitive(scene: scene) else { return false }
        guard SceneSuggestionPolicy.suppressionReason(scene: scene, textBeforeCursor: nil) != .promptInjection else {
            return false
        }
        return true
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

    /// Whether a silent Tier-1 completion at `(context, trailingTextAfterCaret)`
    /// is eligible to schedule a 500 ms Tier-2 pause escalation: requires at
    /// least `SuggestionActivationPolicy.minimumTypedCharacters` typed
    /// alphanumeric characters, growing edge, and a word or punctuation boundary.
    public static func shouldSchedulePauseEscalation(
        context: String,
        trailingTextAfterCaret: String,
        allowsPunctuation: Bool
    ) -> Bool {
        guard SuggestionActivationPolicy.allowsSuggestions(
            afterUserTyped: context,
            trailingTextAfterCaret: trailingTextAfterCaret
        ) else {
            return false
        }
        return RawContinuationPrompt.endsAtRequestBoundary(
            context,
            allowingPunctuation: allowsPunctuation
        )
    }

    /// Safety/availability silence reasons from Tier 1 must never escalate to
    /// Tier 2; only completion-quality silence (low confidence, empty output,
    /// echo, non-actionable small-model gate, etc.) may escalate after a pause.
    public static func shouldEscalateAfterTier1Silence(reason: SuggestionDecisionReason?) -> Bool {
        guard let reason else { return true }
        switch reason {
        case .suggestionsPaused,
             .fieldTargetLost,
             .sensitiveScene,
             .promptInjectionScene,
             .runtimeUnavailable,
             .supersededByTyping,
             .notAtGrowingEdge,
             .behindVisibleGhost,
             .shown:
            return false
        default:
            return true
        }
    }
}
