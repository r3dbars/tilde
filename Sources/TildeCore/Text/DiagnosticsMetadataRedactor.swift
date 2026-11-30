import Foundation

public enum DiagnosticsMetadataRedactor {
    private static let enumValues: Set<String> = [
        "launch-failed", "assets-missing", "port-in-use", "health-timeout", "directory",
        "already-running", "process-exited", "completion-failed",
        "unsafeHiddenOrControlCharacter", "emptyOutput", "noSuggestionSentinel",
        "promptInstructionEcho", "emptyAfterPrefixTrimming", "replaysContext", "replaysScene",
        "lowConfidence", "unsupportedFact", "repeatsItself",
        "notRegistered", "enabled", "requiresApproval", "notFound", "unknown",
        "store-corrupt", "key-unavailable", "storage-unavailable", "internal-error",
        // Screen Memory's `screen-capture-skipped` reason vocabulary
        // (ScreenCaptureService.describe / CaptureOutcome) — fixed enum
        // cases with no user data, so they belong in this allowlist same as
        // everything else here. Without an entry, a value falls through to
        // `redacted(value)` and prints as e.g. "String(8 chars)" instead of
        // the literal reason, which is what made every skip look identical
        // in the log regardless of cause.
        "disabled", "no-permission", "screen-locked", "secure-input", "no-active-text-field",
        "no-active-session", "below-threshold", "excluded-app", "cadence",
        "enumeration-failed", "no-display",
        // The 2026-08-16 first-launch Screen Recording permission prompt's
        // outcome vocabulary from the setup permission flow.
        "requested", "settings-opened", "dismissed",
        // `accessibility-permission` (exact screen text): held or only asked.
        "granted",
        // `ScreenScene.Mode`'s raw values, logged by the `scene-classified`
        // diagnostic (`ScreenCaptureService.freshScene`) so a classification
        // is never opaque — mode only, never any of the OCR'd text itself.
        "replying", "referencing", "composing",
        // `scaffold-prewarm`'s outcome and kind (`ScaffoldPrewarmer`): whether
        // the register scaffold or scene prefix was prefilled into the helper's
        // slot. No text.
        "warmed", "failed", "scaffold", "scene",
        // `voice-meter`'s outcome: the dots were drawn, the text meter
        // stood in, or the session ended before either showed.
        "drawn", "text", "unplaced",
        // `SensitiveScenePolicy`'s suppression reason, logged by the
        // `suggestion-suppressed` diagnostic (`GhostBrainServerHost`) —
        // count-only, never the matched category or any scene text.
        "sensitive-scene", "prompt-injection-scene", "no-incoming-turn",
        "resolved-conversation", "ambiguous-choice", "non-actionable-scene",
        // `PersonalSuggestionSource`'s fixed vocabulary, logged as the
        // `source` field on `suggestion-served` only when the "Personal
        // suggestions (experimental)" toggle is on
        // (`PersonalSuggestionPolicy.apply`, `GhostBrainServerHost`) — which
        // engine's word actually reached the user, never the word itself.
        "base", "personal", "agreed", "cloud-pause",
        // Tier-2 Cloud Pause request kinds (`GhostBrainRequestKind`),
        // including the writer's explicit `@@` instructed reply, whose
        // `instructed-reply` funnel line reuses the `stage` vocabulary below.
        "empty-cursor", "pause-escalation", "instructed-reply",
        // `screen-capture-completed`/`screen-capture-failed`'s `kind` field
        // (`ScreenCaptureService.performWindowCapture`/`performFullDisplayCapture`)
        // — which capture path ran, never any captured text.
        "window", "display", "ax",
        // `screen-capture-completed`'s `ocrScope` field (incremental OCR,
        // `ScreenCaptureService.performWindowCapture`/`performFullDisplayCapture`,
        // backed by `CaptureChangeDetector`) — how much of the frame the OCR
        // pass actually covered this capture: the whole frame, a bounded
        // region, or none at all because nothing changed. Never any
        // captured text or the region's coordinates.
        "full", "region", "skipped",
        // "P99 at every section": `GhostBrainServerHost.awaitPersonalPrediction`'s
        // outcome vocabulary, logged as the `outcome` field on
        // `personal-lookup-timing` — which arm of the 250ms personal-brain
        // race actually decided the request, never the prediction itself.
        "resolved", "timeout",
        // `personal-stream-hold`'s outcome (`GhostBrainServerHost.PartialResponseSink`):
        // what the first streamed prefix did while the personal lookup raced.
        "not-held", "streamed", "expired", "final-only", "held-until-end",
        // `personal-model-unreadable`'s reason (`PersonalHistoryStore`): why a
        // persisted trained model was discarded and rebuilt. Never its contents.
        "permissions", "size", "header", "authentication", "schema", "read",
        // `cloud-pause-timing`'s outcome vocabulary (`CodexCloudPauseClient`):
        // fixed status tokens only, never prompt or completion text.
        "completed", "empty", "cancelled", "superseded", "cli-missing", "unavailable", "off",
        // `cloud-pause-skipped`'s reason vocabulary (`GhostBrainServerHost`):
        // fixed gate/filter tokens only, never prompt, scene, or completion text.
        "paused", "target-missing", "scene-missing", "scene-sensitive",
        "scene-not-actionable", "scene-suppressed", "empty-context",
        "provider-empty", "redaction-leak", "cleaned-empty", "scene-echo",
        "unsupported-fact", "target-changed",
        // `cloud-pause-readahead`'s outcome vocabulary (`CloudPauseCoordinator`):
        // fixed status tokens only ("skipped" is already allowlisted above).
        // Never logs scene keys, prompts, or reply text.
        "started", "hit", "joined", "stored", "dropped",
        // `cloud-pause-funnel`'s `origin` and `stage` vocabulary
        // (`GhostBrainServerHost.handleCloudPause`): where a Tier-2 reply came
        // from and the last gate it reached. Fixed tokens only, never text.
        "live", "none", "served",
        // `scene-classified`'s `newest` speaker token
        // (`ScreenScene.Speaker` raw values; "unknown"/"none" above).
        "self", "other",
        // `cloud-pause-readahead` `reason` on `dropped`: the model declined
        // with the no-suggestion sentinel, the output cleaner rejected its
        // reply, or the turn never completed / state moved on mid-call.
        "declined", "filtered", "stale",
        // `instructed-reply` IME ghost-note stages (`GhostInputController`):
        // genuine model decline/filter rejection vs infrastructure/timeout failure.
        "declined-note", "unreachable-note",
        // `instructed-reply-event`'s `kind` and `reason` (`InstructedReplyEvent`,
        // the text-free `@@` lifecycle pulse; "failed", "timeout", and
        // "declined" are allowlisted above), and the `refine-empty` skip
        // reason for a steering follow-up whose previous reply scrubbed away.
        "sent", "unreachable", "lost", "replacement-ignored", "refine-empty",
        // `voice-instruction` `stage` (Talk to `@@`, `VoiceInstructionListener`):
        // fixed tokens only, never audio or a transcript. "cancelled" and
        // "sent" are allowlisted above.
        "listening", "sent-at-cap", "no-speech",
        "refused-off", "refused-blocked", "refused-busy", "refused-microphone-denied",
        "refused-speech-unavailable", "refused-failed", "refused-no-speech",
        "stopped-off", "stopped-blocked", "stopped-busy", "stopped-microphone-denied",
        "stopped-speech-unavailable", "stopped-failed", "stopped-no-speech",
        // `sessionKind`: a reused warm session, the pre-primed standby, or a
        // fresh one.
        "warm", "standby", "fresh",
        // `instructed-reply-speculation` `outcome`: a speculative `@@` reply
        // started, served the real request, did not match, could not be
        // used, or hit the per-reply cap.
        "hit", "miss", "unusable", "capped",
    ]

    public static func logSafeEvent(_ event: String) -> String {
        matches(event, #"^[a-z][a-z0-9-]{0,63}$"#) ? event : "event-redacted"
    }

    public static func logSafeField(forKey key: String, value: String) -> String {
        let safe: Bool
        switch key {
        case "totalMilliseconds", "cleanedChars", "chars", "turns", "refs", "duration_ms", "blocks",
             // "P99 at every section" timing fields (2026-08-18): scene
             // classification (`milliseconds` on `scene-classified`), the
             // capture/OCR split (`ocrMilliseconds` on
             // `screen-capture-completed`), the personal-brain race
             // (`waitedMilliseconds` on `personal-lookup-timing`), and the
             // socket request total (`requestMilliseconds` on
             // `ghost-request-timing`) — all whole milliseconds, no text.
             "milliseconds", "ocrMilliseconds", "waitedMilliseconds", "requestMilliseconds",
             // Accept-to-parsed on `ghost-handshake-timing`: the peer
             // code-signature handshake plus the wire read, before
             // `ghost-request-timing` starts. A whole millisecond count, no text.
             "handshakeMilliseconds",
             // Streaming split on `llama-completion-timing`: first token,
             // first complete-word partial, settled/3-word ready time, and
             // llama-server prompt/cache/decode token counts. Whole numbers only.
             "firstTokenMilliseconds", "firstPartialMilliseconds", "settledMilliseconds",
             "promptTokens", "cachedTokens", "predictedTokens",
             // Pre-inference overhead inside `ghost-request-timing`
             // (readiness + target + scene lookup before llama-server).
             "preInferenceMilliseconds",
             // `personal-stream-hold`: how long the first prefix was held.
             "heldMilliseconds",
             // `cloud-pause-funnel`: how long an empty-cursor request waited
             // for focus to settle (target + focus capture) before gating.
             "sceneWaitMilliseconds",
             // `scene-classified` attribution shape: total blocks in the
             // classified capture, blocks owned by the typing app and by its
             // exact target window, and the capture's age. Counts only.
             "appBlocks", "windowBlocks", "ageMilliseconds",
             // `instructed-reply-latency`: the `@@` speed scoreboard.
             "firstVisibleMilliseconds", "landedMilliseconds", "voiceMilliseconds",
             // `instructed-reply-timing`: each app stage of one `@@` request
             // (screen, memories, prompt, client, session, cloud, cleanup,
             // after the cloud) and its sizes. Whole numbers only.
             "sceneMilliseconds", "prepMilliseconds", "providerMilliseconds", "postMilliseconds",
             "memoryMilliseconds", "promptBuildMilliseconds", "clientMilliseconds",
             "cloudMilliseconds", "cleanMilliseconds", "sessionMilliseconds", "takeOneMilliseconds",
             "promptSentMilliseconds", "lastTokenMilliseconds",
             "memories", "promptChars", "outputChars", "retries",
             // `voice-timing` / `voice-transcribe-timing` (Talk to `@@`): mic
             // start, talk length, final transcript after release, model load,
             // live and final Parakeet passes, and audio length. Never audio.
             "startMilliseconds", "listenedMilliseconds", "finishMilliseconds", "transcriptChars",
             "loadMilliseconds", "livePasses", "livePassMaxMilliseconds",
             "livePassAverageMilliseconds", "finalPassMilliseconds", "windows", "audioMilliseconds",
             // How many live passes ran because the writer went quiet, and
             // the last pass's Parakeet stages.
             "endpointPasses", "preprocessorMilliseconds", "encoderMilliseconds", "decodeMilliseconds",
             // `voice-meter`: the drawn meter's per-app scoreboard. Line
             // counts, how far ahead the host answers, and two sizes in
             // whole points. Never a position on screen.
             "lines", "drawnLines", "lead", "figureWidth", "lineHeight",
             // `voice-timing`: the loudest moment of the listen, as whole
             // decibels below full scale. A number, never audio.
             "peakBelowFullDecibels":
            safe = matches(value, #"^(?:[0-9]+(?:\.[0-9]+)?|none|unknown)$"#)
        case "willRestart", "firstInstall", "lora",
             // `voice-instruction` refusals: which gate was off.
             "cloudPause", "voiceSetting",
             // `instructed-reply-latency`: whether the instruction was spoken.
             "spoken",
             // `instructed-reply-timing`: whether the run was speculative.
             "speculative",
             // `cloud-pause-timing`: whether the turn finished on the reply's
             // end marker rather than the CLI's own "turn done".
             "endedAtMarker",
             // `voice-transcribe-timing`: whether letting go reused the
             // last live read instead of a final pass.
             "finalPassReused",
             // `voice-meter`: the host family.
             "chromium",
             // `llama-completion-timing`: whether the stream was cut once the
             // display cap had settled the visible text. A bare flag, no text.
             "stoppedAtCap",
             // `cloud-pause-timing`: whether the warm Codex thread rotated.
             "rotatedThread",
             // `scene-classified`: whether the capture carried a target window id.
             "targetWindow":
            safe = value == "true" || value == "false"
        case "reason", "status", "mode", "source", "kind", "outcome", "ocrScope",
             // `cloud-pause-funnel`: last gate reached and reply origin.
             "stage", "origin",
             // `scene-classified`: which capture answered and newest speaker.
             "capture", "newest",
             // `cloud-pause-timing` / `instructed-reply-timing`: which cloud
             // session served the turn.
             "sessionKind":
            safe = enumValues.contains(value)
        case "app":
            safe = value == "unknown"
                || matches(value, #"^[A-Za-z0-9][A-Za-z0-9-]*(?:\.[A-Za-z0-9][A-Za-z0-9-]*)+$"#)
        default:
            return "metadata=\(redacted(value))"
        }

        return "\(key)=\(safe ? value : redacted(value))"
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
    }

    private static func redacted(_ value: String) -> String {
        "String(\(value.count) chars)"
    }
}
