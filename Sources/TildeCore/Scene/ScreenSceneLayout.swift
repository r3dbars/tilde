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
    private static let gutterMaxPosition = 0.45
    /// The narrowest empty vertical strip that counts as a gutter.
    private static let gutterMinWidth = 0.01
    /// The list column needs at least this many blocks spread over at least
    /// this fraction of the window height: a list fills its column.
    private static let listMinBlocks = 3
    private static let listMinVerticalExtent = 0.4
    /// Maximum median line length (characters) for a sidebar list column.
    private static let listMaxMedianLineLength = 80
    /// Tolerance around the median vertical step when checking whether a list
    /// column repeats on a regular row pitch.
    private static let listPitchToleranceRatio = 0.30
    /// Dense-sidebar threshold for allowing a split when the open transcript
    /// pane currently shows only 1–2 body bubbles (e.g. a brand-new Messages
    /// thread) and every pane body block shares a row with the list.
    private static let sparsePaneDenseListMinBodyBlocks = 8
    /// Ignore rows in the top and bottom 10% of the window when counting
    /// side-by-side shared rows so a single-column chat's header (name left
    /// / action button right) and compose bar (placeholder left / "Send"
    /// right) never masquerade as two columns.
    private static let sharedRowMinY = 0.10
    private static let sharedRowMaxY = 0.90
    /// How many pane bubble blocks whose vertical center lies within the list
    /// column's vertical extent must share a row with some body-band list
    /// block: at least `sharedRowsMin` AND at least `sharedRowsMinPercent`%
    /// of those overlapping pane blocks (or all 1–2 body pane blocks when the
    /// sidebar is dense with a regular row pitch). Measuring only over the
    /// vertical overlap band lets short channel sidebars (Slack, Discord)
    /// split reliably without letting chance overlap in dense panes flip the
    /// decision across scroll shifts.
    private static let sharedRowsMin = 3
    private static let sharedRowsMinPercent = 33
    /// The pane must hold real message-shaped content, measured against the
    /// pane's own width (min) and window width (max), or there is nothing
    /// worth keeping on that side.
    private static let paneMinBubbles = 2
    /// Minimum horizontal origin spread (as a fraction of pane width) that
    /// counts as bubble-like alignment variety (e.g. left incoming bubbles vs
    /// right outgoing bubbles or centered timestamps).
    private static let paneAlignmentVarietyMinSpan = 0.18
    /// Minimum width spread (as a fraction of pane width) for single-margin
    /// chat panes (Slack, Discord) to distinguish message clusters from
    /// uniform prose or compact single-column chats.
    private static let paneClusterWidthVarietyMinSpan = 0.15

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

        var height: Double { bottom - top }
        var width: Double { right - left }
        var centerY: Double { (top + bottom) / 2 }
    }

    /// Drops the list column of a split-view window and attaches the pane's
    /// bounds as `paneFrame` alongside the original `windowFrame`, so
    /// speaker bucketing and `bubbleMinWidth` are measured against the
    /// transcript pane while `bubbleMaxWidth` stays measured against the
    /// whole window. Blocks without a window frame, and windows with no
    /// detectable split, pass through unchanged. Input order is preserved.
    ///
    /// Note: the compose-field left-column guard requires typed text
    /// (`normalizedField`) matching a lower-half compose block to know the
    /// user is typing on the left; when the field is empty (e.g. an IDE with
    /// a left-docked chat panel beside a code editor), the chat-pane and
    /// list-column shape checks suppress false splits onto code/prose panes.
    static func transcriptPaneBlocks(
        of blocks: [OCRBlock],
        normalizedField: String = ""
    ) -> [OCRBlock] {
        transcriptPaneSplit(
            of: blocks,
            normalizedField: normalizedField
        ).kept
    }

    /// Same split-view isolation as `transcriptPaneBlocks(of:)`, returning
    /// both the kept pane blocks and any dropped list-column blocks so
    /// callers can run base-equivalent fail-closed sensitivity checks strictly
    /// when blocks were actually dropped.
    static func transcriptPaneSplit(
        of blocks: [OCRBlock],
        normalizedField: String = ""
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
                normalizedField: normalizedField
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
    /// window reads as a single column or the right pane looks like code or
    /// uniform prose rather than chat. The leftmost qualifying gap wins:
    /// inside a transcript pane, the space between short incoming bubbles
    /// and outgoing ones can look like a second gutter, and choosing it
    /// would throw the incoming side away.
    ///
    /// The left-column compose guard relies on typed text (`normalizedField`)
    /// matching a visible compose block; empty-field left-docked IDE layouts
    /// are guarded by `paneLooksLikeChat` and `listLooksLikeSidebar`.
    private static func listGutter(
        in blocks: [OCRBlock],
        frame: NormalizedRect,
        normalizedField: String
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
        guard relative.count >= listMinBlocks + 1 else { return nil }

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
            let list = relative.filter { $0.right <= gap.lo }
            let pane = relative.filter { $0.left >= gap.hi }
            guard list.count >= listMinBlocks else { continue }
            guard let listTop = list.map(\.top).min(),
                  let listBottom = list.map(\.bottom).max(),
                  listBottom - listTop >= listMinVerticalExtent else { continue }
            guard listLooksLikeSidebar(list) else { continue }

            let paneWidth = 1 - gutter
            let contentPane = nonChromePaneBlocks(
                from: pane,
                windowFrame: frame,
                gutter: gutter,
                paneWidth: paneWidth
            )
            let paneBubbles = contentPane.filter {
                let windowWidth = $0.width
                let paneRelativeWidth = windowWidth / paneWidth
                return paneRelativeWidth >= bubbleMinWidth && windowWidth <= bubbleMaxWidth
            }
            guard !paneBubbles.isEmpty else { continue }
            let bodyList = list.filter(inSharedRowBodyBand)
            guard !bodyList.isEmpty else { continue }
            let bodyPane = contentPane.filter(inSharedRowBodyBand)
            let bodyPaneBubbles = paneBubbles.filter(inSharedRowBodyBand)
            guard !bodyPaneBubbles.isEmpty else { continue }
            guard paneLooksLikeChat(bodyPaneBubbles, paneWidth: paneWidth) else { continue }

            let overlappingPane = bodyPaneBubbles.filter {
                $0.centerY >= listTop && $0.centerY <= listBottom
            }
            let standardSplit: Bool
            if paneBubbles.count >= paneMinBubbles, !overlappingPane.isEmpty {
                let requiredSharedRows = max(
                    sharedRowsMin,
                    (overlappingPane.count * sharedRowsMinPercent + 99) / 100
                )
                standardSplit = overlappingPane.count >= requiredSharedRows
                    && sharedRowCount(pane: overlappingPane, list: bodyList, stopAt: requiredSharedRows) >= requiredSharedRows
            } else {
                standardSplit = false
            }
            if standardSplit {
                return gutter
            }

            // Sparse 1–2 bubble transcript (e.g. a brand-new Messages thread)
            // beside a dense, regular-pitch sidebar: allow the split when
            // every body-band pane block shares a row with the list.
            if (1...2).contains(bodyPaneBubbles.count),
               !bodyPane.isEmpty,
               bodyPane.count <= 2,
               bodyList.count >= sparsePaneDenseListMinBodyBlocks,
               hasRegularRowPitch(in: bodyList),
               sharedRowCount(pane: bodyPane, list: bodyList, stopAt: bodyPane.count) == bodyPane.count {
                return gutter
            }
        }
        return nil
    }

    /// Whether the left column has list-like shape: short lines and a
    /// repeated vertical row pitch.
    private static func listLooksLikeSidebar(_ list: [WindowRelativeBlock]) -> Bool {
        let lengths = list.map { trimmedSubstring($0.block.text).count }.sorted()
        guard !lengths.isEmpty else { return false }
        let medianLength = lengths[lengths.count / 2]
        guard medianLength <= listMaxMedianLineLength else { return false }
        return hasRegularRowPitch(in: list)
    }

    /// Whether a list column repeats on a regular vertical row pitch — either
    /// line-by-line (channel lists, history lists, tightly packed previews) or
    /// item-by-item (multi-line rows separated by a row gap). Also checks the
    /// dominant left-margin sub-column so a narrow icon/label rail beside the
    /// list (e.g. Teams) does not disturb pitch measurement.
    private static func hasRegularRowPitch(in listBlocks: [WindowRelativeBlock]) -> Bool {
        if hasRegularRowPitchInColumn(listBlocks) {
            return true
        }
        if let primary = dominantLeftColumn(in: listBlocks),
           primary.count >= listMinBlocks,
           primary.count < listBlocks.count {
            return hasRegularRowPitchInColumn(primary)
        }
        return false
    }

    private static func dominantLeftColumn(in blocks: [WindowRelativeBlock]) -> [WindowRelativeBlock]? {
        var bucketCounts: [Int: Int] = [:]
        for block in blocks {
            let bucket = Int((block.left / 0.03).rounded())
            bucketCounts[bucket, default: 0] += 1
        }
        guard let bestBucket = bucketCounts.max(by: { lhs, rhs in
            lhs.value < rhs.value || (lhs.value == rhs.value && lhs.key > rhs.key)
        })?.key else { return nil }
        let centerLeft = Double(bestBucket) * 0.03
        return blocks.filter { abs($0.left - centerLeft) <= 0.03 }
    }

    private static func hasRegularRowPitchInColumn(_ blocks: [WindowRelativeBlock]) -> Bool {
        let sorted = blocks.sorted { $0.top < $1.top }
        guard sorted.count >= 3 else { return false }
        var rowBands: [(top: Double, bottom: Double, height: Double)] = []
        rowBands.reserveCapacity(sorted.count)
        for item in sorted {
            if let last = rowBands.last,
               item.top - last.top < max(last.height, item.height) * 0.5 {
                rowBands[rowBands.count - 1] = (
                    top: last.top,
                    bottom: max(last.bottom, item.bottom),
                    height: max(last.height, item.height)
                )
            } else {
                rowBands.append((top: item.top, bottom: item.bottom, height: item.height))
            }
        }
        if deltasHaveRegularPitch(rowBands.map(\.top)) {
            return true
        }
        guard let firstBand = rowBands.first else { return false }
        var itemTops: [Double] = [firstBand.top]
        var prev = firstBand
        for band in rowBands.dropFirst() {
            let gap = band.top - prev.bottom
            let refHeight = max(prev.height, band.height)
            if refHeight > 0, gap > refHeight * wrappedLineMaxGapRatio {
                itemTops.append(band.top)
            }
            prev = band
        }
        return deltasHaveRegularPitch(itemTops)
    }

    private static func deltasHaveRegularPitch(_ tops: [Double]) -> Bool {
        guard tops.count >= 3 else { return false }
        var deltas: [Double] = []
        deltas.reserveCapacity(tops.count - 1)
        for index in 1..<tops.count {
            let delta = tops[index] - tops[index - 1]
            if delta > 0 { deltas.append(delta) }
        }
        guard deltas.count >= 2 else { return false }
        let sorted = deltas.sorted()
        let mid = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2)
            ? (sorted[mid - 1] + sorted[mid]) / 2
            : sorted[mid]
        guard median > 0 else { return false }
        let tolerance = median * listPitchToleranceRatio
        let regularCount = deltas.filter { abs($0 - median) <= tolerance }.count
        return regularCount * 5 >= deltas.count * 3
    }

    /// Rejects kept panes that look like source code or uniform prose/compact
    /// single-column lines rather than a chat transcript. A chat pane either
    /// shows bubble-like horizontal alignment variety (left/right bubbles or
    /// centered timestamps) or, for single-margin clients (Slack, Discord),
    /// groups lines into message clusters (both tight intra-message line gaps
    /// and wider inter-message gaps, with varied line widths). Sparse 1–2
    /// bubble panes only need to not look like code.
    private static func paneLooksLikeChat(
        _ bodyPaneBubbles: [WindowRelativeBlock],
        paneWidth: Double
    ) -> Bool {
        guard !bodyPaneBubbles.isEmpty, paneWidth > 0 else { return false }
        var codeLines = 0
        var keywordCodeLines = 0
        for item in bodyPaneBubbles {
            let signals = codeLineSignals(item.block.text)
            if signals.isCode { codeLines += 1 }
            if signals.isKeywordCode { keywordCodeLines += 1 }
        }
        if codeLines * 2 >= bodyPaneBubbles.count
            || (keywordCodeLines >= paneCodeKeywordLineThreshold
                && keywordCodeLines * 100 >= bodyPaneBubbles.count * paneCodeKeywordLineMinPercent) {
            return false
        }
        guard bodyPaneBubbles.count >= 3 else { return true }

        // Branch 1: bubble-like alignment variety (at least two meaningfully
        // distinct horizontal origins relative to the pane).
        var minLeft = Double.infinity
        var maxLeft = -Double.infinity
        var minWidth = Double.infinity
        var maxWidth = -Double.infinity
        for item in bodyPaneBubbles {
            if item.left < minLeft { minLeft = item.left }
            if item.left > maxLeft { maxLeft = item.left }
            if item.width < minWidth { minWidth = item.width }
            if item.width > maxWidth { maxWidth = item.width }
        }
        if (maxLeft - minLeft) / paneWidth >= paneAlignmentVarietyMinSpan {
            return true
        }

        // Branch 2: single-margin chat message clusters (Slack, Discord) —
        // distinct line widths plus both tight intra-message gaps and wider
        // inter-message separation.
        guard (maxWidth - minWidth) / paneWidth >= paneClusterWidthVarietyMinSpan else {
            return false
        }
        let sorted = bodyPaneBubbles.sorted { $0.top < $1.top }
        var hasTightGap = false
        var hasWideGap = false
        for index in 1..<sorted.count {
            let prev = sorted[index - 1]
            let curr = sorted[index]
            let refHeight = max(prev.height, curr.height)
            guard refHeight > 0 else { continue }
            let gap = curr.top - prev.bottom
            if gap <= refHeight * wrappedLineMaxGapRatio {
                hasTightGap = true
            } else {
                hasWideGap = true
            }
            if hasTightGap && hasWideGap {
                return true
            }
        }
        return false
    }

    /// Minimum count and share of keyword-led code lines in a pane before
    /// treating the pane as source code when non-keyword lines outnumber them.
    private static let paneCodeKeywordLineThreshold = 3
    private static let paneCodeKeywordLineMinPercent = 25

    private static let unambiguousCodeKeywords: Set<Substring> = [
        "struct", "enum", "const", "fileprivate",
    ]
    private static let ambiguousCodeKeywords: Set<Substring> = [
        "def", "func", "return", "class", "import", "public", "private", "internal",
    ]
    private static let accessModifierKeywords: Set<Substring> = [
        "public", "private", "internal",
    ]

    private static func codeLineSignals(_ text: String) -> (isCode: Bool, isKeywordCode: Bool) {
        let trimmed = trimmedSubstring(text)
        guard !trimmed.isEmpty else { return (false, false) }

        let firstWordEnd = trimmed.firstIndex(where: \.isWhitespace) ?? trimmed.endIndex
        let firstWord = trimmed[..<firstWordEnd]
        let hasTrailingText = firstWordEnd < trimmed.endIndex
        let remainder = hasTrailingText ? trimmedSubstring(trimmed[firstWordEnd...]) : Substring()

        if hasTrailingText {
            if unambiguousCodeKeywords.contains(firstWord) {
                return (true, true)
            }
            if (firstWord == "let" || firstWord == "var"),
               startsWithBindingDeclaration(remainder) {
                return (true, true)
            }
        }

        let hasAmbiguousKeyword = hasTrailingText && ambiguousCodeKeywords.contains(firstWord)
        if hasAmbiguousKeyword {
            if accessModifierKeywords.contains(firstWord),
               startsWithKeywordOrBindingDeclaration(remainder) {
                return (true, true)
            }
            if trimmed.last == ":" || hasSelfPrefix(remainder) {
                return (true, true)
            }
        }

        if let last = trimmed.last, last == ";" || last == "{" || last == "}" {
            return (true, hasAmbiguousKeyword)
        }
        if hasSelfPrefix(trimmed) {
            return (true, false)
        }

        // Single-pass UTF-8 check for common code operator/comment digraphs
        // (->, =>, ::, !=, ==, &&, ||, // excluding any run of slashes right
        // after ":", /*) and, when a line starts with an English-ambiguous
        // keyword, confirming code punctuation (identifier-preceded (, =, {,
        // }, ;) so ordinary chat like "return it tmrw?", "class got cancelled
        // :(", or "import fees were wild (ugh)" is not treated as code.
        var prev: UInt8 = 0
        var inSchemeSlashes = false
        for byte in trimmed.utf8 {
            if byte == UInt8(ascii: "/") {
                if prev == UInt8(ascii: ":") {
                    inSchemeSlashes = true
                }
            } else {
                inSchemeSlashes = false
            }
            if hasAmbiguousKeyword {
                switch byte {
                case UInt8(ascii: "(") where isASCIIIdentifierByte(prev):
                    return (true, true)
                case UInt8(ascii: "="),
                     UInt8(ascii: "{"),
                     UInt8(ascii: "}"),
                     UInt8(ascii: ";"):
                    return (true, true)
                default:
                    break
                }
            }
            switch (prev, byte) {
            case (UInt8(ascii: "-"), UInt8(ascii: ">")),
                 (UInt8(ascii: "="), UInt8(ascii: ">")),
                 (UInt8(ascii: ":"), UInt8(ascii: ":")),
                 (UInt8(ascii: "!"), UInt8(ascii: "=")),
                 (UInt8(ascii: "="), UInt8(ascii: "=")),
                 (UInt8(ascii: "&"), UInt8(ascii: "&")),
                 (UInt8(ascii: "|"), UInt8(ascii: "|")),
                 (UInt8(ascii: "/"), UInt8(ascii: "*")):
                return (true, hasAmbiguousKeyword)
            case (UInt8(ascii: "/"), UInt8(ascii: "/")) where !inSchemeSlashes:
                return (true, hasAmbiguousKeyword)
            default:
                break
            }
            prev = byte
        }
        return (false, false)
    }

    private static func startsWithBindingDeclaration(_ text: Substring) -> Bool {
        guard let first = text.first, first.isLetter || first == "_" else { return false }
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let ch = text[index]
            if ch.isLetter || ch.isNumber || ch == "_" {
                index = text.index(after: index)
            } else {
                break
            }
        }
        while index < text.endIndex && text[index].isWhitespace {
            index = text.index(after: index)
        }
        guard index < text.endIndex else { return false }
        let delimiter = text[index]
        return delimiter == ":" || delimiter == "="
    }

    private static func isASCIIIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || byte == UInt8(ascii: "_")
    }

    private static func startsWithKeywordOrBindingDeclaration(_ text: Substring) -> Bool {
        let wordEnd = text.firstIndex(where: \.isWhitespace) ?? text.endIndex
        guard wordEnd < text.endIndex else { return false }
        let word = text[..<wordEnd]
        if unambiguousCodeKeywords.contains(word) || word == "func" {
            return true
        }
        if word == "let" || word == "var" {
            let afterWord = trimmedSubstring(text[wordEnd...])
            return startsWithBindingDeclaration(afterWord)
        }
        return false
    }

    private static func hasSelfPrefix(_ text: Substring) -> Bool {
        guard text.hasPrefix("self.") else { return false }
        let afterDot = text.index(text.startIndex, offsetBy: 5)
        guard afterDot < text.endIndex else { return false }
        let ch = text[afterDot]
        return ch.isLetter || ch == "_"
    }

    private static func sharedRowCount(
        pane: [WindowRelativeBlock],
        list: [WindowRelativeBlock],
        stopAt: Int
    ) -> Int {
        guard !pane.isEmpty, !list.isEmpty, stopAt > 0 else { return 0 }
        let sortedPane = pane.sorted { $0.top < $1.top }
        let sortedList = list.sorted { $0.top < $1.top }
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
            var mergedOverlapEnd = -Double.infinity
            var totalOverlap = 0.0
            let paneOverlapThreshold = paneItem.height * 0.5
            while listIndex < sortedList.count && sortedList[listIndex].top < paneItem.bottom {
                let listItem = sortedList[listIndex]
                if sharesRow(paneItem, listItem) {
                    sharedRows += 1
                    if sharedRows >= stopAt { return sharedRows }
                    break
                }
                let lo = max(paneItem.top, listItem.top)
                let hi = min(paneItem.bottom, listItem.bottom)
                if hi > lo {
                    let clippedLo = max(lo, mergedOverlapEnd)
                    if hi > clippedLo {
                        totalOverlap += hi - clippedLo
                        mergedOverlapEnd = hi
                    }
                    if paneOverlapThreshold > 0 && totalOverlap >= paneOverlapThreshold {
                        sharedRows += 1
                        if sharedRows >= stopAt { return sharedRows }
                        break
                    }
                }
                listIndex += 1
            }
        }
        return sharedRows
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
        let index: Int
        let block: OCRBlock
        let speaker: Speaker
        let verdict: BlockChromeVerdict
    }

    /// Excludes conversation-chrome blocks from a candidate right pane using
    /// the candidate pane's own alignment frame before shared-row and sparse
    /// split checks. Fast-paths windows with no chrome-shaped lines without
    /// allocating pane-framed copies.
    private static func nonChromePaneBlocks(
        from pane: [WindowRelativeBlock],
        windowFrame: NormalizedRect,
        gutter: Double,
        paneWidth: Double
    ) -> [WindowRelativeBlock] {
        guard !pane.isEmpty else { return pane }
        let candidatePaneFrame = NormalizedRect(
            x: windowFrame.x + gutter * windowFrame.width,
            y: windowFrame.y,
            width: paneWidth * windowFrame.width,
            height: windowFrame.height
        )
        var hasPotentialChrome = false
        for item in pane {
            let blockSpeaker = speaker(for: item.block, alignmentFrame: candidatePaneFrame)
            let verdict = chromeVerdict(for: item.block, speaker: blockSpeaker)
            if verdict == .unconditionalChrome || verdict == .bareReceipt || verdict == .centeredTimestamp {
                hasPotentialChrome = true
                break
            }
        }
        guard hasPotentialChrome else { return pane }

        let paneFramed = pane.map { item in
            OCRBlock(
                text: item.block.text,
                boundingBox: item.block.boundingBox,
                windowOwnerBundleID: item.block.windowOwnerBundleID,
                windowIdentifier: item.block.windowIdentifier,
                windowTitle: item.block.windowTitle,
                windowFrame: windowFrame,
                paneFrame: candidatePaneFrame,
                confidence: item.block.confidence
            )
        }
        let keptIndexSet = Set(nonChromeSortedIndices(in: paneFramed))
        return pane.enumerated().compactMap { index, item in
            keptIndexSet.contains(index) ? item : nil
        }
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
        nonChromeSortedIndices(in: blocks).map { blocks[$0] }
    }

    private static func nonChromeSortedIndices(in blocks: [OCRBlock]) -> [Int] {
        let sortedIndices = blocks.indices.sorted { lhsIndex, rhsIndex in
            let lhs = blocks[lhsIndex]
            let rhs = blocks[rhsIndex]
            if lhs.boundingBox.y != rhs.boundingBox.y { return lhs.boundingBox.y < rhs.boundingBox.y }
            if lhs.boundingBox.x != rhs.boundingBox.x { return lhs.boundingBox.x < rhs.boundingBox.x }
            return lhs.text < rhs.text
        }
        let classified = sortedIndices.map { index -> ChromeClassifiedBlock in
            let block = blocks[index]
            let blockSpeaker = speaker(for: block)
            let verdict = chromeVerdict(for: block, speaker: blockSpeaker)
            return ChromeClassifiedBlock(index: index, block: block, speaker: blockSpeaker, verdict: verdict)
        }
        let medianHeight = medianMessageLineHeight(in: classified)

        struct MessageRun {
            let block: OCRBlock
            let speaker: Speaker
            let lastLineHeight: Double
        }

        var kept: [Int] = []
        kept.reserveCapacity(classified.count)
        var lastRun: MessageRun?

        for entry in classified {
            let block = entry.block
            let blockSpeaker = entry.speaker
            switch entry.verdict {
            case .empty:
                kept.append(entry.index)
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

            kept.append(entry.index)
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
        trimmedSubstring(text[...])
    }

    private static func trimmedSubstring(_ text: Substring) -> Substring {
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
        if !firstWord.isEmpty,
           firstWord.allSatisfy(\.isLetter),
           !chromeLeadingLetterWords.contains(firstWord.lowercased()) {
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
