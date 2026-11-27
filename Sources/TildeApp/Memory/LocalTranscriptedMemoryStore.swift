import CryptoKit
import Foundation
import TildeCore

/// Summary counts from an incremental Transcripted memory refresh (privacy-safe: counts only).
struct TranscriptedMemoryRefreshStats: Equatable, Sendable {
    let scannedFiles: Int
    let reparsedFiles: Int
    let skippedUnchangedFiles: Int
    let removedFiles: Int
    let totalChunks: Int
    let embeddedChunks: Int
}

/// On-device incremental index & retrieval actor over local Transcripted Markdown captures
/// (`~/Library/Application Support/Transcripted/captures/{meetings,dictations,writing}`).
///
/// Privacy & storage invariants:
/// - All chunks are scrubbed via `SecretRules.scrub(..., config: .forPersistence)` before
///   persisting AND re-scrubbed fail-closed by `SemanticMemoryRanker` on retrieval.
/// - Persisted index (`index.bin`) lives strictly in owner-only storage (`0700` dir,
///   `0600` file) managed through `SecureLocalStorage` (symlink-safe atomic rename).
/// - Personal writing and raw file paths are never printed or logged.
actor LocalTranscriptedMemoryStore {
    static let defaultMaxIndexedFiles = 500
    static let defaultMaxIndexedChunks = 4_000
    static let defaultMaxFileBytes: Int64 = 2 * 1024 * 1024
    static let defaultLiveQueryEmbedTimeout: Duration = .milliseconds(150)
    static let defaultIndexingEmbedTimeout: Duration = .seconds(5)

    private static let indexFileName = "index.bin"
    private static let binaryMagic: [UInt8] = Array("TLDM".utf8)
    private static let binaryFormatVersion: UInt32 = 2
    private static let binaryHeaderBytes = 24
    private static let maxManifestJSONBytes = 32 * 1024 * 1024
    private static let maxIndexFileBytes: Int64 = 64 * 1024 * 1024
    private static let maxEmbeddingDimension = 16_384
    private static let defaultEmbeddingModelIdentifier = "embeddinggemma-2-Q8_0.gguf"

    private struct DecodedIndex {
        let records: [String: InMemoryFileRecord]
        let dimension: Int?
        let modelFingerprint: UInt64
        let invalidatedVectors: Bool
    }

    // MARK: - Persistence Models

    private struct PersistedChunkEntry: Codable, Equatable, Sendable {
        let chunk: TranscriptedMemoryChunk
        let vectorSlot: Int?
    }

    private struct PersistedFileEntry: Codable, Equatable, Sendable {
        let pathHash: String
        let sourceKind: TranscriptedSourceKind
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
        let size: Int64
        let chunks: [PersistedChunkEntry]
    }

    private struct PersistedManifest: Codable, Equatable, Sendable {
        let version: Int
        let files: [PersistedFileEntry]
    }

    private struct InMemoryFileRecord: Sendable {
        let pathHash: String
        let sourceKind: TranscriptedSourceKind
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
        let size: Int64
        var items: [IndexedMemoryChunk]
    }

    private struct ScannedFile: Sendable {
        let url: URL
        let relativePath: String
        let pathHash: String
        let sourceKind: TranscriptedSourceKind
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
        let size: Int64
    }

    // MARK: - State

    let capturesDirectory: URL
    let indexDirectory: URL

    private let embeddingClient: (any LocalEmbeddingProviding)?
    private let maxIndexedFiles: Int
    private let maxIndexedChunks: Int
    private let liveQueryEmbedTimeout: Duration
    private let indexingEmbedTimeout: Duration
    private let nowProvider: @Sendable () -> Date

    private var fileRecords: [String: InMemoryFileRecord] = [:]
    private var flatCandidates: [IndexedMemoryChunk] = []
    private var hasAnyEmbeddings = false
    private var hasLoadedFromDisk = false
    private var isCacheCleared = false
    private(set) var isEnabled = true
    private var activeEmbeddingDimension: Int?
    private var loadedModelFingerprint: UInt64?
    private var needsPersistAfterLoad = false
    private var mutationEpoch: UInt64 = 0
    private var activeRefreshTask: Task<TranscriptedMemoryRefreshStats, Never>?
    private var activeRefreshToken: UUID?

    init(
        capturesDirectory: URL = LocalTranscriptedMemoryStore.defaultCapturesDirectory(),
        indexDirectory: URL = LocalTranscriptedMemoryStore.defaultIndexDirectory(),
        embeddingClient: (any LocalEmbeddingProviding)? = nil,
        maxIndexedFiles: Int = defaultMaxIndexedFiles,
        maxIndexedChunks: Int = defaultMaxIndexedChunks,
        liveQueryEmbedTimeout: Duration = defaultLiveQueryEmbedTimeout,
        indexingEmbedTimeout: Duration = defaultIndexingEmbedTimeout,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.capturesDirectory = capturesDirectory
        self.indexDirectory = indexDirectory
        self.embeddingClient = embeddingClient
        self.maxIndexedFiles = max(1, maxIndexedFiles)
        self.maxIndexedChunks = max(1, maxIndexedChunks)
        self.liveQueryEmbedTimeout = liveQueryEmbedTimeout
        self.indexingEmbedTimeout = indexingEmbedTimeout
        self.nowProvider = nowProvider
    }

    static func defaultCapturesDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Transcripted/captures", isDirectory: true)
    }

    static func defaultIndexDirectory(profile: TildeProductProfile = .current) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(profile.supportDirectoryName, isDirectory: true)
            .appendingPathComponent("TranscriptedMemory", isDirectory: true)
    }

    var indexFileURL: URL {
        indexDirectory.appendingPathComponent(Self.indexFileName)
    }

    var indexedChunkCount: Int {
        flatCandidates.count
    }

    var indexedFileCount: Int {
        fileRecords.count
    }

    // MARK: - Public API

    /// Enables or disables the store explicitly.
    ///
    /// Lifecycle contract for callers (such as `AppDelegate`):
    /// - Call `setEnabled(true)` when toggling Transcripted memory ON (re-enables indexing/retrieval
    ///   and resumes the local embedding client after a prior `stop()`).
    /// - Call `stopAndClearMemoryCache()` (or `setEnabled(false)`) when toggling OFF.
    /// - Call `deleteIndex()` when the user deletes local memory data (atomically disables, wipes
    ///   RAM and `index.bin`, and stops the embedding helper).
    func setEnabled(_ enabled: Bool) async {
        if enabled {
            if isEnabled {
                isCacheCleared = false
                await embeddingClient?.resume()
                if !isEnabled {
                    await embeddingClient?.stop()
                }
                return
            }
            let epoch = mutationEpoch
            isEnabled = true
            isCacheCleared = false
            await embeddingClient?.resume()
            if mutationEpoch != epoch || !isEnabled {
                await embeddingClient?.stop()
            }
        } else {
            await stopAndClearMemoryCache()
        }
    }

    /// Non-blocking incremental scan over `{meetings,dictations,writing}`.
    /// No-ops while the store is disabled (after `stopAndClearMemoryCache()` or `deleteIndex()`).
    /// Coalesces concurrent calls if a refresh is already running.
    func refreshIfNeeded() {
        guard isEnabled else { return }
        isCacheCleared = false
        guard activeRefreshTask == nil else { return }
        let epoch = mutationEpoch
        let token = UUID()
        activeRefreshToken = token
        activeRefreshTask = Task(priority: .utility) { [weak self] in
            guard let self else {
                return TranscriptedMemoryRefreshStats(
                    scannedFiles: 0,
                    reparsedFiles: 0,
                    skippedUnchangedFiles: 0,
                    removedFiles: 0,
                    totalChunks: 0,
                    embeddedChunks: 0
                )
            }
            return await self.performRefresh(expectedEpoch: epoch, token: token)
        }
    }

    /// Runs (or awaits an in-flight) incremental refresh and returns privacy-safe counts.
    /// Returns empty counts immediately while the store is disabled.
    @discardableResult
    func refreshNow() async -> TranscriptedMemoryRefreshStats {
        guard isEnabled else { return emptyStats() }
        isCacheCleared = false
        if let existing = activeRefreshTask {
            return await existing.value
        }
        let epoch = mutationEpoch
        let token = UUID()
        activeRefreshToken = token
        let task = Task(priority: .utility) { [weak self] in
            guard let self else {
                return TranscriptedMemoryRefreshStats(
                    scannedFiles: 0,
                    reparsedFiles: 0,
                    skippedUnchangedFiles: 0,
                    removedFiles: 0,
                    totalChunks: 0,
                    embeddedChunks: 0
                )
            }
            return await self.performRefresh(expectedEpoch: epoch, token: token)
        }
        activeRefreshTask = task
        return await task.value
    }

    /// Retrieves up to `limit` scrubbed, deduplicated memory snippets matching `query`.
    /// Embeds `query` within `liveQueryEmbedTimeout` (`<= 150 ms`) and seamlessly falls back
    /// to `<5 ms` BM25 + recency ranking when embeddings are unavailable or time out.
    /// Returns `[]` immediately if disabled or if a concurrent wipe occurs while embedding.
    func retrieve(
        query: String,
        limit: Int = 4,
        maxTotalCharacters: Int = 1_200
    ) async -> [RetrievedMemorySnippet] {
        guard isEnabled else { return [] }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, limit > 0 else { return [] }

        let epoch = mutationEpoch
        if !hasLoadedFromDisk && !isCacheCleared {
            loadFromDiskIfPresent(expectedEpoch: epoch)
        }
        guard isEnabled, mutationEpoch == epoch else { return [] }

        let candidates = flatCandidates
        guard !candidates.isEmpty else { return [] }

        let scrubbedQuery = SecretRules.scrub(trimmedQuery, config: .forPersistence).clean
        guard !scrubbedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        var queryEmbedding: [Float]?
        if hasAnyEmbeddings, let client = embeddingClient {
            queryEmbedding = await client.embed(scrubbedQuery, timeout: liveQueryEmbedTimeout)
            guard isEnabled, mutationEpoch == epoch else {
                return []
            }
        }

        let referenceDateISO = SemanticMemoryRanker.utcDateISO(for: nowProvider())
        let policy = SemanticMemoryRanker.Policy(
            topK: limit,
            maxTotalCharacters: maxTotalCharacters
        )
        return SemanticMemoryRanker.rank(
            query: scrubbedQuery,
            queryEmbedding: queryEmbedding,
            candidates: candidates,
            referenceDateISO: referenceDateISO,
            policy: policy
        )
    }

    /// Atomically disables the store, cancels any in-flight refresh, clears all in-memory
    /// chunks/vectors, and stops any managed embedding helper. Leaves the on-disk index
    /// untouched (for toggle-off). Call `setEnabled(true)` to re-enable.
    func stopAndClearMemoryCache() async {
        clearInMemoryStateAndDisable()
        await embeddingClient?.stop()
    }

    /// Full privacy wipe: synchronously disables the store, bumps `mutationEpoch`, cancels
    /// any in-flight refresh, clears memory, and deletes all persisted index files BEFORE the
    /// first `await`, then stops the embedding helper.
    func deleteIndex() async {
        clearInMemoryStateAndDisable()
        removePersistedFiles()
        await embeddingClient?.stop()
    }

    private func clearInMemoryStateAndDisable() {
        isEnabled = false
        mutationEpoch &+= 1
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        activeRefreshToken = nil
        fileRecords.removeAll()
        flatCandidates.removeAll()
        hasAnyEmbeddings = false
        hasLoadedFromDisk = false
        isCacheCleared = true
        activeEmbeddingDimension = nil
        loadedModelFingerprint = nil
        needsPersistAfterLoad = false
    }

    // MARK: - Incremental Indexing Pipeline

    private func performRefresh(expectedEpoch: UInt64, token: UUID) async -> TranscriptedMemoryRefreshStats {
        defer {
            if activeRefreshToken == token {
                activeRefreshTask = nil
                activeRefreshToken = nil
            }
        }

        guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
            return emptyStats()
        }

        if !hasLoadedFromDisk {
            loadFromDiskIfPresent(expectedEpoch: expectedEpoch)
        }

        guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
            return emptyStats()
        }

        let capturesRoot = capturesDirectory
        let fileCap = maxIndexedFiles
        let scanned = await Task.detached(priority: .utility) {
            Self.scanCaptureFiles(in: capturesRoot, limit: fileCap)
        }.value

        guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
            return emptyStats()
        }

        let scannedHashes = Set(scanned.map(\.pathHash))
        let existingRecords = fileRecords
        let removedKeys = existingRecords.keys.filter { !scannedHashes.contains($0) }
        let removedCount = removedKeys.count

        var nextRecords: [String: InMemoryFileRecord] = [:]
        var reparsedCount = 0
        var skippedCount = 0
        var remainingChunkBudget = maxIndexedChunks
        var expectedDimension = activeEmbeddingDimension
        var didMutate = needsPersistAfterLoad
            || removedCount > 0
            || !FileManager.default.fileExists(atPath: indexFileURL.path)

        func stripMismatchedVectors(keeping dimension: Int) {
            for (key, var record) in nextRecords {
                var changed = false
                for idx in record.items.indices {
                    if let vec = record.items[idx].embedding, vec.count != dimension {
                        record.items[idx] = IndexedMemoryChunk(chunk: record.items[idx].chunk, embedding: nil)
                        changed = true
                    }
                }
                if changed {
                    nextRecords[key] = record
                    didMutate = true
                }
            }
        }

        for file in scanned {
            guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
                return emptyStats()
            }
            guard remainingChunkBudget > 0 else { break }

            if let existing = existingRecords[file.pathHash],
               existing.mtimeSeconds == file.mtimeSeconds,
               existing.mtimeNanoseconds == file.mtimeNanoseconds,
               existing.size == file.size,
               existing.sourceKind == file.sourceKind {
                skippedCount += 1
                var reusedItems = Array(existing.items.prefix(remainingChunkBudget))

                // Invalidate any vectors whose dimension mismatches the active embedding space.
                if let expectedDim = expectedDimension {
                    for idx in reusedItems.indices {
                        if let vec = reusedItems[idx].embedding, vec.count != expectedDim {
                            reusedItems[idx] = IndexedMemoryChunk(chunk: reusedItems[idx].chunk, embedding: nil)
                            didMutate = true
                        }
                    }
                }

                // If embeddings were previously unavailable or invalidated, backfill them when an
                // embedder is online without re-parsing the unchanged file.
                if let client = embeddingClient,
                   reusedItems.contains(where: { $0.embedding == nil }) {
                    let missingIndices = reusedItems.indices.filter { reusedItems[$0].embedding == nil }
                    let missingTexts = missingIndices.map { reusedItems[$0].chunk.text }
                    let vectors = await client.embedBatch(missingTexts, timeout: indexingEmbedTimeout)
                    guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
                        return emptyStats()
                    }
                    for (offset, itemIndex) in missingIndices.enumerated() where offset < vectors.count {
                        if let rawVector = vectors[offset],
                           let normalized = SemanticMemoryRanker.l2Normalize(rawVector),
                           normalized.count <= Self.maxEmbeddingDimension {
                            if let currentDim = expectedDimension {
                                if normalized.count != currentDim {
                                    expectedDimension = normalized.count
                                    stripMismatchedVectors(keeping: normalized.count)
                                    for idx in reusedItems.indices where idx != itemIndex {
                                        if let vec = reusedItems[idx].embedding, vec.count != normalized.count {
                                            reusedItems[idx] = IndexedMemoryChunk(
                                                chunk: reusedItems[idx].chunk,
                                                embedding: nil
                                            )
                                        }
                                    }
                                }
                            } else {
                                expectedDimension = normalized.count
                            }
                            reusedItems[itemIndex] = IndexedMemoryChunk(
                                chunk: reusedItems[itemIndex].chunk,
                                embedding: normalized
                            )
                            didMutate = true
                        }
                    }
                }

                nextRecords[file.pathHash] = InMemoryFileRecord(
                    pathHash: file.pathHash,
                    sourceKind: file.sourceKind,
                    mtimeSeconds: file.mtimeSeconds,
                    mtimeNanoseconds: file.mtimeNanoseconds,
                    size: file.size,
                    items: reusedItems
                )
                remainingChunkBudget -= reusedItems.count
                continue
            }

            // New or modified file: read and chunk off-actor, then optionally embed.
            reparsedCount += 1
            didMutate = true

            let chunks = await Task.detached(priority: .utility) {
                Self.readAndChunkFile(file)
            }.value

            guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
                return emptyStats()
            }

            let boundedChunks = Array(chunks.prefix(remainingChunkBudget))
            var indexedItems: [IndexedMemoryChunk] = []
            indexedItems.reserveCapacity(boundedChunks.count)

            if let client = embeddingClient, !boundedChunks.isEmpty {
                let vectors = await client.embedBatch(
                    boundedChunks.map(\.text),
                    timeout: indexingEmbedTimeout
                )
                guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
                    return emptyStats()
                }
                for (index, chunk) in boundedChunks.enumerated() {
                    let rawVector = index < vectors.count ? vectors[index] : nil
                    let normalized = rawVector.flatMap { vec -> [Float]? in
                        guard vec.count <= Self.maxEmbeddingDimension else { return nil }
                        return SemanticMemoryRanker.l2Normalize(vec)
                    }
                    if let normalized {
                        if let currentDim = expectedDimension {
                            if normalized.count != currentDim {
                                expectedDimension = normalized.count
                                stripMismatchedVectors(keeping: normalized.count)
                                for idx in indexedItems.indices {
                                    if let vec = indexedItems[idx].embedding, vec.count != normalized.count {
                                        indexedItems[idx] = IndexedMemoryChunk(
                                            chunk: indexedItems[idx].chunk,
                                            embedding: nil
                                        )
                                    }
                                }
                            }
                        } else {
                            expectedDimension = normalized.count
                        }
                    }
                    indexedItems.append(IndexedMemoryChunk(chunk: chunk, embedding: normalized))
                }
            } else {
                indexedItems = boundedChunks.map { IndexedMemoryChunk(chunk: $0, embedding: nil) }
            }

            nextRecords[file.pathHash] = InMemoryFileRecord(
                pathHash: file.pathHash,
                sourceKind: file.sourceKind,
                mtimeSeconds: file.mtimeSeconds,
                mtimeNanoseconds: file.mtimeNanoseconds,
                size: file.size,
                items: indexedItems
            )
            remainingChunkBudget -= indexedItems.count
        }

        guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
            return emptyStats()
        }

        // If a new vector dimension invalidated earlier records during this pass, backfill them now.
        if let client = embeddingClient, let targetDim = expectedDimension {
            let keysNeedingBackfill = nextRecords.keys.sorted().filter { key in
                nextRecords[key]?.items.contains(where: { $0.embedding == nil }) == true
            }
            for key in keysNeedingBackfill {
                guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
                    return emptyStats()
                }
                guard var record = nextRecords[key] else { continue }
                let missingIndices = record.items.indices.filter { record.items[$0].embedding == nil }
                guard !missingIndices.isEmpty else { continue }
                let vectors = await client.embedBatch(
                    missingIndices.map { record.items[$0].chunk.text },
                    timeout: indexingEmbedTimeout
                )
                guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
                    return emptyStats()
                }
                for (offset, itemIndex) in missingIndices.enumerated() where offset < vectors.count {
                    if let rawVector = vectors[offset],
                       let normalized = SemanticMemoryRanker.l2Normalize(rawVector),
                       normalized.count == targetDim {
                        record.items[itemIndex] = IndexedMemoryChunk(
                            chunk: record.items[itemIndex].chunk,
                            embedding: normalized
                        )
                        didMutate = true
                    }
                }
                nextRecords[key] = record
            }
        }

        guard !Task.isCancelled, isEnabled, mutationEpoch == expectedEpoch else {
            return emptyStats()
        }

        fileRecords = nextRecords
        activeEmbeddingDimension = expectedDimension
        needsPersistAfterLoad = false
        rebuildFlatCandidates()

        if didMutate {
            persistToDisk(expectedEpoch: expectedEpoch)
        }

        let embeddedCount = flatCandidates.reduce(into: 0) { count, item in
            if item.embedding != nil { count += 1 }
        }
        return TranscriptedMemoryRefreshStats(
            scannedFiles: scanned.count,
            reparsedFiles: reparsedCount,
            skippedUnchangedFiles: skippedCount,
            removedFiles: removedCount,
            totalChunks: flatCandidates.count,
            embeddedChunks: embeddedCount
        )
    }

    private func rebuildFlatCandidates() {
        let orderedRecords = fileRecords.values.sorted { lhs, rhs in
            if lhs.mtimeSeconds != rhs.mtimeSeconds {
                return lhs.mtimeSeconds > rhs.mtimeSeconds
            }
            if lhs.mtimeNanoseconds != rhs.mtimeNanoseconds {
                return lhs.mtimeNanoseconds > rhs.mtimeNanoseconds
            }
            return lhs.pathHash < rhs.pathHash
        }

        var flattened: [IndexedMemoryChunk] = []
        flattened.reserveCapacity(min(maxIndexedChunks, orderedRecords.reduce(0) { $0 + $1.items.count }))
        var anyVectors = false

        for record in orderedRecords {
            for item in record.items {
                guard flattened.count < maxIndexedChunks else { break }
                if item.embedding != nil { anyVectors = true }
                flattened.append(item)
            }
            if flattened.count >= maxIndexedChunks { break }
        }

        flatCandidates = flattened
        hasAnyEmbeddings = anyVectors
    }

    private func emptyStats() -> TranscriptedMemoryRefreshStats {
        TranscriptedMemoryRefreshStats(
            scannedFiles: 0,
            reparsedFiles: 0,
            skippedUnchangedFiles: 0,
            removedFiles: 0,
            totalChunks: flatCandidates.count,
            embeddedChunks: flatCandidates.filter { $0.embedding != nil }.count
        )
    }

    // MARK: - Capture Directory Scanner

    private static func scanCaptureFiles(in capturesDirectory: URL, limit: Int) -> [ScannedFile] {
        let fm = FileManager.default
        var results: [ScannedFile] = []

        for sourceKind in TranscriptedSourceKind.allCases {
            let laneURL = capturesDirectory.appendingPathComponent(
                sourceKind.captureDirectoryName,
                isDirectory: true
            )
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: laneURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: laneURL,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                ],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }

            let laneBasePath = laneURL.standardizedFileURL.path
            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "md" else { continue }
                guard let resourceValues = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                ),
                resourceValues.isSymbolicLink != true,
                resourceValues.isRegularFile == true else {
                    continue
                }

                // Use `lstat` directly to obtain sub-second mtime and double-check non-symlink regular file.
                var info = stat()
                guard lstat(fileURL.path, &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG,
                      info.st_size > 0,
                      info.st_size <= defaultMaxFileBytes else {
                    continue
                }

                let fullPath = fileURL.standardizedFileURL.path
                let relativePath: String
                let hash: String
                if fullPath.hasPrefix(laneBasePath + "/") {
                    let suffix = String(fullPath.dropFirst(laneBasePath.count + 1))
                    relativePath = "\(sourceKind.captureDirectoryName)/\(suffix)"
                    hash = sha256Hex(relativePath)
                } else {
                    // Hash the full canonical path so identical filenames in distinct folders never collide.
                    hash = sha256Hex("\(sourceKind.captureDirectoryName):\(fullPath)")
                    relativePath = "\(sourceKind.captureDirectoryName)/\(hash.prefix(16))-\(fileURL.lastPathComponent)"
                }

                results.append(
                    ScannedFile(
                        url: fileURL,
                        relativePath: relativePath,
                        pathHash: hash,
                        sourceKind: sourceKind,
                        mtimeSeconds: Int64(info.st_mtimespec.tv_sec),
                        mtimeNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                        size: Int64(info.st_size)
                    )
                )
            }
        }

        // Keep newest files first, deterministic tie-break on pathHash.
        results.sort { lhs, rhs in
            if lhs.mtimeSeconds != rhs.mtimeSeconds {
                return lhs.mtimeSeconds > rhs.mtimeSeconds
            }
            if lhs.mtimeNanoseconds != rhs.mtimeNanoseconds {
                return lhs.mtimeNanoseconds > rhs.mtimeNanoseconds
            }
            return lhs.pathHash < rhs.pathHash
        }

        if results.count > limit {
            return Array(results.prefix(limit))
        }
        return results
    }

    private static func readAndChunkFile(_ file: ScannedFile) -> [TranscriptedMemoryChunk] {
        // Open without following symlinks and verify regular file size before reading.
        let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0,
              info.st_size <= defaultMaxFileBytes else {
            return []
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.readToEnd(),
              let markdown = String(data: data, encoding: .utf8) else {
            return []
        }

        let fallbackDate = SemanticMemoryRanker.utcDateISO(
            for: Date(timeIntervalSince1970: TimeInterval(file.mtimeSeconds))
        )
        return TranscriptedMemoryChunker.chunk(
            markdown: markdown,
            sourceKind: file.sourceKind,
            documentIdentifier: file.relativePath,
            fallbackDateISO: fallbackDate
        )
    }

    private static func sha256Hex(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Owner-Only Binary Persistence (`0700` dir / `0600` file)

    private func currentModelFingerprint() -> UInt64 {
        if let client = embeddingClient {
            return Self.fnv1a64(client.embeddingModelIdentifier)
        }
        if let loadedModelFingerprint {
            return loadedModelFingerprint
        }
        return Self.fnv1a64(Self.defaultEmbeddingModelIdentifier)
    }

    static func fnv1a64(_ input: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return hash
    }

    private func persistToDisk(expectedEpoch: UInt64) {
        guard isEnabled, mutationEpoch == expectedEpoch else { return }
        guard SecureLocalStorage.ensureOwnerOnlyDirectory(at: indexDirectory) else {
            return
        }

        // Determine consistent embedding dimension (never mix vector spaces on disk).
        var dimension = activeEmbeddingDimension ?? 0
        var vectors: [[Float]] = []
        var persistedFiles: [PersistedFileEntry] = []

        let orderedRecords = fileRecords.values.sorted { $0.pathHash < $1.pathHash }
        for record in orderedRecords {
            var persistedChunks: [PersistedChunkEntry] = []
            persistedChunks.reserveCapacity(record.items.count)
            for item in record.items {
                // Guarantee every persisted chunk is scrubbed before touching disk.
                let scrubbed = SecretRules.scrub(item.chunk.text, config: .forPersistence)
                let verify = SecretRules.scrub(scrubbed.clean, config: .forPersistence)
                guard verify.findings.isEmpty else { continue }

                let safeChunk = TranscriptedMemoryChunk(
                    id: item.chunk.id,
                    sourceKind: item.chunk.sourceKind,
                    dateISO: item.chunk.dateISO,
                    text: verify.clean,
                    salientTerms: item.chunk.salientTerms,
                    channel: item.chunk.channel
                )

                var slot: Int?
                if let embedding = item.embedding,
                   let normalized = SemanticMemoryRanker.l2Normalize(embedding),
                   normalized.count <= Self.maxEmbeddingDimension {
                    if dimension == 0 {
                        dimension = normalized.count
                    }
                    if normalized.count == dimension {
                        slot = vectors.count
                        vectors.append(normalized)
                    }
                }
                persistedChunks.append(PersistedChunkEntry(chunk: safeChunk, vectorSlot: slot))
            }

            persistedFiles.append(
                PersistedFileEntry(
                    pathHash: record.pathHash,
                    sourceKind: record.sourceKind,
                    mtimeSeconds: record.mtimeSeconds,
                    mtimeNanoseconds: record.mtimeNanoseconds,
                    size: record.size,
                    chunks: persistedChunks
                )
            )
        }

        if vectors.isEmpty {
            dimension = 0
        }

        let manifest = PersistedManifest(
            version: Int(Self.binaryFormatVersion),
            files: persistedFiles
        )
        guard let jsonData = try? JSONEncoder().encode(manifest),
              jsonData.count <= Self.maxManifestJSONBytes,
              let jsonLength = UInt32(exactly: jsonData.count),
              let dimU32 = UInt32(exactly: dimension),
              let vecCountU32 = UInt32(exactly: vectors.count) else {
            return
        }

        let totalBytes = Int64(Self.binaryHeaderBytes)
            + Int64(jsonData.count)
            + 4
            + (Int64(vectors.count) * Int64(dimension) * 4)
        guard totalBytes <= Self.maxIndexFileBytes else { return }

        let fingerprint = currentModelFingerprint()
        var payload = Data()
        payload.reserveCapacity(Int(totalBytes))
        payload.append(contentsOf: Self.binaryMagic)
        appendUInt32LE(Self.binaryFormatVersion, to: &payload)
        appendUInt64LE(fingerprint, to: &payload)
        appendUInt32LE(jsonLength, to: &payload)
        appendUInt32LE(dimU32, to: &payload)
        payload.append(jsonData)
        appendUInt32LE(vecCountU32, to: &payload)
        for vector in vectors {
            for value in vector {
                appendUInt32LE(value.bitPattern, to: &payload)
            }
        }

        guard isEnabled, mutationEpoch == expectedEpoch else { return }

        let tempName = ".index.bin.tmp.\(UUID().uuidString)"
        let tempURL = indexDirectory.appendingPathComponent(tempName)
        guard let handle = SecureLocalStorage.openFileForReadingAndAppending(at: tempURL) else {
            return
        }
        do {
            try handle.write(contentsOf: payload)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            removePersistedFile(named: tempName)
            return
        }

        guard isEnabled, mutationEpoch == expectedEpoch else {
            removePersistedFile(named: tempName)
            return
        }

        if !SecureLocalStorage.replaceOwnerOnlyFile(at: indexFileURL, with: tempURL) {
            removePersistedFile(named: tempName)
        }
    }

    private func loadFromDiskIfPresent(expectedEpoch: UInt64) {
        guard isEnabled, mutationEpoch == expectedEpoch else { return }
        hasLoadedFromDisk = true
        guard let handle = SecureLocalStorage.openExistingFileForReading(at: indexFileURL) else {
            return
        }
        var info = stat()
        let sizeValid = fstat(handle.fileDescriptor, &info) == 0
            && info.st_size > 0
            && info.st_size <= Self.maxIndexFileBytes
        guard sizeValid else {
            try? handle.close()
            if isEnabled && mutationEpoch == expectedEpoch {
                removePersistedFile(named: Self.indexFileName)
            }
            return
        }
        let data = try? handle.readToEnd()
        try? handle.close()

        guard isEnabled, mutationEpoch == expectedEpoch else { return }

        let expectedFingerprint = embeddingClient.map { Self.fnv1a64($0.embeddingModelIdentifier) }
        guard let data,
              let decoded = Self.decodeBinaryIndex(
                  data,
                  expectedModelFingerprint: expectedFingerprint
              ) else {
            // Corrupt, truncated, or older-version index file: discard cleanly so next refresh rebuilds.
            removePersistedFile(named: Self.indexFileName)
            return
        }

        guard isEnabled, mutationEpoch == expectedEpoch else { return }
        fileRecords = decoded.records
        activeEmbeddingDimension = decoded.dimension
        loadedModelFingerprint = decoded.modelFingerprint
        needsPersistAfterLoad = decoded.invalidatedVectors
        rebuildFlatCandidates()
    }

    private static func decodeBinaryIndex(
        _ data: Data,
        expectedModelFingerprint: UInt64?
    ) -> DecodedIndex? {
        // v2 Header: 4B magic + 4B version + 8B modelFingerprint + 4B jsonLen + 4B dimension = 24 bytes,
        // plus 4B vectorCount after JSON.
        guard data.count >= binaryHeaderBytes + 4 else { return nil }
        guard Array(data.prefix(4)) == binaryMagic else { return nil }

        let version = readUInt32LE(from: data, at: 4)
        guard version == binaryFormatVersion else { return nil }

        let storedFingerprint = readUInt64LE(from: data, at: 8)
        let jsonLength = Int(readUInt32LE(from: data, at: 16))
        let dimension = Int(readUInt32LE(from: data, at: 20))
        guard jsonLength > 0, jsonLength <= maxManifestJSONBytes,
              dimension >= 0, dimension <= maxEmbeddingDimension else {
            return nil
        }

        let jsonEnd = binaryHeaderBytes + jsonLength
        guard jsonEnd + 4 <= data.count else { return nil }

        let jsonSlice = data.subdata(in: binaryHeaderBytes..<jsonEnd)
        guard let manifest = try? JSONDecoder().decode(PersistedManifest.self, from: jsonSlice),
              manifest.version == Int(binaryFormatVersion) else {
            return nil
        }

        let vectorCount = Int(readUInt32LE(from: data, at: jsonEnd))
        let floatSectionOffset = jsonEnd + 4

        let (floatCount, overflow1) = vectorCount.multipliedReportingOverflow(by: dimension)
        let (floatBytes, overflow2) = floatCount.multipliedReportingOverflow(by: 4)
        guard !overflow1, !overflow2,
              floatSectionOffset + floatBytes == data.count else {
            return nil
        }

        let fingerprintMatches: Bool
        if let expected = expectedModelFingerprint {
            fingerprintMatches = (storedFingerprint == expected)
        } else {
            fingerprintMatches = true
        }

        var vectors: [[Float]?] = []
        var invalidatedAny = !fingerprintMatches && vectorCount > 0
        if fingerprintMatches && dimension > 0 && vectorCount > 0 {
            vectors.reserveCapacity(vectorCount)
            var offset = floatSectionOffset
            for _ in 0..<vectorCount {
                var vec = [Float]()
                vec.reserveCapacity(dimension)
                for _ in 0..<dimension {
                    let bits = readUInt32LE(from: data, at: offset)
                    vec.append(Float(bitPattern: bits))
                    offset += 4
                }
                let normalized = SemanticMemoryRanker.l2Normalize(vec)
                if normalized == nil { invalidatedAny = true }
                vectors.append(normalized)
            }
        }

        var records: [String: InMemoryFileRecord] = [:]
        records.reserveCapacity(manifest.files.count)
        for file in manifest.files {
            var items: [IndexedMemoryChunk] = []
            items.reserveCapacity(file.chunks.count)
            for entry in file.chunks {
                // Re-verify scrubbing on load so tampered/stale disk entries never slip through.
                let first = SecretRules.scrub(entry.chunk.text, config: .forPersistence)
                let second = SecretRules.scrub(first.clean, config: .forPersistence)
                guard second.findings.isEmpty else { continue }
                let safeChunk = TranscriptedMemoryChunk(
                    id: entry.chunk.id,
                    sourceKind: entry.chunk.sourceKind,
                    dateISO: entry.chunk.dateISO,
                    text: second.clean,
                    salientTerms: entry.chunk.salientTerms,
                    channel: entry.chunk.channel
                )
                let vector: [Float]?
                if fingerprintMatches, let slot = entry.vectorSlot, slot >= 0, slot < vectors.count {
                    vector = vectors[slot]
                } else {
                    if entry.vectorSlot != nil && !fingerprintMatches {
                        invalidatedAny = true
                    }
                    vector = nil
                }
                items.append(IndexedMemoryChunk(chunk: safeChunk, embedding: vector))
            }
            records[file.pathHash] = InMemoryFileRecord(
                pathHash: file.pathHash,
                sourceKind: file.sourceKind,
                mtimeSeconds: file.mtimeSeconds,
                mtimeNanoseconds: file.mtimeNanoseconds,
                size: file.size,
                items: items
            )
        }
        let resolvedDimension: Int? = (fingerprintMatches && dimension > 0 && !vectors.isEmpty) ? dimension : nil
        return DecodedIndex(
            records: records,
            dimension: resolvedDimension,
            modelFingerprint: storedFingerprint,
            invalidatedVectors: invalidatedAny
        )
    }

    /// Removes `index.bin`, any stale `.index.bin.tmp.*` files, and an empty `indexDirectory`
    /// strictly via descriptor-based `O_NOFOLLOW` traversal. Never follows symlinks, never
    /// deletes entries outside an owner-owned real directory, and never performs recursive removal.
    private func removePersistedFiles() {
        guard let opened = Self.openExistingOwnerOwnedDirectoryWithParent(at: indexDirectory) else {
            return
        }
        let parentFD = opened.parentFD
        let dirFD = opened.dirFD
        let leafName = opened.leafName

        var dirClosed = false
        defer {
            if !dirClosed {
                close(dirFD)
            }
            close(parentFD)
        }

        guard flock(dirFD, LOCK_EX) == 0 else { return }
        var dirInfo = stat()
        guard fstat(dirFD, &dirInfo) == 0,
              dirInfo.st_mode & S_IFMT == S_IFDIR,
              dirInfo.st_uid == getuid(),
              dirInfo.st_nlink > 0 else {
            return
        }

        Self.unlinkOwnerOwnedRegularFile(named: Self.indexFileName, in: dirFD)

        let dupFD = dup(dirFD)
        if dupFD >= 0 {
            if let dirStream = fdopendir(dupFD) {
                defer { closedir(dirStream) }
                var tempNames: [String] = []
                while let entryPtr = readdir(dirStream) {
                    var entry = entryPtr.pointee
                    let nameLength = Int(entry.d_namlen)
                    let name: String = withUnsafeBytes(of: &entry.d_name) { rawBuffer in
                        let count = min(nameLength, rawBuffer.count)
                        return String(decoding: rawBuffer.prefix(count), as: UTF8.self)
                    }
                    if name.hasPrefix(".index.bin.tmp.") {
                        tempNames.append(name)
                    }
                }
                for name in tempNames {
                    Self.unlinkOwnerOwnedRegularFile(named: name, in: dirFD)
                }
            } else {
                close(dupFD)
            }
        }

        close(dirFD)
        dirClosed = true
        _ = unlinkat(parentFD, leafName, AT_REMOVEDIR)
    }

    private func removePersistedFile(named leafName: String) {
        guard let opened = Self.openExistingOwnerOwnedDirectoryWithParent(at: indexDirectory) else {
            return
        }
        defer {
            close(opened.dirFD)
            close(opened.parentFD)
        }
        guard flock(opened.dirFD, LOCK_EX) == 0 else { return }
        Self.unlinkOwnerOwnedRegularFile(named: leafName, in: opened.dirFD)
    }

    /// Walks path components from `/` using `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`
    /// without creating missing directories, returning descriptors for the penultimate parent and
    /// validated owner-owned leaf directory.
    private static func openExistingOwnerOwnedDirectoryWithParent(
        at directory: URL
    ) -> (parentFD: Int32, dirFD: Int32, leafName: String)? {
        let components = directory.path.split(separator: "/").map(String.init)
        guard directory.isFileURL,
              !components.isEmpty,
              !components.contains(where: { $0 == "." || $0 == ".." }) else {
            return nil
        }

        var parent = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return nil }

        for index in 0..<(components.count - 1) {
            let component = components[index]
            let child = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(parent)
            guard child >= 0 else { return nil }
            var info = stat()
            guard fstat(child, &info) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else {
                close(child)
                return nil
            }
            parent = child
        }

        let leafName = components[components.count - 1]
        let leafFD = openat(parent, leafName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard leafFD >= 0 else {
            close(parent)
            return nil
        }

        var leafInfo = stat()
        guard fstat(leafFD, &leafInfo) == 0,
              leafInfo.st_mode & S_IFMT == S_IFDIR,
              leafInfo.st_uid == getuid() else {
            close(leafFD)
            close(parent)
            return nil
        }

        return (parentFD: parent, dirFD: leafFD, leafName: leafName)
    }

    /// Unlinks `leafName` inside `dirFD` ONLY if `fstatat(..., AT_SYMLINK_NOFOLLOW)` confirms
    /// it is an owner-owned regular file (never follows symlinks, never unlinks directories).
    /// Tolerates file mode drift (e.g. `0644`) so user privacy wipes still remove `index.bin`.
    private static func unlinkOwnerOwnedRegularFile(named leafName: String, in dirFD: Int32) {
        guard !leafName.isEmpty,
              leafName != ".",
              leafName != "..",
              !leafName.contains("/") else {
            return
        }
        var info = stat()
        guard fstatat(dirFD, leafName, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid() else {
            return
        }
        _ = unlinkat(dirFD, leafName, 0)
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendUInt64LE(_ value: UInt64, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt32LE(from data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1]) << 8
        let b2 = UInt32(data[base + 2]) << 16
        let b3 = UInt32(data[base + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func readUInt64LE(from data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(from: data, at: offset))
        let hi = UInt64(readUInt32LE(from: data, at: offset + 4))
        return lo | (hi << 32)
    }
}
