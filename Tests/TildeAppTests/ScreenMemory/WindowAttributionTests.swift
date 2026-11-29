import Testing
@testable import TildeApp
@testable import TildeCore

@Suite("Window attribution")
struct WindowAttributionTests {
    private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> NormalizedDisplayRect {
        NormalizedDisplayRect(x: x, y: y, width: w, height: h)
    }

    @Test("A block inside a single window attributes to it")
    func singleWindowMatch() {
        let editor = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.TextEdit",
            title: "Untitled",
            frame: rect(0, 0, 0.5, 1.0)
        )
        let block = rect(0.1, 0.1, 0.1, 0.05)
        let match = WindowAttribution.attribute(boundingBox: block, frontToBackWindows: [editor])
        #expect(match?.bundleIdentifier == "com.apple.TextEdit")
    }

    @Test("Overlapping windows: the frontmost (first) one wins")
    func overlapPrefersFrontmost() {
        let front = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.Notes",
            title: "Note",
            frame: rect(0, 0, 0.6, 0.6)
        )
        let back = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.Safari",
            title: "Page",
            frame: rect(0, 0, 1.0, 1.0)
        )
        // Both frames contain this block's center; front-to-back order says Notes wins.
        let block = rect(0.2, 0.2, 0.1, 0.1)
        let match = WindowAttribution.attribute(boundingBox: block, frontToBackWindows: [front, back])
        #expect(match?.bundleIdentifier == "com.apple.Notes")

        // Reversing the (still valid) front-to-back order flips the winner —
        // this proves attribution trusts caller-supplied order, it doesn't
        // infer it.
        let reversedMatch = WindowAttribution.attribute(boundingBox: block, frontToBackWindows: [back, front])
        #expect(reversedMatch?.bundleIdentifier == "com.apple.Safari")
    }

    @Test("A block outside every window frame attributes to nothing")
    func noMatchReturnsNil() {
        let editor = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.TextEdit",
            title: "Untitled",
            frame: rect(0, 0, 0.3, 0.3)
        )
        let block = rect(0.8, 0.8, 0.05, 0.05)
        #expect(WindowAttribution.attribute(boundingBox: block, frontToBackWindows: [editor]) == nil)
    }

    @Test("Attribution keys off the block's center, not its corner")
    func usesCenterPoint() {
        // Block straddles the window's right edge; its top-left corner is
        // outside but its center is inside.
        let window = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.example.app",
            title: nil,
            frame: rect(0.0, 0.0, 0.5, 0.5)
        )
        let block = rect(0.4, 0.2, 0.2, 0.05) // spans 0.4...0.6, center at 0.5 — on the boundary, inclusive
        #expect(WindowAttribution.attribute(boundingBox: block, frontToBackWindows: [window])?.bundleIdentifier
            == "com.example.app")
    }

    @Test("Empty window list attributes to nothing")
    func emptyWindowListReturnsNil() {
        #expect(WindowAttribution.attribute(boundingBox: rect(0, 0, 1, 1), frontToBackWindows: []) == nil)
    }

    // MARK: - mapWindowRelativeBox (window-only capture's coordinate mapping)

    @Test("A window-relative box at the window's origin/full-size maps to exactly the window's own frame")
    func fullWindowBoxMapsToWindowFrame() {
        let windowFrame = rect(0.2, 0.1, 0.4, 0.5)
        let mapped = WindowAttribution.mapWindowRelativeBox(rect(0, 0, 1, 1), windowFrame: windowFrame)
        #expect(mapped == windowFrame)
    }

    @Test("A window-relative box in the window's bottom-right quadrant maps into the matching display-relative quadrant")
    func partialBoxMapsProportionally() {
        // Window occupies the right half of the display (x: 0.5...1.0).
        let windowFrame = rect(0.5, 0.0, 0.5, 1.0)
        // A box covering the window's own right half (its local x: 0.5...1.0,
        // width 0.5) should land at the display's far-right quarter.
        let localBox = rect(0.5, 0.25, 0.5, 0.1)
        let mapped = WindowAttribution.mapWindowRelativeBox(localBox, windowFrame: windowFrame)
        #expect(mapped.x == 0.75)
        #expect(mapped.y == 0.25)
        #expect(mapped.width == 0.25)
        #expect(mapped.height == 0.1)
    }

    @Test("A tiny window shrinks a full-width local box down to the window's own display-relative width")
    func mappingPreservesDisplayRelativeWidthForBubbleGates() {
        // A narrow chat window pinned to a corner: 0.15 wide, 0.2 tall.
        let windowFrame = rect(0.0, 0.0, 0.15, 0.2)
        // Vision sees a message bubble spanning most of the window locally
        // (width 0.8 in window space) — well above ScreenScene's
        // bubbleMinWidth (0.12) if read as display-relative, but the mapped,
        // TRUE display-relative width must reflect the window's own small
        // footprint (0.8 * 0.15 = 0.12), not the unmapped local value.
        let localBox = rect(0.1, 0.4, 0.8, 0.1)
        let mapped = WindowAttribution.mapWindowRelativeBox(localBox, windowFrame: windowFrame)
        #expect(abs(mapped.width - 0.12) < 0.0001)
        #expect(mapped.width != localBox.width)
    }

    @Test("Mapping through the identity (full-display) window frame is a no-op")
    func identityWindowFrameIsNoOp() {
        let windowFrame = rect(0, 0, 1, 1)
        let box = rect(0.33, 0.44, 0.1, 0.2)
        #expect(WindowAttribution.mapWindowRelativeBox(box, windowFrame: windowFrame) == box)
    }

    @Test("Dock and ownerless full-display overlays are skipped while third-party full-display overlays stay attributable")
    func systemChromeOverlaysAreNotAttributable() {
        let fullDisplay = rect(0, 0, 1, 1)
        // Live 2026-11-27 window stack: Dock at layer 20 spanning the whole
        // display, ranked ahead of every layer-0 app window, is skipped.
        #expect(!WindowAttribution.isAttributable(
            bundleIdentifier: "com.apple.dock",
            layer: 20,
            frame: fullDisplay
        ))
        // An ownerless full-display non-zero-layer window is skipped.
        #expect(!WindowAttribution.isAttributable(
            bundleIdentifier: nil,
            layer: 25,
            frame: rect(-0.01, 0, 1.02, 1)
        ))
        #expect(!WindowAttribution.isAttributable(
            bundleIdentifier: nil,
            layer: -2_147_483_601,
            frame: fullDisplay
        ))
        // A third-party app's full-display overlay at layer 25 is kept so it
        // owns its own text instead of leaking it to the window beneath.
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: "com.example.overlay",
            layer: 25,
            frame: fullDisplay
        ))
        // Small system chrome (menu bar, Notification Center banner, Control Center)
        // and small ownerless windows stay in the list so they occlude their own
        // region rather than letting their text fall through to an app window underneath.
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: "com.apple.WindowServer",
            layer: 24,
            frame: rect(0, 0, 1, 0.04)
        ))
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: "com.apple.notificationcenterui",
            layer: 20,
            frame: rect(0.7, 0.04, 0.28, 0.12)
        ))
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: nil,
            layer: -2_147_483_601,
            frame: rect(0.1, 0.1, 0.3, 0.3)
        ))
        // Normal app windows always count, even full-screen ones.
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: "com.apple.MobileSMS",
            layer: 0,
            frame: rect(0.16, 0.08, 0.67, 0.74)
        ))
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: "com.apple.MobileSMS",
            layer: 0,
            frame: fullDisplay
        ))
        // A real app's floating panel or menu keeps its own text.
        #expect(WindowAttribution.isAttributable(
            bundleIdentifier: "com.example.panel",
            layer: 101,
            frame: rect(0.3, 0.3, 0.2, 0.3)
        ))

        let messages = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.MobileSMS",
            windowIdentifier: 412,
            title: "Messages",
            frame: rect(0.16, 0.08, 0.67, 0.74)
        )
        let dock = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.dock",
            windowIdentifier: 7,
            title: nil,
            frame: fullDisplay
        )
        let ownerless = WindowAttribution.WindowInfo(
            bundleIdentifier: nil,
            windowIdentifier: 8,
            title: nil,
            frame: fullDisplay
        )
        let thirdPartyOverlay = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.example.overlay",
            windowIdentifier: 501,
            title: "Spotlight HUD",
            frame: fullDisplay
        )
        let bubble = rect(0.25, 0.5, 0.2, 0.03)
        // Unfiltered, front-to-back order hands the bubble to the Dock...
        #expect(WindowAttribution.attribute(boundingBox: bubble, frontToBackWindows: [dock, messages])?.bundleIdentifier == "com.apple.dock")
        // ...so the capture path drops Dock and ownerless full-display overlays first.
        let attributable = [(dock, 20), (ownerless, 25), (messages, 0)].filter {
            WindowAttribution.isAttributable(
                bundleIdentifier: $0.0.bundleIdentifier,
                layer: $0.1,
                frame: $0.0.frame
            )
        }.map(\.0)
        #expect(WindowAttribution.attribute(boundingBox: bubble, frontToBackWindows: attributable)?.windowIdentifier == 412)

        // When a third-party app presents a full-display layer-25 overlay, it
        // stays in the list and owns blocks in its region instead of passing
        // them through to Messages underneath.
        let withThirdPartyOverlay = [(dock, 20), (thirdPartyOverlay, 25), (messages, 0)].filter {
            WindowAttribution.isAttributable(
                bundleIdentifier: $0.0.bundleIdentifier,
                layer: $0.1,
                frame: $0.0.frame
            )
        }.map(\.0)
        let overlayOwner = WindowAttribution.attribute(boundingBox: bubble, frontToBackWindows: withThirdPartyOverlay)
        #expect(overlayOwner?.bundleIdentifier == "com.example.overlay")
        #expect(overlayOwner?.windowIdentifier == 501)
    }

    @Test("A positive-layer banner over a chat window occludes its own text while bubbles beside it stay with the chat window")
    func positiveLayerBannerOccludesItsOwnRegionWithoutSwallowingChatWindow() {
        let banner = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.notificationcenterui",
            windowIdentifier: 99,
            title: "Notification Center",
            frame: rect(0.65, 0.05, 0.30, 0.14)
        )
        let dock = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.dock",
            windowIdentifier: 7,
            title: nil,
            frame: rect(0, 0, 1, 1)
        )
        let messages = WindowAttribution.WindowInfo(
            bundleIdentifier: "com.apple.MobileSMS",
            windowIdentifier: 412,
            title: "Messages",
            frame: rect(0.10, 0.05, 0.85, 0.80)
        )

        let attributable = [(dock, 20), (banner, 20), (messages, 0)].filter {
            WindowAttribution.isAttributable(
                bundleIdentifier: $0.0.bundleIdentifier,
                layer: $0.1,
                frame: $0.0.frame
            )
        }.map(\.0)

        let bannerText = rect(0.70, 0.08, 0.20, 0.04)
        let chatBubble = rect(0.20, 0.12, 0.25, 0.04)

        let bannerOwner = WindowAttribution.attribute(boundingBox: bannerText, frontToBackWindows: attributable)
        #expect(bannerOwner?.bundleIdentifier == "com.apple.notificationcenterui")
        #expect(bannerOwner?.windowIdentifier == 99)

        let bubbleOwner = WindowAttribution.attribute(boundingBox: chatBubble, frontToBackWindows: attributable)
        #expect(bubbleOwner?.bundleIdentifier == "com.apple.MobileSMS")
        #expect(bubbleOwner?.windowIdentifier == 412)
    }
}
