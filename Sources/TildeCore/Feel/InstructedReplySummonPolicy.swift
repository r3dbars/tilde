import Foundation

/// Where Space in an empty text box summons `@@` (a tap arms the command,
/// a hold talks). Code editors and terminals are skipped: an empty file or
/// prompt there is a place to write code, not a message.
public enum InstructedReplySummonPolicy {
    static let skippedBundlePrefixes = [
        "com.apple.dt.Xcode",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "com.jetbrains.",
        "com.sublimetext.",
        "dev.zed.Zed",
        "dev.warp.Warp",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
    ]

    public static func allowsSummon(bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        return !skippedBundlePrefixes.contains(where: bundleIdentifier.hasPrefix)
    }
}
