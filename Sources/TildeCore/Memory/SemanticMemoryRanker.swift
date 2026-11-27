import Foundation

/// A chunk paired with an optional L2-normalized Float32 embedding vector.
public struct IndexedMemoryChunk: Codable, Equatable, Sendable {
    public let chunk: TranscriptedMemoryChunk
    public let embedding: [Float]?

    public init(chunk: TranscriptedMemoryChunk, embedding: [Float]? = nil) {
        self.chunk = chunk
        self.embedding = embedding
    }
}

/// Pure, deterministic hybrid ranker combining on-device cosine similarity,
/// gentle recency decay, and salient-term BM25 lexical scoring — with an
/// automatic `<5 ms` lexical-only fallback whenever embeddings are unavailable.
///
/// Privacy invariant: every candidate snippet is re-scrubbed fail-closed via
/// `SecretRules.scrub(..., config: .forPersistence)` before being returned.
public enum SemanticMemoryRanker {
    public struct Policy: Equatable, Sendable {
        public var topK: Int
        public var maxTotalCharacters: Int
        public var recencyHalfLifeDays: Double
        public var embeddingWeight: Double
        public var lexicalWeight: Double
        public var recencyWeight: Double
        public var lexicalOnlyLexicalWeight: Double
        public var lexicalOnlyRecencyWeight: Double
        public var minimumSemanticSimilarity: Double
        public var minimumLexicalScore: Double
        public var minimumHybridLexicalOverride: Double
        public var minimumSemanticRelativeScoreRatio: Double
        public var nearDuplicateJaccardThreshold: Double

        public init(
            topK: Int = 4,
            maxTotalCharacters: Int = 1_200,
            recencyHalfLifeDays: Double = 30.0,
            embeddingWeight: Double = 0.72,
            lexicalWeight: Double = 0.18,
            recencyWeight: Double = 0.10,
            lexicalOnlyLexicalWeight: Double = 0.85,
            lexicalOnlyRecencyWeight: Double = 0.15,
            minimumSemanticSimilarity: Double = 0.36,
            minimumLexicalScore: Double = 0.15,
            minimumHybridLexicalOverride: Double = 0.35,
            minimumSemanticRelativeScoreRatio: Double = 0.55,
            nearDuplicateJaccardThreshold: Double = 0.75
        ) {
            self.topK = max(1, topK)
            self.maxTotalCharacters = max(64, maxTotalCharacters)
            self.recencyHalfLifeDays = max(1.0, recencyHalfLifeDays)
            self.embeddingWeight = embeddingWeight
            self.lexicalWeight = lexicalWeight
            self.recencyWeight = recencyWeight
            self.lexicalOnlyLexicalWeight = lexicalOnlyLexicalWeight
            self.lexicalOnlyRecencyWeight = lexicalOnlyRecencyWeight
            self.minimumSemanticSimilarity = minimumSemanticSimilarity
            self.minimumLexicalScore = minimumLexicalScore
            self.minimumHybridLexicalOverride = minimumHybridLexicalOverride
            self.minimumSemanticRelativeScoreRatio = max(0.0, min(1.0, minimumSemanticRelativeScoreRatio))
            self.nearDuplicateJaccardThreshold = nearDuplicateJaccardThreshold
        }
    }

    private struct ScoredCandidate {
        let chunk: TranscriptedMemoryChunk
        let score: Double
    }

    /// L2-normalizes `vector`, returning `nil` if empty, non-finite, or zero-norm.
    public static func l2Normalize(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        var sumSquares = 0.0
        for value in vector {
            guard value.isFinite else { return nil }
            let doubleValue = Double(value)
            sumSquares += doubleValue * doubleValue
        }
        let norm = sqrt(sumSquares)
        guard norm.isFinite, norm > 1e-12 else { return nil }
        let inverse = Float(1.0 / norm)
        return vector.map { $0 * inverse }
    }

    /// Computes cosine similarity in `[-1, 1]`, returning `nil` for dimension mismatch,
    /// empty vectors, or non-finite/zero norms.
    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Double? {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return nil }
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for index in lhs.indices {
            let a = lhs[index]
            let b = rhs[index]
            guard a.isFinite, b.isFinite else { return nil }
            let da = Double(a)
            let db = Double(b)
            dot += da * db
            normA += da * da
            normB += db * db
        }
        let denom = sqrt(normA * normB)
        guard denom.isFinite, denom > 1e-12 else { return nil }
        return min(1.0, max(-1.0, dot / denom))
    }

    /// Gentle exponential recency boost in `(0, 1]`: `1.0` for today, `0.5` at
    /// `halfLifeDays` (default 30 days), and `0.15` for undated chunks.
    public static func recencyScore(
        dateISO: String,
        referenceDateISO: String,
        halfLifeDays: Double = 30.0
    ) -> Double {
        guard halfLifeDays > 0,
              let chunkDay = julianDayNumber(forISO: dateISO),
              let referenceDay = julianDayNumber(forISO: referenceDateISO) else {
            return 0.15
        }
        let ageDays = max(0.0, Double(referenceDay - chunkDay))
        return exp(-log(2.0) * ageDays / halfLifeDays)
    }

    /// Ranks `candidates` against `query` using hybrid semantic+lexical+recency scoring
    /// when normalized embeddings are available, or fast BM25+recency fallback otherwise.
    ///
    /// Deduplicates near-identical chunks, enforces `policy.topK` and
    /// `policy.maxTotalCharacters`, and re-scrubs every returned snippet fail-closed.
    public static func rank(
        query: String,
        queryEmbedding: [Float]?,
        candidates: [IndexedMemoryChunk],
        referenceDateISO: String,
        policy: Policy = Policy()
    ) -> [RetrievedMemorySnippet] {
        guard !candidates.isEmpty else { return [] }

        let scrubbedQuery = SecretRules.scrub(query, config: .forPersistence).clean
        let queryTerms = extractQueryTerms(from: scrubbedQuery)
        let normalizedQueryEmbedding = queryEmbedding.flatMap(l2Normalize)

        guard normalizedQueryEmbedding != nil || !queryTerms.isEmpty else {
            return []
        }

        // Precompute corpus statistics for Okapi BM25 over each candidate's salient terms.
        let corpusCount = Double(candidates.count)
        var docFrequencies: [String: Int] = [:]
        var totalTermCount = 0
        let candidateTermSets: [Set<String>] = candidates.map { candidate in
            let terms = Set(candidate.chunk.salientTerms)
            totalTermCount += terms.count
            for queryTerm in queryTerms where terms.contains(queryTerm) {
                docFrequencies[queryTerm, default: 0] += 1
            }
            return terms
        }
        let averageDocLength = max(1.0, Double(totalTermCount) / corpusCount)

        var scored: [ScoredCandidate] = []
        scored.reserveCapacity(min(candidates.count, policy.topK * 4))
        var anyUsedSemantic = false

        for index in candidates.indices {
            let candidate = candidates[index]
            let termSet = candidateTermSets[index]

            let lexical = bm25NormalizedScore(
                queryTerms: queryTerms,
                candidateTerms: termSet,
                candidateSalientList: candidate.chunk.salientTerms,
                docFrequencies: docFrequencies,
                corpusCount: corpusCount,
                averageDocLength: averageDocLength
            )
            let recency = recencyScore(
                dateISO: candidate.chunk.dateISO,
                referenceDateISO: referenceDateISO,
                halfLifeDays: policy.recencyHalfLifeDays
            )

            if let queryVec = normalizedQueryEmbedding {
                if let candidateVec = candidate.embedding,
                   candidateVec.count == queryVec.count,
                   let cosine = cosineSimilarity(queryVec, candidateVec) {
                    let semantic = max(0.0, cosine)
                    guard semantic >= policy.minimumSemanticSimilarity
                            || (semantic >= 0.20 && lexical >= policy.minimumHybridLexicalOverride) else {
                        continue
                    }
                    anyUsedSemantic = true
                    let combined = (policy.embeddingWeight * semantic)
                        + (policy.lexicalWeight * lexical)
                        + (policy.recencyWeight * recency)
                    scored.append(ScoredCandidate(chunk: candidate.chunk, score: combined))
                } else {
                    // Query embedding is present, but this chunk lacks a compatible embedding
                    // (e.g., partial backfill). Score on the hybrid scale with semantic = 0 so it
                    // cannot outrank real semantic matches or distort the relative floor.
                    guard lexical >= policy.minimumHybridLexicalOverride else { continue }
                    let combined = (policy.lexicalWeight * lexical)
                        + (policy.recencyWeight * recency)
                    scored.append(ScoredCandidate(chunk: candidate.chunk, score: combined))
                }
            } else {
                // Fast lexical + recency fallback when no query embedding is available.
                guard lexical >= policy.minimumLexicalScore else { continue }
                let combined = (policy.lexicalOnlyLexicalWeight * lexical)
                    + (policy.lexicalOnlyRecencyWeight * recency)
                scored.append(ScoredCandidate(chunk: candidate.chunk, score: combined))
            }
        }

        guard !scored.isEmpty else { return [] }

        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 1e-12 {
                return lhs.score > rhs.score
            }
            if lhs.chunk.dateISO != rhs.chunk.dateISO {
                return lhs.chunk.dateISO > rhs.chunk.dateISO
            }
            return lhs.chunk.id < rhs.chunk.id
        }

        let topScore = scored[0].score
        let semanticRelativeFloor = anyUsedSemantic
            ? (topScore * policy.minimumSemanticRelativeScoreRatio)
            : 0.0

        var selected: [RetrievedMemorySnippet] = []
        selected.reserveCapacity(policy.topK)
        var selectedTokenSets: [Set<String>] = []
        var selectedNormalizedTexts: [String] = []
        var remainingCharacters = policy.maxTotalCharacters

        for entry in scored {
            guard selected.count < policy.topK, remainingCharacters >= TranscriptedMemoryChunker.minimumChunkCharacters else {
                break
            }
            if anyUsedSemantic && entry.score < semanticRelativeFloor {
                break
            }

            // Fail-closed re-scrub before any snippet can leave the ranker.
            guard let scrubbedText = failClosedScrub(entry.chunk.text) else { continue }

            let candidateTokens = Set(
                TranscriptedMemoryChunker.tokenizeAlphanumeric(
                    TranscriptedMemoryChunker.stripRedactionTokens(from: scrubbedText)
                )
            )
            let normalizedText = normalizedForDedupe(scrubbedText)
            guard !candidateTokens.isEmpty else { continue }

            if isNearDuplicate(
                tokens: candidateTokens,
                normalizedText: normalizedText,
                existingTokenSets: selectedTokenSets,
                existingNormalizedTexts: selectedNormalizedTexts,
                threshold: policy.nearDuplicateJaccardThreshold
            ) {
                continue
            }

            let finalText: String
            if scrubbedText.count <= remainingCharacters {
                finalText = scrubbedText
            } else if remainingCharacters >= 80,
                      let truncated = safeWordBoundaryPrefix(scrubbedText, limit: remainingCharacters),
                      let reScrubbed = failClosedScrub(truncated) {
                finalText = reScrubbed
            } else {
                continue
            }

            selected.append(
                RetrievedMemorySnippet(
                    sourceKind: entry.chunk.sourceKind,
                    dateISO: entry.chunk.dateISO,
                    text: finalText,
                    score: entry.score
                )
            )
            selectedTokenSets.append(candidateTokens)
            selectedNormalizedTexts.append(normalizedText)
            remainingCharacters -= finalText.count
        }

        return selected
    }

    /// Formats a `Date` into canonical UTC `YYYY-MM-DD` for deterministic ranking.
    public static func utcDateISO(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year,
              let month = components.month,
              let day = components.day else {
            return ""
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    // MARK: - BM25 Lexical Scoring

    private static func extractQueryTerms(from scrubbedQuery: String) -> [String] {
        let stripped = TranscriptedMemoryChunker.stripRedactionTokens(from: scrubbedQuery)
        let tokens = TranscriptedMemoryChunker.tokenizeAlphanumeric(stripped)
        var unique: [String] = []
        var seen = Set<String>()
        for token in tokens where TranscriptedMemoryChunker.isSalientToken(token) {
            if seen.insert(token).inserted {
                unique.append(token)
            }
        }
        if !unique.isEmpty { return unique }
        // Fallback for very short queries composed solely of short words (e.g., "go to la").
        for token in tokens where token.count >= 2 && seen.insert(token).inserted {
            unique.append(token)
        }
        return unique
    }

    private static func bm25NormalizedScore(
        queryTerms: [String],
        candidateTerms: Set<String>,
        candidateSalientList: [String],
        docFrequencies: [String: Int],
        corpusCount: Double,
        averageDocLength: Double
    ) -> Double {
        guard !queryTerms.isEmpty, !candidateTerms.isEmpty else { return 0 }
        let k1 = 1.2
        let b = 0.75
        let docLength = Double(candidateTerms.count)
        let lengthNorm = 1.0 - b + b * (docLength / averageDocLength)

        var rawBM25 = 0.0
        for term in queryTerms {
            let tf: Double
            if candidateTerms.contains(term) {
                tf = 1.0
            } else if term.count >= 4,
                      candidateSalientList.contains(where: { $0.hasPrefix(term) || term.hasPrefix($0) && $0.count >= 4 }) {
                tf = 0.5
            } else {
                continue
            }

            let df = Double(docFrequencies[term] ?? 0)
            let idf = log(1.0 + (corpusCount - df + 0.5) / (df + 0.5))
            rawBM25 += idf * ((tf * (k1 + 1.0)) / (tf + k1 * lengthNorm))
        }

        guard rawBM25 > 0 else { return 0 }
        return rawBM25 / (rawBM25 + 1.5)
    }

    // MARK: - Fail-Closed Scrubbing & Deduplication

    private static func failClosedScrub(_ text: String) -> String? {
        let first = SecretRules.scrub(text, config: .forPersistence)
        // Fail closed if a second pass still detects any secret shape.
        let second = SecretRules.scrub(first.clean, config: .forPersistence)
        guard second.findings.isEmpty else { return nil }
        let trimmed = second.clean.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= TranscriptedMemoryChunker.minimumChunkCharacters else { return nil }
        let meaningful = TranscriptedMemoryChunker.stripRedactionTokens(from: trimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard meaningful.count >= 12 else { return nil }
        return trimmed
    }

    private static func isNearDuplicate(
        tokens: Set<String>,
        normalizedText: String,
        existingTokenSets: [Set<String>],
        existingNormalizedTexts: [String],
        threshold: Double
    ) -> Bool {
        for index in existingTokenSets.indices {
            let existingText = existingNormalizedTexts[index]
            if normalizedText == existingText { return true }
            if normalizedText.count >= 24, existingText.count >= 24 {
                if normalizedText.contains(existingText) || existingText.contains(normalizedText) {
                    return true
                }
            }
            let existingTokens = existingTokenSets[index]
            let intersectionCount = tokens.intersection(existingTokens).count
            let unionCount = tokens.count + existingTokens.count - intersectionCount
            if unionCount > 0, Double(intersectionCount) / Double(unionCount) >= threshold {
                return true
            }
        }
        return false
    }

    private static func normalizedForDedupe(_ text: String) -> String {
        text
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func safeWordBoundaryPrefix(_ text: String, limit: Int) -> String? {
        guard limit > 0, text.count > limit else { return text }
        let cutoff = text.index(text.startIndex, offsetBy: limit)
        var slice = String(text[..<cutoff])

        // Never cut mid-token inside a `⟨redacted:...⟩` placeholder.
        if let openIndex = slice.lastIndex(of: "\u{27E8}") {
            let tail = slice[openIndex...]
            if !tail.contains("\u{27E9}") {
                slice = String(slice[..<openIndex])
            }
        }

        if let lastSpace = slice.lastIndex(where: \.isWhitespace),
           slice.distance(from: slice.startIndex, to: lastSpace) >= 40 {
            slice = String(slice[..<lastSpace])
        }

        let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Pure Julian Day Calendar Math

    private static func julianDayNumber(forISO dateISO: String) -> Int? {
        let parts = dateISO.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1970...2199).contains(year),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }
        // Standard proleptic Gregorian Julian Day Number formula.
        let a = (14 - month) / 12
        let y = year + 4800 - a
        let m = month + 12 * a - 3
        return day + (153 * m + 2) / 5 + 365 * y + y / 4 - y / 100 + y / 400 - 32045
    }
}
