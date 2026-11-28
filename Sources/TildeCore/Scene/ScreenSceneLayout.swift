import Foundation

/// Window layout and chrome handling for reply scenes.
///
/// A split-view chat window (Apple Messages is the motivating case: a
/// conversation list on the left, the open transcript on the right; most
/// desktop chat clients share the shape) used to be read as one column.
/// That had two effects. The list's names, timestamps and previews became
/// "turns", and because left/right speaker bucketing measured against the
/// whole window, the list sat on the far left and read as the other party
/// while the transcript's real incoming bubbles, which start a third of the
/// way across the window, centered near the middle and read as `unknown`.
/// The newest "incoming" turn was then a list preview.
///
/// The fix is geometric and app-agnostic: find a clean vertical gutter that
/// separates a narrower list column from a wider pane, where both columns
/// are populated side by side, and keep only the pane, re-measured against
/// its own bounds. A single-column chat never trips it, because its
/// incoming and outgoing bubbles take turns down the window instead of
/// sharing rows.
extension ScreenScene {
    // MARK: - Split-view transcript pane

    /// A gutter is only looked for in this band of the window width. Below
    /// it sit avatars and initials beside their own text; above it the
    /// "left column" would be the wider one, which is not a list.
    private static let gutterMinPosition = 0.12
    private static let gutterMaxPosition = 0.5
    /// The narrowest empty vertical strip that counts as a gutter.
    private static let gutterMinWidth = 0.01
    /// The list column needs at least this many blocks spread over at least
    /// this fraction of the window height: a list fills its column.
    private static let listMinBlocks = 3
    private static let listMinVerticalExtent = 0.4
    /// How many list blocks must share a row with a pane block. This is the
    /// signal that separates two columns from a single chat column, whose
    /// left and right bubbles never sit on the same row.
    private static let sharedRowsMin = 2
    /// The pane must hold real message-shaped content, measured against the
    /// pane's own width, or there is nothing worth keeping on that side.
    private static let paneMinBubbles = 2

    private struct WindowRelativeBlock {
        let block: OCRBlock
        let left: Double
        let right: Double
        let top: Double
        let bottom: Double
    }

    /// Drops the list column of a split-view window and re-stamps the kept
    /// blocks' `windowFrame` with the pane's bounds, so bubble-width gates
    /// and speaker bucketing are measured against the transcript instead of
    /// the whole window. Blocks without a window frame, and windows with no
    /// detectable split, pass through unchanged. Input order is preserved.
    static func transcriptPaneBlocks(of blocks: [OCRBlock]) -> [OCRBlock] {
        var frames: [NormalizedRect] = []
        for block in blocks {
            guard let frame = block.windowFrame, frame.width > 0, frame.height > 0,
                  !frames.contains(frame) else { continue }
            frames.append(frame)
        }
        guard !frames.isEmpty else { return blocks }

        var panes: [(window: NormalizedRect, gutter: Double, pane: NormalizedRect)] = []
        for frame in frames {
            let windowBlocks = blocks.filter { $0.windowFrame == frame }
            guard let gutter = listGutter(in: windowBlocks, frame: frame) else { continue }
            let pane = NormalizedRect(
                x: frame.x + gutter * frame.width,
                y: frame.y,
                width: (1 - gutter) * frame.width,
                height: frame.height
            )
            panes.append((frame, gutter, pane))
        }
        guard !panes.isEmpty else { return blocks }

        return blocks.compactMap { block in
            guard let frame = block.windowFrame,
                  let split = panes.first(where: { $0.window == frame }) else { return block }
            let left = (block.boundingBox.x - frame.x) / frame.width
            guard left >= split.gutter else { return nil }
            return OCRBlock(
                text: block.text,
                boundingBox: block.boundingBox,
                windowOwnerBundleID: block.windowOwnerBundleID,
                windowIdentifier: block.windowIdentifier,
                windowTitle: block.windowTitle,
                windowFrame: split.pane,
                confidence: block.confidence
            )
        }
    }

    /// The window-relative x of the list/pane gutter, or `nil` when the
    /// window reads as a single column. The leftmost qualifying gap wins:
    /// inside a transcript pane, the space between short incoming bubbles
    /// and outgoing ones can look like a second gutter, and choosing it
    /// would throw the incoming side away.
    private static func listGutter(in blocks: [OCRBlock], frame: NormalizedRect) -> Double? {
        let relative = blocks.compactMap { block -> WindowRelativeBlock? in
            guard !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let left = (block.boundingBox.x - frame.x) / frame.width
            let right = left + block.boundingBox.width / frame.width
            // Full-bleed banners and title strips cross every column.
            guard right - left < bubbleMaxWidth else { return nil }
            let top = (block.boundingBox.y - frame.y) / frame.height
            return WindowRelativeBlock(
                block: block,
                left: left,
                right: right,
                top: top,
                bottom: top + block.boundingBox.height / frame.height
            )
        }
        guard relative.count >= listMinBlocks + paneMinBubbles else { return nil }

        var gaps: [(lo: Double, hi: Double)] = []
        var coveredUpTo: Double?
        for item in relative.sorted(by: { $0.left < $1.left }) {
            if let end = coveredUpTo, item.left - end >= gutterMinWidth {
                gaps.append((end, item.left))
            }
            coveredUpTo = max(coveredUpTo ?? item.right, item.right)
        }

        for gap in gaps {
            let gutter = (gap.lo + gap.hi) / 2
            guard gutter >= gutterMinPosition, gutter <= gutterMaxPosition else { continue }
            let list = relative.filter { $0.right <= gap.lo }
            let pane = relative.filter { $0.left >= gap.hi }
            guard list.count >= listMinBlocks else { continue }
            guard let listTop = list.map(\.top).min(),
                  let listBottom = list.map(\.bottom).max(),
                  listBottom - listTop >= listMinVerticalExtent else { continue }
            let paneWidth = 1 - gutter
            let paneBubbles = pane.filter {
                let width = ($0.right - $0.left) / paneWidth
                return width >= bubbleMinWidth && width <= bubbleMaxWidth
            }
            guard paneBubbles.count >= paneMinBubbles else { continue }
            let sharedRows = list.filter { item in pane.contains { sharesRow(item, $0) } }
            guard sharedRows.count >= sharedRowsMin else { continue }
            return gutter
        }
        return nil
    }

    /// Two blocks share a row when they overlap vertically by at least half
    /// the shorter one's height; merely touching boxes do not count.
    private static func sharesRow(_ lhs: WindowRelativeBlock, _ rhs: WindowRelativeBlock) -> Bool {
        let overlap = min(lhs.bottom, rhs.bottom) - max(lhs.top, rhs.top)
        let shorter = min(lhs.bottom - lhs.top, rhs.bottom - rhs.top)
        return shorter > 0 && overlap >= shorter * 0.5
    }

    // MARK: - Conversation chrome

    /// Lines a chat window draws around messages that are not messages: the
    /// service label and compose placeholder ("iMessage", "Text Message •
    /// RCS"), delivery receipts ("Delivered", "Read 9:41 AM"), centered day
    /// and time separators ("Today 9:41 AM", "Yesterday"), and reaction
    /// notices ("Liked “…”", "reacted ♥ to …"). Each rule matches the whole
    /// line, never a word inside a longer message, and the ones a real short
    /// reply could also say (a bare "Read", a bare "Yesterday") only match
    /// where chrome sits: receipts never on the incoming side, separators
    /// only when centered.
    static func isConversationChrome(_ block: OCRBlock) -> Bool {
        let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if isServiceLabel(text) { return true }
        if isReactionNotice(text) { return true }

        let words = text
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
        let speaker = speaker(for: block)
        if let status = statusPhraseLength(words) {
            let rest = Array(words.dropFirst(status))
            if rest.isEmpty { return speaker != .other }
            if isTimestamp(rest) { return true }
        }
        if isTimestamp(words) { return speaker == .unknown }
        return false
    }

    private static let serviceWords: Set<String> = ["imessage", "text", "message", "rcs", "sms", "mms"]

    private static func isServiceLabel(_ text: String) -> Bool {
        let tokens = text
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        guard !tokens.isEmpty, tokens.allSatisfy(serviceWords.contains) else { return false }
        if tokens.contains(where: { ["imessage", "rcs", "sms", "mms"].contains($0) }) { return true }
        return tokens == ["text", "message"]
    }

    private static let statusPhrases: [[String]] = [
        ["sent", "as", "text", "message"],
        ["delivered", "quietly"],
        ["not", "delivered"],
        ["delivered"],
        ["read"],
        ["sent"],
        ["sending"],
        ["sending…"],
        ["sending..."],
        ["seen"],
        ["edited"],
    ]

    /// How many leading words form a delivery-receipt phrase, if any.
    private static func statusPhraseLength(_ words: [String]) -> Int? {
        statusPhrases.first { phrase in
            words.count >= phrase.count && Array(words.prefix(phrase.count)) == phrase
        }?.count
    }

    private static let dayWords: Set<String> = [
        "today", "yesterday",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    private static let timeFillerWords: Set<String> = ["at", "am", "pm", "a.m.", "p.m."]

    /// A line made only of day, date and clock words, with at least one of
    /// them (not just "at" or a bare number).
    private static func isTimestamp(_ words: [String]) -> Bool {
        guard !words.isEmpty else { return false }
        var anchored = false
        for raw in words {
            let word = raw.hasSuffix(".") && !raw.hasSuffix("m.") ? String(raw.dropLast()) : raw
            if dayWords.contains(word) || isClock(word) || isNumericDate(word) {
                anchored = true
            } else if timeFillerWords.contains(word) || isBareNumber(word) {
                continue
            } else {
                return false
            }
        }
        return anchored
    }

    /// "9:41", "9:41am", "5pm".
    private static func isClock(_ word: String) -> Bool {
        var body = Substring(word)
        for suffix in ["am", "pm"] where body.hasSuffix(suffix) {
            body = body.dropLast(suffix.count)
            break
        }
        let parts = body.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 {
            return body.count < word.count && isDigits(parts[0], maxLength: 2)
        }
        return parts.count == 2 && isDigits(parts[0], maxLength: 2)
            && parts[1].count == 2 && isDigits(parts[1], maxLength: 2)
    }

    /// "11/24/26", "2026-11-24".
    private static func isNumericDate(_ word: String) -> Bool {
        let parts = word.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." })
        return (2...3).contains(parts.count) && parts.allSatisfy { isDigits($0, maxLength: 4) }
    }

    private static func isBareNumber(_ word: String) -> Bool {
        isDigits(Substring(word), maxLength: 4)
    }

    private static func isDigits(_ text: Substring, maxLength: Int) -> Bool {
        !text.isEmpty && text.count <= maxLength && text.allSatisfy(\.isASCII) && text.allSatisfy(\.isNumber)
    }

    /// "Liked “see you at 6”", "Laughed at “…”", and "<name> reacted ♥ to
    /// “…”". The quote (or the symbol between "reacted" and "to") is what
    /// keeps ordinary sentences like "loved it" or "she reacted badly to
    /// that" out.
    private static let reactionPatterns: [NSRegularExpression] = [
        #"^(liked|loved|disliked|laughed at|emphasized|emphasised|questioned)\s+["“‘']"#,
        #"\breacted\s+[^\p{L}\s]{1,8}\s+to\b"#,
        #"^reacted\s+with\b"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static func isReactionNotice(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return reactionPatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }
}
