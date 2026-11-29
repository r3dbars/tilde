import Foundation

public struct InlineSuggestionTicket: Equatable, Sendable {
    public let clientIdentifier: String
    public let bundleIdentifier: String
    public let contextFingerprint: UInt64
    public let selectionLocation: Int
    public let selectionLength: Int
    public let requestIdentifier: Int

    public init(
        clientIdentifier: String,
        bundleIdentifier: String,
        contextFingerprint: UInt64,
        selectionLocation: Int,
        selectionLength: Int,
        requestIdentifier: Int = 0
    ) {
        self.clientIdentifier = clientIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.contextFingerprint = contextFingerprint
        self.selectionLocation = selectionLocation
        self.selectionLength = selectionLength
        self.requestIdentifier = requestIdentifier
    }

    public static func fingerprint(_ text: String) -> UInt64 {
        text.utf8.reduce(14_695_981_039_346_656_037) { value, byte in
            (value ^ UInt64(byte)) &* 1_099_511_628_211
        }
    }

    public static func boundedContext(_ text: String, utf16Limit: Int) -> String {
        let utf16Text = text as NSString
        return utf16Text.substring(from: max(0, utf16Text.length - max(0, utf16Limit)))
    }

    /// The bounded context after `text` is inserted at a caret whose window
    /// was `boundedContext`. When the caret is known (`selectionLocation >=
    /// 0`) this mirrors `RawContinuationPrompt.stableWindowStart`, the same
    /// quantized window `contextBeforeCaret` reads from the host, so a long
    /// field crossing a quantum boundary still matches the live read.
    public static func advancedContext(
        _ boundedContext: String,
        appending text: String,
        selectionLocation: Int,
        utf16Limit: Int
    ) -> String {
        SpeculativeChainKey.projectedContext(
            beforeAccept: boundedContext,
            accepted: text,
            remainder: "",
            utf16Limit: utf16Limit,
            selectionLocation: selectionLocation
        )
    }

    public func advancing(
        with text: String,
        boundedContext: String,
        utf16Limit: Int
    ) -> Self {
        let utf16Count = text.utf16.count
        let nextLocation = selectionLocation < 0 ? selectionLocation : selectionLocation + utf16Count
        let nextContext = Self.advancedContext(
            boundedContext,
            appending: text,
            selectionLocation: selectionLocation,
            utf16Limit: utf16Limit
        )
        return Self(
            clientIdentifier: clientIdentifier,
            bundleIdentifier: bundleIdentifier,
            contextFingerprint: Self.fingerprint(nextContext),
            selectionLocation: nextLocation,
            selectionLength: 0,
            requestIdentifier: requestIdentifier
        )
    }

    /// A visible suggestion keeps its original request identity while the user
    /// types through it. Only the live field state must still match.
    public func matchesFieldState(of other: Self) -> Bool {
        clientIdentifier == other.clientIdentifier
            && bundleIdentifier == other.bundleIdentifier
            && contextFingerprint == other.contextFingerprint
            && selectionLocation == other.selectionLocation
            && selectionLength == other.selectionLength
    }
}

public struct InlineSuggestionState: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case awaitSuggestion(InlineSuggestionTicket)
        case present(String, InlineSuggestionTicket)
        /// Extends an already-visible streamed suggestion without recording a
        /// second impression. The ticket must still match the live field.
        case update(String, InlineSuggestionTicket)
        case type(String, current: InlineSuggestionTicket?, advanced: InlineSuggestionTicket?)
        case acceptNextWord(
            current: InlineSuggestionTicket?,
            boundedContext: String,
            utf16Limit: Int
        )
        /// `appendsSeparator` moves the following space into the inserted
        /// text, the way a word accept already does, so the writer can keep
        /// typing (or a chained request can fire) without pressing space.
        case acceptAll(current: InlineSuggestionTicket?, appendsSeparator: Bool = false)
        /// Dismisses only the request that still owns pending or visible
        /// state. A late callback cannot erase a newer request.
        case dismissTicket(InlineSuggestionTicket)
        case dismiss
    }

    public enum Effect: Equatable, Sendable {
        case hide
        case insert(String)
        case show(String)
        /// A matching keystroke: insert the writer's own character, then
        /// re-mark `remainder` (nothing when it is empty) in place. Unlike a
        /// `.hide` + `.insert` + `.show` round trip, the host may do this
        /// without painting a blank frame and the ghost keeps its style.
        case typeThrough(String, remainder: String)
        case schedule(afterTyping: String)
        /// A fresh presentation became visible: either nothing was visible
        /// before, or a different suggestion was replaced. The re-show of a
        /// shortened remainder after a matching keystroke or a Tab accept is
        /// a continuation of the same presentation and does not repeat this.
        case shown
        /// The first word-accept of the current presentation. Later Tab
        /// presses that walk further through the same presentation do not
        /// repeat this.
        case accepted
    }

    public private(set) var visibleText = ""
    public private(set) var visibleTicket: InlineSuggestionTicket?
    public private(set) var pendingTicket: InlineSuggestionTicket?
    /// Whether the current presentation has already recorded its one
    /// `.accepted` effect. Reset whenever a new presentation begins.
    private var presentationAccepted = false

    public init() {}

    public var isVisible: Bool { !visibleText.isEmpty }

    public mutating func reduce(_ event: Event) -> [Effect] {
        switch event {
        case let .awaitSuggestion(ticket):
            // A ghost that still matches the live field stays on screen: a
            // newer request may only grow it (see `presentPending`), never
            // blank it while the writer is reading or typing through it.
            if isVisible, let visibleTicket, visibleTicket.matchesFieldState(of: ticket) {
                pendingTicket = ticket
                return []
            }
            let effects: [Effect] = isVisible ? [.hide] : []
            visibleText = ""
            visibleTicket = nil
            pendingTicket = ticket
            return effects

        case let .present(text, ticket):
            guard !text.isEmpty, pendingTicket == ticket else { return [] }
            return presentPending(text, ticket: ticket)

        case let .update(text, ticket):
            guard !text.isEmpty else { return [] }
            if pendingTicket == ticket {
                return presentPending(text, ticket: ticket)
            }
            guard visibleTicket == ticket else { return [] }
            // A stream may only grow the already-visible prefix. Rewrites,
            // shrinking frames, and duplicate frames are ignored so marked
            // text never flickers or moves backwards.
            guard text.count > visibleText.count, text.hasPrefix(visibleText) else { return [] }
            visibleText = text
            // `show` replaces the current marked text in IMKit; no hide/show
            // round-trip keeps streamed updates quiet while the user types.
            return [.show(text)]

        case let .type(grapheme, current, advanced):
            pendingTicket = nil
            guard
                visibleTicket == current,
                let advanced,
                let first = visibleText.first,
                TypeThroughMatch.matches(typed: grapheme, ghost: first)
            else {
                let effects: [Effect] = isVisible
                    ? [.hide, .insert(grapheme), .schedule(afterTyping: grapheme)]
                    : [.insert(grapheme), .schedule(afterTyping: grapheme)]
                visibleText = ""
                visibleTicket = nil
                return effects
            }

            // The writer's own character is inserted (case and quote style
            // included); the rest of the ghost stays as predicted.
            let remainder = String(visibleText.dropFirst())
            visibleText = remainder
            visibleTicket = remainder.isEmpty ? nil : advanced
            // An exhausted ghost asks for the next words, exactly as a key
            // that diverged would.
            return remainder.isEmpty
                ? [.typeThrough(grapheme, remainder: ""), .schedule(afterTyping: grapheme)]
                : [.typeThrough(grapheme, remainder: remainder)]

        case let .acceptNextWord(current, boundedContext, utf16Limit):
            pendingTicket = nil
            guard isVisible, let current, visibleTicket == current else {
                let effects: [Effect] = isVisible ? [.hide] : []
                visibleText = ""
                visibleTicket = nil
                return effects
            }
            let rawAccepted = Self.nextWordPrefix(in: visibleText)
            let rawRemainder = visibleText.dropFirst(rawAccepted.count)
            let remainder = String(rawRemainder.drop(while: \Character.isWhitespace))
            let accepted = rawAccepted.contains(where: { !$0.isWhitespace })
                && rawAccepted.last?.isWhitespace != true
                ? rawAccepted + " "
                : rawAccepted
            let recordAccepted = !presentationAccepted
            presentationAccepted = true
            visibleText = remainder
            visibleTicket = remainder.isEmpty
                ? nil
                : current.advancing(
                    with: accepted,
                    boundedContext: boundedContext,
                    utf16Limit: utf16Limit
                )
            var effects: [Effect] = remainder.isEmpty
                ? [.hide, .insert(accepted)]
                : [.hide, .insert(accepted), .show(remainder)]
            if recordAccepted { effects.append(.accepted) }
            return effects

        case let .acceptAll(current, appendsSeparator):
            pendingTicket = nil
            guard isVisible, let current, visibleTicket == current else {
                let effects: [Effect] = isVisible ? [.hide] : []
                visibleText = ""
                visibleTicket = nil
                return effects
            }
            let accepted = appendsSeparator && visibleText.last?.isWhitespace != true
                ? visibleText + " "
                : visibleText
            visibleText = ""
            visibleTicket = nil
            presentationAccepted = true
            return [.hide, .insert(accepted), .accepted]

        case let .dismissTicket(ticket):
            guard pendingTicket == ticket || visibleTicket == ticket else { return [] }
            let effects: [Effect] = visibleTicket == ticket && isVisible ? [.hide] : []
            if pendingTicket == ticket { pendingTicket = nil }
            if visibleTicket == ticket {
                visibleText = ""
                visibleTicket = nil
            }
            return effects

        case .dismiss:
            pendingTicket = nil
            let effects: [Effect] = isVisible ? [.hide] : []
            visibleText = ""
            visibleTicket = nil
            return effects
        }
    }

    /// A result for the pending request. With nothing visible it is a fresh
    /// presentation. While a ghost that matches the field is visible, the
    /// result may only replace it by growing it: it must start with the
    /// visible remainder and be longer. Empty, shorter, and diverging results
    /// are dropped silently and the request stays pending, so a later, longer
    /// frame of the same stream can still extend the ghost.
    private mutating func presentPending(_ text: String, ticket: InlineSuggestionTicket) -> [Effect] {
        if isVisible {
            guard text.count > visibleText.count, text.hasPrefix(visibleText) else { return [] }
            pendingTicket = nil
            visibleText = text
            visibleTicket = ticket
            return [.show(text)]
        }
        pendingTicket = nil
        visibleText = text
        visibleTicket = ticket
        presentationAccepted = false
        return [.shown, .show(text)]
    }

    /// Includes whitespace before the first visible word. Acceptance moves the
    /// following separator into the inserted text so the user can type again
    /// immediately while repeated Tab presses still advance one word at a time.
    private static func nextWordPrefix(in text: String) -> String {
        guard let wordStart = text.firstIndex(where: { !$0.isWhitespace }) else {
            return text
        }
        guard let nextSeparator = text[wordStart...].firstIndex(where: \Character.isWhitespace) else {
            return text
        }
        return String(text[..<nextSeparator])
    }
}

/// Pure identity & projected-context math for speculative chained-Tab prefetch.
/// While the user is accepting a multi-word ghost word-by-word (Tab), the
/// keyboard already knows the exact bounded context that exhausting the visible
/// ghost will produce (`currentContext + accepted + remainder + " "`). Keying
/// the prefetched continuation on `(clientIdentifier, bundleIdentifier,
/// contextFingerprint)` guarantees a stale or mismatched field can never
/// consume a speculative result.
public struct SpeculativeChainKey: Equatable, Sendable {
    public let clientIdentifier: String
    public let bundleIdentifier: String
    public let contextFingerprint: UInt64

    public init(
        clientIdentifier: String,
        bundleIdentifier: String,
        contextFingerprint: UInt64
    ) {
        self.clientIdentifier = clientIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.contextFingerprint = contextFingerprint
    }

    public init(clientIdentifier: String, bundleIdentifier: String, context: String) {
        self.init(
            clientIdentifier: clientIdentifier,
            bundleIdentifier: bundleIdentifier,
            contextFingerprint: InlineSuggestionTicket.fingerprint(context)
        )
    }

    /// Computes the exact bounded context after accepting `accepted` and the
    /// remaining visible words `remainder` (plus the trailing separator that
    /// word-accept / chaining appends). When `selectionLocation` is known
    /// (>= 0), mirrors `RawContinuationPrompt.stableWindowStart` so crossing
    /// `utf16Limit` produces the exact quantized window `contextBeforeCaret`
    /// will read from the host field.
    public static func projectedContext(
        beforeAccept: String,
        accepted: String,
        remainder: String,
        utf16Limit: Int,
        selectionLocation: Int = -1
    ) -> String {
        let inserted: String
        if remainder.isEmpty {
            inserted = accepted
        } else {
            let suffix = remainder.last?.isWhitespace == true ? remainder : remainder + " "
            inserted = accepted + suffix
        }
        let combined = beforeAccept + inserted
        guard selectionLocation >= 0 else {
            return InlineSuggestionTicket.boundedContext(combined, utf16Limit: utf16Limit)
        }
        let beforeNS = beforeAccept as NSString
        let combinedNS = combined as NSString
        let oldStart = max(0, selectionLocation - beforeNS.length)
        let newEnd = selectionLocation + (inserted as NSString).length
        let newStart = RawContinuationPrompt.stableWindowStart(end: newEnd, limit: utf16Limit)
        let dropUTF16 = max(0, newStart - oldStart)
        guard dropUTF16 < combinedNS.length else { return "" }
        return combinedNS.substring(from: dropUTF16)
    }

    /// Result of checking a Chromium/Electron host's live field after a
    /// chained accept while awaiting asynchronous `insertText` settlement.
    public enum SettleVerdict: Equatable, Sendable {
        /// Live field matches the projected post-accept context: ready to present.
        case settled
        /// Live field still reflects the pre-accept context: host has not committed `insertText` yet.
        case stillSettling
        /// Live field moved elsewhere: bail to a fresh chained request.
        case drifted
    }

    public static func settleVerdict(
        liveFingerprint: UInt64,
        expectedFingerprint: UInt64,
        preAcceptFingerprint: UInt64?
    ) -> SettleVerdict {
        if liveFingerprint == expectedFingerprint { return .settled }
        if let preAcceptFingerprint, liveFingerprint == preAcceptFingerprint {
            return .stillSettling
        }
        return .drifted
    }
}
