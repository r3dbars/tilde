import Foundation

/// A paint role for one run of marked text. `FeelPalette` maps each role to
/// one color that stays legible on both light and dark hosts.
public enum FeelRole: String, Sendable, CaseIterable {
    case ghost
    /// No foreground color: the host's own text color.
    case ink
    case accent
    case spinner
    case success
    case error
    case warpCyan
    case warpMagenta
    case warpLime
}

public enum FeelUnderline: Sendable, Equatable {
    case none, single, thick, dotted, dashed
}

/// One styled stretch of marked text.
public struct FeelRun: Sendable, Equatable {
    public var text: String
    public var role: FeelRole
    public var alpha: Double
    public var underline: FeelUnderline
    /// Underline color; `nil` lets the host pick.
    public var underlineRole: FeelRole?
    public var underlineAlpha: Double
    /// When set, the run (and its underline) is painted in
    /// `FeelPalette.hueRGB` at this angle instead of its role's color.
    public var hueDegrees: Double?

    public init(
        _ text: String,
        _ role: FeelRole,
        alpha: Double = 1,
        underline: FeelUnderline = .none,
        underlineRole: FeelRole? = nil,
        underlineAlpha: Double = 1
    ) {
        self.text = text
        self.role = role
        self.alpha = alpha
        self.underline = underline
        self.underlineRole = underlineRole
        self.underlineAlpha = underlineAlpha
    }

    /// Plain colored text with no underline.
    public static func plain(_ text: String, _ role: FeelRole, alpha: Double = 1) -> FeelRun {
        FeelRun(text, role, alpha: alpha)
    }

    /// The same run with an underline. Without an explicit color, the
    /// underline carries the run's own role and alpha, which is how calm
    /// hosts see meaning.
    public func underlined(
        _ style: FeelUnderline,
        role underlineRole: FeelRole? = nil,
        alpha underlineAlpha: Double? = nil
    ) -> FeelRun {
        var run = self
        run.underline = style
        run.underlineRole = underlineRole ?? role
        run.underlineAlpha = underlineAlpha ?? alpha
        return run
    }
}

/// One step of a marked-text animation.
public struct FeelFrame: Sendable, Equatable {
    public var runs: [FeelRun]
    /// Delay before showing this frame, relative to the previous frame.
    public var delayMilliseconds: Int
    /// Sound to play when this frame appears.
    public var cue: FeelSoundCue?
    /// Whether to fire a light haptic when this frame appears.
    public var haptic: Bool

    public init(
        runs: [FeelRun],
        delayMilliseconds: Int = 0,
        cue: FeelSoundCue? = nil,
        haptic: Bool = false
    ) {
        self.runs = runs
        self.delayMilliseconds = delayMilliseconds
        self.cue = cue
        self.haptic = haptic
    }

    /// The marked text this frame shows.
    public var text: String {
        runs.map(\.text).joined()
    }
}

/// How much styling the focused host honors.
public enum FeelHost: Sendable {
    /// Native AppKit text: foreground color, alpha, and underline all render.
    case native
    /// Chromium/Electron: only underline style and color render, and fast
    /// restyles flicker, so frames step slower and carry color in the
    /// underline.
    case calm
}
