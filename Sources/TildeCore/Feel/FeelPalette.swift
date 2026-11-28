import Foundation

/// Inline colors for `FeelRole`. The input method cannot know the host's
/// appearance, so every color keeps a relative luminance in [0.1, 0.3],
/// which clears WCAG 3:1 against both pure white and pure black.
public enum FeelPalette {
    /// Opaque sRGB in 0...1, or `nil` for `.ink` (the host's own text color).
    public static func inlineRGB(_ role: FeelRole) -> (r: Double, g: Double, b: Double)? {
        switch role {
        case .ink: nil
        // The existing marked-text ghost gray, luminance 0.216.
        case .ghost:
            (
                InlineGhostColorSpec.markedText.fillWhite,
                InlineGhostColorSpec.markedText.fillWhite,
                InlineGhostColorSpec.markedText.fillWhite
            )
        case .accent: hex(0x6366F1) // indigo, luminance 0.185
        case .spinner: hex(0x0B84BA) // sky, darkened, luminance 0.201
        case .success: hex(0x0F8B7D) // teal, darkened, luminance 0.200
        case .error: hex(0xF43F5E) // rose, luminance 0.236
        case .warpCyan: hex(0x04889E) // cyan, darkened, luminance 0.201
        case .warpMagenta: hex(0xEC4899) // pink, luminance 0.248
        case .warpLime: hex(0x59890F) // lime, darkened, luminance 0.200
        }
    }

    private static func hex(_ value: Int) -> (r: Double, g: Double, b: Double) {
        (
            Double((value >> 16) & 0xFF) / 255,
            Double((value >> 8) & 0xFF) / 255,
            Double(value & 0xFF) / 255
        )
    }
}
