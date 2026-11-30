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

    /// The luminance every color on the wheel is tuned to, inside the
    /// palette's [0.1, 0.3] band.
    static let hueLuminance = 0.2

    /// A saturated color at `degrees` around the color wheel, with its
    /// lightness chosen so the relative luminance is `hueLuminance`: every
    /// hue stays legible on both light and dark hosts, and the wheel never
    /// flashes brighter at yellow or darker at blue.
    public static func hueRGB(_ degrees: Double) -> (r: Double, g: Double, b: Double) {
        let hue = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        var low = 0.0
        var high = 1.0
        var color = hsl(hue: hue, saturation: 0.8, lightness: 0.5)
        for _ in 0..<20 {
            let lightness = (low + high) / 2
            color = hsl(hue: hue, saturation: 0.8, lightness: lightness)
            if relativeLuminance(color) < hueLuminance {
                low = lightness
            } else {
                high = lightness
            }
        }
        return color
    }

    /// WCAG relative luminance of an sRGB color.
    public static func relativeLuminance(_ color: (r: Double, g: Double, b: Double)) -> Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
    }

    private static func hsl(hue: Double, saturation: Double, lightness: Double) -> (r: Double, g: Double, b: Double) {
        let chroma = (1 - abs(2 * lightness - 1)) * saturation
        let second = chroma * (1 - abs((hue / 60).truncatingRemainder(dividingBy: 2) - 1))
        let match = lightness - chroma / 2
        let (r, g, b): (Double, Double, Double)
        switch hue {
        case ..<60: (r, g, b) = (chroma, second, 0)
        case ..<120: (r, g, b) = (second, chroma, 0)
        case ..<180: (r, g, b) = (0, chroma, second)
        case ..<240: (r, g, b) = (0, second, chroma)
        case ..<300: (r, g, b) = (second, 0, chroma)
        default: (r, g, b) = (chroma, 0, second)
        }
        return (r + match, g + match, b + match)
    }

    private static func hex(_ value: Int) -> (r: Double, g: Double, b: Double) {
        (
            Double((value >> 16) & 0xFF) / 255,
            Double((value >> 8) & 0xFF) / 255,
            Double(value & 0xFF) / 255
        )
    }
}
