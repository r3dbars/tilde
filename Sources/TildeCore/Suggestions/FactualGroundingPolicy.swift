import Foundation

/// Rejects a suggestion that invents a fact the writer never saw. A
/// suggestion may only carry factual anchors — numbers, addresses, dates,
/// names — that already appear in what the writer typed or in the scene on
/// screen. Anything else is the model asserting something on the writer's
/// behalf, and the honest answer to that is silence.
///
/// This was Tilde Lab's `LabOutputJudge` grounding rule first; Q12 measured
/// it offline and on the development partition (35 unsupported-fact wrongs
/// removed at zero useful displays lost) and nominated it as a validation
/// candidate. The rule lives here so the product path and the Lab judge
/// share one implementation rather than two that can drift; the Lab judge
/// calls straight into it.
public enum FactualGroundingPolicy {
    public enum Mode: String, Codable, Equatable, Sendable {
        case off
        case numbersAndNames = "numbers-and-names"
        case allAnchors = "all-anchors"
    }

    /// True when the candidate carries a factual anchor that neither the
    /// typed context, the scene, nor `additionalSources` (e.g. scrubbed
    /// retrieved memory snippets) supports. Fails closed: an unsupported
    /// anchor means no suggestion.
    ///
    /// `wordSources` is text the writer typed as an explicit request (an
    /// `@@` instruction): every word in it grounds the matching anchor, so
    /// "tell maya" supports "Maya" even though the writer did not capitalize
    /// it, and a number given in words supports its digits ("a hundred
    /// percent" supports "100", "seven thirty" supports "7:30"). Numbers and
    /// names the writer never gave stay unsupported.
    public static func containsUnsupportedFact(
        _ candidate: String,
        typedContext: String,
        scene: ScreenScene.Scene?,
        additionalSources: [String] = [],
        wordSources: [String] = [],
        mode: Mode
    ) -> Bool {
        containsUnsupportedFact(
            candidate,
            in: prepared(
                typedContext: typedContext,
                scene: scene,
                additionalSources: additionalSources,
                wordSources: wordSources,
                mode: mode
            )
        )
    }

    /// The anchors one request is allowed to assert, extracted once.
    ///
    /// The supported set comes from the typed context, the scene, and any
    /// additional grounding sources, none of which change while the model
    /// streams — so a streaming request derives it once here rather than
    /// re-scanning the whole context and every scene turn for each partial.
    /// Only the candidate side is per-output.
    public struct PreparedAnchors: Sendable {
        let mode: Mode
        let allowed: Set<String>

        /// Grounding off: nothing is ever unsupported.
        public static let ungated = PreparedAnchors(mode: .off, allowed: [])
    }

    public static func prepared(
        typedContext: String,
        scene: ScreenScene.Scene?,
        additionalSources: [String] = [],
        wordSources: [String] = [],
        mode: Mode
    ) -> PreparedAnchors {
        guard mode != .off else { return .ungated }
        let source = ([typedContext]
            + (scene?.conversationTurns.map(\.text) ?? [])
            + (scene?.referenceSnippets ?? [])
            + additionalSources)
            .joined(separator: " ")
        var allowed = factualAnchors(in: source, mode: mode, dropsLeadingCapital: false)
        for text in wordSources {
            for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "@" }) {
                allowed.insert(word.lowercased())
            }
            // "a hundred percent" grounds "100": the writer's own number,
            // in the digits a reply writes it with.
            allowed.formUnion(SpokenNumberAnchors.anchors(in: text))
        }
        return PreparedAnchors(mode: mode, allowed: allowed)
    }

    public static func containsUnsupportedFact(
        _ candidate: String,
        in context: PreparedAnchors
    ) -> Bool {
        guard context.mode != .off else { return false }
        let offered = factualAnchors(in: candidate, mode: context.mode, dropsLeadingCapital: true)
        return !offered.isSubset(of: context.allowed)
    }

    /// The anchors a piece of text asserts, folded to lowercase.
    ///
    /// `dropsLeadingCapital` is set for the candidate side only:
    /// - Token index 0 is capitalized by sentence position, not because it
    ///   names anything.
    /// - At a genuine sentence 2+ opening (after sentence-ending `.`, `!`, or
    ///   `?` followed by whitespace, excluding abbreviations like `Dr.`/`e.g.`
    ///   and single-letter initials like `J.`), the opening capitalized word is
    ///   exempted ONLY when its lowercased form (or contraction form) is in the
    ///   closed allowlist `sentenceStarterWords`. Numbers, dates/days, emails,
    ///   unlisted sentence-2 capitals (proper nouns), and mid-sentence capitals
    ///   remain strictly gated.
    public static func factualAnchors(
        in text: String,
        mode: Mode,
        dropsLeadingCapital: Bool
    ) -> Set<String> {
        let tokens = text.split { !$0.isLetter && !$0.isNumber && $0 != "@" }
        var result = Set<String>()
        var previousEnd = text.startIndex
        for (index, tokenValue) in tokens.enumerated() {
            let token = String(tokenValue)
            let folded = token.lowercased()
            let separator = text[previousEnd..<tokenValue.startIndex]
            let prevTokenEnd = previousEnd
            previousEnd = tokenValue.endIndex

            let exemptCapital: Bool
            if dropsLeadingCapital {
                if index == 0 {
                    exemptCapital = true
                } else if isGenuineSentenceBoundary(in: text, separator: separator, previousEnd: prevTokenEnd) {
                    exemptCapital = isAllowedSentenceStarter(
                        folded: folded,
                        tokenEnd: tokenValue.endIndex,
                        in: text
                    )
                } else {
                    exemptCapital = false
                }
            } else {
                exemptCapital = false
            }

            let hasDigit = token.contains(where: \.isNumber)
            let isCapitalized = token.first?.isUppercase == true && !exemptCapital
            let isKnownFactWord = factWords.contains(folded)
            let isEmailish = token.contains("@")
            if hasDigit || isEmailish || isKnownFactWord || isCapitalized {
                if !ignoredCapitalizedWords.contains(folded) { result.insert(folded) }
            } else if mode == .allAnchors, token.count >= 7 {
                result.insert(folded)
            }
        }
        return result
    }

    private static func isAllowedSentenceStarter(
        folded: String,
        tokenEnd: String.Index,
        in text: String
    ) -> Bool {
        if sentenceStarterWords.contains(folded) {
            return true
        }
        if tokenEnd < text.endIndex {
            let nextChar = text[tokenEnd]
            if nextChar == "'" || nextChar == "\u{2019}" {
                let afterApostrophe = text.index(after: tokenEnd)
                var suffixEnd = afterApostrophe
                while suffixEnd < text.endIndex, text[suffixEnd].isLetter {
                    suffixEnd = text.index(after: suffixEnd)
                }
                if suffixEnd > afterApostrophe {
                    let contraction = folded + "'" + text[afterApostrophe..<suffixEnd].lowercased()
                    if sentenceStarterWords.contains(contraction) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isGenuineSentenceBoundary(
        in text: String,
        separator: Substring,
        previousEnd: String.Index
    ) -> Bool {
        var idx = separator.startIndex
        while idx < separator.endIndex {
            let ch = text[idx]
            guard ch == "." || ch == "!" || ch == "?" else {
                idx = text.index(after: idx)
                continue
            }

            let punctStart = idx
            var runEnd = text.index(after: idx)
            while runEnd < separator.endIndex,
                  text[runEnd] == "." || text[runEnd] == "!" || text[runEnd] == "?" {
                runEnd = text.index(after: runEnd)
            }
            var closingEnd = runEnd
            while closingEnd < separator.endIndex, sentenceClosers.contains(text[closingEnd]) {
                closingEnd = text.index(after: closingEnd)
            }

            let followedByWhitespace = closingEnd < separator.endIndex && text[closingEnd].isWhitespace
            if followedByWhitespace {
                let isSinglePeriod = ch == "." && text.index(after: punctStart) == runEnd
                if !isSinglePeriod || !isPrecededByAbbreviationOrInitial(in: text, before: punctStart, limit: previousEnd) {
                    return true
                }
            }

            idx = closingEnd
        }
        return false
    }

    private static func isPrecededByAbbreviationOrInitial(
        in text: String,
        before periodIndex: String.Index,
        limit: String.Index
    ) -> Bool {
        guard periodIndex >= limit else { return false }
        var tokenStart = periodIndex
        while tokenStart > text.startIndex {
            let prev = text.index(before: tokenStart)
            let ch = text[prev]
            if ch.isLetter || ch == "." {
                tokenStart = prev
            } else {
                break
            }
        }
        guard tokenStart < periodIndex else { return false }
        let token = String(text[tokenStart..<periodIndex]).lowercased()
        if nonSentenceEndingAbbreviations.contains(token) {
            return true
        }
        // Single-letter initial like "J." or dotted initial chain like "J.K." / "U.S."
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        if !parts.isEmpty,
           parts.allSatisfy({ $0.count == 1 && $0.allSatisfy(\.isLetter) }) {
            let precededByWordBoundary = tokenStart == text.startIndex
                || (!text[text.index(before: tokenStart)].isLetter && !text[text.index(before: tokenStart)].isNumber)
            if precededByWordBoundary {
                return true
            }
        }
        return false
    }

    private static let sentenceClosers: Set<Character> = [
        "\"", "'", "\u{201D}", "\u{2019}", ")", "]",
    ]

    private static let nonSentenceEndingAbbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "st", "jr", "sr", "vs", "etc",
        "e.g", "i.e", "fig", "dept", "inc", "ltd", "co", "approx",
    ]

    static let factWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december", "today", "tomorrow", "yesterday",
        "am", "pm", "noon", "midnight",
    ]

    static let ignoredCapitalizedWords: Set<String> = [
        "i", "yes", "no", "okay", "ok", "thanks", "thank", "sure", "sounds", "sorry",
    ]

    /// Explicit closed allowlist of common non-proper-noun English sentence
    /// starters exempted ONLY at a genuine sentence 2+ opening (merged with
    /// `ignoredCapitalizedWords`). Proper nouns (e.g. "Marcus", "Priya",
    /// "Stripe") are never exempted here.
    static let sentenceStarterWords: Set<String> = ignoredCapitalizedWords.union([
        // Pronouns and contractions
        "i", "i'll", "i'm", "i'd", "i've",
        "we", "we'll", "we're", "we'd", "we've",
        "you", "you'll", "you're", "you'd",
        "it", "it's", "it'll",
        "they", "they'll", "they're",
        "he", "she",
        "that", "that's", "this", "these", "those",
        "there", "there's", "here", "here's",
        // Auxiliaries, imperatives, discourse markers, and common starters
        "let", "let's", "will", "would", "can", "could", "should", "shall",
        "may", "might", "must",
        "do", "don't", "does", "did",
        "have", "has", "had",
        "are", "is", "was", "were", "be",
        "please", "thanks", "thank", "sorry", "sure",
        "yes", "yeah", "yep", "no", "nope", "ok", "okay",
        "great", "good", "perfect", "awesome", "sounds", "happy", "glad",
        "honestly", "actually", "probably", "maybe", "definitely", "totally",
        "just", "also", "plus", "and", "but", "so", "or", "yet", "still",
        "otherwise", "however", "meanwhile", "instead",
        "either", "neither", "both", "all", "most", "some", "any", "every", "each",
        "if", "when", "while", "after", "before", "until", "since", "because",
        "although", "though", "unless", "once", "even",
        "not", "never", "always", "usually", "sometimes",
        "next", "later", "soon", "today", "tomorrow", "tonight",
        "feel", "keep", "send", "check", "try", "make", "take", "give", "go", "see",
        "talk", "chat", "switch", "hold", "push", "save", "skip", "leave", "drop",
        "ping", "call", "text", "email", "reply", "update", "confirm",
        "need", "want", "hope", "think", "believe", "looks", "seems", "works",
        "going", "heading", "running", "waiting", "working", "coming", "getting", "looking",
    ])
}
