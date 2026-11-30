import Testing
@testable import TildeCore

@Suite("Diagnostics metadata redactor")
struct DiagnosticsMetadataRedactorTests {
    @Test("Known scalar fields survive unchanged")
    func keepsKnownScalars() {
        #expect(field("totalMilliseconds", "42") == "totalMilliseconds=42")
        #expect(field("cleanedChars", "8") == "cleanedChars=8")
        #expect(field("willRestart", "true") == "willRestart=true")
        #expect(field("reason", "launch-failed") == "reason=launch-failed")
        #expect(field("reason", "assets-missing") == "reason=assets-missing")
        #expect(field("reason", "port-in-use") == "reason=port-in-use")
        #expect(field("reason", "health-timeout") == "reason=health-timeout")
        #expect(field("reason", "directory") == "reason=directory")
        #expect(field("reason", "already-running") == "reason=already-running")
        #expect(field("reason", "store-corrupt") == "reason=store-corrupt")
        #expect(field("reason", "key-unavailable") == "reason=key-unavailable")
        #expect(field("reason", "storage-unavailable") == "reason=storage-unavailable")
        #expect(field("reason", "internal-error") == "reason=internal-error")
        #expect(field("app", "com.apple.TextEdit") == "app=com.apple.TextEdit")
        // Screen Memory duty-cycle instrumentation (Phase 1b): counts and
        // timings only, no screen text, so the power probe harness can read
        // them back out of the diagnostics log.
        #expect(field("duration_ms", "187") == "duration_ms=187")
        #expect(field("blocks", "12") == "blocks=12")
        // ScreenCaptureService's actual skip reasons — every one of these
        // was being silently redacted before this fix, which would have
        // made the Phase 1b power probe's TCC-blocked detection always miss.
        #expect(field("reason", "no-permission") == "reason=no-permission")
        #expect(field("reason", "enumeration-failed") == "reason=enumeration-failed")
        #expect(field("reason", "no-display") == "reason=no-display")
        #expect(field("reason", "disabled") == "reason=disabled")
        #expect(field("reason", "screen-locked") == "reason=screen-locked")
        #expect(field("reason", "secure-input") == "reason=secure-input")
        #expect(field("reason", "no-active-text-field") == "reason=no-active-text-field")
        #expect(field("reason", "no-active-session") == "reason=no-active-session")
        #expect(field("reason", "below-threshold") == "reason=below-threshold")
        #expect(field("reason", "excluded-app") == "reason=excluded-app")
        #expect(field("reason", "cadence") == "reason=cadence")
    }

    @Test("Screen Memory's screen-capture-skipped reasons survive as their literal enum case, not a redacted shape")
    func keepsScreenCaptureSkipReasons() {
        // Regression for the bug where `reason=disabled` (exactly 8 chars)
        // logged as `reason=String(8 chars)`: every skip reason looked
        // identical regardless of which gate actually blocked capture.
        #expect(field("reason", "disabled") == "reason=disabled")
        #expect(field("reason", "no-permission") == "reason=no-permission")
        #expect(field("reason", "screen-locked") == "reason=screen-locked")
        #expect(field("reason", "secure-input") == "reason=secure-input")
        #expect(field("reason", "no-active-text-field") == "reason=no-active-text-field")
        #expect(field("reason", "no-active-session") == "reason=no-active-session")
        #expect(field("reason", "below-threshold") == "reason=below-threshold")
        #expect(field("reason", "excluded-app") == "reason=excluded-app")
        #expect(field("reason", "cadence") == "reason=cadence")
        #expect(field("reason", "enumeration-failed") == "reason=enumeration-failed")
        #expect(field("reason", "no-display") == "reason=no-display")
    }

    @Test("The first-launch screen-permission-prompt outcome survives as its literal enum case")
    func keepsScreenPermissionPromptOutcomes() {
        #expect(field("status", "requested") == "status=requested")
        #expect(field("status", "settings-opened") == "status=settings-opened")
        #expect(field("status", "dismissed") == "status=dismissed")
    }

    @Test("The sensitive-scene suppression reason survives as its literal enum case")
    func keepsSensitiveSceneSuppressionReason() {
        #expect(field("reason", "sensitive-scene") == "reason=sensitive-scene")
    }

    @Test("The personal-suggestion source vocabulary survives as its literal enum case")
    func keepsPersonalSuggestionSourceValues() {
        #expect(field("source", "base") == "source=base")
        #expect(field("source", "personal") == "source=personal")
        #expect(field("source", "agreed") == "source=agreed")
        // Nothing free-text ever gets through the "source" key either.
        #expect(field("source", "tomorrow") == "source=String(8 chars)")
    }

    @Test("Scene classification diagnostics survive as fixed vocabulary and integers, never OCR'd text")
    func keepsSceneClassifiedFields() {
        #expect(field("mode", "replying") == "mode=replying")
        #expect(field("mode", "referencing") == "mode=referencing")
        #expect(field("mode", "composing") == "mode=composing")
        #expect(field("turns", "3") == "turns=3")
        #expect(field("turns", "0") == "turns=0")
        #expect(field("refs", "1") == "refs=1")
        // Nothing free-text ever gets through the "mode"/"turns"/"refs" keys.
        #expect(field("mode", "hey are you around") == "mode=String(18 chars)")
        #expect(field("turns", "3 (Slack)") == "turns=String(9 chars)")
        // Attribution shape added for empty-cursor click diagnostics.
        #expect(field("capture", "window") == "capture=window")
        #expect(field("capture", "display") == "capture=display")
        #expect(field("newest", "other") == "newest=other")
        #expect(field("newest", "self") == "newest=self")
        #expect(field("newest", "none") == "newest=none")
        #expect(field("appBlocks", "12") == "appBlocks=12")
        #expect(field("windowBlocks", "0") == "windowBlocks=0")
        #expect(field("ageMilliseconds", "840") == "ageMilliseconds=840")
        #expect(field("targetWindow", "true") == "targetWindow=true")
        #expect(field("newest", "Can we meet?") == "newest=String(12 chars)")
        #expect(field("capture", "Messages") == "capture=String(8 chars)")
    }

    @Test("Cloud pause funnel and read-ahead drop reasons survive as fixed tokens")
    func keepsCloudPauseFunnelFields() {
        #expect(field("stage", "served") == "stage=served")
        #expect(field("stage", "scene-not-actionable") == "stage=scene-not-actionable")
        #expect(field("origin", "hit") == "origin=hit")
        #expect(field("origin", "joined") == "origin=joined")
        #expect(field("origin", "live") == "origin=live")
        #expect(field("reason", "declined") == "reason=declined")
        #expect(field("reason", "filtered") == "reason=filtered")
        #expect(field("reason", "stale") == "reason=stale")
        #expect(field("sceneWaitMilliseconds", "173") == "sceneWaitMilliseconds=173")
        #expect(field("app", "com.apple.MobileSMS") == "app=com.apple.MobileSMS")
        #expect(field("stage", "Thursday works") == "stage=String(14 chars)")
        #expect(field("stage", "scene-waited") == "stage=String(12 chars)")
    }

    @Test("The screen-capture-completed/-failed kind field survives as its literal enum case")
    func keepsScreenCaptureKindValues() {
        #expect(field("kind", "window") == "kind=window")
        #expect(field("kind", "display") == "kind=display")
        // Nothing free-text ever gets through the "kind" key either.
        #expect(field("kind", "fullscreen") == "kind=String(10 chars)")
    }

    @Test("P99-at-every-section timing fields survive as whole milliseconds")
    func keepsStageTimingFields() {
        // Scene classification (`ScreenCaptureService.freshScene`).
        #expect(field("milliseconds", "4") == "milliseconds=4")
        // Capture/OCR split (`ScreenCaptureService.performWindowCapture`/
        // `performFullDisplayCapture`).
        #expect(field("ocrMilliseconds", "112") == "ocrMilliseconds=112")
        // Personal-brain race (`GhostBrainServerHost.awaitPersonalPrediction`).
        #expect(field("waitedMilliseconds", "250") == "waitedMilliseconds=250")
        // Socket request total (`GhostBrainServerHost`'s `ghost-request-timing`).
        #expect(field("requestMilliseconds", "38") == "requestMilliseconds=38")
        // Accept-to-parsed handshake on its own timing event: the peer
        // code-signature verification plus the wire read.
        #expect(field("handshakeMilliseconds", "12") == "handshakeMilliseconds=12")
        // Pre-inference overhead, settled time, and prompt/cache token counts.
        #expect(field("preInferenceMilliseconds", "3") == "preInferenceMilliseconds=3")
        #expect(field("settledMilliseconds", "43") == "settledMilliseconds=43")
        #expect(field("promptTokens", "18") == "promptTokens=18")
        #expect(field("cachedTokens", "512") == "cachedTokens=512")
        #expect(field("predictedTokens", "6") == "predictedTokens=6")
        #expect(field("kind", "scaffold") == "kind=scaffold")
        #expect(field("kind", "scene") == "kind=scene")
        // Nothing free-text ever gets through any of these keys either.
        #expect(field("milliseconds", "private") == "milliseconds=String(7 chars)")
        #expect(field("waitedMilliseconds", "-5") == "waitedMilliseconds=String(2 chars)")
        #expect(field("handshakeMilliseconds", "soon") == "handshakeMilliseconds=String(4 chars)")
    }

    @Test("The personal-lookup-timing outcome vocabulary survives as its literal enum case")
    func keepsPersonalLookupOutcomeValues() {
        #expect(field("outcome", "resolved") == "outcome=resolved")
        #expect(field("outcome", "timeout") == "outcome=timeout")
        #expect(field("outcome", "disabled") == "outcome=disabled")
        // Nothing free-text ever gets through the "outcome" key either.
        #expect(field("outcome", "maybe") == "outcome=String(5 chars)")
    }

    @Test("Cloud pause timing fields survive as fixed vocabulary, booleans, and milliseconds")
    func keepsCloudPauseTimingFields() {
        #expect(field("firstTokenMilliseconds", "1180") == "firstTokenMilliseconds=1180")
        #expect(field("firstTokenMilliseconds", "none") == "firstTokenMilliseconds=none")
        #expect(field("totalMilliseconds", "1420") == "totalMilliseconds=1420")
        #expect(field("rotatedThread", "true") == "rotatedThread=true")
        #expect(field("rotatedThread", "false") == "rotatedThread=false")
        #expect(field("rotatedThread", "secret") == "rotatedThread=String(6 chars)")
        for outcome in ["completed", "empty", "timeout", "cancelled", "superseded", "cli-missing", "unavailable", "off"] {
            #expect(field("outcome", outcome) == "outcome=\(outcome)")
        }
    }

    @Test("Cloud pause skip event and fixed reason vocabulary survive while freeform text is redacted")
    func keepsCloudPauseSkipReasonsAndRedactsFreeform() {
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("cloud-pause-skipped") == "cloud-pause-skipped")
        #expect(field("kind", "empty-cursor") == "kind=empty-cursor")
        #expect(field("kind", "pause-escalation") == "kind=pause-escalation")

        let allowlistedReasons = [
            "off", "paused", "excluded-app", "secure-input", "target-missing",
            "scene-missing", "scene-sensitive", "scene-not-actionable", "scene-suppressed",
            "empty-context", "provider-empty", "redaction-leak", "cleaned-empty",
            "scene-echo", "unsupported-fact", "target-changed",
        ]
        for reason in allowlistedReasons {
            #expect(field("reason", reason) == "reason=\(reason)")
        }

        // Freeform text MUST still be redacted even under reason/kind.
        #expect(field("reason", "Running 5 mins late") == "reason=String(19 chars)")
        #expect(field("reason", "user-secret-reason") == "reason=String(18 chars)")
        #expect(field("kind", "custom-freeform") == "kind=String(15 chars)")
    }

    @Test("Cloud pause read-ahead event and fixed outcome vocabulary survive while freeform text is redacted")
    func keepsCloudPauseReadAheadOutcomesAndRedactsFreeform() {
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("cloud-pause-readahead") == "cloud-pause-readahead")
        for outcome in ["started", "hit", "joined", "skipped"] {
            #expect(field("outcome", outcome) == "outcome=\(outcome)")
        }
        #expect(field("outcome", "Staging Redis moved to port 6380") == "outcome=String(32 chars)")
        #expect(field("outcome", "scene-key-deadbeef") == "outcome=String(18 chars)")
    }

    @Test("Unknown and text-like fields expose shape only")
    func redactsUnknownFields() {
        #expect(field("selectedText", "private draft") == "metadata=String(13 chars)")
        #expect(field("newMetric", "42") == "metadata=String(2 chars)")
    }

    @Test("Free text, paths, URLs, and newlines never survive")
    func redactsUnsafeValues() {
        #expect(field("reason", "private draft") == "reason=String(13 chars)")
        #expect(field("app", "/Users/me/draft") == "app=String(15 chars)")
        #expect(field("app", "https://private.example") == "app=String(23 chars)")
        #expect(field("app", "private") == "app=String(7 chars)")
        #expect(field("app", "com.apple.TextEdit\n") == "app=String(19 chars)")
        #expect(field("status", "enabled\nprivate") == "status=String(15 chars)")
        #expect(field("reason", "-50") == "reason=String(3 chars)")
        #expect(field("duration_ms", "private") == "duration_ms=String(7 chars)")
    }

    @Test("Event names are single fixed tokens")
    func sanitizesEvents() {
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("llama-server-start") == "llama-server-start")
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("launch\n") == "event-redacted")
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("private event\ntext") == "event-redacted")
    }

    private func field(_ key: String, _ value: String) -> String {
        DiagnosticsMetadataRedactor.logSafeField(forKey: key, value: value)
    }
}

extension DiagnosticsMetadataRedactorTests {
    @Test("The instructed-reply funnel event keeps its kind, stage, app, and duration but never text")
    func instructedReplyFunnel() {
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("instructed-reply") == "instructed-reply")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "kind", value: "instructed-reply") == "kind=instructed-reply")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "stage", value: "served") == "stage=served")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "stage", value: "unsupported-fact") == "stage=unsupported-fact")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "stage", value: "declined-note") == "stage=declined-note")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "stage", value: "unreachable-note") == "stage=unreachable-note")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "totalMilliseconds", value: "1840") == "totalMilliseconds=1840")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "stage", value: "tell her thursday") == "stage=String(17 chars)")
        #expect(DiagnosticsMetadataRedactor.logSafeField(forKey: "instruction", value: "tell her") == "metadata=String(8 chars)")
    }

    @Test("The voice-meter scoreboard keeps its app, outcome, flags, and whole numbers but never text or a position")
    func voiceMeterScoreboard() {
        #expect(DiagnosticsMetadataRedactor.logSafeEvent("voice-meter") == "voice-meter")
        #expect(field("app", "com.google.Chrome") == "app=com.google.Chrome")
        #expect(field("outcome", "drawn") == "outcome=drawn")
        #expect(field("outcome", "text") == "outcome=text")
        #expect(field("chromium", "true") == "chromium=true")
        #expect(field("outcome", "unplaced") == "outcome=unplaced")
        #expect(field("lines", "42") == "lines=42")
        #expect(field("drawnLines", "40") == "drawnLines=40")
        #expect(field("lead", "1") == "lead=1")
        #expect(field("figureWidth", "15") == "figureWidth=15")
        #expect(field("lineHeight", "30") == "lineHeight=30")
        #expect(field("outcome", "tell her thursday") == "outcome=String(17 chars)")
        #expect(field("lead", "one ahead") == "lead=String(9 chars)")
        #expect(field("app", "tell her thursday") == "app=String(17 chars)")
        #expect(field("rect", "216,534,60,30") == "metadata=String(13 chars)")
    }
}
