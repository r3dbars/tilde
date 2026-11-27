import Foundation

/// Which Transcripted capture lane a memory chunk came from.
public enum TranscriptedSourceKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case meeting
    case dictation
    case writing

    /// Maps a Transcripted capture subdirectory or frontmatter kind token
    /// (`meetings`, `dictations`, `writing`, or singular equivalents) to a source kind.
    public static func fromLabel(_ raw: String) -> TranscriptedSourceKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "meeting", "meetings", "transcript", "call":
            return .meeting
        case "dictation", "dictations", "voice", "voice-note", "voice_note":
            return .dictation
        case "writing", "note", "notes", "document", "doc", "journal":
            return .writing
        default:
            return nil
        }
    }

    public var captureDirectoryName: String {
        switch self {
        case .meeting: "meetings"
        case .dictation: "dictations"
        case .writing: "writing"
        }
    }
}

/// One scrubbed, bounded semantic memory chunk parsed from a local Transcripted
/// Markdown capture. Persisted only in owner-only (`0600`) local storage.
public struct TranscriptedMemoryChunk: Codable, Equatable, Sendable {
    public let id: String
    public let sourceKind: TranscriptedSourceKind
    public let dateISO: String
    public let text: String
    public let salientTerms: [String]
    public let channel: String?

    public init(
        id: String,
        sourceKind: TranscriptedSourceKind,
        dateISO: String,
        text: String,
        salientTerms: [String],
        channel: String? = nil
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.dateISO = dateISO
        self.text = text
        self.salientTerms = salientTerms
        self.channel = channel
    }
}

/// One ranked, re-scrubbed memory snippet ready to enter a bounded autocomplete prompt.
public struct RetrievedMemorySnippet: Codable, Equatable, Sendable {
    public let sourceKind: TranscriptedSourceKind
    public let dateISO: String
    public let text: String
    public let score: Double

    public init(
        sourceKind: TranscriptedSourceKind,
        dateISO: String,
        text: String,
        score: Double
    ) {
        self.sourceKind = sourceKind
        self.dateISO = dateISO
        self.text = text
        self.score = score
    }
}

/// Pure, deterministic parser and chunker for local Transcripted Markdown captures
/// (`meetings`, `dictations`, `writing`).
///
/// Privacy invariant: every document body is scrubbed via `SecretRules.scrub`
/// before chunk boundaries are cut (so multi-line secrets such as PEM blocks or
/// tokens straddling a split point cannot survive), and every emitted chunk is
/// scrubbed again before construction.
public enum TranscriptedMemoryChunker {
    public static let defaultTargetMinCharacters = 200
    public static let defaultTargetMaxCharacters = 400
    public static let minimumChunkCharacters = 24
    public static let minimumMeaningfulWords = 3
    public static let maxChunksPerDocument = 120
    public static let maxSalientTerms = 32

    private struct FrontmatterMetadata {
        var dateISO: String?
        var kind: TranscriptedSourceKind?
        var channel: String?
    }

    private struct SectionSegment {
        let isTranscript: Bool
        let entryDateISO: String?
        let body: String
    }

    /// Parses a Transcripted Markdown document into scrubbed, bounded chunks.
    ///
    /// - Parameters:
    ///   - markdown: Raw Markdown file text.
    ///   - sourceKind: Directory-inferred capture kind; when `nil`, inferred from
    ///     frontmatter (`kind`/`type`) or defaults to `.writing`.
    ///   - documentIdentifier: Stable relative path or filename used for deterministic
    ///     chunk IDs and filename date fallback.
    ///   - fallbackDateISO: Optional `YYYY-MM-DD` fallback (e.g., file mtime formatted in UTC).
    public static func chunk(
        markdown: String,
        sourceKind: TranscriptedSourceKind? = nil,
        documentIdentifier: String,
        fallbackDateISO: String? = nil,
        targetMinCharacters: Int = defaultTargetMinCharacters,
        targetMaxCharacters: Int = defaultTargetMaxCharacters
    ) -> [TranscriptedMemoryChunk] {
        let clampedMin = max(minimumChunkCharacters, targetMinCharacters)
        let clampedMax = max(clampedMin + 40, targetMaxCharacters)

        let normalizedNewlines = normalizeNewlines(markdown)
        let (frontmatter, rawBody) = stripFrontmatter(from: normalizedNewlines)

        let resolvedKind = sourceKind ?? frontmatter.kind ?? .writing
        let baseDateISO = frontmatter.dateISO
            ?? extractDateISO(from: documentIdentifier)
            ?? fallbackDateISO.flatMap(extractDateISO(from:))
            ?? ""
        let scrubbedChannel = frontmatter.channel.flatMap(sanitizeChannel)

        // Scrub the full body BEFORE splitting so secrets spanning chunk boundaries
        // (e.g. PEM blocks or tokens near a 400-char split) are always redacted whole.
        let scrubbedBody = SecretRules.scrub(rawBody, config: .forPersistence).clean
        let segments = splitIntoSections(body: scrubbedBody, sourceKind: resolvedKind)

        var emitted: [TranscriptedMemoryChunk] = []
        emitted.reserveCapacity(min(32, segments.count * 2))

        for segment in segments {
            guard emitted.count < maxChunksPerDocument else { break }
            let units: [String]
            if segment.isTranscript {
                units = splitTranscriptTurns(segment.body)
            } else {
                units = splitParagraphUnits(segment.body)
            }

            let packed = packUnits(
                units,
                minCharacters: clampedMin,
                maxCharacters: clampedMax,
                separator: segment.isTranscript ? "\n" : " "
            )

            let chunkDate = segment.entryDateISO ?? baseDateISO
            for rawChunk in packed {
                guard emitted.count < maxChunksPerDocument else { break }
                // Defense-in-depth: re-scrub each emitted chunk before persistence.
                guard let cleanText = scrubAndValidateChunkText(rawChunk) else { continue }
                let terms = extractSalientTerms(from: cleanText)
                guard !terms.isEmpty else { continue }

                let chunkIndex = emitted.count
                let id = makeDeterministicID(
                    documentIdentifier: documentIdentifier,
                    chunkIndex: chunkIndex,
                    text: cleanText
                )
                emitted.append(
                    TranscriptedMemoryChunk(
                        id: id,
                        sourceKind: resolvedKind,
                        dateISO: chunkDate,
                        text: cleanText,
                        salientTerms: terms,
                        channel: scrubbedChannel
                    )
                )
            }
        }

        return emitted
    }

    // MARK: - Salient Terms & Tokenization

    /// Extracts deterministic, lowercase salient terms for hybrid and lexical-fallback
    /// retrieval. Strips `⟨redacted:...⟩` tokens first so redaction markers never enter
    /// the vocabulary.
    public static func extractSalientTerms(
        from text: String,
        maxTerms: Int = maxSalientTerms
    ) -> [String] {
        guard maxTerms > 0 else { return [] }
        let withoutRedactions = stripRedactionTokens(from: text)
        var counts: [String: Int] = [:]
        for token in tokenizeAlphanumeric(withoutRedactions) {
            guard isSalientToken(token) else { continue }
            counts[token, default: 0] += 1
        }
        guard !counts.isEmpty else { return [] }
        return counts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(maxTerms)
            .map(\.key)
    }

    /// Lowercase alphanumeric tokenization shared with `SemanticMemoryRanker`.
    static func tokenizeAlphanumeric(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        current.reserveCapacity(16)
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    static func stripRedactionTokens(from text: String) -> String {
        text.replacingOccurrences(
            of: #"\u{27E8}redacted:[a-z-]+\u{27E9}"#,
            with: " ",
            options: .regularExpression
        )
    }

    static func isSalientToken(_ token: String) -> Bool {
        guard token.count >= 3 else { return false }
        guard !stopwords.contains(token) else { return false }
        // Ignore pure short numbers (e.g. timestamps "01", "123"); keep 4-digit years or words.
        if token.allSatisfy(\.isNumber) {
            return token.count == 4
        }
        return token.contains(where: \.isLetter)
    }

    /// Deterministic 64-bit FNV-1a hash as 16 lowercase hex chars.
    /// Unlike `Swift.Hasher`, FNV-1a is invariant across process launches.
    public static func stableHashHex(_ input: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    // MARK: - Frontmatter Parsing

    private static func normalizeNewlines(_ raw: String) -> String {
        var text = raw
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func stripFrontmatter(from text: String) -> (FrontmatterMetadata, String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let firstLine = lines.first,
              firstLine.trimmingCharacters(in: .whitespaces) == "---" else {
            return (FrontmatterMetadata(), text)
        }

        var closingIndex: Int?
        for index in 1..<lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIndex = index
                break
            }
        }

        guard let endIndex = closingIndex else {
            return (FrontmatterMetadata(), text)
        }

        var metadata = FrontmatterMetadata()
        for line in lines[1..<endIndex] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let colon = trimmed.firstIndex(of: ":") else {
                continue
            }
            let key = trimmed[..<colon]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let rawValue = trimmed[trimmed.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !rawValue.isEmpty else { continue }

            switch key {
            case "date", "created", "created_at", "timestamp", "recorded_at":
                if metadata.dateISO == nil, let date = extractDateISO(from: rawValue) {
                    metadata.dateISO = date
                }
            case "kind", "type", "capture_type", "source_kind":
                if metadata.kind == nil, let parsed = TranscriptedSourceKind.fromLabel(rawValue) {
                    metadata.kind = parsed
                }
            case "channel", "app", "source", "platform":
                if metadata.channel == nil {
                    metadata.channel = rawValue
                }
            default:
                break
            }
        }

        let bodyLines = lines[(endIndex + 1)...]
        return (metadata, bodyLines.joined(separator: "\n"))
    }

    private static let isoDateRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)(\d{4})[-_](\d{2})[-_](\d{2})(?!\d)"#
    )

    static func extractDateISO(from text: String) -> String? {
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        for match in isoDateRegex.matches(in: text, range: range) {
            guard match.numberOfRanges == 4,
                  let yearRange = Range(match.range(at: 1), in: text),
                  let monthRange = Range(match.range(at: 2), in: text),
                  let dayRange = Range(match.range(at: 3), in: text),
                  let year = Int(text[yearRange]),
                  let month = Int(text[monthRange]),
                  let day = Int(text[dayRange]),
                  (1970...2199).contains(year),
                  (1...12).contains(month),
                  (1...31).contains(day) else {
                continue
            }
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        return nil
    }

    private static func sanitizeChannel(_ raw: String) -> String? {
        let scrubbed = SecretRules.scrub(raw, config: .forPersistence)
        guard scrubbed.findings.isEmpty else { return nil }
        let cleaned = scrubbed.clean
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !cleaned.isEmpty, cleaned.count <= 48 else { return nil }
        return cleaned
    }

    // MARK: - Section & Turn Splitting

    private static func splitIntoSections(
        body: String,
        sourceKind: TranscriptedSourceKind
    ) -> [SectionSegment] {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var segments: [SectionSegment] = []
        var currentLines: [String] = []
        var currentIsTranscript = false
        var currentEntryDateISO: String?

        func flushCurrent() {
            let joined = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                segments.append(
                    SectionSegment(
                        isTranscript: currentIsTranscript,
                        entryDateISO: currentEntryDateISO,
                        body: joined
                    )
                )
            }
            currentLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let heading = parseHeading(trimmed) {
                let isTranscriptHeading = heading.level <= 3
                    && heading.title.lowercased().contains("transcript")
                let splitsHere: Bool
                switch sourceKind {
                case .dictation:
                    // Preserve `## ` (and `### `) entry boundaries in dictations.
                    splitsHere = heading.level >= 2 && heading.level <= 3
                case .meeting:
                    splitsHere = heading.level <= 3
                case .writing:
                    splitsHere = heading.level <= 3
                }

                if splitsHere {
                    flushCurrent()
                    currentIsTranscript = isTranscriptHeading
                    currentEntryDateISO = extractDateISO(from: heading.title)
                    // Keep meaningful non-boilerplate headings in writing/notes for topical context,
                    // but omit bare section dividers like `## Transcript` or timestamp-only headers.
                    if sourceKind == .writing, !isBoilerplateHeading(heading.title) {
                        currentLines.append(heading.title)
                    } else if sourceKind == .dictation,
                              let headingTopic = dictationHeadingTopic(heading.title) {
                        currentLines.append(headingTopic)
                    }
                    continue
                }
            }

            if isHorizontalRule(trimmed) {
                flushCurrent()
                continue
            }

            currentLines.append(line)
        }

        flushCurrent()
        return segments
    }

    private static func parseHeading(_ trimmedLine: String) -> (level: Int, title: String)? {
        guard trimmedLine.hasPrefix("#") else { return nil }
        let hashes = trimmedLine.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmedLine.dropFirst(hashes.count)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
        return (hashes.count, title)
    }

    private static func isHorizontalRule(_ trimmedLine: String) -> Bool {
        guard trimmedLine.count >= 3 else { return false }
        let nonSpace = trimmedLine.filter { !$0.isWhitespace }
        guard nonSpace.count >= 3 else { return false }
        return nonSpace.allSatisfy({ $0 == "-" })
            || nonSpace.allSatisfy({ $0 == "*" })
            || nonSpace.allSatisfy({ $0 == "_" })
    }

    private static func isBoilerplateHeading(_ title: String) -> Bool {
        let lower = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return ["transcript", "notes", "summary", "action items", "overview", "metadata"].contains(lower)
    }

    private static func dictationHeadingTopic(_ title: String) -> String? {
        // Strip leading timestamps/dates like `2026-11-20 14:32 — ` or `09:15 - `.
        let stripped = title.replacingOccurrences(
            of: #"^(?:\d{4}[-_]\d{2}[-_]\d{2}\s*)?(?:\d{1,2}:\d{2}(?::\d{2})?\s*(?:am|pm)?\s*)?(?:[-—–:|]\s*)?"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.count >= 4, stripped.contains(where: \.isLetter) else { return nil }
        return stripped
    }

    private static let speakerTurnPatterns: [NSRegularExpression] = [
        // [00:01:23] Speaker: text  OR  00:01:23 Speaker: text
        try! NSRegularExpression(pattern: #"^(?:[-*]\s+)?\[?\d{1,2}:\d{2}(?::\d{2})?\]?\s+[^:\n]{1,48}:\s*\S"#),
        // **Speaker** [00:01]: text  OR  **Speaker**: text  OR  **Speaker:** text
        try! NSRegularExpression(pattern: #"^(?:[-*]\s+)?\*\*[^*\n]{1,48}:?\*\*(?:\s*\[\d{1,2}:\d{2}(?::\d{2})?\])?\s*:?\s+\S"#),
        // Speaker Name: text (1-4 short words before colon, not a URL)
        try! NSRegularExpression(pattern: #"^(?:[-*]\s+)?[A-Za-z][A-Za-z0-9 ._-]{0,36}:\s+\S"#),
    ]

    private static func isSpeakerTurnStart(_ trimmedLine: String) -> Bool {
        guard !trimmedLine.isEmpty else { return false }
        let lower = trimmedLine.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return false
        }
        let nsLine = trimmedLine as NSString
        let fullRange = NSRange(location: 0, length: nsLine.length)
        return speakerTurnPatterns.contains { $0.firstMatch(in: trimmedLine, range: fullRange) != nil }
    }

    private static func splitTranscriptTurns(_ body: String) -> [String] {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var turns: [String] = []
        var current = ""

        func flush() {
            let cleaned = normalizeInlineWhitespace(stripLightMarkdown(current))
            if !cleaned.isEmpty {
                turns.append(cleaned)
            }
            current = ""
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                continue
            }
            if isSpeakerTurnStart(trimmed) {
                flush()
                current = trimmed
            } else if current.isEmpty {
                current = trimmed
            } else {
                current += " " + trimmed
            }
        }
        flush()
        return turns
    }

    private static func splitParagraphUnits(_ body: String) -> [String] {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var units: [String] = []
        var buffer: [String] = []

        func flush() {
            let joined = normalizeInlineWhitespace(stripLightMarkdown(buffer.joined(separator: " ")))
            if !joined.isEmpty {
                units.append(joined)
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                continue
            }
            // Treat top-level bullets as distinct units so list items split cleanly.
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flush()
                buffer.append(String(trimmed.dropFirst(2)))
                flush()
            } else {
                buffer.append(trimmed)
            }
        }
        flush()
        return units
    }

    // MARK: - Bounded Packing

    private static func packUnits(
        _ units: [String],
        minCharacters: Int,
        maxCharacters: Int,
        separator: String
    ) -> [String] {
        var chunks: [String] = []
        var current = ""

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                chunks.append(trimmed)
            }
            current = ""
        }

        for unit in units {
            let subUnits = unit.count <= maxCharacters
                ? [unit]
                : splitOversizedUnit(unit, maxCharacters: maxCharacters)

            for piece in subUnits {
                if current.isEmpty {
                    current = piece
                } else if current.count + separator.count + piece.count <= maxCharacters {
                    current += separator + piece
                } else {
                    flush()
                    current = piece
                }

                if current.count >= minCharacters && current.count >= (maxCharacters - 60) {
                    flush()
                }
            }
        }
        flush()
        return chunks
    }

    private static func splitOversizedUnit(_ unit: String, maxCharacters: Int) -> [String] {
        let sentences = splitSentences(unit)
        var pieces: [String] = []
        var current = ""

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                pieces.append(trimmed)
            }
            current = ""
        }

        for sentence in sentences {
            if sentence.count > maxCharacters {
                flush()
                pieces.append(contentsOf: splitByWords(sentence, maxCharacters: maxCharacters))
                continue
            }
            if current.isEmpty {
                current = sentence
            } else if current.count + 1 + sentence.count <= maxCharacters {
                current += " " + sentence
            } else {
                flush()
                current = sentence
            }
        }
        flush()
        return pieces
    }

    private static func splitSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(text)
        for index in chars.indices {
            let ch = chars[index]
            current.append(ch)
            let isTerminator = ch == "." || ch == "!" || ch == "?"
            let followedBySpaceOrEnd = (index + 1 == chars.count) || chars[index + 1].isWhitespace
            if isTerminator && followedBySpaceOrEnd {
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty {
                    sentences.append(piece)
                }
                current = ""
            }
        }
        let trailing = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty {
            sentences.append(trailing)
        }
        return sentences
    }

    private static func splitByWords(_ text: String, maxCharacters: Int) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var pieces: [String] = []
        var current = ""

        for word in words {
            if word.count > maxCharacters {
                if !current.isEmpty {
                    pieces.append(current)
                    current = ""
                }
                // Never split a redaction marker across slices; drop pathological single-token blobs safely.
                var start = word.startIndex
                while start < word.endIndex {
                    let end = word.index(start, offsetBy: maxCharacters, limitedBy: word.endIndex) ?? word.endIndex
                    pieces.append(String(word[start..<end]))
                    start = end
                }
                continue
            }

            if current.isEmpty {
                current = word
            } else if current.count + 1 + word.count <= maxCharacters {
                current += " " + word
            } else {
                pieces.append(current)
                current = word
            }
        }
        if !current.isEmpty {
            pieces.append(current)
        }
        return pieces
    }

    // MARK: - Scrubbing & Cleanup

    private static func scrubAndValidateChunkText(_ raw: String) -> String? {
        let firstPass = SecretRules.scrub(raw, config: .forPersistence)
        // Fail-closed convergence check: a second scrub must report zero remaining secrets.
        let verification = SecretRules.scrub(firstPass.clean, config: .forPersistence)
        guard verification.findings.isEmpty else { return nil }

        let cleaned = verification.clean.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= minimumChunkCharacters else { return nil }

        let meaningful = stripRedactionTokens(from: cleaned)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard meaningful.count >= minimumChunkCharacters else { return nil }
        let words = tokenizeAlphanumeric(meaningful)
        guard words.count >= minimumMeaningfulWords else { return nil }
        return cleaned
    }

    private static func stripLightMarkdown(_ text: String) -> String {
        // Remove bold/italic/code wrappers while keeping inner text intact.
        text
            .replacingOccurrences(of: #"\*\*([^*\n]+)\*\*"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"__([^_\n]+)__"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"`([^`\n]+)`"#, with: "$1", options: .regularExpression)
    }

    private static func normalizeInlineWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeDeterministicID(
        documentIdentifier: String,
        chunkIndex: Int,
        text: String
    ) -> String {
        let docHash = stableHashHex(documentIdentifier)
        let textHash = stableHashHex(text)
        return "\(docHash)-\(chunkIndex)-\(textHash.prefix(8))"
    }

    private static let stopwords: Set<String> = [
        "the", "and", "for", "are", "but", "not", "you", "all", "can", "had",
        "her", "was", "one", "our", "out", "day", "get", "has", "him", "his",
        "how", "man", "new", "now", "old", "see", "two", "way", "who", "did",
        "its", "let", "put", "say", "she", "too", "use", "this", "that", "with",
        "from", "your", "have", "will", "would", "could", "should", "about",
        "there", "their", "which", "when", "where", "what", "just", "like",
        "know", "think", "want", "need", "going", "gonna", "really", "also",
        "then", "than", "them", "they", "were", "been", "being", "into", "over",
        "some", "more", "most", "much", "very", "here", "okay", "right", "good",
        "well", "sure", "yeah", "yes", "these", "those", "because", "through",
        "after", "before", "while", "still", "even", "only", "make", "made",
        "said", "says", "thing", "things", "something", "anything", "everything",
        "someone", "people", "actually", "basically", "kind", "sort", "pretty",
        "maybe", "probably", "definitely", "totally", "literally", "around",
        "back", "down", "does", "dont", "didn", "cant", "wont", "isnt", "arent",
        "redacted",
    ]
}
