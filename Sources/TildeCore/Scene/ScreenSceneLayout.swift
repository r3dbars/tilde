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
/// are populated side by side in the body of the window, and keep only the
/// pane, measuring speaker alignment and min-width against the pane while
/// keeping the max-width banner gate against the original window. A
/// single-column chat never trips it, because its incoming and outgoing
/// bubbles take turns down the window instead of sharing rows.
extension ScreenScene {
    // MARK: - Split-view transcript pane

    /// A gutter is only looked for in this band of the window width. Below
    /// it sit avatars and initials beside their own text; above it the
    /// "left column" would be the wider one, which is not a list.
    ///
    /// Layouts outside this shape — RTL split views (sidebar on the right),
    /// ultrawide windows whose sidebar is narrower than `0.12`, and browser
    /// tab strips (horizontal top chrome with no side-by-side list column) —
    /// safely fall back to the unsplit single-column path rather than
    /// risking a false split.
    private static let gutterMinPosition = 0.12
    private static let gutterMaxPosition = 0.5
    /// The narrowest empty vertical strip that counts as a gutter.
    private static let gutterMinWidth = 0.01
    /// The list column needs at least this many blocks spread over at least
    /// this fraction of the window height: a list fills its column.
    private static let listMinBlocks = 3
    private static let listMinVerticalExtent = 0.4
    /// Ignore rows in the top and bottom 10% of the window when counting
    /// side-by-side shared rows so a single-column chat's header (name left
    /// / action button right) and compose bar (placeholder left / "Send"
    /// right) never masquerade as two columns.
    private static let sharedRowMinY = 0.10
    private static let sharedRowMaxY = 0.90
    /// How many pane blocks in the window body (y 0.10...0.90) must share a
    /// row with some body-band list block: at least `sharedRowsMin` AND at
    /// least 50% of body-band pane blocks. Measuring on the pane side keeps
    /// full-height sidebars (40-52+ blocks) with a sparse 3-10 bubble
    /// transcript splitting reliably, while single-column chats still fail
    /// because their alternating bubbles do not share rows.
    private static let sharedRowsMin = 3
    private static let sharedRowsMinPercent = 50
    /// The pane must hold real message-shaped content, measured against the
    /// pane's own width (min) and window width (max), or there is nothing
    /// worth keeping on that side.
    private static let paneMinBubbles = 2

    struct TranscriptPaneSplit {
        let kept: [OCRBlock]
        let dropped: [OCRBlock]
    }

    private struct WindowRelativeBlock {
        let block: OCRBlock
        let left: Double
        let right: Double
        let top: Double
        let bottom: Double
    }

    /// Drops the list column of a split-view window and attaches the pane's
    /// bounds as `paneFrame` alongside the original `windowFrame`, so
    /// speaker bucketing and `bubbleMinWidth` are measured against the
    /// transcript pane while `bubbleMaxWidth` stays measured against the
    /// whole window. Blocks without a window frame, and windows with no
    /// detectable split, pass through unchanged. Input order is preserved.
    static func transcriptPaneBlocks(
        of blocks: [OCRBlock],
        normalizedField: String = "",
        targetRegion: NormalizedRect? = nil
    ) -> [OCRBlock] {
        transcriptPaneSplit(
            of: blocks,
            normalizedField: normalizedField,
            targetRegion: targetRegion
        ).kept
    }

    /// Same split-view isolation as `transcriptPaneBlocks(of:)`, returning
    /// both the kept pane blocks and any dropped list-column blocks so
    /// callers can run fail-closed sensitivity checks strictly when blocks
    /// were actually dropped.
    static func transcriptPaneSplit(
        of blocks: [OCRBlock],
        normalizedField: String = "",
        targetRegion: NormalizedRect? = nil
    ) -> TranscriptPaneSplit {
        var frames: [NormalizedRect] = []
        for block in blocks {
            guard let frame = block.windowFrame, frame.width > 0, frame.height > 0,
                  !frames.contains(frame) else { continue }
            frames.append(frame)
        }
        guard !frames.isEmpty else { return TranscriptPaneSplit(kept: blocks, dropped: []) }

        var panes: [(window: NormalizedRect, gutter: Double, pane: NormalizedRect)] = []
        for frame in frames {
            let windowBlocks = blocks.filter { $0.windowFrame == frame }
            guard let gutter = listGutter(
                in: windowBlocks,
                frame: frame,
                normalizedField: normalizedField,
                targetRegion: targetRegion
            ) else { continue }
            let pane = NormalizedRect(
                x: frame.x + gutter * frame.width,
                y: frame.y,
                width: (1 - gutter) * frame.width,
                height: frame.height
            )
            panes.append((frame, gutter, pane))
        }
        guard !panes.isEmpty else { return TranscriptPaneSplit(kept: blocks, dropped: []) }

        var kept: [OCRBlock] = []
        var dropped: [OCRBlock] = []
        kept.reserveCapacity(blocks.count)
        for block in blocks {
            guard let frame = block.windowFrame,
                  let split = panes.first(where: { $0.window == frame }) else {
                kept.append(block)
                continue
            }
            let left = (block.boundingBox.x - frame.x) / frame.width
            guard left >= split.gutter else {
                dropped.append(block)
                continue
            }
            kept.append(OCRBlock(
                text: block.text,
                boundingBox: block.boundingBox,
                windowOwnerBundleID: block.windowOwnerBundleID,
                windowIdentifier: block.windowIdentifier,
                windowTitle: block.windowTitle,
                windowFrame: frame,
                paneFrame: split.pane,
                confidence: block.confidence
            ))
        }
        return TranscriptPaneSplit(kept: kept, dropped: dropped)
    }

    /// The window-relative x of the list/pane gutter, or `nil` when the
    /// window reads as a single column. The leftmost qualifying gap wins:
    /// inside a transcript pane, the space between short incoming bubbles
    /// and outgoing ones can look like a second gutter, and choosing it
    /// would throw the incoming side away.
    private static func listGutter(
        in blocks: [OCRBlock],
        frame: NormalizedRect,
        normalizedField: String,
        targetRegion: NormalizedRect?
    ) -> Double? {
        let relative = blocks.compactMap { block -> WindowRelativeBlock? in
            guard block.text.contains(where: { !$0.isWhitespace }) else { return nil }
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
        guard !gaps.isEmpty else { return nil }

        // Lazily compute the compose-field anchor only when at least one
        // candidate gutter sits in the valid horizontal band, avoiding a
        // full-window text normalization scan on unsplit windows.
        var computedComposeAnchor = false
        var composeAnchorLeft: Double?
        let targetRegionCenter: Double? = targetRegion.flatMap { region in
            let center = (region.centerX - frame.x) / frame.width
            let centerY = (region.y + region.height / 2 - frame.y) / frame.height
            guard center >= 0, center <= 1, centerY >= 0, centerY <= 1 else { return nil }
            return center
        }

        for gap in gaps {
            let gutter = (gap.lo + gap.hi) / 2
            guard gutter >= gutterMinPosition, gutter <= gutterMaxPosition else { continue }
            if !computedComposeAnchor {
                computedComposeAnchor = true
                if let composeAnchor = composeFieldMatches(in: blocks, normalizedField: normalizedField)
                    .max(by: { $0.boundingBox.y < $1.boundingBox.y }) {
                    composeAnchorLeft = (composeAnchor.boundingBox.x - frame.x) / frame.width
                }
            }
            if let composeAnchorLeft, composeAnchorLeft < gutter { continue }
            if let targetRegionCenter, targetRegionCenter < gutter { continue }
            let list = relative.filter { $0.right <= gap.lo }
            let pane = relative.filter { $0.left >= gap.hi }
            guard list.count >= listMinBlocks else { continue }
            guard let listTop = list.map(\.top).min(),
                  let listBottom = list.map(\.bottom).max(),
                  listBottom - listTop >= listMinVerticalExtent else { continue }
            let paneWidth = 1 - gutter
            let paneBubbles = pane.filter {
                let windowWidth = $0.right - $0.left
                let paneRelativeWidth = windowWidth / paneWidth
                return paneRelativeWidth >= bubbleMinWidth && windowWidth <= bubbleMaxWidth
            }
            guard paneBubbles.count >= paneMinBubbles else { continue }
            let bodyList = list.filter(inSharedRowBodyBand)
            guard !bodyList.isEmpty else { continue }
            let bodyPane = pane.filter(inSharedRowBodyBand)
            let requiredSharedRows = max(
                sharedRowsMin,
                (bodyPane.count * sharedRowsMinPercent + 99) / 100
            )
            guard bodyPane.count >= requiredSharedRows else { continue }
            if hasSharedRows(
                bodyPane: bodyPane,
                bodyList: bodyList,
                required: requiredSharedRows
            ) {
                return gutter
            }
        }
        return nil
    }

    private static func hasSharedRows(
        bodyPane: [WindowRelativeBlock],
        bodyList: [WindowRelativeBlock],
        required: Int
    ) -> Bool {
        let sortedPane = bodyPane.sorted { $0.top < $1.top }
        let sortedList = bodyList.sorted { $0.top < $1.top }
        var runningMaxBottom: [Double] = []
        runningMaxBottom.reserveCapacity(sortedList.count)
        var maxBottom = -Double.infinity
        for item in sortedList {
            if item.bottom > maxBottom { maxBottom = item.bottom }
            runningMaxBottom.append(maxBottom)
        }

        var sharedRows = 0
        var startIndex = 0
        for paneItem in sortedPane {
            while startIndex < sortedList.count && runningMaxBottom[startIndex] <= paneItem.top {
                startIndex += 1
            }
            var listIndex = startIndex
            while listIndex < sortedList.count && sortedList[listIndex].top < paneItem.bottom {
                if sharesRow(paneItem, sortedList[listIndex]) {
                    sharedRows += 1
                    if sharedRows >= required { return true }
                    break
                }
                listIndex += 1
            }
        }
        return false
    }

    private static func inSharedRowBodyBand(_ block: WindowRelativeBlock) -> Bool {
        block.top >= sharedRowMinY && block.bottom <= sharedRowMaxY
    }

    /// Two blocks share a row when they overlap vertically by at least half
    /// the shorter one's height; merely touching boxes do not count.
    private static func sharesRow(_ lhs: WindowRelativeBlock, _ rhs: WindowRelativeBlock) -> Bool {
        let overlap = min(lhs.bottom, rhs.bottom) - max(lhs.top, rhs.top)
        let shorter = min(lhs.bottom - lhs.top, rhs.bottom - rhs.top)
        return shorter > 0 && overlap >= shorter * 0.5
    }

    // MARK: - Conversation chrome

    /// Bare service labels ("SMS", "iMessage", "Text Message") only count as
    /// chrome when centered (`unknown` speaker) or in the bottom compose band.
    private static let serviceLabelBottomBandMinY = 0.85
    /// A bare receipt word ("Delivered", "Sent", "Read", "Seen", "Edited")
    /// only counts as chrome when its line height is strictly below this
    /// fraction of the pane's median message line height AND it sits
    /// directly below a `self` bubble.
    private static let receiptMaxHeightRatio = 0.85
    private static let receiptMaxGapRatio = 1.5

    private enum BlockChromeVerdict {
        case empty
        case unconditionalChrome
        case bareReceipt
        case centeredTimestamp
        case message
    }

    private struct ChromeClassifiedBlock {
        let block: OCRBlock
        let speaker: Speaker
        let verdict: BlockChromeVerdict
    }

    /// Filters chat-window chrome out of a pane's blocks with full neighbor
    /// and line-height context:
    /// - Service labels: compound badges ("Text Message • RCS") anywhere;
    ///   bare labels ("SMS", "iMessage", "Text Message") only in the bottom
    ///   band or on unknown-speaker lines.
    /// - Anchored reaction notices ("Liked “…”", "<name> reacted ♥ to “…”").
    /// - Delivery receipts: "Delivered"/"Read"/"Seen" followed by a
    ///   timestamp, unambiguous multi-word system statuses ("Sent as Text
    ///   Message", "Delivered Quietly"), or a bare receipt word whose height
    ///   is clearly smaller than the pane's median message line height AND
    ///   sits directly below a `self` bubble.
    /// - Centered day/time separators ("Today 9:41 AM", "Yesterday") only
    ///   when vertically separated from the block above (never a wrapped
    ///   continuation of a multi-line message).
    ///
    /// Order-independent: geometry is evaluated in top-to-bottom order and
    /// surviving blocks are returned in deterministic reading order. Each
    /// block's standalone chrome verdict is computed once and reused by both
    /// `medianMessageLineHeight` and the filtering pass.
    static func filteringConversationChrome(from blocks: [OCRBlock]) -> [OCRBlock] {
        let sorted = blocks.sorted { lhs, rhs in
            if lhs.boundingBox.y != rhs.boundingBox.y { return lhs.boundingBox.y < rhs.boundingBox.y }
            if lhs.boundingBox.x != rhs.boundingBox.x { return lhs.boundingBox.x < rhs.boundingBox.x }
            return lhs.text < rhs.text
        }
        let classified = sorted.map { block -> ChromeClassifiedBlock in
            let blockSpeaker = speaker(for: block)
            let verdict = chromeVerdict(for: block, speaker: blockSpeaker)
            return ChromeClassifiedBlock(block: block, speaker: blockSpeaker, verdict: verdict)
        }
        let medianHeight = medianMessageLineHeight(in: classified)

        struct MessageRun {
            let block: OCRBlock
            let speaker: Speaker
            let lastLineHeight: Double
        }

        var kept: [OCRBlock] = []
        kept.reserveCapacity(classified.count)
        var lastRun: MessageRun?

        for entry in classified {
            let block = entry.block
            let blockSpeaker = entry.speaker
            switch entry.verdict {
            case .empty:
                kept.append(block)
                continue
            case .unconditionalChrome:
                continue
            case .bareReceipt:
                if blockSpeaker != .other,
                   let medianHeight,
                   block.boundingBox.height < medianHeight * receiptMaxHeightRatio,
                   let run = lastRun,
                   run.speaker == .selfSpeaker,
                   isDirectlyBelow(block, previous: run.block, medianHeight: medianHeight) {
                    continue
                }
            case .centeredTimestamp, .message:
                break
            }

            let isContinuation: Bool
            if let run = lastRun {
                isContinuation = isWrappedContinuation(
                    block,
                    below: run.block,
                    previousLineHeight: run.lastLineHeight
                )
            } else {
                isContinuation = false
            }

            if entry.verdict == .centeredTimestamp, !isContinuation {
                continue
            }

            kept.append(block)
            if isContinuation, let run = lastRun {
                let bottom = max(
                    run.block.boundingBox.y + run.block.boundingBox.height,
                    block.boundingBox.y + block.boundingBox.height
                )
                let right = max(
                    run.block.boundingBox.x + run.block.boundingBox.width,
                    block.boundingBox.x + block.boundingBox.width
                )
                let left = min(run.block.boundingBox.x, block.boundingBox.x)
                let extended = OCRBlock(
                    text: run.block.text + " " + block.text,
                    boundingBox: NormalizedRect(
                        x: left,
                        y: run.block.boundingBox.y,
                        width: right - left,
                        height: bottom - run.block.boundingBox.y
                    ),
                    windowOwnerBundleID: run.block.windowOwnerBundleID,
                    windowIdentifier: run.block.windowIdentifier,
                    windowTitle: run.block.windowTitle,
                    windowFrame: run.block.windowFrame,
                    paneFrame: run.block.paneFrame,
                    confidence: run.block.confidence
                )
                let effectiveSpeaker = run.speaker != .unknown ? run.speaker : blockSpeaker
                lastRun = MessageRun(
                    block: extended,
                    speaker: effectiveSpeaker,
                    lastLineHeight: block.boundingBox.height
                )
            } else {
                lastRun = MessageRun(
                    block: block,
                    speaker: blockSpeaker,
                    lastLineHeight: block.boundingBox.height
                )
            }
        }
        return kept
    }

    /// Single-block chrome predicate for rules that do not depend on
    /// neighboring blocks or pane line heights: service labels (with bare
    /// labels restricted to the bottom band or unknown-speaker lines),
    /// anchored whole-line reaction notices, timestamped or multi-word
    /// delivery receipts, and centered day/time separators. Bare single-word
    /// receipt terms ("Sent", "Read", "Seen", "Delivered", "Edited") require
    /// pane context (`filteringConversationChrome(from:)`) so real short
    /// self replies are never dropped here.
    static func isConversationChrome(_ block: OCRBlock) -> Bool {
        let verdict = chromeVerdict(for: block, speaker: speaker(for: block))
        return verdict == .unconditionalChrome || verdict == .centeredTimestamp
    }

    private static let chromeLeadingLetterWords: Set<String> = {
        var words: Set<String> = [
            "imessage", "text", "message", "rcs", "sms", "mms",
            "delivered", "read", "seen", "sent", "not", "edited", "sending",
            "at", "am", "pm",
        ]
        for day in dayWords {
            words.insert(String(day))
        }
        return words
    }()

    private static func trimmedSubstring(_ text: String) -> Substring {
        var start = text.startIndex
        while start < text.endIndex && text[start].isWhitespace {
            start = text.index(after: start)
        }
        var end = text.endIndex
        while end > start {
            let prev = text.index(before: end)
            if text[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return text[start..<end]
    }

    private static func chromeVerdict(for block: OCRBlock, speaker blockSpeaker: Speaker) -> BlockChromeVerdict {
        let trimmed = trimmedSubstring(block.text)
        guard !trimmed.isEmpty else { return .empty }
        if isReactionNotice(trimmed) { return .unconditionalChrome }

        // Exact O(1) first-word bailout: if the first whitespace/comma-
        // delimited token is purely alphabetic and not in the union of words
        // that can begin a service label, receipt, or timestamp, no chrome
        // rule can match, so skip lowercasing and splitting the rest of the
        // line.
        let firstWordEnd = trimmed.firstIndex(where: { $0.isWhitespace || $0 == "," }) ?? trimmed.endIndex
        let firstWord = trimmed[..<firstWordEnd]
        if firstWord.allSatisfy(\.isLetter) && !chromeLeadingLetterWords.contains(firstWord.lowercased()) {
            return .message
        }

        let lowered = trimmed.lowercased()
        if isServiceLabelChrome(lowered: lowered, block: block, speaker: blockSpeaker) {
            return .unconditionalChrome
        }

        let words = lowered.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        if isTimestampedOrSystemReceipt(words, speaker: blockSpeaker) {
            return .unconditionalChrome
        }
        if isBareReceiptWord(words) {
            return .bareReceipt
        }
        if blockSpeaker == .unknown, isTimestamp(words) {
            return .centeredTimestamp
        }
        return .message
    }

    private static func medianMessageLineHeight(in classified: [ChromeClassifiedBlock]) -> Double? {
        let candidateHeights = classified.compactMap { entry -> Double? in
            guard entry.verdict == .message,
                  entry.block.boundingBox.height > 0,
                  isBubbleCandidate(entry.block) else { return nil }
            return entry.block.boundingBox.height
        }
        let heights: [Double]
        if !candidateHeights.isEmpty {
            heights = candidateHeights.sorted()
        } else {
            heights = classified.compactMap { entry -> Double? in
                guard entry.block.boundingBox.height > 0,
                      entry.verdict != .empty,
                      entry.verdict != .bareReceipt else { return nil }
                return entry.block.boundingBox.height
            }.sorted()
        }
        guard !heights.isEmpty else { return nil }
        let mid = heights.count / 2
        return heights.count.isMultiple(of: 2)
            ? (heights[mid - 1] + heights[mid]) / 2
            : heights[mid]
    }

    private static func isDirectlyBelow(
        _ block: OCRBlock,
        previous: OCRBlock,
        medianHeight: Double
    ) -> Bool {
        guard block.windowOwnerBundleID == previous.windowOwnerBundleID else { return false }
        let previousBottom = previous.boundingBox.y + previous.boundingBox.height
        let gap = block.boundingBox.y - previousBottom
        guard gap >= -block.boundingBox.height * 0.25,
              gap <= medianHeight * receiptMaxGapRatio else { return false }
        let blockLeft = block.boundingBox.x
        let blockRight = blockLeft + block.boundingBox.width
        let prevLeft = previous.boundingBox.x
        let prevRight = prevLeft + previous.boundingBox.width
        return min(blockRight, prevRight) > max(blockLeft, prevLeft)
    }

    private static let transportServiceWords: Set<Substring> = ["imessage", "rcs", "sms", "mms"]
    private static let serviceWords: Set<Substring> = ["imessage", "text", "message", "rcs", "sms", "mms"]

    private static func isServiceLabelChrome(lowered: String, block: OCRBlock, speaker: Speaker) -> Bool {
        let tokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !tokens.isEmpty, tokens.allSatisfy(serviceWords.contains) else { return false }
        let isBare = (tokens.count == 2 && tokens[0] == "text" && tokens[1] == "message")
            || (tokens.count == 1 && transportServiceWords.contains(tokens[0]))
        if isBare {
            return speaker == .unknown || windowRelativeY(of: block) >= serviceLabelBottomBandMinY
        }
        return tokens.contains(where: transportServiceWords.contains)
    }

    /// Multi-word system status notices that are unambiguous receipt chrome.
    private static let systemReceiptPhrases: [[Substring]] = [
        ["sent", "as", "text", "message"],
        ["delivered", "quietly"],
    ]

    /// Receipt prefixes that count as chrome when followed by a timestamp
    /// (e.g. "Delivered 9:41 AM", "Read 9:41 AM", "Seen Yesterday").
    private static let timestampedReceiptHeads: Set<Substring> = ["delivered", "read", "seen"]

    /// Bare receipt words/phrases that could also be a real short self reply
    /// ("Sent", "Read", "Seen", "Delivered", "Edited") and therefore require
    /// smaller receipt line height + sitting directly below a self bubble.
    private static let bareReceiptPhrases: [[Substring]] = [
        ["not", "delivered"],
        ["delivered"],
        ["read"],
        ["seen"],
        ["sent"],
        ["edited"],
        ["sending"],
        ["sending…"],
        ["sending..."],
    ]

    private static func isTimestampedOrSystemReceipt(_ words: [Substring], speaker: Speaker) -> Bool {
        if let first = words.first,
           timestampedReceiptHeads.contains(first),
           words.count >= 2,
           isTimestamp(words.dropFirst()) {
            return true
        }
        for phrase in systemReceiptPhrases where words.count >= phrase.count && words.prefix(phrase.count).elementsEqual(phrase) {
            let rest = words.dropFirst(phrase.count)
            if rest.isEmpty { return speaker != .other }
            if isTimestamp(rest) { return true }
        }
        return false
    }

    private static func isBareReceiptWord(_ words: [Substring]) -> Bool {
        bareReceiptPhrases.contains(where: { $0.elementsEqual(words) })
    }

    private static let dayWords: Set<Substring> = [
        "today", "yesterday",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    private static let timeFillerWords: Set<Substring> = ["at", "am", "pm", "a.m.", "p.m."]

    /// A line made only of day, date and clock words, with at least one of
    /// them (not just "at" or a bare number).
    private static func isTimestamp<C: Collection>(_ words: C) -> Bool where C.Element == Substring {
        guard !words.isEmpty else { return false }
        var anchored = false
        for raw in words {
            let word = raw.hasSuffix(".") && !raw.hasSuffix("m.") ? raw.dropLast() : raw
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
    private static func isClock(_ word: Substring) -> Bool {
        var body = word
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
    private static func isNumericDate(_ word: Substring) -> Bool {
        let parts = word.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." })
        return (2...3).contains(parts.count) && parts.allSatisfy { isDigits($0, maxLength: 4) }
    }

    private static func isBareNumber(_ word: Substring) -> Bool {
        isDigits(word, maxLength: 4)
    }

    private static func isDigits(_ text: Substring, maxLength: Int) -> Bool {
        !text.isEmpty && text.count <= maxLength && text.allSatisfy(\.isASCII) && text.allSatisfy(\.isNumber)
    }

    /// Closing quotation characters that every anchored reaction notice must
    /// end with; used as an exact O(1) pre-check before calling ICU regex.
    private static let closingQuoteCharacters: Set<Character> = ["\"", "”", "’", "'"]

    /// Combined whole-line anchored reaction notice pattern: "Liked “see you
    /// at 6”", "Laughed at “…”", "<name> reacted ♥ to “…”", and "reacted with
    /// 😂 to “…”". Requiring both a whole-line anchor and a closing quote at
    /// the end keeps ordinary sentences ("lol she reacted 😂 to my text",
    /// "Loved “Dune” honestly", "reacted with shock tbh") untouched.
    private static let reactionPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^(?:(?:liked|loved|disliked|laughed at|emphasized|emphasised|questioned)\s+|\S+(?:\s\S+)?\s+reacted\s+\S{1,8}\s+to\s+|reacted\s+with\s+[^\p{L}\s]{1,8}\s+to\s+)["“‘'].*["”’']$"#,
        options: [.caseInsensitive]
    )

    private static func isReactionNotice(_ text: Substring) -> Bool {
        guard let last = text.last, closingQuoteCharacters.contains(last),
              let reactionPattern else { return false }
        let string = String(text)
        let range = NSRange(string.startIndex..., in: string)
        return reactionPattern.firstMatch(in: string, range: range) != nil
    }
}
