import Foundation
import TildeCore

final class DiagnosticsLog: @unchecked Sendable {
    static let shared = DiagnosticsLog()
    /// Discards every event instead of writing it. For callers — like the
    /// replay-eval CLI — whose contract promises no side effects beyond
    /// their own single output: they must never contaminate the shared
    /// operational diagnostics log with synthetic timing/rejection entries.
    static let disabled = DiagnosticsLog(logURL: FileManager.default.temporaryDirectory, enabled: false)

    private let queue = DispatchQueue(label: "bar.r3d.tilde.diagnostics")
    private let logURL: URL
    private let enabled: Bool
    private let timestampFormatter = ISO8601DateFormatter()

    private init() {
        self.logURL = FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs")
            .appendingPathComponent(TildeProductProfile.current.supportDirectoryName)
            .appendingPathComponent("diagnostics.log")
        // Test processes must never append synthetic fixture events to the
        // owner's operational log: the 2026-11-27 dogfood read showed test
        // runs (fake `off`/`provider-empty`/`unsupported-fact` skips,
        // `store-corrupt`, `assets-missing`) interleaved with live events in
        // the same second, which made the real Tier-2 funnel unreadable.
        // Tests that assert on logging inject their own `DiagnosticsLog`.
        self.enabled = !Self.isRunningUnderTests
    }

    /// True inside an XCTest / swift-testing host process.
    static let isRunningUnderTests: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil {
            return true
        }
        let processName = ProcessInfo.processInfo.processName
        if processName == "xctest" || processName.hasPrefix("swiftpm-testing-helper") {
            return true
        }
        return Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    }()

    init(logURL: URL, enabled: Bool = true) {
        self.logURL = logURL
        self.enabled = enabled
    }

    func record(_ event: String, metadata: [String: String] = [:]) {
        guard enabled else { return }
        queue.async { [self, logURL] in
            do {
                let line = format(event: event, metadata: metadata)
                guard let handle = SecureLocalStorage.openFileForAppending(at: logURL) else {
                    return
                }
                defer { try? handle.close() }
                try handle.write(contentsOf: Data(line.utf8))
            } catch {
                // Logging must never affect typing.
            }
        }
    }

    /// Blocks until every already-recorded event has reached disk. For
    /// shutdown paths only: an exit racing the async queue would drop the
    /// final events — exactly the crash-vs-quit ambiguity they exist to solve.
    func flush() {
        queue.sync {}
    }

    private func format(event: String, metadata: [String: String]) -> String {
        let timestamp = timestampFormatter.string(from: Date())
        let fields = metadata
            .sorted { $0.key < $1.key }
            .map(DiagnosticsMetadataRedactor.logSafeField)
            .joined(separator: " ")
        let safeEvent = DiagnosticsMetadataRedactor.logSafeEvent(event)

        if fields.isEmpty {
            return "\(timestamp) \(safeEvent)\n"
        }

        return "\(timestamp) \(safeEvent) \(fields)\n"
    }
}
