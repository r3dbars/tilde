import AppKit
import TildeCore

/// Shows the drawn voice meter. The keyboard asks for it over the gap the
/// listening line reserves after the words heard so far. Main thread only,
/// like the rest of the keyboard.
protocol VoiceMeterPresenting: AnyObject {
    /// Shows (or moves) the meter over `rect` (screen coordinates) and
    /// gives it the latest loudness, 0...1. `owner` is the listening
    /// session showing it.
    func show(over rect: NSRect, loudness: Double, owner: String)
    /// Takes the meter down, unless another session is showing it now.
    func hide(owner: String)
}

/// The drawn voice meter: a small click-through window, owned by the
/// keyboard, that paints `VoiceDotMatrix` 60 times a second. It shows only
/// while the writer is talking to `@@`, takes no input, and holds nothing
/// but loudness numbers. Main thread only.
final class VoiceMeterOverlay: VoiceMeterPresenting {
    nonisolated(unsafe) static let shared = VoiceMeterOverlay()

    /// Room around the dots for their glow.
    private static let margin: CGFloat = 6
    private var panel: NSPanel?
    private var view: VoiceMeterView?
    private var timer: Timer?
    private var target = 0.0
    private var lastShown: TimeInterval = 0

    /// How long the meter may go without being shown again before it
    /// takes itself down. The keyboard re-places it on every listening
    /// line (many a second), so a meter this stale has lost its session:
    /// whatever went wrong, dots are never left behind on screen.
    static let staleSeconds: TimeInterval = 2.5

    static func isStale(lastShown: TimeInterval, now: TimeInterval) -> Bool {
        now - lastShown > staleSeconds || now < lastShown
    }

    /// The listening session the meter is up for. One window serves every
    /// text box, so a session that ends late must not take down the meter
    /// a newer session has put up.
    private var owner: String?

    static func mayHide(shownFor current: String?, askedBy owner: String) -> Bool {
        current == nil || current == owner
    }

    func show(over rect: NSRect, loudness: Double, owner: String) {
        self.owner = owner
        target = loudness
        lastShown = ProcessInfo.processInfo.systemUptime
        let frame = rect.insetBy(dx: -Self.margin, dy: -Self.margin)
        let panel = self.panel ?? makePanel()
        if panel.frame != frame {
            panel.setFrame(frame, display: false)
            view?.frame = NSRect(origin: .zero, size: frame.size)
        }
        view?.inset = Self.margin
        if !panel.isVisible {
            view?.matrix = VoiceDotMatrix()
            panel.orderFrontRegardless()
        }
        if timer == nil {
            let timer = Timer(timeInterval: 1.0 / Double(VoiceDotMatrix.ticksPerSecond), repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func hide(owner: String) {
        guard Self.mayHide(shownFor: self.owner, askedBy: owner) else { return }
        takeDown()
    }

    private func takeDown() {
        owner = nil
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        target = 0
    }

    private func tick() {
        guard let view else { return }
        if Self.isStale(lastShown: lastShown, now: ProcessInfo.processInfo.systemUptime) {
            takeDown()
            return
        }
        view.matrix.advance(toward: target)
        view.needsDisplay = true
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        let view = VoiceMeterView(frame: .zero)
        panel.contentView = view
        self.panel = panel
        self.view = view
        return panel
    }
}

/// Paints the dot matrix, fitted to the reserved gap: against its left
/// edge (next to the pencil) and centered on the line.
final class VoiceMeterView: NSView {
    var matrix = VoiceDotMatrix()
    var inset: CGFloat = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let area = bounds.insetBy(dx: inset, dy: inset)
        guard area.width > 4, area.height > 4 else { return }
        let columns = VoiceDotMatrix.columns, rows = VoiceDotMatrix.rows
        // Text lines are taller than the letters in them: keep the dots
        // inside the letters' height.
        let pitch = min(area.width / CGFloat(columns), area.height * 0.82 / CGFloat(rows))
        let diameter = pitch * 0.72
        let originX = area.minX + pitch / 2
        let originY = area.midY - pitch * CGFloat(rows) / 2 + pitch / 2
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        for column in 0..<columns {
            for row in 0..<rows {
                let brightness = matrix.brightness(column: column, row: row)
                guard brightness > 0.02 else { continue }
                let center = CGPoint(x: originX + CGFloat(column) * pitch, y: originY + CGFloat(row) * pitch)
                Self.paintDot(context, center: center, diameter: diameter, brightness: CGFloat(brightness), dark: dark)
            }
        }
    }

    /// One dot. The keyboard cannot see the page it draws over (a white
    /// page in a dark-mode system is common), so every dot is first a disc
    /// in the accent indigo, the one tone that reads on white and on black
    /// alike. In dark mode a loud dot also gets a white-hot center and a
    /// soft halo; in light mode it deepens slightly instead.
    static func paintDot(_ context: CGContext, center: CGPoint, diameter: CGFloat, brightness: CGFloat, dark: Bool) {
        let accent = (r: CGFloat(0x63) / 255, g: CGFloat(0x66) / 255, b: CGFloat(0xF1) / 255)
        func disc(_ color: CGColor, _ size: CGFloat) {
            context.setFillColor(color)
            context.fillEllipse(in: CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size))
        }
        if brightness > 0.5, dark, let space = CGColorSpace(name: CGColorSpace.sRGB),
           let halo = CGGradient(
               colorsSpace: space,
               colors: [
                   CGColor(srgbRed: accent.r, green: accent.g, blue: accent.b, alpha: 0.55 * brightness),
                   CGColor(srgbRed: accent.r, green: accent.g, blue: accent.b, alpha: 0),
               ] as CFArray,
               locations: nil
           ) {
            context.drawRadialGradient(halo, startCenter: center, startRadius: 0, endCenter: center, endRadius: diameter * 1.9, options: [])
        }
        let deepen: CGFloat = dark ? 0 : 0.18 * brightness
        disc(
            CGColor(
                srgbRed: accent.r * (1 - deepen),
                green: accent.g * (1 - deepen),
                blue: accent.b * (1 - deepen * 0.4),
                alpha: Self.baseAlpha(brightness: brightness)
            ),
            diameter
        )
        if dark, brightness > Self.coreThreshold {
            // The center grows and whitens with loudness; the indigo rim stays.
            let heat = (brightness - Self.coreThreshold) / (1 - Self.coreThreshold)
            disc(
                CGColor(srgbRed: 0xEE / 255, green: 0xF0 / 255, blue: 1, alpha: 0.55 + 0.45 * heat),
                diameter * (0.5 + 0.22 * heat)
            )
        }
    }

    /// The indigo disc's opacity: the quiet row stays clearly visible on
    /// any page, loud dots are solid.
    static func baseAlpha(brightness: CGFloat) -> CGFloat {
        min(1, 0.62 + 0.38 * max(0, brightness))
    }

    /// The brightness above which a dark-mode dot gets its white center.
    static let coreThreshold: CGFloat = 0.5
}
