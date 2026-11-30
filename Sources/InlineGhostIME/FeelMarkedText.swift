import AppKit
import TildeCore

/// Turns a `FeelFrame` into the attributed marked text the `@@` workflow
/// shows. Starts from the keyboard's ghost style (the host's font, and on
/// calm hosts the faint underline every composition there carries), then
/// paints each run with its palette color and underline.
enum FeelMarkedText {
    static func attributedString(
        _ frame: FeelFrame,
        base: [NSAttributedString.Key: Any],
        calm: Bool
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in frame.runs where !run.text.isEmpty {
            result.append(NSAttributedString(string: run.text, attributes: attributes(for: run, base: base, calm: calm)))
        }
        return result
    }

    static func attributes(
        for run: FeelRun,
        base: [NSAttributedString.Key: Any],
        calm: Bool
    ) -> [NSAttributedString.Key: Any] {
        var attributes = base
        let hue = run.hueDegrees.map(FeelPalette.hueRGB)
        if let rgb = hue ?? FeelPalette.inlineRGB(run.role) {
            attributes[.foregroundColor] = NSColor(
                srgbRed: CGFloat(rgb.r),
                green: CGFloat(rgb.g),
                blue: CGFloat(rgb.b),
                alpha: CGFloat(run.alpha)
            )
        } else {
            // `.ink`: the host's own text color.
            attributes.removeValue(forKey: .foregroundColor)
        }

        if let style = underlineStyle(run.underline) {
            attributes[.underlineStyle] = style
            if let rgb = hue ?? run.underlineRole.flatMap(FeelPalette.inlineRGB) {
                attributes[.underlineColor] = NSColor(
                    srgbRed: CGFloat(rgb.r),
                    green: CGFloat(rgb.g),
                    blue: CGFloat(rgb.b),
                    alpha: CGFloat(run.underlineAlpha)
                )
            } else {
                attributes.removeValue(forKey: .underlineColor)
            }
        } else if !calm {
            attributes.removeValue(forKey: .underlineStyle)
            attributes.removeValue(forKey: .underlineColor)
        } else if attributes[.underlineStyle] == nil {
            // Chromium/Electron always underline a composition; without an
            // underline attribute of our own it is thick and text-colored.
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    static func underlineStyle(_ underline: FeelUnderline) -> Int? {
        switch underline {
        case .none: nil
        case .single: NSUnderlineStyle.single.rawValue
        case .thick: NSUnderlineStyle.thick.rawValue
        case .dotted: NSUnderlineStyle([.single, .patternDot]).rawValue
        case .dashed: NSUnderlineStyle([.single, .patternDash]).rawValue
        }
    }
}
