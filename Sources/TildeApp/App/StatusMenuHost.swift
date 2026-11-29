import AppKit
import TildeCore

/// A frontmost app, as the menu needs to talk about it: the bundle
/// identifier the exclusion list is keyed by, and the app's own display
/// name. Nothing else about the app is read — never its window title, never
/// anything it is displaying, never anything typed into it.
struct ForegroundApplication: Equatable, Sendable {
    let bundleIdentifier: String
    /// Never empty: an app with no usable display name is named by its
    /// bundle identifier at construction, so no reader repeats the fallback.
    let name: String

    init(bundleIdentifier: String, name: String) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name.isEmpty ? bundleIdentifier : name
    }
}

/// The pure half of the menu's one-click "Ignore <App>" affordance, kept out
/// of the AppKit class so both the wording and the list arithmetic are
/// testable.
enum IgnoreApplicationMenuItem {
    /// `nil` hides the item — there is nothing to offer until some other app
    /// has been frontmost. An app that is already ignored keeps a line in
    /// the menu (with a checkmark) rather than vanishing: silently removing
    /// the row would read as "the click did nothing".
    static func title(for application: ForegroundApplication?, isIgnored: Bool) -> String? {
        guard let application else { return nil }
        return isIgnored ? "Ignoring \(application.name)" : "Ignore \(application.name)"
    }

    /// Adds one bundle identifier to the same excluded-apps list the
    /// Settings file panel writes, normalized exactly the way that flow
    /// normalizes it. Idempotent: adding an app already on the list returns
    /// the list unchanged, so a second click cannot rotate the consent
    /// identifier or grow the stored array. An identifier the shared
    /// contract would reject is dropped rather than stored — the exclusion
    /// would silently never match.
    static func adding(_ bundleIdentifier: String, to excluded: Set<String>) -> Set<String> {
        guard PersonalHistoryEvent.validBundleIdentifier(bundleIdentifier) else { return excluded }
        return Set(
            PersonalHistoryCapturePolicy.normalizedExcludedApps(excluded.union([bundleIdentifier]))
        )
    }
}

/// The pure half of the menu bar's `@@` feel: a brief check when an
/// instructed reply lands, and after a failure a small red dot plus one
/// disabled explainer line. Built only from the text-free
/// `InstructedReplyEvent` and the selected backend's name — never from any
/// message, instruction, or draft text.
struct InstructedReplyMenuFeedback: Equatable {
    /// How long the menu bar shows the check after a sent `@@`.
    static let checkSeconds: Double = 0.8

    /// The disabled info line, or `nil` when there is nothing to explain.
    private(set) var failureLine: String?
    /// The red dot on the status item: from a failure until the menu opens.
    private(set) var showsFailureDot = false
    /// The line stays for the first menu open after a failure and clears on
    /// the next one.
    private var failureLineSeen = false

    /// Applies one event. Returns `true` when the menu bar should flash the
    /// check (a sent `@@`). A sent `@@` also clears any earlier failure.
    @discardableResult
    mutating func record(_ event: InstructedReplyEvent, backendName: String) -> Bool {
        guard event.isValid else { return false }
        switch event.kind {
        case .sent:
            failureLine = nil
            showsFailureDot = false
            failureLineSeen = false
            return true
        case .landed:
            // The speed scoreboard only; nothing changes in the menu bar.
            return false
        case .failed:
            guard let reason = event.reason else { return false }
            failureLine = Self.failureLine(
                reason: reason,
                elapsedMilliseconds: event.elapsedMilliseconds,
                backendName: backendName
            )
            showsFailureDot = true
            failureLineSeen = false
            return false
        }
    }

    /// The menu is opening: the dot has done its job, and a line that was
    /// already seen on an earlier open goes away.
    mutating func menuWillOpen() {
        showsFailureDot = false
        if failureLineSeen {
            failureLine = nil
            failureLineSeen = false
        } else if failureLine != nil {
            failureLineSeen = true
        }
    }

    /// `Last @@: <reason words> (<n> s, <backend>)`, with the backend moved
    /// into the reason for `unreachable` and `n` the rounded seconds.
    static func failureLine(
        reason: InstructedReplyEvent.Reason,
        elapsedMilliseconds: Int?,
        backendName: String
    ) -> String {
        var details: [String] = []
        if let elapsedMilliseconds {
            details.append("\(Int((Double(max(0, elapsedMilliseconds)) / 1_000).rounded())) s")
        }
        if reason != .unreachable {
            details.append(backendName)
        }
        let suffix = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
        return "Last @@: \(reasonWords(reason, backendName: backendName))\(suffix)"
    }

    static func reasonWords(_ reason: InstructedReplyEvent.Reason, backendName: String) -> String {
        switch reason {
        case .timeout: "took too long"
        case .declined: "couldn't write that"
        case .unreachable: "couldn't reach \(backendName)"
        case .lost: "the text field changed"
        case .replacementIgnored: "the app didn't take the text"
        }
    }
}

/// Tilde stays quiet in the menu bar. Personal progress and controls live in
/// one unified window opened from a single menu action.
@MainActor
final class StatusMenuHost: NSObject {
    struct Presentation: Equatable {
        let status: String
        let detail: String
        let primaryAction: String?

        /// `screenMemoryEnabled` is not cosmetic here. `.disabled` covers two
        /// different user choices — suggestions off, or the Screen Memory
        /// master toggle off — and the resume action turns both back on. A
        /// button labelled only "Resume Tilde" would quietly undo an explicit
        /// privacy choice, so when Screen Memory is the reason, the menu says
        /// so and the action names what it will switch on.
        static func make(
            state: TildeApplicationState,
            model: ModelState,
            wordsToday: Int,
            screenMemory: ScreenMemoryStatus = .on,
            ledger: OutcomeLedgerSummary = .empty
        ) -> Self {
            /// Value first: keystrokes saved and the honest held-back count,
            /// falling back to the words line until the ledger has evidence.
            /// "Can Tilde suggest at all" is `ScreenMemoryStatus`'s one answer,
            /// the same one the completion path reads.
            let today = OutcomeLedgerPresentation.menuDetail(
                summary: ledger,
                wordsToday: wordsToday,
                screenAccessGranted: screenMemory.allowsSuggestions
            )
            if state.requiresUserAttention {
                return Self(
                    status: "Tilde Needs Attention",
                    detail: "Finish setup to start suggesting",
                    primaryAction: "Finish Setup"
                )
            }

            if case let .downloading(receivedBytes, totalBytes) = model,
               state == .preparingModel {
                let fraction = totalBytes > 0
                    ? min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
                    : 0
                let percent = Int((fraction * 100).rounded())
                let progress = TildeModelDownloadProgress(
                    receivedBytes: receivedBytes,
                    totalBytes: totalBytes
                )
                return Self(
                    status: "Downloading Local Model · \(percent)%",
                    detail: progress.detail,
                    primaryAction: nil
                )
            }

            switch state {
            case .ready:
                return Self(
                    status: "Tilde is Ready",
                    detail: today,
                    primaryAction: "Pause for 1 Hour"
                )
            case .disabled where screenMemory == .disabled:
                return Self(
                    status: "Screen Memory is Off",
                    detail: "Tilde suggests nothing until it can read the screen",
                    primaryAction: "Turn Screen Memory Back On"
                )
            case .paused, .disabled:
                return Self(
                    status: "Tilde is Paused",
                    detail: today,
                    primaryAction: "Resume Tilde"
                )
            case .needsKeyboard, .needsPermission, .recoverableError:
                assertionFailure("User-attention states are handled above")
                return Self(status: "Tilde Needs Attention", detail: "Finish setup", primaryAction: "Finish Setup")
            case .preparingModel:
                return Self(
                    status: "Tilde is Getting Ready",
                    detail: "Preparing local model",
                    primaryAction: nil
                )
            }
        }
    }

    private weak var appDelegate: AppDelegate?
    private let personalHistory: PersonalHistoryController
    private let settings = TildeSettings()

    private var statusItem: NSStatusItem?
    private var statusLineItem: NSMenuItem?
    private var todayItem: NSMenuItem?
    private var instructedReplyItem: NSMenuItem?
    private var pauseItem: NSMenuItem?
    private var ignoreAppItem: NSMenuItem?
    private var instructedReplySoundsItem: NSMenuItem?
    private var instructedReplyVoiceItem: NSMenuItem?

    /// `@@` menu bar feel (check, red dot, explainer). `refreshIcon` is the
    /// only writer of the status item's image and consults `showsCheck`, so
    /// the check never fights other icon updates; the dot is a separate
    /// subview the image never touches.
    private var instructedReplyFeedback = InstructedReplyMenuFeedback()
    private var showsCheck = false
    private var checkGeneration = 0
    private var lastIconAppearance: TildeMenuIconAppearance = .normal
    private var failureDot: NSView?
    private var setupOrTildeItem: NSMenuItem?
    private var modelPickerItem: NSMenuItem?
    private var modelChoiceItems: [PreviewModelChoice: NSMenuItem] = [:]
    private var h01Item: NSMenuItem?

    private var tildeWindow: TildeSettingsWindowController?

    /// Last aggregate read of the text-free outcome ledger. The menu renders
    /// from this cache; the read itself never runs on the main thread.
    private var ledger = OutcomeLedgerSummary.empty
    private var ledgerLoad: Task<Void, Never>?
    private var ledgerLoadedAt: Date?
    /// A menu opened twice in a few seconds should not re-read the file.
    private static let ledgerRefreshInterval: TimeInterval = 5

    init(appDelegate: AppDelegate, personalHistory: PersonalHistoryController) {
        self.appDelegate = appDelegate
        self.personalHistory = personalHistory
    }

    func start() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.menuBarMark()

        let menu = NSMenu()
        let productName = TildeProductProfile.current.displayName
        statusLineItem = addAction(to: menu, "\(productName) is Getting Ready", #selector(openStatus(_:)))
        todayItem = addAction(to: menu, "0 words with Tilde today", #selector(openYourTilde(_:)))
        // Disabled (no action) explainer for the last failed `@@`; hidden
        // until there is one.
        let explainer = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        explainer.isEnabled = false
        explainer.isHidden = true
        menu.addItem(explainer)
        instructedReplyItem = explainer
        menu.addItem(.separator())

        // The menu is for the three things a writer does in a hurry: see the
        // state, pause, and ignore the app in front of them. Everything else
        // — the model choice, permissions, data — lives in the Tilde window.
        // The Model Preview build keeps its research controls here because
        // it is a research build.
        if TildeProductProfile.current == .modelPreview {
            let picker = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: "Model")
            for choice in PreviewModelChoice.allCases {
                let choiceItem = addAction(
                    to: submenu,
                    choice.displayName,
                    #selector(selectModel(_:))
                )
                choiceItem.representedObject = choice.rawValue
                modelChoiceItems[choice] = choiceItem
            }
            picker.submenu = submenu
            menu.addItem(picker)
            modelPickerItem = picker

            // H01 harness (three visible words vs eight). Model Preview only,
            // off unless the owner turns it on, and inert while off.
            h01Item = addAction(
                to: menu,
                "Experiment: 3 vs 8 Visible Words",
                #selector(toggleH01BlockRandomization(_:))
            )
            menu.addItem(.separator())
        }

        pauseItem = addAction(to: menu, "Pause for 1 Hour", #selector(togglePause(_:)))
        // One click to exclude whatever the user was just writing in, from
        // the same list the Settings file panel writes — so it applies to
        // Screen Memory capture, Personal History, and the outcome ledger
        // alike. Hidden until some other app has actually been frontmost.
        ignoreAppItem = addAction(to: menu, "Ignore App", #selector(ignoreForegroundApplication(_:)))
        ignoreAppItem?.isHidden = true
        // `@@` sound effects, shown only while Cloud Pause is on (the only
        // time `@@` runs).
        instructedReplySoundsItem = addAction(
            to: menu,
            "Sounds for @@",
            #selector(toggleInstructedReplySounds(_:))
        )
        instructedReplySoundsItem?.isHidden = true
        // The `@@` voice option (off by default), also Cloud Pause only.
        instructedReplyVoiceItem = addAction(
            to: menu,
            "Talk to @@",
            #selector(toggleInstructedReplyVoice(_:))
        )
        instructedReplyVoiceItem?.isHidden = true
        setupOrTildeItem = addAction(to: menu, "Open \(productName)", #selector(openTilde(_:)))
        menu.addItem(.separator())
        addAction(to: menu, "Quit \(productName)", #selector(quit(_:)), key: "q")

        menu.delegate = self
        item.menu = menu
        statusItem = item
        refresh()
    }

    func refresh() {
        guard let appDelegate else { return }
        let state = appDelegate.applicationState()
        refreshLedgerIfStale()
        let presentation = Presentation.make(
            state: state,
            model: appDelegate.modelState(),
            wordsToday: TildeStats.todayWordsAccepted(),
            screenMemory: screenMemoryStatus,
            ledger: ledger
        )
        statusLineItem?.title = switch TildeProductProfile.current {
        case .production: "\(appDelegate.selectedProductionModel()?.shortName ?? "Gemma E2B") · \(presentation.status)"
        case .preview26B: "26B Preview · \(presentation.status)"
        case .preview9B: "9B Preview · \(presentation.status)"
        case .modelPreview: "\(appDelegate.selectedPreviewModel()?.shortName ?? "Model Preview") · \(presentation.status)"
        }
        todayItem?.title = presentation.detail
        pauseItem?.title = presentation.primaryAction ?? ""
        pauseItem?.isHidden = presentation.primaryAction == nil
        setupOrTildeItem?.title = "Open \(TildeProductProfile.current.displayName)"
        if let active = appDelegate.selectedPreviewModel() {
            modelPickerItem?.title = "Model: \(active.shortName)"
            for (choice, item) in modelChoiceItems {
                item.state = choice == active ? .on : .off
            }
        }

        let foreground = appDelegate.foregroundApplication()
        let foregroundIsIgnored = foreground.map {
            DefaultExcludedApps.isExcluded(
                $0.bundleIdentifier,
                configuredExcludedApps: personalHistory.excludedApps
            )
        } ?? false
        if let ignoreTitle = IgnoreApplicationMenuItem.title(
            for: foreground,
            isIgnored: foregroundIsIgnored
        ) {
            ignoreAppItem?.title = ignoreTitle
            ignoreAppItem?.state = foregroundIsIgnored ? .on : .off
            ignoreAppItem?.isHidden = false
        } else {
            ignoreAppItem?.isHidden = true
        }

        h01Item?.state = settings.h01BlockRandomizationEnabled ? .on : .off

        let cloudPauseOn = settings.cloudPauseThinkerEnabled
        instructedReplySoundsItem?.isHidden = !cloudPauseOn
        instructedReplySoundsItem?.state = settings.instructedReplySoundsEnabled ? .on : .off
        instructedReplyVoiceItem?.isHidden = !cloudPauseOn
        instructedReplyVoiceItem?.state = settings.instructedReplyVoiceEnabled ? .on : .off
        refreshInstructedReplyFeedback()

        refreshIcon(for: state.iconAppearance)
        tildeWindow?.refresh()
    }

    /// The same answer the completion path gives, never a hand-written copy.
    private var screenMemoryStatus: ScreenMemoryStatus {
        ScreenMemoryStatus.evaluate(
            enabled: settings.screenMemoryEnabled,
            permissionGranted: ScreenRecordingPermission.isGranted()
        )
    }

    private func refreshLedgerIfStale() {
        guard ledgerLoad == nil else { return }
        if let ledgerLoadedAt,
           Date().timeIntervalSince(ledgerLoadedAt) < Self.ledgerRefreshInterval {
            return
        }
        let url = TildeLocalOutcomeStores.eventURL()
        ledgerLoad = Task { [weak self] in
            let summary = await OutcomeLedgerReader.summary(url: url)
            guard let self else { return }
            self.ledger = summary
            self.ledgerLoadedAt = Date()
            self.ledgerLoad = nil
            self.refresh()
        }
    }

    @objc private func togglePause(_ sender: Any?) {
        if appDelegate?.applicationState().requiresUserAttention == true {
            appDelegate?.showSetup()
        } else if settings.pausedUntil != nil {
            settings.resume()
        } else if appDelegate?.applicationState() == .disabled {
            settings.suggestionsEnabled = true
            settings.resume()
            // The menu item says which switch this flips (see
            // `Presentation.make`); the app owns the write and its effects.
            appDelegate?.setScreenMemoryEnabled(true)
        } else {
            settings.pause(for: 3_600)
        }
        refresh()
    }

    @objc private func openStatus(_ sender: Any?) {
        if appDelegate?.applicationState().requiresUserAttention == true {
            appDelegate?.showSetup()
        } else {
            showYourTilde()
        }
    }

    @objc private func openYourTilde(_ sender: Any?) {
        showYourTilde()
    }

    @objc private func openTilde(_ sender: Any?) {
        showYourTilde()
    }

    /// Exact screen text reads the focused window's text through the
    /// Accessibility API instead of OCR. Asks the system prompt, then opens
    /// the pane so a previously dismissed prompt still has a path.
    /// Adds the last frontmost non-Tilde app to the shared excluded-apps
    /// list. Same list, same writer, same normalization as the Settings
    /// "Add App…" panel, so the exclusion applies everywhere it applies
    /// today: Screen Memory capture, Personal History, and the outcome
    /// ledger. Only the bundle identifier is stored.
    @objc private func ignoreForegroundApplication(_ sender: Any?) {
        guard let application = appDelegate?.foregroundApplication() else { return }
        let excluded = personalHistory.excludedApps
        let updated = IgnoreApplicationMenuItem.adding(application.bundleIdentifier, to: excluded)
        if updated != excluded { personalHistory.excludedApps = updated }
        refresh()
    }

    @objc private func toggleInstructedReplySounds(_ sender: Any?) {
        settings.instructedReplySoundsEnabled = !settings.instructedReplySoundsEnabled
        refresh()
    }

    /// Turning the voice option on asks macOS for microphone access once and
    /// downloads the pinned Parakeet model; it never starts listening.
    @objc private func toggleInstructedReplyVoice(_ sender: Any?) {
        let enabled = !settings.instructedReplyVoiceEnabled
        settings.instructedReplyVoiceEnabled = enabled
        refresh()
        guard enabled else { return }
        Task.detached(priority: .utility) {
            guard await VoiceInstructionMicrophone.requestIfNeeded() else { return }
            _ = await OnDeviceVoiceInstructionTranscriber.prepareSpeechModel()
            _ = await VoiceInstructionTranscriberFactory.prepare()
        }
    }

    /// One text-free `@@` outcome from the keyboard (already gated on Cloud
    /// Pause by the socket host).
    func recordInstructedReplyEvent(_ event: InstructedReplyEvent) {
        let flashCheck = instructedReplyFeedback.record(
            event,
            backendName: settings.cloudPauseBackend.shortName
        )
        if flashCheck {
            checkGeneration += 1
            let generation = checkGeneration
            showsCheck = true
            refreshIcon(for: lastIconAppearance)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(InstructedReplyMenuFeedback.checkSeconds * 1_000_000_000))
                guard let self, self.checkGeneration == generation else { return }
                self.showsCheck = false
                self.refreshIcon(for: self.lastIconAppearance)
            }
        }
        refreshInstructedReplyFeedback()
    }

    private func refreshInstructedReplyFeedback() {
        if let line = instructedReplyFeedback.failureLine {
            instructedReplyItem?.title = line
            instructedReplyItem?.isHidden = false
        } else {
            instructedReplyItem?.isHidden = true
        }
        refreshFailureDot()
    }

    private func refreshFailureDot() {
        guard let button = statusItem?.button else { return }
        guard instructedReplyFeedback.showsFailureDot else {
            failureDot?.isHidden = true
            return
        }
        let size: CGFloat = 6
        let dot: NSView
        if let failureDot {
            dot = failureDot
        } else {
            dot = NSView(frame: .zero)
            dot.wantsLayer = true
            dot.layer?.backgroundColor = NSColor.systemRed.cgColor
            dot.layer?.cornerRadius = size / 2
            button.addSubview(dot)
            failureDot = dot
        }
        let bounds = button.bounds
        let y = button.isFlipped ? 2 : bounds.maxY - size - 2
        dot.frame = NSRect(x: bounds.maxX - size - 2, y: y, width: size, height: size)
        dot.autoresizingMask = [.minXMargin, button.isFlipped ? .maxYMargin : .minYMargin]
        dot.isHidden = false
    }

    @objc private func toggleH01BlockRandomization(_ sender: Any?) {
        guard TildeProductProfile.current == .modelPreview else { return }
        settings.h01BlockRandomizationEnabled = !settings.h01BlockRandomizationEnabled
        refresh()
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String else { return }
        if let choice = PreviewModelChoice(rawValue: rawValue) {
            appDelegate?.selectPreviewModel(choice)
        }
    }

    func showTilde() {
        guard let appDelegate else { return }
        if appDelegate.setupRequired() {
            appDelegate.showSetup()
            return
        }
        showYourTilde()
    }

    private func showYourTilde() {
        guard let appDelegate else { return }
        if tildeWindow == nil {
            tildeWindow = TildeSettingsWindowController(
                appDelegate: appDelegate,
                personalHistory: personalHistory
            )
        }
        tildeWindow?.show()
    }

    @objc private func quit(_ sender: Any?) {
        UserDefaults(suiteName: TildeSettings.keyboardSuiteName)?
            .set(true, forKey: "GhostBrainQuietQuit")
        NSApp.terminate(nil)
    }

    private func refreshIcon(for appearance: TildeMenuIconAppearance) {
        lastIconAppearance = appearance
        guard let button = statusItem?.button else { return }
        if showsCheck {
            let image = NSImage(
                systemSymbolName: "checkmark",
                accessibilityDescription: "Message written"
            )
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = nil
            return
        }
        switch appearance {
        case .normal:
            button.image = Self.menuBarMark()
            button.contentTintColor = nil
        case .dimmed:
            button.image = Self.menuBarMark()
            button.contentTintColor = .disabledControlTextColor
        case .warning:
            let image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "Tilde needs attention"
            )
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = nil
        }
    }

    /// The menu bar mark: a pencil, matching the mark Tilde types in a text
    /// box (owner decision, 2026-11-29). Falls back to the drawn tilde if
    /// the system symbol is unavailable.
    private static func menuBarMark() -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        if let pencil = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Tilde")?
            .withSymbolConfiguration(configuration) {
            pencil.isTemplate = true
            return pencil
        }
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 2.5, y: 7.0))
            path.curve(
                to: NSPoint(x: 9.0, y: 9.0),
                controlPoint1: NSPoint(x: 4.5, y: 12.0),
                controlPoint2: NSPoint(x: 7.0, y: 12.0)
            )
            path.curve(
                to: NSPoint(x: 15.5, y: 11.0),
                controlPoint1: NSPoint(x: 11.0, y: 6.0),
                controlPoint2: NSPoint(x: 13.5, y: 6.0)
            )
            path.lineWidth = 2
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.accessibilityDescription = "Tilde"
        image.isTemplate = true
        return image
    }

    @discardableResult
    private func addAction(
        to menu: NSMenu,
        _ title: String,
        _ action: Selector,
        key: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }
}

extension StatusMenuHost: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        instructedReplyFeedback.menuWillOpen()
        refresh()
    }
}
