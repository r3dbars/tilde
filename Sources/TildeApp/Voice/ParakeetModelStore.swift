import CryptoKit
import Foundation

/// The exact Parakeet files Tilde is willing to install for Talk to `@@`:
/// NVIDIA's Parakeet TDT 0.6B v2 (English, CC-BY-4.0), converted to Core ML
/// by FluidInference. Pinned to one Hugging Face commit, every file checked
/// by size and SHA-256, like the Gemma model. There is no runtime manifest
/// lookup and no floating branch.
enum ParakeetModelAsset {
    struct File: Equatable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    static let repository = "FluidInference/parakeet-tdt-0.6b-v2-coreml"
    static let revision = "ee09c569f73759e6d44c9bd16766f477b2b36d39"
    static let directoryName = "parakeet-tdt-0.6b-v2-coreml-ee09c569"

    static let preprocessor = "Preprocessor.mlmodelc"
    static let encoder = "Encoder.mlmodelc"
    static let decoder = "Decoder.mlmodelc"
    static let joint = "JointDecision.mlmodelc"
    static let vocabulary = "parakeet_vocab.json"

    static let files: [File] = [
        File(path: "Decoder.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "46de1a6fe2e49d19a2125bc91acf020df7f2aea84ba821532aade8427a440b05"),
        File(path: "Decoder.mlmodelc/coremldata.bin", bytes: 554, sha256: "d200ca07694a347f6d02a3886a062ae839831e094e443222f2e48a14945966a8"),
        File(path: "Decoder.mlmodelc/metadata.json", bytes: 3427, sha256: "90a279b822496316458febc0ce761ab05954fadd9d66aa97bea077a35fc8f2b2"),
        File(path: "Decoder.mlmodelc/model.mil", bytes: 13106, sha256: "7b95a5a6b672c652000348a67b6d4d92bb8e176b978c6666fe73c28a4d7ec579"),
        File(path: "Decoder.mlmodelc/weights/weight.bin", bytes: 14429952, sha256: "27d26890221d82322c1092fd99d7b40578e435d5cf4b83c887c42603caf97aba"),
        File(path: "Encoder.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "42e638870d73f26b332918a3496ce36793fbb413a81cbd3d16ba01328637a105"),
        File(path: "Encoder.mlmodelc/coremldata.bin", bytes: 485, sha256: "4def7aa848599ad0e17a8b9a982edcdbf33cf92e1f4b798de32e2ca0bc74b030"),
        File(path: "Encoder.mlmodelc/metadata.json", bytes: 2926, sha256: "58222fbc48c13c49d9715567803cd50cb9c23e4360462e0f8ffcea59a2c73c63"),
        File(path: "Encoder.mlmodelc/model.mil", bytes: 959769, sha256: "ed7b19156ca29fa7dfd6891deb9fda4b0e8893f68597c985d135736546a43808"),
        File(path: "Encoder.mlmodelc/weights/weight.bin", bytes: 445187200, sha256: "4adc7ad44f9d05e1bffeb2b06d3bb02861a5c7602dff63a6b494aed3bf8a6c3e"),
        File(path: "JointDecision.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "f1183ba213bb94a918c8d2cad19ab045320618f97f6ca662245b3936d7b090f7"),
        File(path: "JointDecision.mlmodelc/coremldata.bin", bytes: 534, sha256: "e2c6752f1c8cf2d3f6f26ec93195c9bfa759ad59edf9f806696a138154f96f11"),
        File(path: "JointDecision.mlmodelc/metadata.json", bytes: 2936, sha256: "ba8d309417b9acd4a175fdb15687de6a941db2f5b06666a60e7cf3cc8e2d3c3c"),
        File(path: "JointDecision.mlmodelc/model.mil", bytes: 9722, sha256: "93bf82042235127cb81ab537dcae47a1c2e7e242ce4ffdaf772981b45eedc4f0"),
        File(path: "JointDecision.mlmodelc/weights/weight.bin", bytes: 3453388, sha256: "ca22a65903a05e64137677da608077578a8606090a598abf4875fa6199aaa19d"),
        File(path: "Preprocessor.mlmodelc/analytics/coremldata.bin", bytes: 243, sha256: "03ab3c1327a054c54c07a40325db967ec574f2c91dcc8192bfa44aa561bcf2d8"),
        File(path: "Preprocessor.mlmodelc/coremldata.bin", bytes: 494, sha256: "d88ea1fc349459c9e100d6a96688c5b29a1f0d865f544be103001724b986b6d6"),
        File(path: "Preprocessor.mlmodelc/metadata.json", bytes: 2974, sha256: "fb16c581ff5e1b962e7cb2181ed892cd32f9f84c12b6e80ff3e089f28e35bcbb"),
        File(path: "Preprocessor.mlmodelc/model.mil", bytes: 27166, sha256: "3e06d16fd061294c8a75be68c43a3b1ed1f593d4a9c35249e9cdbccadc59721e"),
        File(path: "Preprocessor.mlmodelc/weights/weight.bin", bytes: 298880, sha256: "a5f7df6c7f47147ae9486fe18cc7792f9a44d093ec3c6a11e91ef2dc363c48dc"),
        File(path: "parakeet_vocab.json", bytes: 18762, sha256: "57019fe3c745772ca83a1b048a4bb951cd51329504ea33d4d83316b96e279a97")
    ]

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// The exact immutable `resolve` URL for one pinned file.
    static func downloadURL(for file: File) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")!
    }
}

/// Installs and finds the Parakeet model in Tilde's app-owned model folder
/// (next to the Gemma model, never backed up). Downloads only when Talk to
/// `@@` is turned on, only the pinned files above, only from Hugging Face,
/// and carries no user data. A partial download lives in a staging folder
/// and is promoted only once every file verified.
final class ParakeetModelStore: @unchecked Sendable {
    enum Status: Equatable, Sendable {
        case missing
        case downloading(fraction: Double)
        case installed
        case failed
    }

    static let shared = ParakeetModelStore()

    let directory: URL
    private let stagingDirectory: URL
    private let transport: any ModelDownloadTransport
    private let retryDelay: Duration
    private let lock = NSLock()
    private var installTask: Task<Bool, Never>?
    private var progress: Double?
    private var lastFailed = false
    private var observers: [UUID: @Sendable (Status) -> Void] = [:]
    static let markerName = "tilde-parakeet-installed"

    init(
        rootDirectory: URL = ModelManager.defaultRootDirectory,
        transport: any ModelDownloadTransport = URLSessionModelDownloadTransport(),
        retryDelay: Duration = .seconds(2)
    ) {
        self.retryDelay = retryDelay
        directory = rootDirectory.appendingPathComponent(ParakeetModelAsset.directoryName, isDirectory: true)
        stagingDirectory = rootDirectory.appendingPathComponent(
            "." + ParakeetModelAsset.directoryName + ".staging",
            isDirectory: true
        )
        self.transport = transport
    }

    /// Every pinned file is in place at its pinned size, behind the marker
    /// written after a fully verified install. Cheap: no hashing.
    var isInstalled: Bool {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.appendingPathComponent(Self.markerName).path) else {
            return false
        }
        return ParakeetModelAsset.files.allSatisfy { file in
            let attributes = try? manager.attributesOfItem(atPath: directory.appendingPathComponent(file.path).path)
            return (attributes?[.size] as? NSNumber)?.int64Value == file.bytes
        }
    }

    var status: Status {
        if let progress = lock.withLock({ installTask != nil ? progress ?? 0 : nil }) {
            return .downloading(fraction: progress)
        }
        if isInstalled { return .installed }
        return lock.withLock { lastFailed } ? .failed : .missing
    }

    /// Calls `observer` on every status change until the token is released.
    func observe(_ observer: @escaping @Sendable (Status) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = observer }
        return id
    }

    func stopObserving(_ id: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: id) }
    }

    /// Installs the model if it is missing. Joins a download already
    /// running. Returns whether the model is installed afterwards.
    @discardableResult
    func install() async -> Bool {
        if isInstalled { return true }
        let task: Task<Bool, Never> = lock.withLock {
            if let installTask { return installTask }
            progress = 0
            lastFailed = false
            let task = Task.detached(priority: .utility) { [self] in
                let ok = await self.runInstall()
                self.lock.withLock {
                    self.installTask = nil
                    self.progress = nil
                    self.lastFailed = !ok
                }
                self.notify()
                return ok
            }
            installTask = task
            return task
        }
        notify()
        return await task.value
    }

    /// Removes the installed model and any partial download.
    func remove() {
        lock.withLock { installTask?.cancel() }
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: stagingDirectory)
        notify()
    }

    private func notify() {
        let status = self.status
        let observers = lock.withLock { Array(self.observers.values) }
        for observer in observers { observer(status) }
    }

    private func runInstall() async -> Bool {
        let manager = FileManager.default
        do {
            try? manager.removeItem(at: stagingDirectory)
            try manager.createDirectory(
                at: stagingDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var done: Int64 = 0
            let total = ParakeetModelAsset.totalBytes
            for file in ParakeetModelAsset.files {
                try Task.checkCancellation()
                try await download(file) { written in
                    let fraction = Double(done + written) / Double(total)
                    let changed = self.lock.withLock { () -> Bool in
                        guard fraction - (self.progress ?? 0) >= 0.01 else { return false }
                        self.progress = fraction
                        return true
                    }
                    if changed { self.notify() }
                }
                done += file.bytes
            }
            try Data(ParakeetModelAsset.revision.utf8).write(
                to: stagingDirectory.appendingPathComponent(Self.markerName)
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var staging = stagingDirectory
            try? staging.setResourceValues(values)
            try? manager.removeItem(at: directory)
            try manager.moveItem(at: stagingDirectory, to: directory)
            return isInstalled
        } catch {
            try? manager.removeItem(at: stagingDirectory)
            return false
        }
    }

    /// Streams one pinned file into staging, hashing as it goes; up to
    /// three attempts.
    private func download(_ file: ParakeetModelAsset.File, progress: (Int64) -> Void) async throws {
        let url = ParakeetModelAsset.downloadURL(for: file)
        guard ModelDownloadNetworkPolicy.allows(url) else { throw StoreError.disallowedURL }
        let destination = stagingDirectory.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var lastError: Error = StoreError.verificationFailed
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: retryDelay * attempt) }
            do {
                var request = URLRequest(url: url)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let response = try await transport.response(for: request)
                guard response.statusCode == 200 else { throw StoreError.httpStatus(response.statusCode) }
                FileManager.default.createFile(
                    atPath: destination.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                )
                let handle = try FileHandle(forWritingTo: destination)
                defer { try? handle.close() }
                var hasher = SHA256()
                var written: Int64 = 0
                for try await chunk in response.body {
                    written += Int64(chunk.count)
                    guard written <= file.bytes else { throw StoreError.verificationFailed }
                    hasher.update(data: chunk)
                    try handle.write(contentsOf: chunk)
                    progress(written)
                }
                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard written == file.bytes, digest == file.sha256 else { throw StoreError.verificationFailed }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private enum StoreError: Error {
        case disallowedURL
        case httpStatus(Int)
        case verificationFailed
    }
}

/// Keeps one loaded `ParakeetRecognizer` while Talk to `@@` is in use and
/// lets it go after ten idle minutes. The first load after a download
/// compiles the model for this Mac's Neural Engine (several seconds, once);
/// later loads take a fraction of a second.
final class ParakeetRecognizerCache: @unchecked Sendable {
    static let shared = ParakeetRecognizerCache()
    static let idleRelease: Duration = .seconds(600)

    private let lock = NSLock()
    private var loaded: ParakeetRecognizer?
    private var releaseTask: Task<Void, Never>?
    private let store: ParakeetModelStore

    init(store: ParakeetModelStore = .shared) {
        self.store = store
    }

    func recognizer() throws -> ParakeetRecognizer {
        try lock.withLock {
            releaseTask?.cancel()
            releaseTask = Task.detached { [weak self] in
                try? await Task.sleep(for: Self.idleRelease)
                guard !Task.isCancelled else { return }
                self?.release()
            }
            if let loaded { return loaded }
            guard store.isInstalled else { throw ParakeetError.unexpectedOutput }
            let recognizer = try ParakeetRecognizer(directory: store.directory)
            loaded = recognizer
            return recognizer
        }
    }

    /// Loads (and so compiles) the model ahead of the first `@@` listen.
    func prewarm() {
        Task.detached(priority: .utility) { [self] in
            _ = try? self.recognizer()
        }
    }

    func release() {
        lock.withLock {
            loaded = nil
            releaseTask?.cancel()
            releaseTask = nil
        }
    }
}
