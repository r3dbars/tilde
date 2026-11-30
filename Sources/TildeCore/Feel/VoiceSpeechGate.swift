import Foundation

/// Tells a writer talking from a quiet room.
///
/// A speech model handed near-silence makes up small talk ("Mm-hmm.",
/// "Yeah."). The gate keeps those words off the listening line, out of
/// anything written ahead, and out of the instruction that is sent, until
/// the microphone has actually heard sound at a speaking level: a few
/// buffers in a row, so one key click does not count. A transcript long
/// enough to be a real sentence opens it too, so a very soft voice is
/// never thrown away.
public struct VoiceSpeechGate: Equatable, Sendable {
    /// A buffer at or above this level (decibels below full scale) is
    /// sound at a speaking level; a quiet room sits well under it.
    public static let speechDecibels = -45.0
    /// How many such buffers in a row open the gate (about 0.15 s).
    public static let buffersToOpen = 3
    /// A transcript of at least this many words opens the gate by itself.
    public static let wordsThatOpen = 6

    public private(set) var isOpen = false
    /// The loudest buffer so far, in decibels below full scale (0 is full
    /// scale; `nil` until any sound arrives).
    public private(set) var peakDecibels: Double?
    private var loudBuffersInARow = 0

    public init() {}

    /// One microphone buffer's level (root mean square, 0...1).
    public mutating func note(rms: Float) {
        guard rms.isFinite, rms > 0 else { return }
        let decibels = 20 * log10(Double(rms))
        peakDecibels = max(peakDecibels ?? decibels, decibels)
        guard !isOpen else { return }
        loudBuffersInARow = decibels >= Self.speechDecibels ? loudBuffersInARow + 1 : 0
        if loudBuffersInARow >= Self.buffersToOpen { isOpen = true }
    }

    /// The transcript so far.
    public mutating func note(text: String) {
        guard !isOpen else { return }
        if text.split(whereSeparator: \.isWhitespace).count >= Self.wordsThatOpen { isOpen = true }
    }

    /// `text` once the writer has been heard, nothing before.
    public func heard(_ text: String) -> String {
        isOpen ? text : ""
    }
}
