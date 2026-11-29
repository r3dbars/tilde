import Foundation
import Testing
@testable import TildeApp

@Suite("Screen text recognizer: one outcome per OCR request")
struct ScreenTextRecognizerResumeTests {
    @Test("A second resume (Vision's handler error and `perform` throwing the same failure) is ignored, never a trap")
    func resumesAtMostOnce() async throws {
        struct Boom: Error {}
        let value: Int = try await withCheckedThrowingContinuation { continuation in
            let once = ScreenTextRecognizer.ResumeOnce(continuation)
            once.resume(returning: 7)
            once.resume(throwing: Boom())
            once.resume(returning: 8)
        }
        #expect(value == 7)
    }
}
