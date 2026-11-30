import Foundation

/// The drawn voice meter: a small grid of dots that rests as one row and
/// opens up and down as the writer talks, scrolling right to left.
///
/// This is only the motion: which dots are lit and how brightly. The
/// keyboard paints it (`VoiceMeterOverlay`) over a gap the listening line
/// reserves after the words heard so far. It is fed the same numbers the
/// text meter uses (one level per speech band, 0...8) and nothing else.
public struct VoiceDotMatrix: Sendable, Equatable {
    public static let columns = 15
    public static let rows = 7
    /// The matrix moves this many times a second.
    public static let ticksPerSecond = 60
    /// A new column scrolls in every this many ticks (20 a second).
    static let ticksPerColumn = 3
    /// How far the drawn loudness moves toward the heard loudness each
    /// tick: the app sends 20 levels a second, the matrix moves 60 times.
    static let follow = 0.35
    /// The tallest a column opens above and below the middle row.
    static let maximumReach = 3

    /// Loudness per column, 0...1, oldest first.
    public private(set) var columnLoudness = [Double](repeating: 0, count: VoiceDotMatrix.columns)
    private var loudness = 0.0
    private var tick = 0

    public init() {}

    /// The loudness (0...1) a listening line's levels stand for: the
    /// moment's own loudness when the app sends it (the value after the
    /// five speech bands, see `VoiceLoudnessScale`), else the loudest band.
    public static func loudness(levels: [Int]) -> Double {
        let maximum = VoiceInstructionPolicy.maximumLevel
        let bands = VoiceInstructionPolicy.levelBands
        let value = levels.count > bands ? levels[bands] : (levels.max() ?? 0)
        return Double(min(maximum, max(0, value))) / Double(maximum)
    }

    /// Moves the matrix one tick toward `target` (0...1).
    public mutating func advance(toward target: Double) {
        let bounded = min(1, max(0, target.isFinite ? target : 0))
        loudness += (bounded - loudness) * Self.follow
        tick += 1
        if tick % Self.ticksPerColumn == 0 {
            columnLoudness.removeFirst()
            columnLoudness.append(loudness)
        } else {
            // The newest column keeps following between scrolls.
            columnLoudness[columnLoudness.count - 1] = loudness
        }
    }

    /// How many rows `column` opens above and below the middle row.
    public func reach(column: Int) -> Int {
        guard columnLoudness.indices.contains(column) else { return 0 }
        return min(Self.maximumReach, max(0, Int((columnLoudness[column] * 3.25).rounded())))
    }

    /// How bright the dot at (`column`, `row`) is: 0 is off, 1 is the
    /// brightest. The middle row is always lit, so a quiet room shows one
    /// calm row of dots; the outermost lit dots of an open column are the
    /// brightest, and older columns are dimmer than newer ones.
    public func brightness(column: Int, row: Int) -> Double {
        guard (0..<Self.columns).contains(column), (0..<Self.rows).contains(row) else { return 0 }
        let distance = abs(row - Self.rows / 2)
        let reach = reach(column: column)
        guard distance <= reach else { return 0 }
        let age = 0.55 + 0.45 * Double(column) / Double(Self.columns - 1)
        if reach == 0 { return 0.45 * age }
        return (distance == reach ? 1 : 0.6) * age
    }
}

/// Turns the microphone's loudness into the 0...1 the drawn meter moves
/// with, measured against how loud this writer has recently been rather
/// than a fixed ceiling: a quiet talker and a loud one both fill the meter
/// on their loudest syllables and dip between them, and the room stays 0.
///
/// The slow, compressed band levels suit a text meter with a few heights;
/// a drawn meter needs each moment's own loudness to look alive.
public struct VoiceLoudnessScale: Sendable, Equatable {
    /// Quieter than this is the room, not the writer.
    public static let floorDecibels = Double(VoiceInstructionPolicy.levelFloorDecibels)
    /// The loudest recent syllable fills the meter; this far below it is empty.
    public static let rangeDecibels = 26.0
    /// The recent peak never falls below this, so room noise just above the
    /// floor is not stretched to a full meter.
    public static let minimumPeakDecibels = -32.0
    /// How fast the remembered peak falls back, per frame (20 a second).
    public static let peakDecayDecibels = 0.04

    private var peak = VoiceLoudnessScale.minimumPeakDecibels
    private var last = 0.0

    public init() {}

    /// One frame's loudness, 0...1. An exact zero means no audio arrived
    /// since the last frame: the previous value holds.
    public mutating func loudness(rms: Float) -> Double {
        guard rms.isFinite, rms > 0 else { return last }
        let decibels = 20 * log10(Double(rms))
        peak = max(Self.minimumPeakDecibels, max(decibels, peak - Self.peakDecayDecibels))
        guard decibels > Self.floorDecibels else {
            last = 0
            return 0
        }
        last = min(1, max(0, (decibels - (peak - Self.rangeDecibels)) / Self.rangeDecibels))
        return last
    }

    /// The same loudness as a level, 0...`maximumLevel`, for the listening line.
    public mutating func level(rms: Float) -> Int {
        Int((loudness(rms: rms) * Double(VoiceInstructionPolicy.maximumLevel)).rounded())
    }
}
