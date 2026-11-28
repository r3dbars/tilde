import Foundation

/// Tolerant comparison between a typed key and the ghost character under the
/// caret. The writer's own character is always what gets inserted; this only
/// decides whether the key "follows" the ghost so the rest of it can stay.
///
/// Letters compare case-insensitively, a straight apostrophe matches either
/// curly single quote, and a straight double quote matches either curly
/// double quote. Everything else must match exactly.
public enum TypeThroughMatch {
    public static func matches(typed: String, ghost: Character) -> Bool {
        guard typed.count == 1, let typedCharacter = typed.first else { return false }
        return matches(typedCharacter, ghost)
    }

    public static func matches(_ typed: Character, _ ghost: Character) -> Bool {
        if typed == ghost { return true }
        return fold(typed) == fold(ghost)
    }

    /// The number of leading characters of `text` that `typed` follows, or
    /// `nil` when `typed` diverges from `text` (or is longer than it).
    public static func matchedPrefixLength(of typed: String, in text: String) -> Int? {
        var textIndex = text.startIndex
        var count = 0
        for typedCharacter in typed {
            guard textIndex < text.endIndex, matches(typedCharacter, text[textIndex]) else {
                return nil
            }
            textIndex = text.index(after: textIndex)
            count += 1
        }
        return count
    }

    /// Rebases a later frame of a stream the writer has typed through onto
    /// the visible remainder. Returns the frame past `consumed` only when the
    /// frame still follows what was typed, starts with the visible remainder,
    /// and is longer than it: a stream may grow a typed-through ghost, never
    /// rewrite, shrink, or repeat it.
    public static func rebasedFrame(
        _ text: String,
        consumed: String,
        visibleRemainder: String
    ) -> String? {
        guard let consumedLength = matchedPrefixLength(of: consumed, in: text) else { return nil }
        let rebased = String(text.dropFirst(consumedLength))
        guard rebased.count > visibleRemainder.count, rebased.hasPrefix(visibleRemainder) else {
            return nil
        }
        return rebased
    }

    private static func fold(_ character: Character) -> String {
        switch character {
        case "\u{2019}", "\u{2018}": return "'"
        case "\u{201C}", "\u{201D}": return "\""
        default:
            return character.isLetter ? String(character).lowercased() : String(character)
        }
    }
}

/// Why a visible ghost left the screen. Fixed tokens only, never text, so the
/// value is safe to log publicly.
public enum GhostCloseReason: String, CaseIterable, Sendable {
    /// The writer typed a character the ghost did not predict.
    case firstCharMismatch = "first-char-mismatch"
    /// The live field no longer matched the ghost's expected field state
    /// (host autocorrect, a lagging host that never settled, or a jump).
    case fieldDrift = "field-drift"
    /// Matching keystrokes consumed the whole ghost.
    case exhausted
    case delete
    case navKey = "nav-key"
    case click
    case commitComposition = "commit-composition"
    case focusLost = "focus-lost"
    case replaced
    case escape
    case accepted

    /// Only a real first-character rejection is a "typed past" outcome for
    /// Reply Lab and the H04 refractory. A field-state drift says nothing
    /// about the suggestion, and exhausting a ghost by typing it is agreement.
    public var countsAsTypedPast: Bool { self == .firstCharMismatch }

    /// The reason a printable key closed a visible ghost.
    public static func afterTypedKey(
        fieldMatched: Bool,
        firstCharacterMatched: Bool
    ) -> GhostCloseReason {
        guard fieldMatched else { return .fieldDrift }
        return firstCharacterMatched ? .exhausted : .firstCharMismatch
    }
}

/// The last few field states a type-through chain expects, oldest first. A
/// Chromium/Electron host applies `insertText` asynchronously, so the next
/// keystroke can read the field as it stood one or two keys earlier. Those
/// states are ones Tilde itself produced, so they are "still settling", not
/// a mismatch; anything else is a true drift.
public struct TypeThroughFieldChain: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let ticket: InlineSuggestionTicket
        public let context: String

        public init(ticket: InlineSuggestionTicket, context: String) {
            self.ticket = ticket
            self.context = context
        }
    }

    public static let capacity = 3

    public private(set) var entries: [Entry] = []

    public init() {}

    public var expected: Entry? { entries.last }

    public mutating func reset(_ entry: Entry? = nil) {
        entries = entry.map { [$0] } ?? []
    }

    public mutating func append(_ entry: Entry) {
        entries.append(entry)
        if entries.count > Self.capacity {
            entries.removeFirst(entries.count - Self.capacity)
        }
    }

    /// True when `live` matches any expected state still in the chain (used to
    /// distinguish a lagging Chromium/Electron host from a real field switch).
    public func containsFieldState(matching live: InlineSuggestionTicket) -> Bool {
        entries.contains { $0.ticket.matchesFieldState(of: live) }
    }

    /// Resolves the live field against the visible ghost. Returns the entry
    /// to advance from when the ghost is still valid, `nil` on a drift.
    /// When `toleratesSettling` is `false` (native hosts) or the chain does
    /// not describe `visible` (it was reset elsewhere), only an exact live
    /// match is accepted.
    public func resolve(
        live: InlineSuggestionTicket,
        liveContext: String,
        visible: InlineSuggestionTicket,
        toleratesSettling: Bool = true
    ) -> (verdict: SpeculativeChainKey.SettleVerdict, entry: Entry?) {
        guard toleratesSettling, let expected, expected.ticket == visible else {
            return visible.matchesFieldState(of: live)
                ? (.settled, Entry(ticket: visible, context: liveContext))
                : (.drifted, nil)
        }
        let verdict = Self.settleVerdict(
            live: live,
            expected: expected.ticket,
            earlierExpected: entries.dropLast().map(\.ticket)
        )
        switch verdict {
        case .settled:
            return (verdict, Entry(ticket: visible, context: liveContext))
        case .stillSettling:
            return (verdict, expected)
        case .drifted:
            return (verdict, nil)
        }
    }

    /// Pure verdict: the live field matches the newest expected state
    /// (`settled`), one of the earlier states this chain produced
    /// (`stillSettling`: the host has not applied the latest keys yet), or
    /// neither (`drifted`).
    public static func settleVerdict(
        live: InlineSuggestionTicket,
        expected: InlineSuggestionTicket,
        earlierExpected: [InlineSuggestionTicket]
    ) -> SpeculativeChainKey.SettleVerdict {
        if expected.matchesFieldState(of: live) { return .settled }
        if earlierExpected.contains(where: { $0.matchesFieldState(of: live) }) {
            return .stillSettling
        }
        return .drifted
    }
}
