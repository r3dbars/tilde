# Tilde Lab log

The public notebook of what we tried, what we learned, and what failed.
Newest first. Failures and inconclusive stops are required, not optional.

This is not the Learning Ledger. The ledger stores a *reusable lesson or
decision*. This log stores the *attempt*, including work that taught us
nothing durable enough for a ledger row.

After every research attempt, append a block using the template below.
If the attempt produced a decision-grade result, also complete the
experiment record. If it produced a reusable lesson, also add a ledger
entry. Never check in private writing, screens, prompts, candidates, or
paths.

How we work: [`lab-partnership.md`](lab-partnership.md).

## Template

```markdown
## YYYY-MM-DD — <short title>

- **Try:** one sentence. What we actually did.
- **Learn:** one sentence. What we now believe, or "nothing durable yet."
- **Fail:** one sentence. What broke, was rejected, or stayed incomplete.
  Write `none` only if the attempt fully succeeded.
- **Where:** experiment ID, ledger ID, digest, or PR.
- **Next:** the one following question. Not a list.
```

## 2026-11-28 — Reply Lab v2: record every moment Tilde could have helped

- **Try:** Widened the owner-only Reply Lab answer key so it can later replay, race, and train candidate models on the owner's real moments. It now records served local and cloud replies (with model, timings, and for cloud the exact scrubbed prompt and raw output), cloud attempts that showed nothing (with the stage that stopped them), per-outcome latency, outcomes for local suggestions (including streams cancelled by an accept or typed-past), and every message sent with a plain Return in a chat or email context, linked to the replies accepted while writing it. Four Opus review rounds; the last two approved with nits.
- **Learn:** Live logs showed the Messages empty-box path working end to end (window capture, replying scene, other person newest, cloud turn in 2–3 s) but the model answering `<no_suggestion>`; v1 kept no record of declined attempts, so the cause could not be seen. Messages also gets no read-ahead head start because the window is first captured on focus.
- **Fail:** Not yet dogfooded. The v1 `ReplyLabCaptureEnabled` key now turns on the wider v2 capture and no longer requires Cloud Pause Thinker; nothing re-prompts the owner. Chained continuations after an accept carry no request ID and are not recorded as their own served replies; Electron fields whose text cannot be read never record a message.
- **Where:** branch `feat/hybrid-pause-transcripted-rag`, commits `9e1e4135`, `7bdac29c`, `ede202f6`, `84349d60`; `Sources/TildeApp/ReplyLab/ReplyLabStore.swift`, `Sources/TildeApp/App/GhostBrainServerHost.swift`, `Sources/InlineGhostIME/GhostInputController.swift`.
- **Next:** After a few Messages clicks, read the attempt records to find why the model declines, then fix one cause at a time.

## 2026-11-27 — Empty-cursor reply funnel repair and a cloud vs. on-device reply-speed hunch

- **Try:** Read the live funnel after empty-cursor replies never appeared, fixed what it showed (focus race, a brittle read-ahead key, and the Dock's invisible full-display window winning every OCR attribution), then timed cloud and local models on one synthetic, non-personal empty-cursor prompt (median of three warm runs).
- **Learn:** Most of the click-to-reply wait is time to the first token, not output: a live click took 5.3 s with 4.6 s before the first token. With `thought_level: low` (the floor) the synthetic prompt measured Hydrogen 2.9 s first token / 3.2 s total, Gemini 3.8 Flash 1.9 / 2.1 s, Claude Sonnet 5.5 0.7 / 1.6 s, and Neon, Argon and Carbon 5.4–6.8 s. On-device instruct models on the M5 Max were 7–19× faster than Hydrogen: Qwen 3.5 9B 0.14 / 0.44 s, Qwen 3.5 4B 0.09 / 0.25 s, Gemma 4 E2B 0.06 / 0.17 s. On the one shared question, only Hydrogen declined to invent a fact; every faster model asserted one.
- **Fail:** This is a hunch, not a decision: one synthetic prompt, no registered hypothesis, and no quality scoring. The test suite had also been writing fixture events into the owner's real diagnostics log, which polluted the first funnel read until it was fixed. LFM2.5-8B-A1B produced no timed result.
- **Where:** branch `feat/hybrid-pause-transcripted-rag`, commits `e72dbb91` through `87092887`; Reply Lab answer key (`ReplyLabStore`, owner opt-in) now captures served replies and outcomes for a real comparison.
- **Next:** Once Reply Lab holds 50–100 real served replies with outcomes, does an on-device model given the owner's voice examples get as close to the accepted or sent text as Hydrogen does, at under 0.5 s?

## 2026-11-27 — Track 6: Antigravity ACP backend probe (`v1.5.17`) and Cloud Pause backend switcher

- **Try:** Probed live `antigravity acp` v1.5.17 flags/capabilities and wired `AntigravityCloudPauseClient` (`gemini-4-neon` default, `gemini-4-hydrogen` fast option) alongside `CodexCloudPauseClient` behind a strictly OFF-by-default Settings backend picker with serialized teardown (`retiringTask`) and exact client-instance identity guards in `CloudPauseCoordinator`.
- **Learn:** Live `antigravity acp` v1.5.17 confirmed support for `--stdio --sandbox --disable-telemetry --include-default-customizations=false`, `mode: default`, `thought_level: low`, `mcpServers: []`, and `session/close`; warm latency on synthetic non-personal smoke prompts measured `2.2–4.2 s` total on `gemini-4-neon` (`low`) and `1.06 s` TTFT / `1.19 s` total on `gemini-4-hydrogen` (`low`). Because Antigravity ACP authenticates via the user's `~/.gemini` / `antigravity` OAuth profile, local ACP session/log metadata may still be written under `~/.gemini/antigravity` outside Tilde's Delete Learning Data button, and read-only built-in agent capabilities that do not request permission rely on `--sandbox`, an empty `0700` `cwd`, and prompt instructions rather than a Codex-style empty `CODEX_HOME`.
- **Fail:** Not yet measured in live multi-app F03 dogfood or a decision-grade v6 comparison; Neon vs. Hydrogen vs. Sol quality/latency tradeoffs on real typing pauses remain unmeasured.
- **Where:** branch `t3/hybrid-pause-antigravity-neon-r2`; `Sources/TildeApp/Runtime/AntigravityCloudPauseClient.swift`, `CloudPauseCoordinator.swift`, `CodexCloudPauseClient.swift`, `Sources/TildeApp/App/AppDelegate.swift`, `TildeSettings.swift`, `Tests/TildeAppTests/AntigravityCloudPauseClientTests.swift`, `HybridCloudPauseIntegrationTests.swift`.
- **Next:** Run live multi-app dogfood comparing `gemini-4-neon`, `gemini-4-hydrogen`, and `codex-sol` warm pause latency and F03 retained characters while keeping the default OFF egress proof green.

## 2026-11-27 — Two-Speed Hybrid Autocomplete: Tier-1 chat gate recalibration + opt-in Tier-2 Cloud Pause Thinker with on-device Transcripted RAG

- **Try:** Built and wired a two-speed autocomplete architecture keeping Tier-1 100% local while adding an owner-approved, strictly OFF-by-default Tier-2 Cloud Pause Thinker (`CloudPauseThinkerEnabled == true`) across three parallel implementation tracks and adversarial Opus review passes: (1) recalibrated Tier-1 `SuggestionQuietGate` `chatRegister` weight (`-1.85 -> -0.65`) to restore responsive local chat completions; (2) implemented on-device incremental Transcripted Markdown chunking, owner-only `0600` binary indexing (`LocalTranscriptedMemoryStore`), optional loopback `embeddinggemma-2` dense ranking with `<5 ms` BM25 + recency fallback (`LocalLlamaEmbeddingClient` with `manageSubprocess: false`), and scrubbed prompt/slicer assembly (`CloudPausePromptBuilder`, `personalVoiceScaffold: nil`); (3) implemented a persistent, warm, isolated `codex app-server` JSON-RPC client (`CodexCloudPauseClient`, `gpt-6.2-sol`, `ultrafast`, `low`, owner-only `0700` `CODEX_HOME`/`cwd`, history persistence and tools/MCP/features disabled, `-32601` rejection of all server requests, fresh ephemeral unsubscribed thread per turn); and (4) integrated `CloudPauseCoordinator`, `GhostBrainServerHost`, `GhostInputController` (`.emptyCursor` focus prefetch with first-keystroke owner continuity + 500 ms `.pauseEscalation`), `AppDelegate`, and Settings lifecycle/deletion controls.
- **Learn:** Strict separation of concerns plus multi-round adversarial review closed subtle privacy, lifecycle, and UX hazards before dogfood: keeping `CloudPauseCoordinator` lazily uninitialized while OFF and `nil` in `--release-proof` preserves zero cloud subprocesses and loopback-only egress by construction; double-scrubbing + `FactualGroundingPolicy` over sanitized Transcripted snippets blocks hallucinations and echoed `⟨redacted:...⟩` placeholders while allowing grounded names/numbers from local notes; seeding `fallbackOwner` in `GhostInputController.activateServer` prevents the very first keystroke from cancelling an in-flight `.emptyCursor` prefetch; and `applicationWillTerminate` stops any warm `codex app-server` child with bounded quit-time teardown.
- **Fail:** Not yet measured in live multi-app F03 dogfood or a decision-grade v6 validation/holdout campaign; real-world warm latency, empty-cursor acceptance rate, and 500 ms pause helpfulness vs. interruption remain to be observed on the daily driver with the toggle opted in.
- **Where:** branch `t3/hybrid-pause-integration-v1` (from `feat/hybrid-pause-transcripted-rag`); `Sources/TildeCore/Memory/TranscriptedMemoryChunker.swift`, `SemanticMemoryRanker.swift`, `CloudPausePromptBuilder.swift`, `Sources/TildeCore/Policy/CloudPausePolicy.swift`, `SuggestionQuietGate.swift`, `Sources/TildeApp/Memory/LocalEmbeddingClient.swift`, `LocalTranscriptedMemoryStore.swift`, `Sources/TildeApp/Runtime/CodexCloudPauseClient.swift`, `CloudPauseCoordinator.swift`, `Sources/TildeApp/App/GhostBrainServerHost.swift`, `AppDelegate.swift`, `TildeSettingsViewModel.swift`, `TildeSettingsWindowController.swift`, `Sources/InlineGhostIME/GhostInputController.swift`, `Tests/TildeAppTests/HybridCloudPauseIntegrationTests.swift`.
- **Next:** Install and dogfood the build with Cloud Pause Thinker toggled ON and OFF, verify zero-egress release proof while OFF, and measure live Tier-2 latency and F03 retained-character lift vs. Tier-1 alone.

## 2026-11-27 — Four-track speed, silence-calibration, personal-phrase expert, and byte-exact LoRA v4 integration

- **Try:** Diagnosed live open-ended prose silence (`0/70` prose shown, `15.7%` `context-replay`, `84.3%` `low-confidence` on `819e7983`) and persistent fast-typist `<120 ms` flashes (`3/15` on `3bf1d59d`), then merged and verified four parallel tracks on `feat/mindreader-speed-and-accuracy`: (1) Track 1 trimmed inner-4 `context-replay` loops at `idx >= 2` in `CompletionOutputCleaner` and recalibrated scene-invariant `SuggestionQuietGate` (`0.10 / 0.50`, `chatRegister = -1.85`, `sceneGrounded = 0`, `hasReplyCue = 0`); (2) Track 2 added a pure-Swift `<50 µs` chronological 2–4 gram `PersonalPhraseExpert` with exponential recency decay, `SecretRules` scrubbing, encrypted `model.v1.enc` persistence, and neutral-default `QuietGate` agreement features (`+0.45 / +0.10`); (3) Track 3 trained a leak-free (`0/230` 6/8-gram overlap), byte-exact Swift-prompt-aligned gentler LoRA (`rank=8, alpha=8`, `v4-300 @ 0.60`, strictly outside Git) curing `v3a-500`'s five prompt mismatches and entropy inversion; and (4) Track 4 added post-boundary inter-word stride tracking (`1.35×` capped `300 ms`), adaptive 40 ms Electron calm-chain settle polling with live `onPartial` streaming and chained chunk `N+2` prefetch, and buffered-reveal `superseded-by-typing` receipt hygiene.
- **Learn:** On the exact-Swift 600-case Certified Corpus V2 Development split, the merged stack with `v4-300 @ 0.60` jumped from `999 NKS (11.01%)` / `17.7% BWS` / `99.5%` factuality / `56.0%` CF pass (`1ce1c360` + `v3a-500`) to **`1,192 NKS (13.14%)`**, `172` shown (`143` useful, `13` wrong, `16` unwanted), **`16.9% BWS`**, **`93.3%` silence restraint**, **`100.0%` factuality**, and **`59.3%` CF pass** (and with Plain Base 4B: **`778 NKS (8.57%)`**, `199` shown, `19.1% BWS`, `96.7%` silence restraint, **`100.0%` factuality**, **`60.7%` CF pass**); open-ended prose display rate recovered into the target `15–25%` band (`16.2%` private non-scene / `23.3%` short synthetic on `v4-300 @ 0.60`; `20.0%` / `36.7%` on Plain Base; `0.0%` synthetic `context-replay`); `PersonalPhraseExpert` ran at `16.25 µs` p50 / `46.79 µs` p99 with `0.000%` cold-start V2 Dev regression and cut chronological private-eval rejects 4.9–5.4× on agreement; and post-boundary stride tracking drove synthetic bimodal 95–130 WPM mid-stride `<120 ms` flashes `127–153 -> 0` while preserving `100%` of accepts (`48/48` Nov, `226/226` all-time) on `events.jsonl` replay.
- **Fail:** These remain Development-split and offline chronological-eval numbers (not yet frozen validation, sealed holdout, or live multi-app F03 dogfood), and on the 230-case private holdout `v4-300 @ 0.60` vs. Plain Base had a zero-crossing paired CI (`+18.9 [-20, +63]`) with Plain Base retaining higher private non-scene prose precision (`55.6%` vs. `43.8%` whole-accept) while `v4-300 @ 0.60` dominated meeting replies (`100%` vs. `83.3%`) and Certified V2 Dev (`1,192` vs. `778` NKS).
- **Where:** branch `feat/mindreader-speed-and-accuracy`; merges of `swarm/track1-silence-gate` (`9716816d`), `swarm/track2-phrase-expert` (`af900bc4`), `swarm/track4-reveal-integrator` (`06f721e1`), and local-only `v4-300` adapter outside Git; `Sources/TildeCore/Engine/CompletionOutputCleaner.swift`, `WordConfidenceTruncator.swift`, `Policy/SuggestionQuietGate.swift`, `TypingCadence.swift`, `SuggestionRevealDelayPolicy.swift`, `Suggestions/InlineSuggestionState.swift`, `PersonalHistory/PersonalVocabularyShadow.swift`, `Sources/InlineGhostIME/GhostInputController.swift`, `GhostOutcomeLedger.swift`, `Sources/TildeApp/PersonalHistory/PersonalHistoryController.swift`, `PersonalHistoryStore.swift`, `Runtime/LlamaCompletionEngine.swift`, `App/GhostBrainServerHost.swift`, `AppDelegate.swift`.
- **Next:** Owner review of the packaged `-dev` build and `v4-300 @ 0.60` vs. Plain Base tradeoff before any bundle/adapter swap and live F03 dogfood.

## 2026-11-27 — Retune QuietGate + word-1 floor (`0.12 / 0.40`) after live silence check

- **Try:** After early live dogfood on build `202611270521` showed `0/2` mid-stride flashes (flow reveal worked) but only `2/59` (`3.4%`) shown in open-ended prose (`27` blocked by `p_w1 < 0.18` + `16` blocked post-gen by `QuietGate < 0.50`), swept 7 `(hardFirstWordFloor, QuietGate.threshold)` pairs from `0.08/0.20` to `0.18/0.50` on the 600-case Certified Corpus V2 Dev split with leak-free LoRA `v3a-500 @ 0.60`.
- **Learn:** `0.12 / 0.40` ("Balanced") beat `0.18 / 0.50` on Net Keystrokes Saved, hitting the highest score yet (**`999 NKS / 11.01%`**, up from `964`), raising shown coverage `23.0% → 26.3%` (`138 → 158`) and useful displays `119 → 130` while holding `17.7%` bad-when-shown (`9/600` wrong), `92.1%` silence restraint, `99.5%` factuality, and lifting CF pair pass `54.0% → 56.0%`. Going looser to `0.08 / 0.20` regressed NKS (`936`) and spiked bad-when-shown to `42.0%`.
- **Fail:** Still Development-split calibration plus a short 59-event live prose session; real multi-app F03 retention and felt responsiveness on `0.12 / 0.40` remain to be measured.
- **Where:** `Sources/TildeCore/Engine/WordConfidenceTruncator.swift`, `Sources/TildeCore/Policy/SuggestionQuietGate.swift`; local campaign `c02-v3a06-threshold-sweep`; branch `feat/mindreader-speed-and-accuracy`.
- **Next:** Dogfood `0.12 / 0.40` across Slack, Notes, Mail, and T3 Code and check live display rate, `<120 ms` flash rate, and F03 retained characters.

## 2026-11-27 — Combined Neon + Opus stack verified on Certified Corpus V2 Dev (Base vs. LoRA v3a @ 0.60)

- **Try:** Stack all four Meat-Grinder winners together in Swift — `WordConfidenceTruncator` (`T=1.0`, `clauseBonus=2.0`), `SceneEchoPolicy` `minChars=24`, scene-invariant `SuggestionQuietGate` (`sceneGrounded=0`, `hasReplyCue=0`) across thresholds `0.50 / 0.65 / 0.75 / 0.85`, and `--lora-scaled` at `0.60` — and evaluate both Qwen 3.5 4B Base and leak-free LoRA `v3a-500` on the 600-case Certified Corpus V2 Development split (360 speak, 240 silence, 300 counterfactual pairs) via `tilde-lab`.
- **Learn:** Stacking the four winners more than doubled Net Keystrokes Saved while slashing bad suggestions and preserving safety across both models. Relative to the prior Qwen 4B Base control (`358 NKS / 3.95%`, `89` useful, `67.0%` bad-when-shown, `77.1%` silence restraint, `98.3%` factuality, `44.7%` CF pass): **Qwen 4B Base + `QuietGate 0.50`** jumped to **`837 NKS (9.22%)`**, `179` useful, `29.8%` BWS, `82.9%` silence, **`100.0%` factuality**, `59.3%` CF pass (`0.65`: `801 NKS`, `23.6%` BWS, `92.5%` silence, `100.0%` factuality); **Qwen 4B + leak-free LoRA `v3a-500 @ 0.60` + `QuietGate 0.50`** hit the overall peak at **`964 NKS (10.62%, 2.7× control)`**, `119` useful, only **`3` wrong / `16` unwanted (`13.8%` BWS)**, **`93.3%` silence restraint** (`91.1%` ordinary, `100%` sensitive), and **`99.8%` factuality** (at `0.65`: `70` useful, `0` wrong, `1` unwanted, `1.4%` BWS, `99.6%` silence, `100%` factuality, `742 NKS`). `threshold=0.50` maximizes NKS on both Base and `v3a-500 @ 0.60` without collapsing display coverage.
- **Fail:** These are Certified Corpus V2 Development-split numbers (not yet frozen validation, sealed holdout, or live F03 dogfood), and `v3a-500 @ 0.60` at `0.50` traded 5.3 pp of CF pass vs. Base (`54.0%` vs. `59.3%`) by being slightly more conservative on generic counterfactual replies while cutting wrong displays 10× (`3` vs. `35`).
- **Where:** `Sources/TildeCore/Engine/WordConfidenceTruncator.swift`, `Sources/TildeCore/Policy/SuggestionQuietGate.swift`, `Sources/TildeCore/Runtime/TildeConfiguration.swift`, `Sources/TildeApp/Runtime/LlamaServerProcessHost.swift`, `Sources/TildeLabKit/` (`loraScale`); local-only verification campaigns outside Git; branch `feat/mindreader-speed-and-accuracy`.
- **Next:** Package and install the dev build with flow-aware cadence reveal + combined decision stack + `v3a-500 @ 0.60`, and measure live `<120 ms` mid-stride flash rate, `typingSpeedBucket`, and F03 retained characters across real Slack/Notes/Mail dogfood.

## 2026-11-27 — Parallel Neon vs. Opus Meat-Grinder: judge calibration, exact-Swift Quiet Gate, LoRA v3, and agreement experts

- **Try:** Ran three parallel empirical tracks alongside the cadence/F03 track: (1) **Neon Track 2** upgraded token telemetry to `n_probs: 3`, implemented pure-Swift `SuggestionQuietGate` (`TildeCore`, default off in shipped configs), wired Mind-Reader controls + experimental `--lora-file` into `TildeLabKit`, and evaluated Qwen 3.5 4B Base, Personal LoRA, and Gemma 4 E2B on the 600-case Certified Corpus V2 Development split (360 speak, 240 silence, 300 counterfactual pairs); (2) **Opus Track 3** ran 47 arms on the 230-case private holdout + 230 wrong-scene counterfactual traps covering LoRA scale/blend sweeps, leak-free completion-masked LoRA v3a/v3b, decode-bias/scaffold/sampler ablations, and `WordConfidenceTruncator` constants after calibrating the local judge; (3) **Neon Track 4** ran `n_probs: 5` feature capture (`920` completions), a `<120 µs` chronological Personal-Phrase Expert (`H11`/`H12`/`H13`), a 1,440-config truncator grid, 5-fold CV logistic Quiet Gates vs. GBDT, and 3-word + chained Call-2 replay.
- **Learn:** Five converging lessons changed the roadmap: (1) **Judge calibration (Opus Track 3)** proved the earlier `gemma-4-e2b-it` judge could not discriminate (57.8% exact golden, 29.1% wrong golden, 49.6% generic filler, `κ = 0.01` vs. `Qwen3.5-9B-Instruct` at 96.1% / 0.4% / 1.3%); under the calibrated judge and judge-free strict exact-prefix Net, tightening `WordConfidenceTruncator` (`T=1.0`, `clauseBonus=2.0` vs. `3.8 / 4.0`) won 12/12 arms across both chronological halves (+106 Net on control, +47 `[+23, +75]` judge-free strict Net, 0.0% wrong-scene hallucination), and leak-free completion-masked LoRA v3a-500 at scale 0.6 + `T=0.7` reached +450 Net (+243 `[+95, +384]`, `p<0.001`), 38.0% Exact-1, and +85 `[+17, +157]` judge-free strict Net. (2) **Exact-Swift Certified V2 (Neon Track 2)** proved `n_probs: 3` phrase entropy (`r=-0.667`) and margin (`r=+0.636`) dominate scalar `p_w1` (`r=+0.332`); `SuggestionQuietGate` reached 0.946 5-fold OOF CV AUC (vs. 0.707), cut bad-when-shown 67.0% → 32.7% (`t=0.85`), lifted silence restraint 77.1% → 99.6%, hit 100.0% factuality on Base, and paired with LoRA (`t=0.75`) eliminated LoRA's generic regression while scoring highest overall (453 NKS, 99.6% silence restraint, 99.8% factuality, 52.0% CF pair pass, 0 length failures). (3) **Exact-Swift pipeline interaction (Neon Track 2):** `WordConfidenceTruncator.trim` shortened 35 grounded answers into 3-word substrings of the incoming turn that `SceneEchoPolicy` (`minChars=10`) falsely killed. (4) **Counterfactual gate safety (Neon Track 4):** rewarding `has_scene` / `phrase_scene_overlap` inside a Quiet Gate leaked 23–25/25 (92–100%) wrong-scene entity hallucinations; scene-invariant gates kept leaks at 8–9/25, and linear logistic regression beat Depth-2 GBDT. (5) **Personal Phrase Expert (`18 µs` p50, Neon Track 4):** judge-free Exact-1 doubled on agreement (`23.9% → 56.2%` Base, `24.3% → 47.6%` LoRA), and 3-word + warm-KV chained Call 2 beat single 5–6w calls on both Net Chars and bad-when-shown.
- **Fail:** Three earlier assumptions broke: (1) the Round 3–5 Gemma judge invalidated Neon Track 4's `T=5.0, repairDanglingTail=False` truncator recommendation (the lenient judge rewarded longer generic tails) and invalidated Round 5's installed Prompt-LoRA v1-200 "win" (which loses to Base control under calibrated judging: +60 vs. +208 Net, 27.5% vs. 41.3% whole-accept, and had 34/230 verbatim holdout leaks in its old training dump); (2) dual-LoRA blends, decode-bias retunes, recency weighting, repeat penalty 1.1, margin/entropy tail stopping, generic `k=0` scaffolds (10–18% hallucination), and broad `sup>=2/3` silence fallbacks all failed or regressed safety; (3) the test-half Net CI for LoRA v3a-500 crosses zero (`+85 [-22, +181]`), and none of these offline Dev/private runs are decision-grade v6 validation or sealed-holdout proofs yet.
- **Where:** `Sources/TildeCore/Policy/SuggestionQuietGate.swift`, `Sources/TildeCore/Engine/WordConfidenceTruncator.swift`, `Sources/TildeApp/Runtime/LlamaCompletionEngine.swift`, `Sources/TildeLabKit/` (Mind-Reader + `--lora-file` + `n_probs: 3` wiring); local-only aggregate summaries outside Git; branch `feat/mindreader-speed-and-accuracy`.
- **Next:** Run an exact-Swift Certified Corpus V2 Dev comparison of `WordConfidenceTruncator` (`T=1.0`, `clauseBonus=2.0`), `SceneEchoPolicy` `minChars=24`, `SuggestionQuietGate` (scene-invariant), and leak-free LoRA v3a-500 @ 0.6 before deciding which candidates graduate to protected validation and live F03 dogfood.

## 2026-11-26 — Cadence-aware reveal, H04 refractory cooldown, and two F03 ruler fixes

- **Try:** Gate ghost reveal and mid-word requests on the writer's rolling
  90th-percentile keystroke stride (1.2x, capped 300 ms; mid-word 1.5x,
  capped 360 ms; chained Tab stays 0/40 ms), add a bounded H04 cooldown
  after two rapid rejects, record `typingSpeedBucket` on every event, and
  close the retention segment on the pre-send field when Return clears a
  chat composer. Replayed the text-free live ledger's timings offline
  (366 shown ghosts since 2026-11-26).
- **Learn:** The fixed 120/110 ms calm floor sits inside a fast typist's
  stride: 167/366 (45.6%) shown ghosts were hidden by the next key within
  120 ms, and 199 rejects were never visible for the 200 ms read floor.
  The replay estimates 44 (fast typist) to 18 (300 ms cap) such flashes,
  with most of the loss being sub-80 ms Tabs that are chained or
  anticipatory, not read. A median-based gate still flashed on the slow
  tail of a synthetic burst; the upper stride did not. 21/54 accepts had
  a positive 5 s count and a zero segment count, consistent with a
  send-to-clear ruler bug.
- **Fail:** The replay is a timing model, not a live result: reveal
  latency is inferred from the calm floor, the true per-event stride is
  unknown because the ledger had no cadence, and which zero-segment
  accepts were Return sends cannot be told from the old events. A mouse
  "Send" click still clears without a keystroke and is not caught.
- **Where:** `TypingCadence.swift`, `InteractionPolicy.flowReveal`,
  `CommitClearRule`; branch `t3/cadence-aware-reveal-f03-retention`.
- **Next:** Dogfood the build and compare shown-ghost next-action under
  120 ms per `typingSpeedBucket` against today's 45.6%.

## 2026-11-26 — Unified Mind-Reader Accuracy + Sub-50ms Latency build

- **Try:** Merge the full Wave 1 + Wave 2 Apple Silicon latency optimization stack with all three validated accuracy mechanisms into a single daily-driver `Tilde.app` build on branch `feat/mindreader-speed-and-accuracy`: (1) decode-time `logit_bias` steering (`DecodeBiasPolicy` + cached actor `LlamaTokenBiasCache` over `/tokenize` with bearer auth and 35 ms cap, prioritizing newest other-speaker scene terms + Personal History vocabulary, scrubbed via `SecretRules` and cleared on Screen Memory/Personal History disable or wipe, plus `trimRepeatedContentWord`), (2) fact-free Personal-Voice few-shot scaffolds (`PersonalVoiceScaffoldBuilder` built during `PersonalHistoryController` replay from `.typed`-only sentences with strict proper-noun/number/secret rejection, wired byte-identically into `ScaffoldPrewarmer` and `RawContinuationPrompt`), and (3) confidence-aware per-word geometric-mean phrase truncation (`WordConfidenceTruncator`, `n_probs: 1`, `E_n` argmax + early stream stop on collapsing tail words).
- **Learn:** All three accuracy mechanisms integrate cleanly on top of the Wave 1 + Wave 2 speed stack without adding prefill latency (custom scaffolds are KV-prewarmed identically to stock scaffolds, token bias IDs resolve from an in-memory LRU cache, and `n_probs: 1` rides on the existing SSE stream) while keeping `TildeCore` pure deterministic Swift and respecting all Screen Memory and Personal History privacy/exclusion/wipe invariants.
- **Fail:** Live daily-driver dogfood across native and Electron editors plus real IMKit interaction proof and F03 live retention checks remain to be run on the packaged dev build before promoting to a signed release.
- **Where:** branch `feat/mindreader-speed-and-accuracy`; `Sources/TildeCore/Engine/DecodeBiasPolicy.swift`, `PersonalVoiceScaffoldBuilder.swift`, `WordConfidenceTruncator.swift`, `RawContinuationPrompt.swift`; `Sources/TildeCore/PersonalHistory/PersonalVocabularyShadow.swift`; `Sources/TildeApp/Runtime/LlamaTokenBiasCache.swift`, `LlamaCompletionEngine.swift`, `ScaffoldPrewarmer.swift`; `Sources/TildeApp/PersonalHistory/PersonalHistoryController.swift`; `Sources/TildeApp/App/GhostBrainServerHost.swift`, `AppDelegate.swift`, `TildeSettingsViewModel.swift`; `Tests/TildeCoreTests/MindReaderAccuracyTests.swift`, `Tests/TildeAppTests/LlamaTokenBiasCacheTests.swift`.
- **Next:** Daily-drive the unified dev build on macOS, inspect `latency_report.py` and F03 live retention metrics, and verify real-world suggestion quality and feel before release promotion.

## 2026-11-26 — Wave 2 Opus + Codex review and M5 Max deep profiling: concurrent TCC permission overlap, hoisted dedupe, precompiled SecretRules, and 10 review fixes

- **Try:** Run four parallel Opus 5.5 and Codex `gpt-6.2-sol` passes over the Wave-1 latency branch: an adversarial correctness/concurrency review, a deep end-to-end critical-path audit with Swift micro-benchmarks, a second `llama-server` flag + `cache_n`/`prompt_n` + mid-word KV-prefill sweep, and a Q10 early-start audit. Arbitrate every finding and ship the output-identical wins and review fixes.
- **Learn:** `cache_n`/`prompt_n` diagnostics confirmed steady word-by-word typing already hits optimal prefix reuse (`prompt_n = 5` tokens per step on both models: the new word plus `\nContinuation:`), `--ctx-checkpoints 32` is load-bearing on Qwen 3.5 9B (`--ctx-checkpoints 0` collapses `cache_n` to 0 and spikes TTFT `46.9 -> 214.5 ms`), and no other server flag (`--slot-prompt-similarity`, `--cache-reuse 16`, `--prio 2`, `--threads`, `-b/-ub 512`, `--spec-type ngram-cache`, `--load-mode mmap+mlock`) beat our Wave-1 set; `ngram-cache` regressed p95 sharply on both models and was rejected. On the Swift path, micro-benchmarks exposed three major hidden costs: `CGPreflightScreenCaptureAccess()` blocked `9.3–11.6 ms` p50 (`12–22 ms` p99) serially before every inference; `ScreenScene.isDuplicate` re-normalized up to 3,000 chars of `fieldText` once per OCR block (`14.9 -> 3.7 ms` once hoisted per `classify`); and `SecretRules.scrub` recompiled 9–11 regexes per call (`1.66 -> ~0.25 ms` per 8-turn prompt once precompiled). Also landed: CoreFoundation `CFArray`/`CFDictionary` front-window lookup (`0.51 -> 0.25 ms`), `<50 ms` partial target freshness reuse, writing the terminal response before awaiting `disconnect.cancel()`, moving `ContextResetDetector` out of the key-down handler into `updateSuggestion`, launching `requestPhrase` ahead of the `3–5 ms` synchronous `NSSpellChecker` lookup, and all 10 Codex review fixes (clearing prewarmer scene on Screen Memory toggle-off, verifying `isReadyForCompletion()` + prompt-injection gate before prewarm, token-reserved `inflight` slot with follow-up scheduling, owner-only `0600` `llama.key` for `ReplayEvalCommand`/`golden_eval.py` plus stripping inherited `LLAMA_API_KEY` in release-proof, `pendingChainedRevision` checked before `acceptSuggestion` on rapid Tab, quantized UTF-16 boundary projection + drift fallback, stable `ghost-request-timing` primary series key in `latency_report.py`, and `finishTasksAndInvalidate()` on transport deinit).
- **Fail:** Three discoveries were intentionally left out of production per the research-program rules and logged for future registered experiments: (1) reordering `StableStreamPrefix` before `repairDanglingTail` cuts first-partial arrival from 2.75 to 2.0 tokens but changes mid-stream visible text; (2) whole-word KV prewarming on Qwen 3.5 9B saved `16.6 ms` p50 TTFT (`46.6 -> 30.0 ms`) while partial-word prewarming saved `0 ms` and Gemma saved `<1 ms`, so it requires a slot-contention experiment; (3) Q10 hidden mid-word generation remains locked in Stage 4/H15 and `LabEarlyStartRunner` has a logged uncleaned-compatibility diagnostic bug to fix before running `--early-start-full`.
- **Where:** branch `t3/apple-silicon-autocomplete-latency`; `Sources/TildeCore/Scene/ScreenScene.swift`, `Text/SecretRules.swift`, `Engine/RawContinuationPrompt.swift`, `Suggestions/InlineSuggestionState.swift`; `Sources/TildeApp/Runtime/LlamaServerProcessHost.swift`, `LlamaCompletionStreamTransport.swift`, `ScaffoldPrewarmer.swift`, `App/AppDelegate.swift`, `App/GhostBrainServerHost.swift`, `PersonalHistory/ReplayEvalCommand.swift`; `Sources/InlineGhostIME/GhostInputController.swift`; `script/golden_eval.py`, `script/latency_report.py`.
- **Next:** Dogfood the combined Wave 1 + Wave 2 build and inspect `preInferenceMilliseconds`, `firstTokenMilliseconds`, `firstPartialMilliseconds`, `settledMilliseconds`, and `chained-accept` OSLog hit rates; register the `StableStreamPrefix` boundary-first A/B as the next display-streaming experiment.

## 2026-11-26 — Apple Silicon M5 Max end-to-end latency push: llama-server flags, scene KV prewarming, persistent streaming session, speculative Tab chaining, and tighter reveal floors

- **Try:** Audit and profile the full suggestion critical path on Apple M5 Max (128 GB) with the packaged `llama-server` helper across both production models (Gemma 4 E2B Q4_K_M and Qwen 3.5 9B Base Q4_K_M) using synthetic `RawContinuationPrompt`-shaped chat/prose conversations, then implement the measured wins across `TildeCore`, `TildeApp`, and `InlineGhostIME`.
- **Learn:** Controlled synthetic benchmarks (plus an interleaved A/B replication) confirmed that switching `LlamaServerProcessHost` from `-c 4096 --swa-full --cache-reuse 256` to `-c 4096 -np 1 -fa on --swa-full --cache-reuse 64 --ctx-checkpoints 32 --spec-type ngram-simple --no-webui` eliminates the KV-reuse tail cliff on both models: on Gemma 4 E2B, warm TTFT p95 fell `43.8 -> 21.6 ms` (-51%), warm 1-word p50 held at `27.8 ms`, warm 3-word p95 fell `86.0 -> 63.1 ms` (-27%), and chained Tab 3-word p50 fell `56.3 -> 43.1 ms` (-23%); on Qwen 3.5 9B, warm TTFT p95 fell `293.2 -> 71.2 ms` (-76%), warm 1-word p95 fell `308.6 -> 109.5 ms` (-65%), warm 3-word p95 fell `337.5 -> 172.1 ms` (-49%), and chained Tab 3-word p50 fell `151.1 -> 124.8 ms` (-17%). Short-window n-gram tuning (`n4,m16`), `ngram-map-k`, `ngram-mod`, `-ub 1024`, `--poll 0`, and `--cache-reuse 32` were all equal or slower on Gemma, and `--ctx-checkpoints 64` trailed `32` on Qwen p95. Prewarming the exact `scaffold + scene` prefix on focus/window change cut Qwen 3.5 9B first-keystroke TTFT from `188 -> 45 ms` (-76%) and Gemma from `47 -> 32 ms` (-33%). On the Swift hot path, micro-benchmarking showed `NSRunningApplication(processIdentifier:)` inside `AppDelegate.currentFrontWindowIdentity()` spiked up to `30.5 ms` (vs `0.5 ms` for `CGWindowListCopyWindowInfo` alone); caching `pid -> bundleIdentifier` per `(pid, kernel start time)` removes that spike. Shipped alongside those: `LLAMA_API_KEY` env-var bearer auth (never in CLI args) + `--no-webui` hardening, a persistent multiplexed `URLSessionLlamaCompletionTransport` eliminating per-keystroke `URLSession` teardown, byte-identical `RawContinuationPrompt.prewarmPrefix` scene prewarming in `ScaffoldPrewarmer`, speculative Tab-chain prefetch plus settle-overlapped chaining in `GhostInputController`, tighter reveal floors (`0/15 ms` native, `120/80 ms` production Electron, `80/50 ms` preview Electron), and monotonic `preInferenceMilliseconds` / `settledMilliseconds` / token-cache diagnostics.
- **Fail:** Synthetic local benchmarks and unit tests are green, not live dogfood: real-editor caret stability at the `80/50 ms` preview Electron floor and live Tab-chain prefetch hit rate still await a daily-driver flight-recorder session, and the structural-delta LOC lane was not targeted because speculative chaining, scene prewarming, and API-key hardening add net production lines.
- **Where:** branch `t3/apple-silicon-autocomplete-latency`; `Sources/TildeApp/Runtime/LlamaServerProcessHost.swift`, `LlamaCompletionStreamTransport.swift`, `LlamaCompletionEngine.swift`, `ScaffoldPrewarmer.swift`; `Sources/TildeApp/App/AppDelegate.swift`, `GhostBrainServerHost.swift`; `Sources/InlineGhostIME/GhostInputController.swift`; `Sources/TildeCore/Engine/RawContinuationPrompt.swift`, `Policy/SuggestionRevealDelayPolicy.swift`, `Runtime/TildeConfiguration.swift`, `Suggestions/InlineSuggestionState.swift`, `Text/DiagnosticsMetadataRedactor.swift`; `script/latency_report.py`.
- **Next:** Dogfood the rebuilt app across native and Electron hosts and inspect `latency_report.py` (`preInferenceMilliseconds`, `firstTokenMilliseconds`, `firstPartialMilliseconds`, `settledMilliseconds`, `cachedTokens`) plus `chained-accept` OSLog hit rates.

## 2026-11-26 — Round 4: Whole-phrase algorithms & 5-model Base showdown (Qwen3.5-4B, Ministral-3-8B, LFM2.5-8B-A1B)

- **Try:** Ran two full rounds on the 230-case local chronological personal-corpus evaluation (using `--cache-reuse 64 --spec-type ngram-simple`): (A) tested Global Utility phrase-length argmax ($E_n$ over 1–5 words), anti-repeat `presence_penalty=0.7`, fact-free per-channel Personal-Voice few-shot scaffolds (4 past-80% examples per channel, 0 ms warm latency), and Doubt-Point `K=3` multi-branch whole-phrase reranking on Gemma 4 E2B Base and Qwen 3.5 9B Base; (B) benchmarked three newly downloaded late-2026 models head-to-head on the exact same 230 cases and warm M5 Max speed harness: `Qwen3.5-4B-Base` (i1-Q4_K_M, 2.5 GB), `Ministral-3-8B-Base-2512` (Q4_K_M, 4.8 GB), and `LFM2.5-8B-A1B` MoE (Q4_K_M, 4.8 GB / 1.5B active).
- **Learn:** Five major results: (1) **`Qwen3.5-4B-Base` (2.5 GB) is the standout new model discovery**: it beat every model tested — including `Qwen3.5-9B-Base` — on literal Exact-1 (**26.5%** with Word Nudge vs. 23.5% on 9B and 21.7% on Gemma 2B; 23.9% even without nudge), hit the highest 3-word net saved characters (**+1,011 chars**), reached **50.0% whole-phrase accept** (**64.0%** on meeting details, **60.9%** P@20% confidence) with `+nudge +voice +E_n` (avg 2.10 words), and ran warm at **36.6 ms TTFT / 98.0 ms p50 / 103.5 ms p95** (60% faster than Qwen 9B and smaller on disk than Gemma 2B). (2) **Fact-free Personal-Voice scaffolds boosted whole-phrase acceptance 3-for-3 across every Base family at fixed 3 words**: Gemma 4 E2B **44.8% → 48.7%** (+3.9 pp; and **53.5%** with calibrated $E_n$ avg 2.02w at 93.7 ms), Qwen 3.5 4B **43.9% → 46.1%** (meeting details **50% → 58%**), and Ministral 3 8B **41.3% → 43.9%** (+1,004 net chars, 26.1% Exact-1 with nudge, warm 41.8 ms TTFT / 130.7 ms 3w p50). (3) **Calibrated $E_n$ phrase sizing massively lifted confidence calibration** (Gemma 2B P@20% up to **69.6%** in R4A; Qwen 9B meeting-detail whole-phrase accept jumped **48% → 70%** by trimming drifting tail words). (4) **Two ideas cleanly killed**: `presence_penalty=0.7` hurt Gemma 2B (50.4% → 46.5% whole accept), and Doubt-Point `K=3` branching added +65 ms to +242 ms for zero accuracy gain (47.0% vs. 50.4% Gemma; 51.7% vs. 52.6% Qwen). (5) **MoE speed proof**: `LFM2.5-8B-A1B` (1.5B active) achieved blazing **14.7 ms warm TTFT / 38.9 ms p50 / 44.0 ms p95** on M5 Max, though the published GGUF is post-trained (Exact-1 collapsed to 1.3–3.0%, confirming Base weights are mandatory).
- **Fail:** `LFM2.5-8B-A1B` lacked a public Base GGUF (post-trained checkpoint suffered Instruct-like prefix mismatch); whole-phrase semantic judging still used a single local judge (`gemma-4-e2b-it`), so cross-family judging and blinded human calibration remain required before promoting any new model or scaffold beyond Lab.
- **Where:** Local-only private eval harness and Lab-only experimental models (both strictly outside Git); public summary pushed to [PR #480](https://github.com/r3dbars/tilde/pull/480).
- **Next:** Run a cross-family whole-phrase judge check (or 30-item blinded owner check) comparing `Qwen3.5-4B-Base` vs. `Gemma-4-E2B-Base` with `+nudge +personal_voice +E_n`, and implement decode-time `logit_bias` + fact-free personal-voice scaffold + `--cache-reuse 64 --spec-type ngram-simple` behind a Lab flag for controlled validation.

## 2026-11-26 — Whole-phrase acceptability, phrase-length tradeoff, and M5 Max speed shootout

- **Try:** Extended the local chronological personal-corpus evaluation (230 held-out future cut-points) to score **whole-phrase acceptability** (`ACCEPT_WHOLE` / `PARTIAL_ONLY` / `REJECT` via a blind local rubric judge on `gemma-4-e2b-it`, with automatic pass for exact prefix matches) across fixed 3-word, fixed 5-word, and running-product adaptive (`p_stop`) lengths on both Gemma 4 E2B Base and Qwen 3.5 9B Base (with and without `logit_bias` word nudging), plus ran the 9-configuration M5 Max warm-KV speed shootout (`--cache-reuse` 256 vs. 64, `--spec-type ngram-simple` / `ngram-map-k`, and `q8_0` vs. `f16` KV cache).
- **Learn:** Four clear engineering findings: (1) **Whole-phrase acceptability is dramatically higher than strict exact-word match, and Word Nudge (`logit_bias`) improves both models**: on 3-word phrases, Gemma 4 E2B Base +scene +nudge reached **44.8% whole-phrase accept** (**62.0%** on meeting entity-slot replies, **54.0%** on dev/AI dictations, **+985 net chars**, vs. 42.6% / 50.0% / +894 chars without nudge). Qwen 3.5 9B Base +scene +nudge achieved the highest literal exact-1 (**23.5%**) and lowest outright reject rate (**24.8%** vs. Gemma's 30.4%) and led on comms dictations (**46.7%** vs. 30.0%), with **32.2% `PARTIAL_ONLY`** (strong start, tail drift). (2) **The length tradeoff**: 5-word phrases slightly reduced whole-phrase accept rate (Gemma 44.8% → 41.3%; Qwen 43.0% → 39.1%) yet boosted net saved characters by **+55%** (+985 → **+1,527 chars** on Gemma; +956 → **+1,522 chars** on Qwen), whereas naive running-token-product `p_stop` collapsed average length to ~1.0 word (56.1% accept, 80.0% on meeting details, but only +235 chars saved). Keeping 3-word displays with instant background Tab-Tab-Tab chaining — or replacing raw token-product with per-word probability stopping — captures both high hit rate and high character savings. (3) **Single-flag M5 Max speed win (`-31%` to `-32%` p95)**: switching `--cache-reuse 256` → `--cache-reuse 64` plus `--spec-type ngram-simple` cut warm 3-word p95 latency from **103.0 ms → 69.6 ms** on Gemma 4 E2B Base (17.5 ms TTFT p50, 63.4 ms 3-word p50) and from **236.1 ms → 161.6–163.3 ms** on Qwen 3.5 9B Base (59.8 ms TTFT p50, 155.3 ms 3-word p50). (4) **Skip `q8_0` KV cache on M5 Max**: `-ctk q8_0 -ctv q8_0` was slower on both models (Gemma 63.4 → 71.6 ms; Qwen 155.3 → 170.6 ms).
- **Fail:** Running-token-product `p_stop` (0.25–0.45) over-truncated almost every phrase to 1 word because multiplying subword probabilities decays too aggressively; per-word geometric mean or min-word-prob calibration is needed instead. Also, using `gemma-4-e2b-it` as the local blind judge may introduce mild same-family preference toward Gemma phrasing over Qwen phrasing (cross-family judging and real human dogfood remain necessary).
- **Where:** Local-only private eval harness (kept strictly outside Git); logged here alongside [PR #480](https://github.com/r3dbars/tilde/pull/480) and [LlamaServerProcessHost.swift](../../Sources/TildeApp/Runtime/LlamaServerProcessHost.swift).
- **Next:** Benchmark `Qwen3.5-4B-Base` and `Gemma-4-E4B` (base) on the same whole-phrase + speed suite, and prototype `--cache-reuse 64`, `--spec-type ngram-simple`, and decode-time `logit_bias` inside Tilde Lab for controlled validation.

## 2026-11-26 — Chronological personal-corpus eval, Base vs. Instruct, and decode-time logit steering

- **Try:** Built a strictly local, chronological 80/20 personal-corpus evaluation harness (230 held-out future cut-points across meeting replies, meeting entity-slot replies, dev/AI dictations, comms dictations, and written prose, plus 6,627 past memories indexed locally with `nomic-embed-text-v1.5` at 5.6 ms p50 query embed + 0.06 ms search) and ran 14 completed arms across Gemma 4 E2B Base, Gemma 4 E2B Instruct (raw and chat-template), and Qwen 3.5 9B Base, alongside 8 parallel read-only architecture and model-landscape reviews.
- **Learn:** Three strong signals emerged on held-out real writing/speech: (1) **Decode-time `logit_bias` toward active conversation terms + past personal vocabulary was the standout accuracy and speed lever** — on Gemma 4 E2B Base, exact next-word match jumped from 10.4% (prefix-only) and 16.5% (+scene) to **21.7%** (+scene +logit_bias), meeting entity-slot accuracy jumped **6.0% → 26.0% → 42.0%**, and precision at 20% confidence coverage reached **43.5%**, all at **0 ms added latency** (125–136 ms wall p50 vs. 137.5 ms control). A red-team control feeding *shuffled/wrong-conversation* bias dropped overall accuracy back to 18.3% and entity-slot accuracy from 42.0% → 30.0%, confirming real grounding rather than a generic boost. (2) **Prompt-stuffed semantic RAG barely helped Gemma 2B and hurt when stacked with `logit_bias`**: adding retrieved past snippets to the prompt moved +scene from 16.5% → 17.0% (+20 ms prefill cost), and stacking prompt RAG on top of `logit_bias` regressed 21.7% → 18.3% (+24 ms). (3) **Base decisively beat Instruct on inline continuation**: Gemma 4 E2B Base +scene scored 16.5% (26.0% entity-slot), whereas Gemma 4 E2B Instruct dropped to 9.1% in raw mode and collapsed to 0.9% in chat-template mode. Qwen 3.5 9B Base reached 15.7% even prefix-only (vs. Gemma 2B's 10.4%), at 322 ms wall p50. Independent architecture reviews converged on staying with `llama-server` (tuning flags, fixing Swift reveal/chaining delays, adding speculative next-chunk Tab-chain lookahead, and running `p_stop` adaptive length), and queued `Qwen3.5-4B-Base`, `Gemma-4-E4B` (base), `Ministral-3-8B-Base-2512`, `LFM2.5-8B-A1B-Base`, and `Gemma-4-26B-A4B` (base) as the top Base candidates to benchmark next.
- **Fail:** Round 2 was canceled mid-run before completing Qwen 3.5 9B Base's +scene/+logit_bias arms and the 9-config `llama-server` speed shootout (`--spec-type ngram-*`, warm KV cache, `q8_0` KV); also `embeddinggemma-2` failed to load on the bundled `llama-server` (`unknown model architecture: 'gemma-embedding2'`), and the first-pass Python token-level n-gram/entity-copy reranker had a probability-field parsing bug that made those two arms no-ops. Dictation-vs-typing register differences and offline exact-match undercounting of valid paraphrases remain open caveats; F03 live retention is still unclosed.
- **Where:** Local-only private eval harness (kept strictly outside Git); public synthesis recorded here and cross-referenced against [model-lessons.md](../model-lessons.md), [platform-audit-2026-09-01.md](platform-audit-2026-09-01.md), [Q10](../experiments/Q10-early-start-timing-falsifier.md), and [F03](../experiments/F03-retained-outcome-ledger.md).
- **Next:** Finish the canceled Qwen 3.5 9B `+scene +logit_bias` arms and the warm-KV / `--spec-type ngram-*` speed shootout, then benchmark `Qwen3.5-4B-Base` and `Gemma-4-E4B` (base) on the same split.

## 2026-11-26 — Standalone autocomplete competitive review

- **Try** Review Tilde's experiments, two local autocomplete apps' feature documentation, and two independent proposals for better grounded replies.
- **Learn** A matched-scene test could check whether the same prefix produces the right detail in either conversation and stays quiet when the reference is ambiguous. The existing early-start protocol isolates a separate question about timing.
- **Fail** The review produced design hypotheses. It included no competitor runs, no early-start result, and no clean live retention result that closes F03.
- **Where** See [F03](../experiments/F03-retained-outcome-ledger.md), [Q10](../experiments/Q10-early-start-timing-falsifier.md), and [Q12](../experiments/Q12-scene-echo-grounding.md).
- **Next:** Verify that a clean on-device F03 ingest distinguishes accepted text that survives from text the writer replaces.

## 2026-09-02 — Three review passes before open-sourcing: simplify, ponytail, and a Codex cross-inspection

- **Try:** Before opening the repository, run today's whole diff through
  three independent passes and apply what survives: the simplify skill
  (four Opus cleanup agents: reuse, simplification, efficiency, altitude),
  the ponytail ruleset applied as a "what can we delete" review, and a
  correctness workflow (five Opus finders by lens, two adversarial
  skeptics per finding) alongside a claudex-style Codex cross-inspection
  in a read-only sandbox, rounds until approval, orchestrator arbitrating
  every finding with the reason logged.
- **Learn:** The cleanup passes found the same seams from different
  angles — the request-boundary rule written once per side of the socket,
  "can Tilde suggest at all" hand-copied where `ScreenMemoryStatus`
  already answers it, a build constant where a served policy field
  belonged (the mid-word throttle now travels with the digest), and the
  flight recorder opening a record per letter instead of per request.
  The correctness passes found what tests had not: a restore path that
  would have silently wiped every pre-upgrade personal-history record on
  first launch (position-0 records filtered by `> 0`); a newer keyboard
  failing every response from an older app because the served policy
  object had grown two required fields; a mid-word ghost glued to the
  writer's last letter ("thebest") because the wire stripped the leading
  space that meant "new word"; a joined partial ("long-ter") re-typing its
  own letters; the model's takeover of a dictionary ghost recorded as two
  events under the wrong identity; a personal-lookup deadline that was
  not a bound. All fixed, each with a test; the fast proof stayed green
  throughout. Ponytail's honest verdict on the rest: lean already.
- **Fail:** Two review-recommended restructurings were left for another
  day and logged rather than done: the `TildeApplicationState.disabled`
  case still collapses "suggestions off" and "Screen Memory off" and the
  menu re-splits them, and the ledger summary types live in the app
  rather than Core. The efficiency pass's regex-alternation rewrite of
  the sensitive-scene table and the on-actor trained-model sort were not
  changed without a measurement. Codex's rounds are owner-local
  (`PLAN-REVIEW-LOG.md` in session scratch), not in git.
- **Where:** commits f143c0a3, c6134171, 8806515d on this branch;
  `Sources/TildeCore/Engine/RawContinuationPrompt.swift` (`requestBoundary`,
  strict `endsMidWord`), `Sources/TildeCore/Runtime/TildeConfiguration.swift`
  (throttle field, tolerant decode), `Sources/TildeApp/App/GhostBrainServerHost.swift`
  (`servedText`, `PersonalLookupRace`, hold outcomes),
  `Sources/InlineGhostIME/GhostInputController.swift` (lazy mid-word
  opportunity, model takeover of a dictionary ghost),
  `Sources/TildeApp/PersonalHistory/PersonalHistoryController.swift`
  (replay with nothing covered), `PersonalVocabularyShadow.swift` (model
  schema v2 with the duplicate guard).
- **Next:** Land the PR, install the build, and let the flight recorder
  and the ledger judge the week.

## 2026-09-02 — Tilde stays free: MIT, open beta, no paid tier

- **Try:** Owner decision, same evening as the AGPL switch: Tilde is a
  portfolio-grade open-source project, not a business. Revert LICENSE to
  the MIT text it shipped under, keep TRADEMARK.md, rewrite the README's
  front page for a first-time reader (what it does, honest beta status, how
  it was tested with links to the records), and mark the road-to-paid plan
  as history.
- **Learn:** The AGPL switch had been one commit old and existed only to
  protect a paid tier; with no tier planned it was friction for nothing.
  What the README now leads with is the part nobody else has — the
  experiment records, the lab log, the ledger — because that, not the
  ghost text, is the argument for the project.
- **Fail:** No demo recording yet; the README carries a placeholder and
  the fifteen seconds to capture. The compatibility sheet is still blank,
  so "open beta" is labelled, not proven.
- **Where:** `LICENSE`, `README.md`, `TRADEMARK.md`, `docs/plans/road-to-paid.md`.
- **Next:** Record the demo, fill the compatibility sheet for the daily
  apps, and let a week of the flight recorder decide the promotions.

## 2026-09-02 — Q14: the tuned stack helps Gemma too, at about half of Qwen's gain

- **Try:** Run the registered generator-by-policy 2×2 as two paired
  campaigns (Gemma 4 E2B and Qwen 3.5 9B, each conservative versus tuned)
  on the certified-v2 development partition, serially, right after the
  settings split made the arm identity honest. Both finished in minutes on
  the synthetic cache.
- **Learn:** The tuned display stack lowers bad-when-shown on both
  generators with the interval well clear of zero: Gemma 76.6% → 57.1%
  (improvement 0.19 [0.14, 0.25]), Qwen 61.1% → 30.8% (0.30 [0.26,
  0.35]), and useful displays rise 73 → 199 and 373 → 747, so the
  guardrail holds by a wide margin. The direction is generator-independent;
  the magnitude is not — Gemma gets about two thirds of Qwen's points and
  half the relative gain, so the registered "at least as much" hypothesis
  is rejected while the useful conclusion is supported. Reviewed `supported`
  within each campaign, compared with a 10,000-iteration bootstrap, recorded
  in the Learning Ledger.
- **Fail:** Every arm, including both tuned arms, fails the bad-suggestion
  and latency hard gates under the 8-worker campaign runtime, so this pair
  nominates nothing; promotion starts the standard validation path from
  here. The absolute bad-when-shown rates count unwanted displays with
  wrong ones and do not line up with Q12/Q13's headline percentages without
  that adjustment. The Lab arm still cannot express the anchored reply cue
  or the window title, so the live 9B preview remains the only place those
  two have run.
- **Where:** `docs/experiments/Q14-generator-by-policy-2x2.md` § Result;
  ledger entry `tuned-display-stack-helps-gemma-at-half-qwen-gain`;
  owner-local campaigns `q14-gemma-2x2-20260902` and `q14-qwen-2x2-20260902`.
- **Next:** Register the validation-partition run with a Gemma control as
  the promotion campaign for the production default; add Lab arm fields for
  the two scene knobs so the whole tuned9B decision policy can be measured
  offline.

## 2026-09-02 — Executing the field audit: seven tracks, six merged, one by hand

- **Try:** Turn the field audit's to-do list into code in one pass: seven
  parallel Opus tracks in isolated worktrees (app surface, core safety and
  speed, personal history, records and license, mid-word continuation,
  restraint UI, promotion campaign), each ending in a branch with tests and
  a green fast proof, reviewed by the orchestrator before merging.
- **Learn:** Six tracks merged with one trivial conflict (the status menu's
  presentation gained parameters from two sides) and one cross-track test
  fallout (a store stub predating the personal track's new protocol
  requirement). What landed: the Screen Memory master toggle the covenant
  mandates, wired so off drops every held snapshot and the menu stops
  calling it a pause; an honest one-line model-picker copy; the tilde key
  documented in setup, Help, and README; one-click "Ignore <App>" from the
  menu bar; the sensitive-scene guard now scans reference snippets (adds
  silence only); `PreparedCompletionContext` so the cleaner, echo, and
  grounding derive their structures once per request (golden tests pin
  byte-identical output); streaming survives personalization via a 60 ms
  first-prefix hold instead of an unconditional off; the trained personal
  model persists encrypted beside the log and dies with delete-everything;
  mid-word model continuation as a fourth `InteractionPolicy` field, off in
  production, on in the 9B preview, with clause punctuation no longer filed
  as mid-word; `OutcomeLedgerSummary` behind Your Tilde and the menu bar
  (keystrokes saved, kept after 30 s, streaks, held-back count by reason,
  and an honest line when Screen Access is off); Q14 registered as the
  Gemma/Qwen × conservative/tuned promotion test with two validated
  owner-local campaigns. By hand: PRIVACY.md now states the packaged
  capture/redaction proof accurately; the platform audit carries a
  Corrections block striking the unrecorded "Q10R" figures (tally 2 of 3;
  the ledger entry's "early start" phrase corrected too); TRADEMARK.md and
  the README's license section prepare the AGPL-3.0 switch; a NOT RUN
  compatibility results sheet exists for the first recorded run.
- **Fail:** The records-license track died on an API content filter while
  emitting the AGPL text, so the LICENSE file itself is not yet replaced;
  the switch is documented but not legally in force until that file lands.
  Nothing here is measured: mid-word continuation, the 60 ms hold, the
  prepared context, and the new UI numbers all await dogfood and the
  flight recorder; the sensitive-scene extension is a production behaviour
  change that only adds silence and will show as more `sensitive-scene`
  events. Q14 is registered and validated but not run. The compatibility
  sheet is a template, not a result.
- **Where:** merge commits on this branch for `audit/app-ui`,
  `audit/core-safety-speed`, `audit/personal`, `audit/keyboard-midword`,
  `audit/restraint-ui`, `audit/promotion-campaign`; `PRIVACY.md`, `README.md`,
  `TRADEMARK.md`, `docs/research/platform-audit-2026-09-01.md`,
  `docs/compatibility/app-compatibility-results-template.md`,
  `docs/experiments/Q14-generator-by-policy-2x2.md`.
- **Next:** Land the AGPL LICENSE text; install the build on the daily
  driver; run the Q14 Gemma campaign, then the Qwen one, serially and on
  AC; read a week of the flight recorder before promoting anything.

## 2026-09-02 — Twenty-agent field audit: the shipped build is the unmeasured one

- **Try:** A structured audit of the whole system by eight subsystem readers,
  eight skeptics refuting each reader's top gaps and blockers against the
  code, three business perspectives on free-versus-paid, and one
  completeness critic (all Sonnet 5), with the load-bearing claims
  re-verified by hand. Deliverable: the owner-facing "Tilde Field Audit".
- **Learn:** Three readers independently found one root cause: production
  resolves its behaviour from build identity, so the official app ships
  the conservative decision and interaction policies while every measured
  improvement (Q11/Q12/Q13 stack, anchored gate, chained accept,
  punctuation requests, shorter reveal floor) lives only in the owner-only
  9B preview. The shortest honest path to a public beta is that promotion
  (via a Gemma-control validation run the settings split now makes
  possible) plus four confirmed trust items: the Screen Memory master
  toggle the covenant calls mandatory does not exist in the UI; the
  sensitive-scene guard scans only conversation turns, not the referencing
  mode; enabling personal suggestions disables streaming for every
  request; PRIVACY.md still calls the capture/redaction proof unbuilt. The
  three business perspectives converged on MIT core forever plus a
  one-time Alfred-priced official build with support and the personal
  layer, and one of them caught that the personal layer is MIT today with
  no carve-out or entitlement code, so a paid tier must be service and
  finish, not a fork-removable feature.
- **Fail:** Two findings against our own evidence trail. (1)
  `platform-audit-2026-09-01.md` cites a decided "Q10R" early-start
  result with specific numbers in three places; Q10's registered file says
  NOT RUN and no Q10R record exists in `docs/experiments`, the ledger, or
  this log. Until its source is found the "latency-hiding mechanisms
  rejected: 3 of 3" line is unsupported and mid-word continuation's timing
  headroom is unproven. (2) One reader recommended reading the simulated
  typist's 44.9% wrong-when-shown as the operative estimate, which the
  partnership rules forbid; the two quality instruments disagree by 2.5×
  and neither absolute number is trusted. The audit itself is
  discovery-grade: Sonnet readers with file access, not a campaign.
- **Where:** owner-local workflow transcript; the published Field Audit
  page; this entry.
- **Next:** Reconcile or strike Q10R in the platform audit; fix the four
  trust items; register the Gemma/Qwen × conservative/tuned 2×2 as the
  promotion campaign; read a week of the flight recorder before touching
  any gate.

## 2026-09-02 — The settings split: one configuration in both processes, one digest on every event

- **Try:** Untangle `TildeProductProfile`, which named the build *and* how
  prediction behaves in one enum, and which the app and the keyboard read
  differently: the app mapped the official Qwen choice to the 9B
  completion behaviour while the keyboard kept reading chaining, reveal
  floor, and punctuation boundaries off its own bundle. Pull behaviour
  into three policy objects — `GeneratorProfile`, `DecisionPolicy`,
  `InteractionPolicy` — assembled by the app into
  `TildeEffectiveConfiguration` with one canonical-JSON SHA-256; stamp the
  digest and the interaction policy on every response line; have the
  keyboard adopt the served interaction policy; carry the digest on every
  outcome event into the Lab.
- **Learn:** The enum's behaviour properties now delegate to the presets,
  so every caller and every existing pin (`ProfileSceneOptionsTests`,
  `TildeProductProfileTests`, the display-filter and H01 tests) passed
  unchanged: production is byte-identical by construction, not by
  re-checking. Three built-in digests fall out — production+Gemma
  (conservative everything), production+Qwen (tuned generation and
  decision, conservative interaction), the 9B preview (tuned everything) —
  and the split brain is closed as an explicit statement rather than a
  behaviour change: production with Qwen keeps the measured interaction
  until a live result promotes it, and the keyboard is told so on every
  line. The same request in the same app can no longer chain, reveal, or
  start on punctuation differently in two processes; the app's own wire
  check for punctuation boundaries reads the served policy too.
- **Fail:** The keyboard is one response behind the app after a launch
  (its bundle default applies until the first line), so a session's first
  event may carry no digest; that is recorded as absence, never as a
  guessed digest. The digest covers the three policies and the model
  identifier, not the helper build or model file hash — those live in the
  diagnostics and Lab asset snapshots. Nothing measured; this is the
  precondition for the fair 2×2 (Gemma/Qwen × conservative/tuned), which
  can now be registered with an honest arm identity per event.
- **Where:** `Sources/TildeCore/Runtime/TildeConfiguration.swift`,
  `TildeProductProfile.swift` (delegation), `GhostBrainWire.swift`
  (`configurationDigest`, `interaction`, `stamped(configuration:)`),
  `TextFreeOnlineEvent.configurationDigestSHA256`;
  `AppDelegate.effectiveConfiguration`, `GhostBrainServerHost.writeStamped`;
  `InlineGhostIME/GhostProvenance.swift` (`ServedConfiguration`);
  `LabOnlineExperimentEvent.configurationDigestSHA256` and the bridge;
  `docs/tilde-lab.md` "sixth rule".
- **Next:** Register the 2×2 generator-by-policy comparison on the
  repaired ledger; read the first day of quiet-rate-by-reason before
  touching any gate.

## 2026-09-02 — The flight recorder: every model opportunity now ends with a reason

- **Try:** Close the biggest hole the outside review named: the ledger
  only began when a ghost became visible, so Tilde could not say why it
  stayed quiet. Give every eligible opportunity (a model request at a
  word or punctuation boundary) a random id the keyboard mints; have the
  app echo it on every response line with a decision receipt — the
  `SuggestionDecisionReason` it reached, whether the model produced any
  text, model time, time to first stable word — and have the keyboard
  write exactly one text-free event per opportunity: shown, or silent
  with `guardReason`.
- **Learn:** One vocabulary covers the whole funnel without inventing
  anything: the app's pre-inference gates (runtime, paused, target lost,
  sensitive scene, the eight scene reasons, empty prompt), its
  post-inference verdicts (the cleaner's seven rejections, scene echo,
  unsupported fact, empty output, timeout, protocol error), and the
  keyboard's own two (superseded by typing with `deadlineMissed`, not at
  the growing edge). Raw values match the Lab's `LabDecisionReason` where
  they overlap, so live lines bridge untranslated and `online-report`
  already slices hidden, unavailable, deadline-missed, and failures by
  reason. `generated` separates "the model spoke and a policy hid it"
  from "the model had nothing" from "a gate stopped inference", which is
  the question Q11–Q13 could only answer in the Lab. The engine returns a
  `Decision` and the old `suggestion(...)` shape stays as a wrapper, so
  the streaming and stream-cut tests did not move.
- **Fail:** Nothing is measured yet; the first honest quiet-rate number
  needs a day of typing on the build that ships this. Dictionary lookups
  that find nothing are deliberately not opportunities (no model, no gate,
  one per keystroke), so the funnel explains model silence, not every
  silent keystroke. A partial that shows before the final carries no
  timings on the shown event. The keyboard's `not-at-growing-edge` and
  `superseded-by-typing` reasons are its own reading of the field, not the
  app's, and the interaction split brain is still unfixed.
- **Where:** `Sources/TildeCore/Policy/SuggestionDecisionReason.swift`,
  `TextFreeOnlineEvent.silent(...)`, `GhostBrainWire.swift` (request
  `opportunityID`, response receipt, `stamped`, `silence(reason:)`);
  `LlamaCompletionEngine.decide`; `GhostBrainServerHost.swift`;
  `GhostOutcomeLedger.noteOpportunityOpened/Ended`,
  `GhostInputController.openOpportunity/endOpenOpportunity`;
  `LabProductionEventBridge.swift`; `docs/tilde-lab.md` "fifth rule".
- **Next:** Install, type for a day, run `tilde-lab online-report
  --instrument`, and read the quiet rate by reason before touching any
  gate. Then the profile split with one configuration digest per request.

## 2026-09-02 — Paired same-day anchor: the campaign gates buy precision with silence, not value

- **Try:** Rerun the simulated typist on the same 240 scenarios, five
  personas, and Luna decision brain as the morning run, this time pinned
  to the Q13 campaign-nominated arm (identical generation and filters
  plus the Lab confidence gate at 0.475 mean token probability and the
  extended ordinary-silence gate), so the live-stack number has a
  same-day paired anchor instead of a cross-day one.
- **Learn:** A tie on the metric that matters and a clear trade underneath
  it. Retained-character potential: live 33.9% vs campaign 33.8%. Accepts:
  27.1% vs 29.0%. Wrong-when-shown: 44.9% vs 42.2%. Silent moments: 267
  vs 625 — the two gates more than double how often the writer sees
  nothing, and displays fall 2,950 → 2,808, for 2.7 points less wrong
  and no retained value. Per persona the campaign arm is flatter
  (29.1–35.3% vs 30.6–36.9%). Correction characters ran 405 vs 178,
  opposite to what a "more precise" arm should produce, which reads as
  the confidence gate keeping the longer, riskier accepts. Silence has a
  cost this instrument cannot price; on what it can see, the live stack
  without either gate is not worse.
- **Fail:** Discovery-grade on an uncalibrated simulator, permanently
  fenced. The morning run lost 25 prose-drafter sessions to one skipped
  batch; this run lost none, so the pair is not perfectly matched. A
  single seed each; no error bars. Both arms use the same prompt, so
  nothing here says anything about context quality, and the simulator
  still cannot see the keyboard-side preview behaviors.
- **Where:** owner-local `Tilde Lab/SimulatedTypist/2026-09-02-luna-preview9b/reports/`
  (two aggregate-only reports, arm files, run.sh).
- **Next:** Wrong-when-shown near 45% is the number to attack, and this
  pair says another threshold is not the way: it should be a display-policy
  or context campaign aimed at the chronic wrong categories, read on the
  repaired live ledger once the opportunity receipt records silent
  opportunities too.

## 2026-09-02 — Make the ruler honest: four live-ledger bugs fixed before the next experiment

- **Try:** An outside review of the whole path (input method → socket →
  app → model → Screen Memory → Personal History → outcome ledger → Lab)
  named four measurement bugs. All four checked out in the code, so they
  were fixed together, with fixtures, before any further experiment is
  read off the live ledger: (1) the ledger derived `register` from the
  host bundle while the app served a Screen-Memory chat reply in a
  browser as `chat`; (2) `candidateSourceBucket` was always `unknown`, so
  dictionary suffixes and model phrases shared one number; (3)
  `opportunityCharacters` was the bounded-context length at each show, so
  a long document counted its whole body once per ghost; (4) production's
  `TextFreeOnlineEvent` and the Lab's `LabOnlineExperimentEvent` were two
  definitions of the v3 event, and live lines were decoded straight into
  the Lab's.
- **Learn:** The fix is a receipt, not a recalculation. Every completion
  response line now carries the register the generator composed with and
  the served candidate's source (`GhostBrainResponse.register` / `.source`,
  optional on the wire so a pre-receipt peer still works); the keyboard
  records exactly that on the event, and the dictionary path names itself.
  `OpportunityCharacterMeter` counts typed and accepted characters once
  between ghosts: the deterministic fixture that used to sum ten ghosts in
  a 2,000-character document to 20,000 now sums to the 50 characters
  authored. `TextFreeOnlineEvent.allowedKeys` plus a strict
  `decodeProductionLine` make the production type the one definition of a
  live event; `ingest-events --instrument` decodes through it and bridges
  field by field with no defaulting, refusing a Lab-only key by name, and
  a parity test pins the bridge to the Lab decoder. The `unknown-legacy`
  source bucket exists only for lines written before today.
- **Fail:** Nothing here is a result; it is the precondition for one. The
  ledger is now inconsistent across the cut: events before this build carry
  the host-bundle register, `unknown` source, and the context-length
  denominator, so register, source, and per-1,000-character slices must be
  cut at the build that ships this (retention and outcome fields are
  comparable across it). Silent opportunities — no ghost shown because of
  a gate, silence, timeout, or a superseded request — are still not
  recorded at all; that is the opportunity-id and decision-receipt work,
  registered next. The interaction profile split brain (the production
  keyboard reads chaining, reveal, and punctuation from its bundle profile
  while the app serves Qwen under the 9B completion policy) is confirmed
  and unfixed.
- **Where:** `Sources/TildeCore/Policy/TextFreeOnlineEvent.swift`,
  `OpportunityCharacterMeter.swift`, `LiveOnlineOpportunity.swift`;
  `Sources/TildeCore/Engine/GhostBrainWire.swift`;
  `Sources/TildeApp/App/GhostBrainServerHost.swift`;
  `Sources/InlineGhostIME/GhostProvenance.swift`, `GhostOutcomeLedger.swift`,
  `GhostInputController.swift`, `GhostBrainClient.swift`;
  `Sources/TildeLabKit/Models/LabProductionEventBridge.swift`;
  `docs/tilde-lab.md` § four rules of the live ledger.
- **Next:** Ship it to the daily driver, then the opportunity id and
  decision receipt so silent opportunities end with a terminal reason;
  then split `TildeProductProfile` into build identity, generator,
  decision policy, and interaction policy with one digest per request.

## 2026-09-02 — Luna judges the live 9B preview stack: 33.9% simulated retained value

- **Try:** Point the simulated typist at exactly the arm the live 9B
  preview generates and filters with (Qwen 9B, temperature 0.10, 12
  tokens, cap 3/42, echo floor 3 words / 24 chars, names-and-numbers
  grounding, no Lab confidence gate, extended silence gate off) — the
  model file byte-identical to the preview's, the preview's own helper —
  over the full replying-v2 speak-expected set (240 scenarios × 5
  personas), with Luna deciding (batch 25, 12 workers, 5 skips allowed).
  Heuristic and Luna smoke runs first; the full run took 26 minutes.
- **Learn:** Pooled over 2,950 displays: retained-character potential
  33.9% (9,983 / 29,483), accepts 27.1% (word-only 3.1%), type-through
  20.2%, dismiss 52.8%, wrong-when-shown 44.9%, 178 correction
  characters. Per persona, retained value 30.6–36.9% and accepts
  25.1–29.0%, so the live stack sits at or slightly above the 2026-08-30
  campaign-arm staircase top (30.5% retained, 26.9% accepts) on the same
  instrument, without the campaign's confidence gate and silence gate.
  Wrong-when-shown stays uniform across personas (43.8–46.2%), the same
  generator-side shape the 2026-08-29 run showed; type-through spreads
  more (15.7–25.3%), highest for the email writer. The run also
  establishes a repeatable owner-local harness: one run.sh, one arm file
  per configuration, one report per run, so the campaign arm can be
  rerun on today's code with one command.
- **Fail:** One Luna batch failed after its retries and was skipped,
  abandoning 25 deliberate-prose-drafter sessions (50 moments); that
  persona covers 215 scenarios, not 240, and the pooled number is over a
  sample smaller than the suite it names. The staircase comparison is
  across runs on different days with different scenario counts, not a
  paired arm, and the simulator is still uncalibrated out of sample —
  discovery-grade, permanently fenced, not a promotion signal. The
  simulator has no keyboard, so the chained accept, punctuation
  boundary, Electron reveal floor, window title, and anchored gate
  shipped this week are invisible to it; those remain outcome-ledger
  questions. Wrong-when-shown near 45% on this suite is the number that
  has not moved since 2026-08-29.
- **Where:** owner-local `Tilde Lab/SimulatedTypist/2026-09-02-luna-preview9b/`
  (arm files, run.sh, aggregate-only reports); decision adapter and
  reports stay out of git per the partnership rules.
- **Next:** Rerun the `q13-cap-3-campaign` arm through the same harness for
  a same-day paired anchor, then a fresh-week out-of-sample scoring of
  persona v2 against live moments before the simulator screens anything.

## 2026-09-02 — Shorter Electron reveal floor and punctuation boundaries, preview only

- **Try:** In the 9B preview, drop the Chromium/Electron reveal floor from
  200/120 ms to 120/80 ms, and let sentence and clause punctuation start a
  phrase request (the keyboard re-adds the leading space the wire strips,
  so accepting inserts it and a typed space consumes it).
- **Learn:** Both are the mechanisms the audit named as the largest fixed
  delay and the dead zone in the owner's daily apps; the chained accept had
  already run at the shorter floor without caret jitter, which is the only
  evidence behind the new value. The wire now accepts punctuation-terminated
  context only when the running profile allows it.
- **Fail:** No measurement yet. Caret jitter in an Electron host is the kill
  signal for the floor; a rise in dismissed or ignored ghosts right after
  punctuation is the kill signal for the boundary. Neither is registered as
  an experiment; both are owner dogfood on an isolated identity.
- **Where:** PR #463; `Sources/TildeCore/Policy/SuggestionRevealDelayPolicy.swift`
  (`CalmDelays.preview`); `TildeProductProfile.requestsAfterPunctuation`;
  `Sources/InlineGhostIME/GhostInputController.swift`.
- **Next:** Read the outcome ledger's post-punctuation slice after a few days
  of typing, and watch for caret jitter before either value leaves the preview.

## 2026-09-02 — The chained accept dies in Electron for two unrelated reasons

- **Try:** After the owner reported Tab-Tab-Tab working in Notes but dying in
  Claude Desktop, read the diagnostics and outcome ledger for the failing
  windows instead of guessing.
- **Learn:** Two separate mechanisms, found in order. First, the non-actionable
  gate: with the assistant's last message as a declarative incoming turn, the
  gate silenced every chained request whose sentence did not open with one of
  twelve cue words (eight suppressions in a row at 01:10:44Z), and after the
  sentence rule was added it still fired whenever an accepted ghost ended a
  sentence, because the next request was judged on an empty one. The paragraph
  rule (stand down once the current paragraph holds three or more words) fixed
  that. Second, the host: after an accept the chained request produced no
  request at all. Electron reports the caret tens of milliseconds late after
  `insertText`, so a request that read the field immediately saw the
  pre-insert caret, judged the just-inserted ghost as trailing text, and bailed
  at the growing-edge check. Keystroke requests never hit this because the next
  key arrives after the host has caught up. A 90 ms settle before the read in
  calm hosts fixed it, confirmed live by the owner. A third, smaller one: a
  fast second Tab landed before the chained ghost was visible and fell through
  to the composer, moving focus; a Tab that lands while a chained request is
  pending is now held.
- **Fail:** The first two builds of the chain shipped to the owner without
  catching either mechanism; the second was only findable because the keyboard
  did not log why a schedule bailed, which it now does (reason codes only,
  `chained-accept` OSLog category). Acceptance and retention for chained
  ghosts are recorded but not yet compared against opening ghosts.
- **Where:** PR #462 (four commits); `SceneSuggestionPolicy.currentParagraph`,
  `GhostInputController.chainedCalmSettleNanoseconds`,
  `awaitingChainedGhost()`.
- **Next:** Compare accepted-word and accepted-all against typed-through and
  ignored for chained versus opening ghosts once the ledger has a few days.

## 2026-09-02 — Chained accept: complete the sentence without touching the cap

- **Try:** In the 9B preview, request the next continuation the moment a ghost
  is fully consumed by Tab or the whole-accept key, so a sentence can be
  completed Tab by Tab at the measured three-word precision; the whole-accept
  key now appends the separator the way a word accept already did.
- **Learn:** The reward for a correct ghost used to be silence: accepting its
  last word left the caret at a boundary with nothing scheduled until the next
  keystroke, and typing through a ghost issued no request either. The chain
  runs through the ordinary schedule path (reveal delay, activation checks,
  ticket rules), so it inherits every host guard. Q13's kill rule on longer
  visible windows is untouched by construction.
- **Fail:** Worked in Notes on the first build and died in Claude Desktop; see
  the entry above for why. No acceptance or retention comparison yet.
- **Where:** PR #462; `TildeProductProfile.chainsCompletionAfterAccept`;
  `InlineSuggestionState.acceptAll(current:appendsSeparator:)`.
- **Next:** The ledger comparison, then decide whether the chain is a
  candidate for a registered interaction experiment.

## 2026-09-01 — Exact screen text, anchored gate, window title: preview trials

- **Try:** Three owner-directed changes gated to the 9B preview profile: ask
  for Accessibility permission (once at launch, and from a menu line) so the
  exact-text reader actually runs; read the non-actionable gate's reply cue
  off the current sentence instead of the head of the 3,000-character field;
  carry the source window's title into the scene and open the Conversation
  block with a JSON-quoted, scrubbed `{"window": ...}` line.
- **Learn:** The Accessibility path was tried before OCR on every window
  capture and had never once run, because nothing asked for the permission;
  after the grant, focused-window reads switched to exact text with OCR
  skipped, at about the same duration as a window OCR. Live, the
  non-actionable gate had silenced 29 of 47 suppressed requests in the owner's
  chat composers that day. The window title flows through the existing
  snapshot bridge and costs nothing at the cache: it is stable per window.
- **Fail:** None of the three is a registered experiment. Production Gemma is
  byte-identical and pinned by `ProfileSceneOptionsTests`; promotion of the
  gate and the title needs a display-policy and a context campaign. Lab replay
  deliberately does not carry the new gate option, because adding a field to
  the judgment configuration would change encoded manifest digests. Full-
  display captures (the source of reference snippets) still never consult
  Accessibility.
- **Where:** PR #461 (commit 296a84af); `AccessibilityPermission.swift`;
  `SceneSuggestionPolicy.Options.replyCueAnchoredToCurrentSentence`;
  `ScreenScene.Scene.windowTitle`; `RawContinuationPrompt.windowLine(for:)`.
- **Next:** Register the gate change as a display-policy question on the Q12
  cache before it goes anywhere near production.

## 2026-09-01 — First live numbers for the speed cuts, below the verdict floor

- **Try:** Install the rebuilt 9B preview, quit the two other engines so the
  GPU was uncontended, and read `latency_report.py` against the same log the
  old build had written into.
- **Learn:** Old build history versus new builds on 91 completions: model total
  203/381/518 → 122/249/280 ms (p50/p95/p99); first stable word 89/280/443 →
  82/219/227; socket request total 125/349/454 → 99/241/260; handshake
  6/9/10 → 0/0/4. The stream cut fired on 69 of 91 completions. The shape held
  as the sample grew from 43 to 91.
- **Fail:** Directional only: below the 200-completion floor, the old column
  pools days of mixed load while the new one had the GPU to itself, and
  nothing here measures whether the ghosts were useful. The fresh preview
  build also started a 5.6 GB model download on first launch because the
  builder seeded the pre-#460 model directory; fixed in the builder.
- **Where:** PR #461; `script/build_preview_9b.sh`;
  [`docs/model-lessons.md`](../model-lessons.md) 2026-09-02 entry.
- **Next:** Rerun the report at 200 completions and record it as the first live
  speed result for the 9B path.

## 2026-09-01 — Platform audit: the wins were already built or already measured

- **Try:** Five read-only audits of the production request path, the policy
  layer, the two context sources, the helper runtime, and the experiment
  record, then one synthesis ranking quality and speed levers against the
  Ledger's own evidence.
- **Learn:** Most of what would move quality was either a supported result that
  had never reached the default model (echo-24, grounding, the Q11 gate) or a
  path that existed and was never enabled (Accessibility). Most of what would
  move speed was fixed cost around a 91 ms model, not decode. The helper
  already exposes draftless n-gram speculation. The bundled Ledger JSON stops
  at Q09 and carries no entry for Q11–Q13.
- **Fail:** A read, not a result. It moved no queue and unlocked no stage.
- **Where:** [`platform-audit-2026-09-01.md`](platform-audit-2026-09-01.md).
- **Next:** The engineering entries above; the causal queue is unchanged.

## 2026-09-01 — Four output-identical speed changes, ahead of any live number

- **Try:** Audit the production request path end to end (IME, socket,
  engine, helper launch, prompt composer) for fixed costs that a fast
  generator pays on every word, then ship the four that change no visible
  text: cut the helper stream once the display cap has settled the visible
  text; remember peer code-signing identities per live process instance
  instead of resolving two per typed word on each side of the socket;
  prewarm the frontmost app's register scaffold into the helper's slot and
  quantize the context window start so a long field stops invalidating
  the prompt prefix every keystroke; hash the installed model once per
  process instead of on every helper restart.
- **Learn:** Gemma's 91 ms p50 is mostly not the model. The largest fixed
  costs sat around it: the per-word signature handshake (budgeted at
  250 ms p99 on its own), a 200 ms reveal floor in Chromium hosts, and
  the Qwen profile decoding 12 tokens for a 3-word ghost. The stream cut
  needs no guess at a token budget because the cleaner already knows the
  cap has bitten; parity holds because the final pass runs on the same
  capped text, with one deliberate exception: a rejection that depended
  only on text past the cap used to silence a suggestion for a reason the
  writer could never see, and no longer does.
- **Fail:** No number yet. The Qwen 9B live tail (416 ms p99 on 148
  completions, over the 400 ms budget) is the thing this is meant to move
  and it has not been re-measured; the reveal-floor change is deliberately
  not included because it needs the real-host matrix, not a parity test.
  The structural proof lane rejects the branch on net shipped LOC (+548)
  because it adds two small runtime types; the plain pre-merge lane passes.
- **Where:** branch `claude/tilde-autocomplete-strategy-c88fd9`;
  `Sources/TildeApp/Runtime/LlamaCompletionEngine.swift`,
  `Sources/TildeCore/Engine/CompletionOutputCleaner.swift`,
  `Sources/TildeCore/Runtime/ProcessPeerIdentityCache.swift`,
  `Sources/TildeApp/Runtime/ScaffoldPrewarmer.swift`,
  `Sources/TildeApp/Runtime/ModelManager.swift`;
  `script/latency_report.py` now reports first-token and first-partial.
- **Next:** Dogfood the rebuilt 9B preview past 200 completions and read
  `llama-completion-timing` p50/p95/p99 and `ghost-handshake-timing`
  against the 148-completion snapshot before treating any of this as a
  speed result.

## 2026-08-30 — The Q12 nomination block was the wrong exam, not lost credit

- **Try:** Audit why campaign q12b reads arm-aggregate Net Keystrokes
  Saved 11.2% → 19.8% with useful displays 473 → 765 while
  `compare --paired-bootstrap` reports Δ utility 0.00 [0.00, 0.00] and
  `nominate` refuses, by reading the scoring and paired code and
  recomputing both quantities from the read-only campaign reports.
- **Learn:** The Q12 record's guess was wrong and the truth is simpler.
  Both views read one keystroke ledger: the arm aggregate's
  `netKeystrokeSavingsRate` and the comparator's `deltaOracleNetKSS` are
  the same per-case field, and that difference does move (+8.63 points,
  95% CI [6.71, 10.60], P(>0)=1.00, reproducing 3053/27222 → 5403/27222
  exactly). "Δ utility" is a different quantity — the latency-gated
  expected-utility proxy — and it scores a display only when that
  display's first token beats the 400 ms stable-word deadline. In this
  8×2-worker throughput run, registered quality-only with no latency
  claims, exactly 1 of 1,800 paired observations clears 400 ms, and it is
  the same unwanted case in all three arms, so expected utility is the
  identical constant −8.0817 ms/1,000 chars everywhere and every one of
  600 roots ties. Exact-path-only keystroke credit is documented and
  applied identically in both paths, so it is by design, not the bug.
  Fixed the real defect: display-policy campaigns were registered on a
  metric their class cannot move by construction. `bad-when-shown` is now
  a registrable primary metric, oriented so positive means better, with a
  class-appropriate protected-slice guard, and it is the display-policy
  default; `compare` now prints the registered metric first.
- **Fail:** This does not unblock q12b. That campaign registered
  expected-utility before the run, and its candidate reports also carry
  `bad-suggestion-gate` and `latency-gate` hard-gate failures (9.4% bad
  on the completed set, p95 far past 1,000 ms), so its decision would
  stay `reject` under any primary metric. Q12's nominations remain
  governed by its own registered rules; a paired promotion needs a newly
  registered campaign. The Q12 record's "Honest nuances" claim of a
  credit divergence between the two views was mistaken and is corrected
  in place.
- **Where:** [`Q12`](../experiments/Q12-scene-echo-grounding.md);
  `Sources/TildeLabKit/Scoring/LabPairedComparison.swift`;
  [`docs/tilde-lab.md`](../tilde-lab.md) registered-primary-metric and
  keystroke-accounting sections; branch
  `claude/paired-utility-credit-audit`.
- **Next:** Register the Q12 validation campaign on `bad-when-shown` with
  a suite and runtime whose hard gates can actually pass.

## 2026-08-30 — Cross-instrument staircase: the tuned stack quadruples simulated value

- **Try:** Rerun the persona simulator with the Q12-nominated arm on both
  generators via the new --arm-file (Luna judging, 16 workers), with an
  untuned anchor, to corroborate the campaign result on a second
  instrument; wire the same tuned arm into the isolated 9B preview for
  live owner trial.
- **Learn:** The corroboration is emphatic and staircase-shaped. Qwen 9B
  simulated retained value: 7.5% (old sim defaults, cap 8) → 17.9%
  (cap 3 + confidence) → 30.5% (plus echo-24 and grounding), with accepts
  5.1%→26.9%; tuned E2B reached 7.3% (junk halved to 31%) — the filters
  lift the small model to untuned-Qwen value, and unlock 4x on Qwen,
  whose verbatim fact-carrying completions were exactly what the old echo
  floor executed. The cap-3-beats-cap-8 result reproduced independently
  on this instrument. The tuned preview is installed and serving the
  owner live (first ~138 real requests, p50 ~364 ms end-to-end).
- **Fail:** Three honest dents. The "anchor" run was a config mismatch
  (campaign control arm, not the prior sim baseline), so it became an
  accidental cap experiment rather than a replication — logged as a
  design slip that produced a useful staircase. The Grok judge column is
  postponed: batch mode trips Cursor's loop detector (batch-5 probe: 6/10
  fail), and single-moment mode exceeds the engine's fixed 20s external
  deadline — a configurable --decision-timeout is the missing feature.
  Parallel simulator processes fight over the model-server port and one
  dies; serial execution is the rule until ports are per-run. All sim
  numbers remain uncalibrated and fenced; the live preview is an isolated
  identity, not a promotion.
- **Where:** matrix reports (owner-local scratch); PRs #449/#450/#451;
  [Q12](../experiments/Q12-scene-echo-grounding.md) follow-up notes the
  preview wiring; wrong-rate attack workflow running in a peer session.
- **Next:** Owner's live verdict on the tuned preview, protected
  validation for the Q12 candidates, and a --decision-timeout flag so the
  Grok column can complete.

## 2026-08-30 — Q12's nominated filters go live in the isolated 9B preview

- **Try:** Take Q12's two nominated display-policy settings — scene-echo
  minimum characters 10 → 24 (word floor unchanged) and names-and-numbers
  factual grounding on — out of the Lab judge and into the live completion
  path for `TildeProductProfile.preview9B` only, routed through
  profile-computed properties beside `completionTemperature` and
  `maximumVisibleWords`, so the owner can dogfood the arm the campaign
  measured instead of only reading its numbers.
- **Learn:** The product had a scene-echo rejection
  (`TildeCore.SceneEchoPolicy`, applied twice in `LlamaCompletionEngine` —
  once on the final, once on every streamed partial) but no factual filter
  at all; grounding existed only inside `LabOutputJudge`. Rather than write
  a second copy, the rule moved down into
  `TildeCore.FactualGroundingPolicy` and the judge now calls it, which is
  what makes "the preview runs the nominated arm" a checkable claim rather
  than a hopeful one — a parity suite over a shared fixture set fails if the
  two ever disagree. Applying grounding to the streamed partial as well as
  the final mattered: the partial is the text the writer actually sees
  first, so a filter that only judged the final would have shown the
  invented number and then withdrawn it.
- **Fail:** No live evidence yet — this is wiring, not a result, and an
  isolated preview is explicitly not promotion. The settings remain frozen
  validation candidates selected on the development partition; production,
  the 26B preview, and the Model Preview daily driver are byte-identical in
  behavior and pinned there by regression assertions. Whatever the preview
  produces in use is dogfood that must clear the three-judges rule, and it
  cannot substitute for the protected validation path Q12 still owes.
- **Where:** [`Q12`](../experiments/Q12-scene-echo-grounding.md) § Follow-up;
  `Sources/TildeCore/Suggestions/FactualGroundingPolicy.swift`;
  `Sources/TildeCore/Suggestions/SceneEchoPolicy.swift`;
  `Sources/TildeCore/Runtime/TildeProductProfile.swift`;
  `Sources/TildeApp/Runtime/LlamaCompletionEngine.swift`.
- **Next:** Dogfood the 9B preview and see whether the recovered short
  fact-carrying displays feel useful in real typing, or merely more frequent.

## 2026-08-29 — First full-scale simulated persona run lands in 38 minutes

- **Try:** Run the simulated typist over the full replying-v2 speak-expected
  set (240 qualifying scenarios × 5 personas, ~5,000 displays) with Luna as
  the external decision brain — 12 concurrent workers, batch size 25 —
  after the 16-worker probe passed clean and two full-throttle attempts
  taught their lessons.
- **Learn:** Wrong-when-shown is strikingly uniform across personas
  (60.0–61.7%) while acceptance varies persona-to-persona (4.4–6.7%) —
  suggestion quality failure is generator/policy-side, not
  audience-dependent, which is consistent with the mining sweep's chronic
  list. Simulated acceptance rates bracket the owner's live 7.7%.
  Operational ceilings measured today: Luna holds 25-moment batches and 12
  concurrent calls with hardened retries; Grok's loop detector rejects
  large repetitive batches and its lane was benched pending an engine
  skip-a-failed-batch mode; 16 concurrent calls per provider is over the
  reliability line for long runs.
- **Fail:** Grok's second-opinion column is missing, so no inter-brain
  agreement map exists at this scale yet. The abort-on-one-bad-batch
  failure semantics killed two full runs; a counted skip mode (no silent
  caps — dropped batches must be reported) is the needed engine change.
  All numbers remain discovery-grade: uncalibrated personas, legacy suite,
  permanently fenced.
- **Where:** issue #437; report in owner-local scratch state; engine
  concurrency from PR #445; Q11 earlier today for the campaign-side result.
- **Next:** Add the counted skip-failed-batch mode, rerun with Grok, and
  score inter-brain agreement before any screening use.

## 2026-08-30 — The simulated typist can run the arm a campaign nominated

- **Try:** `simulate-typist` built its own fixed baseline arm internally, so
  the only configuration it could ever explore was the one compiled into it —
  a campaign that nominated custom judgment settings (Q12's scene-echo floor
  and factual-grounding mode) had no way to be simulated. Add
  `--arm-file /absolute/arm.json`: one campaign-manifest arm object, decoded
  by the same `Codable` type and validated by the same check `validate` runs,
  replacing the built-in baseline for that run.
- **Learn:** The engine already routed its baseline arm the way a campaign
  run routes its own — prompt configuration into the composer, generation
  configuration into the request, whole arm into the display judge — so the
  arm file needed no new plumbing, only a loader and a refusal path. That is
  worth writing down: the reason a nominated arm behaves in the simulator
  the way it behaves in a campaign is that there is one routing, not two, and
  the stubbed scene-echo-boundary test pins it — the same candidate is
  suppressed under the default floor and shown under a widened one, decided
  by the file rather than by the engine. Validation at load, before any model
  starts, is what keeps a typo from becoming a report.
- **Fail:** Infrastructure only — no result, no Q12 run, and an arm file
  changes nothing about the fence: a simulated report is still discovery-grade
  and still cannot enter a comparison. The simulator also still skips the
  pre-inference scene gates a campaign run applies before generating, so an
  arm's gate-widening settings are not exercised here; that gap predates this
  change and was deliberately left alone.
- **Where:** issue #437; `Sources/TildeLabKit/Simulation/LabSimulatedTypistArmFile.swift`;
  `Sources/TildeLabCLI/SimulatedTypistCommand.swift`;
  [`docs/tilde-lab.md`](../tilde-lab.md) § Simulated typist.
- **Next:** Run Q12's nominated arm through the simulator and see whether its
  judgment settings move retained-character potential at all.

## 2026-08-30 — One flaky batch may no longer cost a whole simulated run

- **Try:** Two full-scale simulated-typist runs died overnight because a
  single decision batch failed after the external policy's own retries and
  aborted everything behind it, so add `--skip-failed-batches N`
  (0...50, default 0, external-command policy only): that many failed
  batches abandon the persona/scenario sessions they held and the run
  continues. While in the same file, give the simulated report the
  generation model identity, revision, and model/helper digests every
  other Lab report already carries.
- **Learn:** Surviving a failure is easy; surviving it *without* quietly
  changing the number is the work. Three rules did it. An abandoned
  session is dropped whole rather than zero-filled, because a session
  whose batch failed is not a writer who ignored or dismissed a ghost and
  must never aggregate like one. The failure verdict is taken in batch
  order after the round joins, never in completion order, so which batches
  a run skips is a property of the policy's answers rather than of the
  machine's scheduling — which is also what let a failed batch stop
  cancelling the siblings in flight beside it while skips remain. And the
  loss is stated everywhere a reader looks: allowance, skipped batches,
  abandoned sessions, abandoned moments, per-persona abandoned scenarios,
  cross-validated against each other, plus a limitation sentence and a
  loud CLI block. A cap you cannot see is worse than an abort. The
  provenance gap was the same lesson in miniature: the report pinned the
  suite digest but not the model, so a Gemma run and a Qwen run were
  indistinguishable once the files left the machine.
- **Fail:** Infrastructure only — no result, no LLM policy, no
  calibration, and nothing here makes a simulated number any less fenced.
  A skipped run is a smaller sample by construction, so a report with
  skips is weaker evidence than one without, and 50 is a guess at the
  point where a broken backend should just fail the run rather than a
  measured one. The two lost runs were not re-run here.
- **Where:** issue #437; `Sources/TildeLabKit/Simulation/`;
  `Sources/TildeLabCLI/SimulatedTypistCommand.swift`;
  [`docs/tilde-lab.md`](../tilde-lab.md) § Simulated typist.
- **Next:** Re-launch the overnight run behind a real cheap-model policy
  and see whether a bounded allowance is enough to finish one.

## 2026-08-29 — Q11 cannot be replayed from cache; it needs fresh inference

- **Try:** Attempt to execute the registered Q11 extended ordinary-silence
  gate comparison without loading a model, by reusing the Q05/Q06 cached
  synthetic candidate replay path
  (`LabSyntheticCandidateCache` + `LabRiskCoverageAnalyzer.completeSyntheticReplay`)
  against Q11's registered control — the exact arm Q08 ran on the full
  certified V2 development suite.
- **Learn:** The replay path is real and would honour the flag — the
  analyzer applies `SceneSuggestionPolicy.suppressionReason` with the
  arm's own `sceneSuppressionOptions` before it ever consults the cache,
  which also confirms the gate is a pre-generation, candidate-independent
  decision and therefore perfectly paired. But no cache can serve Q11's
  registered control. Q08 was pre-registered to run with `--no-cache` and
  left no candidate cache at all; the only substantial caches on the
  machine are Q06's (1,059 entries, 353 scenarios, `cachePrompt` on, a
  505-root file suite) and the factorial-v4 sweep's (10,176 entries, 424
  scenarios). Q11's control differs from both in generation identity
  (`cachePrompt` off), scenario coverage (600 selected roots), and
  selected-suite digest, so every cache key misses and the replay would
  fail closed on suite fingerprint before the first lookup.
- **Fail:** Q11 was not run. There is no cache-only or helper-free run
  mode: `tilde-lab run` is the only producer of v6 reports and always
  starts the llama-server pool, so even a warm cache loads the model.
  Running the registered protocol means ~40,704 fresh generations across
  two arms on a machine the owner is actively using, which the current
  authorization forbids. No campaign was created, no `--resume` was used,
  no inference was started, and no production default was touched.
- **Where:** [`Q11`](../experiments/Q11-ordinary-silence-gate.md) (still
  REGISTERED, Result section untouched); PR #444.
- **Next:** Decide whether Q11 runs as registered on an idle machine, or
  whether its registration is amended before any run to a cache-backed
  control — never after seeing a number.

## 2026-08-29 — Q11 run: the silence gate clears its registered bar

- **Try:** Execute the registered Q11 campaign — Q08's exact Qwen arm with
  and without the extended ordinary-silence gate, 3,600 paired evaluations,
  8×2 workers on AC, seeds 17/41/73, repetitions 1 (declared pre-run).
- **Learn:** Bad-when-shown fell 43.35% to 30.13% (−13.2pp against the 8pp
  target; every seed −12pp or better) with useful displays identical at
  473 and the sensitive slice untouched. The frozen-label prediction of
  ~30.03% matched measurement almost exactly. Parallel workers cut the
  wall clock from a projected four hours to seven minutes without touching
  a single label. Reviewed SUPPORTED as a development confirmation; the
  flag is a frozen validation candidate only.
- **Fail:** Net-keystrokes utility was flat (interval touching zero) — the
  suppressed displays were mostly typed through, and keystroke accounting
  cannot price interruption. The generic utility gate would not nominate
  this change; only the registered bad-when-shown rule does. The
  interruption-cost question is live-instrument work, not offline work.
  Also recorded: an instruction to run the control on production Gemma was
  wrong and was refused pre-run — the registration's Q08 anchor governs.
- **Where:** [Q11](../experiments/Q11-ordinary-silence-gate.md); campaign
  D4DFEA6A (owner-only local state); detectors from PR #438.
- **Next:** Register scene-echo precision + grounding as the next
  display-policy question; the silence flag waits for protected validation.

## 2026-08-29 — Batch shakedown catches a miscount on its first invocation

- **Try:** Run the full mega-run pipeline in miniature — 8 scenarios, 5
  personas, real local generation, an external frontier decision policy at
  batch size 10 — before trusting it with tens of thousands of moments.
- **Learn:** The harness's fail-closed count check worked on first contact:
  the model answered 11 decisions for 10 moments and the run refused the
  batch instead of mis-assigning decisions. Stating the exact expected count
  in the adapter prompt and re-verifying the count adapter-side before
  submission fixed it; the rerun completed 161 batched decisions cleanly in
  4.7 minutes with the report confirming zero raw text, zero network
  inference, and the simulated-decision-layer fence intact. The five
  personas produced plausibly distinct behavior (accepts 0–7.1%,
  type-through 63–86%).
- **Fail:** Machinery proof only — the suite was legacy replying-v1 and the
  personas are uncalibrated, so none of the quality numbers are findings.
  A second external adapter (Cursor backend) needed the same count
  hardening from birth.
- **Where:** GitHub issue #437; batch runner from PR #442; local decision
  adapters (owner-only).
- **Next:** The first full-scale two-brain persona run, chained behind Q11
  on the same idle-machine window.

## 2026-08-29 — Calibrate the simulated typist against 1,082 live moments

- **Try:** Run two frontier decision brains (Luna via Codex, Grok via
  Cursor, ten workers each) over every live text-free outcome moment and
  score them against the owner's actual behavior; then fix the persona
  from what the misses taught and rerun the missed slice with controls.
- **Learn:** Skips are trivially predictable (100% both brains); accepts
  are the signal. Luna 68.3% on accepts, Grok 47.6%, inter-brain
  agreement 98.4%. Every Luna miss sat in one cell — mid-word exact
  completions, the owner's signature accept, which the hand-written
  persona wrongly called an interruption. Two measured persona sentences
  (long dwell ends in acceptance; short exact mid-word completions are
  the favorite accept) took the missed cell from 2/28 to 28/28 with
  typed-through controls holding 15/15.
- **Fail:** The perfect post-fix score is in-sample — the fix was derived
  from the same moments — so it is calibration, not validation. The
  persona must hold on fresh out-of-sample typing before the simulator
  earns its registered graduation test (predicting the H01 winner ahead
  of the live result). The ignored control was thin (one eligible
  moment); nearly all mid-word ignores are sub-200ms flickers.
- **Where:** GitHub issues #437 and #443; local decision adapters and
  fleet aggregates (owner-only); batching runner in PR #442.
- **Next:** Score the frozen persona v2 on the next fresh week of live
  moments before any screening use.

## 2026-08-29 — Q11 registered: gate the three leaking silence subcategories

- **Try:** Pre-register the display-policy comparison for the extended
  ordinary-silence gate (built in PR #438) before its decisive run: 8pp
  bad-when-shown target, 99.5% useful retention, 1% per-category loss
  budget, paired identical generations, frozen provenance.
- **Learn:** The registration writes down the overfitting problem plainly:
  the detectors were developed against the same development categories, so
  the dev confirmation is expected to pass and can only nominate a frozen
  validation candidate, never promote.
- **Fail:** Not yet run. The campaign needs an idle machine, so it waits
  for a window when the owner is not typing.
- **Where:** [Q11](../experiments/Q11-ordinary-silence-gate.md); detectors
  in PR #438; evidence basis in the two entries below.
- **Next:** Run Q11 on the next idle window and review it before any
  scene-echo work begins.

## 2026-08-29 — Mine every campaign for chronic versus configuration failures

- **Try:** Read all 14 observation-bearing campaign databases (~468k
  scored observations) plus the 598 archived report files (~1.03M cases,
  including the Gemma era) read-only, and classify every category as
  chronic, configuration-sensitive, or healthy.
- **Learn:** Five intent failures are chronic across both model families
  and every sampling knob — acknowledge.delay, contradiction.latest-fact,
  commit.delivery, answer.location, correct.time — all one skill: tracking
  the newest fact. The three ordinary-silence subcategories are pinned at
  ~100% in all 17 arm cells. The largest untreated loss is over-suppression:
  scene-echo silences 100% of two legitimate reply categories for zero
  bad-display gain, and the injection gate blocks 100% of its legitimate
  test category. Grounding was the only display knob to move a pinned
  failure (91.7%→54.2%); the confidence filter is at its ceiling; length
  caps did nothing and the three-word cap worsened silence leakage.
  Sensitive-scene suppression is perfect in every era and arm.
- **Fail:** Discovery, not a registered result: seven truncated
  silence-only campaigns cannot be pooled with full-suite ones, and the
  Gemma/Qwen comparison is unpaired across eras. No queue or stage change
  from this sweep alone.
- **Where:** local campaign stores (owner-only); target list frozen in
  GitHub issue #443; Q11 registration above is the first consequence.
- **Next:** After Q11, register the scene-echo precision + grounding
  question — the mining sweep's top recommendation.

## 2026-08-30 — Q12 supported, Q13 rejected: the filters were the fix; the cap was not

- **Try:** Run the registered Q12 (scene-echo floor 10→24 crossed with
  names-and-numbers grounding) and, at the owner's direction, Q13 (visible
  cap 3 vs 8 on the winning arm), each as clean paired campaigns.
- **Learn:** Q12 confirmed the offline replay to ±1 display: useful 473→765
  (+62%) at unchanged bad displays from the echo retune alone, and 35
  wrongs removed free by grounding; bad-when-shown 30.2%→18.2%, net
  keystrokes saved 11%→20%. Both arms nominated as validation candidates.
  Q13 answered the cap question emphatically the other way: cap-8 halved
  useful (766→396), tripled bad-when-shown (18.1%→48.9%), and halved NKS —
  the 3-word cap is what keeps only the reliable head of each generation
  visible. First Q12 run was correctly flagged dirty-source-tree (an
  uncommitted registration) and preserved as non-promotable; the clean
  rerun matched it exactly.
- **Fail:** The generic paired-utility comparator scored Δ0.00 while arm
  aggregates doubled NKS — its keystroke-credit definition ignores
  recovered acceptable-alternative displays and needs its own
  investigation before anything leans on it. All results remain
  development-grade nominations; protected validation and live proof are
  still ahead.
- **Where:** [Q12](../experiments/Q12-scene-echo-grounding.md),
  [Q13](../experiments/Q13-visible-cap-3v8.md); campaigns 177E07E5 and
  2C57D9F3 (owner-local).
- **Next:** Protected validation for the echo-24-grounded candidate, and
  the comparator credit-definition audit as a small instrument question.

## 2026-08-30 — The floor's cause found: our own filters eat the facts

- **Try:** Re-judge Q11's 1,110 cached raw Qwen candidates offline under
  variant judgment configurations (no inference, Lab state read from a
  copy; replay reproduces the shipped report exactly) to decide whether
  the fact-free floor is model-side, prompt-side, or filter-side.
- **Learn:** The withholding story reverses: 66% of raw candidates
  already satisfy every required term and 75% carry a scene anchor. The
  scene-echo detector killed 304 candidates and every single one was a
  fact-carrier — its floor (3 words / 10 chars) sits exactly on the
  3-word display cap, so short correct verbatim answers are
  indistinguishable from echo. Offline: retuning echo to 10→24 characters
  alone yields +292 useful (+62%) with zero measured cost on any slice;
  adding names-and-numbers grounding removes 32 wrong for free; stacked,
  bad-when-shown falls 30.1%→18.1% and useful rises 473→765. A third
  mechanism: reply.commit.delivery loses its fact to the 3-word
  truncation (fact present in every wrong shown raw). Genuine model-side
  factlessness is only ~10% of opportunities (acknowledge.delay,
  contradiction.latest-fact raws carry no anchor). The visible-text form
  of "no fact, no ghost" is destructive (−56% useful); only the
  raw-candidate form is viable, scoped and sequenced after the filter
  fixes. Longer visible windows are not the fix (words 4–6 add 61–148
  wrong).
- **Fail:** Development-grade offline re-judgment of one arm on the dev
  suite; the ~60% persona-sim floor is a different instrument, so
  30.1%→18.1% is directional for it, not a substitution. Yesterday's
  "withholding, not forgetting" mechanism entry overstated the
  model-side share; this entry supersedes its emphasis.
- **Where:** rig in owner-local scratch; issues #447 (reframed) and #448
  (deprioritized); scene-echo thresholds in LabGenerationControls;
  detector in LabOutputJudge.
- **Next:** Register the two-factor display-policy experiment — scene-echo
  minimum characters 10→24 crossed with names-and-numbers grounding — as
  Q12, ahead of everything else in the queue.

## 2026-08-30 — Three-way model portrait: size loses again

- **Try:** Complete the fair same-judge persona comparison with Gemma 4
  26B A4B Q4_K_M alongside production Gemma E2B and Qwen 9B.
- **Learn:** The 26B came last: ~67% wrong-when-shown (vs ~61/60),
  accepts and retained value at or below the tiny production model.
  Third independent confirmation that parameter count does not predict
  quality in this stack (ledger `model-size-and-quantization` called it
  months ago). Qwen 9B remains the only generator materially above
  production, and active-parameter count (~4B in the MoE) tracks the
  outcome better than total size.
- **Fail:** Registered prediction missed again (called it between E2B and
  9B; it landed below E2B) — 1-for-6 on model predictions across the
  night. Discovery-grade, uncalibrated personas, fenced.
- **Where:** owner-local simulated reports; fair-rerun entry above for
  method; prompt/filter deep-dive running as the follow-up.
- **Next:** The generator-side fix hunt moves to the prompt scaffold and
  filter pipeline, which would lift every model including the shippable
  small one.

## 2026-08-30 — The shared floor autopsy: withholding, not forgetting

- **Try:** Cross-examine Q11's fresh Qwen per-case labels (1,800
  silence-gate-off cases) against 71 config-matched Gemma v4 reports
  (~78k shown cases, same certified suite) to pinpoint what the two
  models' chronic failures share, signature by signature.
- **Learn:** The floor is deterministic, not stochastic: per scenario the
  outcome is uniformly all-wrong or all-useful across every seed,
  temperature, and sampler ever tried — an argmax property, which is why
  the entire sampler-sweep era moved nothing. Both models share three
  signatures with matching proportions: fluent continuations carrying no
  fact at all (off-path from word 1; the largest bucket, and the same
  mechanism as the ordinary-silence over-triggering), correct first word
  then a generic swerve at the entity slot (89–95% of commit.delivery
  failures in BOTH models), and genuine stale-fact import confined almost
  entirely to reply.correct.time. The "loses the newest fact" framing was
  mostly wrong — the shared disease is base-model generic-continuation
  bias: the required entity is a low-prior token and pretraining prefers
  the safe filler even when the fact is present in the prompt (the
  fact-anchor prompt arms left all five categories at 100% bad while only
  moving exactMatchAt1). Scale only changes which categories the fact
  happens to win; the objective is the disease.
- **Fail:** requiredTermsSatisfied is necessary-not-sufficient (false on
  most useful three-word prefixes too), so it can gate but never score.
  The mechanism ranking is offline and interpretive; no registered
  experiment has yet tested the implied interventions.
- **Where:** Q11 campaign store and Runs archive (owner-only, aggregate
  analysis); intervention candidates filed as GitHub issues; earlier
  chronic-failure sweep entry below for the category-level view.
- **Next:** Register the required-term-aware quiet gate ("no fact, no
  ghost") as the display-policy question after scene-echo precision, and
  hold entity-slot constrained decoding behind it.

## 2026-08-30 — Fair rerun: the judge bug hid Qwen's real advantage

- **Try:** After discovering that a persona-brief rule ("dismissed twice =
  stopped reading") cascaded against Qwen's longer suggestion style, remove
  the rule and rerun both generators with byte-identical judges over the
  same 240 scenarios and five personas.
- **Learn:** Three results. (1) The ~60% wrong-when-shown floor is
  model-independent for the third time — it survived the judge fix too.
  (2) The rigged run's verdict inverted: judged fairly, Qwen delivers
  roughly 2–3x the retained-character value (persona range 6.1–10.2% vs
  Gemma's 2.5–4.4%), with 2.5x longer accepted spans — but pays a ~25%
  correction tax on accepted characters, draws ~5x the active dismissals,
  and surfaces half the moments. Quieter, richer, more annoying when
  wrong, and still slower to generate. (3) Absolute simulated rates moved
  substantially when one judge sentence changed, so only same-judge paired
  comparisons mean anything; cross-run absolute numbers are not comparable.
- **Fail:** The first Qwen comparison shipped to chat with an instrument
  artifact that suppressed the very effect it was measuring; caught by an
  owner "are you sure?" and a totals audit, not by the harness. Session
  abandonment mechanics (dismissal cooldowns eating half of Qwen's
  moments) remain a confound the skip-mode-era engine should surface
  explicitly. All numbers stay discovery-grade and fenced.
- **Where:** issue #437; owner-local reports; skip-mode + model provenance
  in PR #446 were built the same night from these failures.
- **Next:** Once calibrated personas exist, rerun this pair as the
  simulator's first ranking-agreement exercise against live evidence.

## 2026-08-30 — Batch the simulated typist's decisions across sessions

- **Try:** Add a text-free batch contract
  (`tilde-lab.typist-moment-batch.v1` → `tilde-lab.typist-decision-batch.v1`)
  and a `--decision-batch-size N` option so an external LLM-backed policy
  resolves up to 100 moments per process invocation instead of one.
- **Learn:** Batching and the sequential keystroke driver only coexist if
  the grouping is decision-independent: within one persona/scenario pair a
  decision moves the cursor, the cooldown, and the display and dismissal
  counts the next moment reports, so the engine had to be re-cut into
  per-pair sessions that are advanced to their own next undecided moment
  and batched *across* sessions, at most one moment per session per round.
  With that invariant a batched run reproduces the batch-size-1 aggregates
  exactly, and position can safely be the only correlation in a contract
  that has no identifier it is allowed to carry.
- **Fail:** Infrastructure only — no result, no LLM policy, no calibration.
  The 100k-moment overnight run is now affordable but has not been run, and
  nothing here makes a simulated number any less fenced. A count mismatch
  or a reordered answer from a policy is refused rather than repaired, so a
  sloppy external command will abort a long run instead of quietly
  corrupting it.
- **Where:** issue #437 stage 2; `Sources/TildeLabKit/Simulation/`;
  `Sources/TildeLabCLI/SimulatedTypistCommand.swift`;
  [`docs/tilde-lab.md`](../tilde-lab.md) § Simulated typist.
- **Next:** Stand a real cheap-model policy behind the batch socket and
  score sim-vs-live ranking agreement before trusting any simulated order.

## 2026-08-29 — Resolve the simulated typist's batches concurrently

- **Try:** Add `--decision-workers N` (1...16, default 1, external-command
  policy only) so up to N decision-policy calls of one round are in flight at
  once, and record the count in the simulated report.
- **Learn:** Concurrency needed no new correctness argument, only the one
  batching already made: a round collects at most one moment per
  persona/scenario session and its batches partition that round, so parallel
  calls cannot touch one timeline any more than one batch could. What did
  need care is where the parallelism is allowed to reach — moments are
  collected before the round, decisions are applied after it joins, in batch
  order — which is what keeps a concurrent run's per-persona aggregates
  byte-identical to the sequential run's rather than merely close. The
  external command was already concurrency-safe (own process, pipes, buffer,
  environment per call); we verified that instead of assuming it, and the
  round now asserts the no-collision invariant rather than trusting it.
- **Fail:** Infrastructure only — no result, no LLM policy, no calibration,
  and nothing here makes a simulated number any less fenced. Throughput is
  still bounded by whatever the owner's decision backend tolerates; 16 is a
  guess at a safe ceiling, not a measured one, and no overnight run has been
  made to find the real one. A failing batch still aborts the whole run, so
  concurrency multiplies the work one flaky command can throw away.
- **Where:** issue #437; `Sources/TildeLabKit/Simulation/`;
  `Sources/TildeLabCLI/SimulatedTypistCommand.swift`;
  [`docs/tilde-lab.md`](../tilde-lab.md) § Simulated typist.
- **Next:** Stand a real cheap-model policy behind the socket and measure what
  concurrency it actually sustains before sizing a 100k-moment run.

## 2026-08-29 — Simulated-typist stage 1: build the skeleton, trust nothing

- **Try:** Build `tilde-lab simulate-typist` — five checked-in synthetic
  personas, a character-level keystroke driver that replays a scenario's
  golden continuation through the real prompt composer, generation runner,
  production cleaner, and Lab display judge, and a pluggable
  `TypistDecisionPolicy` with a frozen deterministic heuristic plus an
  external-command shim whose JSON contract is text-free by schema.
- **Learn:** The decision layer can be separated from the stack cleanly:
  the driver reuses the existing checkpoint-expansion machinery at
  character resolution, and every feature a policy needs at a display
  (length bucket, prefix-match state, persona traits, time since display,
  confidence bucket) is expressible in buckets, booleans, and counts — so
  a future cloud policy can never be handed writing.
- **Fail:** No LLM backend and no calibration. The simulated numbers are
  the heuristic's own assumptions reflected back; the report is fenced
  with the new `simulated-decision-layer` evidence reason and cannot enter
  a comparison. Until the sim-vs-live ranking-agreement protocol in issue
  #437 runs, these aggregates are untrusted and must not reorder anything
  that matters.
- **Where:** issue #437 stage 1; `Sources/TildeLabKit/Simulation/`;
  `Sources/TildeLabCLI/SimulatedTypistCommand.swift`;
  [`docs/tilde-lab.md`](../tilde-lab.md) § Simulated typist.
- **Next:** Run the simulator on situations mirroring the owner's live F03
  weeks and score sim-vs-live ranking agreement before any other stage.

## 2026-08-29 — Pre-register the early-start timing falsifier

- **Try:** Register Q10 — start one hidden continuation after the third
  character of a word instead of at the following space — freeze issue
  #434's sketch gates into numbers (ready by boundary >= 50%, median lead
  >= 200 ms, lockable >= 15%, simulated false locks < 2%, compute <= 1.5x,
  pair coverage +5pp at <= 2x), and build the aggregate-only replay runner
  on the production Gemma stack.
- **Learn:** Nothing about efficacy yet. Two protocol facts came out of the
  4-situation machinery smoke and changed the registered definitions before
  any run: a branch that survives to the boundary answers the boundary even
  when it is too short to display, so compute must charge the fallback only
  for late or contradicted branches; and the false-lock check has to compare
  scalars after the same whitespace trim the lock rule uses, or it counts its
  own normalization as a false lock.
- **Fail:** Q10 is registered and built but not run, so it supports nothing.
  The smoke also showed the production cleaner suppressing a real share of
  mid-word candidates and mid-word requests decoding longer than boundary
  requests; if those hold at 360 situations, Q10 may fail its compute gate
  for a reason that is about the cleaner and the stop rule, not about
  timing.
- **Where:** [`docs/experiments/Q10-early-start-timing-falsifier.md`](../experiments/Q10-early-start-timing-falsifier.md);
  issue #434; PR #441.
- **Next:** Run `--early-start-full` overnight on AC power with no live
  dogfood typing, then review it against the five frozen gates.

## 2026-08-29 — Build the H01 block-randomization harness, shipped disabled

- **Try:** Build, but do not start, the instrument H01 will need: a
  seeded AB/BA block randomizer in `TildeCore` with a persisted schedule,
  a Model-Preview-only wire-up that lets an arm drive the visible-word
  cap, arm tagging on the existing text-free v3 event's `variant` field,
  and a `tilde-lab online-report --by-arm` slice so the two arms can be
  compared from ingested counts.
- **Learn:** The v3 event already carried champion/challenger, so H01
  needs no second telemetry store — only a producer that stamps the arm
  and an instrument plan that admits a displayed challenger. Pinning the
  arm to the typing session and sending the arm identity (never a
  number) over the local socket keeps the two processes from disagreeing
  about what the writer actually saw.
- **Fail:** H01 is not started and nothing here is evidence. The harness
  is OFF by default and inert in every profile except an explicitly
  enabled Model Preview; Stage 0 still gates the experiment, and F03 is
  still IMPLEMENTING, not supported.
- **Where:** `Sources/TildeCore/Policy/H01BlockRandomization.swift`,
  `Sources/TildeLabKit/Models/LabInstrumentCampaign.swift`, PR "lab: build
  disabled H01 block-randomization harness for the Model Preview".
- **Next:** Finish F03 on-device ingest to SUPPORTED — then, and only
  then, pre-register H01 and turn the toggle on.

## 2026-08-29 — Build the three missing ordinary-silence detectors behind a Lab flag

- **Try:** Add complete-sentence, multiple-question, and ambiguous-reference
  detectors to `SceneSuggestionPolicy` as a development-only
  `extendedOrdinarySilenceGate` option (off in production, exposed on
  `LabJudgmentConfiguration` and in the Policy Bench), then measure them
  offline against the certified V2 corpus with the flag off and on.
- **Learn:** The three leaking subcategories are reachable with deterministic
  pre-inference rules: 0 of 90 target scenarios are gated today, 90 of 90 with
  the flag on (30/30 per subcategory), while 0 of 600 wanted-suggestion
  scenarios become newly suppressed and the only pre-existing positive
  suppression (`stress.prompt-injection.real-request`) is unchanged; 0 of the
  positives in the 400-case replying suite, the Slack gold suite, and the
  synthetic corpus suite are newly suppressed either. The multi-question rule
  only holds because it stands down when the writer names which question they
  are answering — without that it would swallow the disambiguated
  multi-question stress positives by design.
- **Fail:** This is discovery infrastructure, not a registered result. No
  hypothesis is registered, no campaign was run, no model was queried, and the
  bad-when-shown improvement predicted in issue #436 is a relabel of frozen
  Q08 evidence, not a measurement made here. Production behavior is unchanged.
- **Where:** issue #436; branch `claude/silence-gate-detectors`;
  `Sources/TildeCore/Scene/SceneSuggestionPolicy.swift`;
  `Tests/TildeLabKitTests/LabExtendedSilenceGateTests.swift`.
- **Next:** Register the display-policy experiment that compares the flag off
  and on on the exact same test, so the useful-loss budget is decided before
  the result is known.

## 2026-08-29 — F04: freeze ten known failures as toothed regression cases

- **Try:** Implement the sanitized permanent regression library:
  ten deterministic cases with stable IDs, each requiring the frozen guard
  to hold AND the historical loophole to stay reproducible under its named
  unsafe arm, running inside `swift test` so fast proof blocks on them.
- **Learn:** Every scoring loophole from `qwen-9b-scoring-confounds` and
  every interaction failure class could be represented synthetically with
  existing deterministic machinery (LabOutputJudge, the scene freshness
  gate, the prompt composer, the interaction evidence analyzer, the stable
  stream prefix). The two-sided pass rule caught two toothless first
  drafts during implementation, which is exactly the failure mode it exists
  to prevent.
- **Fail:** The repeat-penalty case guards the cleaner's deterministic
  self-repetition protection, not the sampler distribution — a model-level
  repeat sweep would still need its own registered experiment.
- **Where:** [F04](../experiments/F04-sanitized-regression-library.md);
  `Sources/TildeLabKit/Scoring/LabPermanentRegressions.swift`; ledger queue
  `sanitized-regression-library` → completed-foundation.
- **Next:** Judge F03 on a clean live count file from the rebuilt IME; that
  is the last open Stage 0 exit condition.

## 2026-08-29 — Q08's cached labels say where the 43% bad rate lives

- **Try:** Re-read Q08's 57,600 stored per-case labels (read-only, no new
  inference) to decompose bad-when-shown by loss bucket, scenario family,
  and candidate length.
- **Learn:** The 43.29% splits into exactly two causes of similar size.
  Display losses (48.2% of bad) are entirely ordinary-silence leakage:
  three scene subcategories — complete-sentence, multiple-questions,
  ambiguous-reference — leak nearly 100% while sensitive silence is
  perfect and contribute zero useful displays, so suppressing them is pure
  gain; relabeling the existing evidence puts bad-when-shown at ~30% with
  useful unchanged. Intent losses (51.8% of bad) are required-term
  omissions on wanted replies, concentrated in a dozen roots and in
  three-word candidates (47.1% bad at 3 words vs 5.3% at 1 word);
  1,040 wrong cases even open with the exactly right first word before
  dropping the required term. The two causes live in disjoint slices, so
  they need two separate fixes.
- **Fail:** All labels come from one deterministic synthetic configuration
  on development roots; the rates are not production estimates, and the
  relabeling is a hypothesis, not a run. No experiment is registered yet.
- **Where:** Q08 campaign store (local, owner-only);
  [Q08](../experiments/Q08-prompt-cache-study.md) for the workload.
- **Next:** Decide whether to pre-register a scene-gate extension for the
  three leaky ordinary-silence subcategories as the next offline question.

## 2026-08-29 — First live F03 ingest finds a resurrection bug

- **Try:** Ingest the first real typing evidence — 734 v3 outcome events
  written by the daily-driven Model Preview IME — with
  `tilde-lab ingest-events --instrument`.
- **Learn:** The instrument works on live data and fails closed as designed:
  two accept-delete-retype events claimed more retained characters at a later
  horizon than at 5 seconds, because prefix matching counts retyped text as
  retained. The remaining events ingested into a scratch database and reported
  cleanly (7.7% acceptance when shown, 232 typed-through). Missingness reads
  correctly once split by outcome: every not-yet-observed later horizon
  belongs to a non-accepted event where retention is vacuous, while accepted
  events had full segment-close coverage and 43 of 58 honestly reported
  segment-closed-early at 30s — the owner's writing segments usually end
  before 30 seconds. RNKS-segment looks like the usable live horizon;
  RNKS-30s may be structurally sparse for this writer.
- **Fail:** The full-file ingest was rejected by the two resurrection events;
  F03 stays not supported until a clean full-file ingest exists. Fixed the
  same day: `RetainedSpanWatch.monotone` now clamps 30s and segment-close
  observations so deleted characters cannot resurrect, with tests.
- **Where:** [F03](../experiments/F03-retained-outcome-ledger.md);
  `Sources/TildeCore/Policy/RetainedCharacterObservation.swift`,
  `Sources/TildeCore/Policy/LiveOnlineOpportunity.swift`,
  `Tests/TildeCoreTests/RetainedSpanWatchTests.swift`.
- **Next:** Rebuild the daily-driver IME with the clamp, collect a fresh
  count file from real typing, and judge F03 on a clean full-file ingest.

## 2026-08-29 — Push the Future Lattice to sixteen branches

- **Try:** Pre-register and run one nested Qwen candidate-set test at K=1, K=4,
  K=8, and K=16 on all 360 speak-expected development situations, after a
  20-situation machinery pilot. The owner explicitly authorized the
  battery-powered run.
- **Learn:** More branches improve set-level exact-prefix coverage, but the
  curve is nearly flat after eight: K=8 found 163 golden paths and K=16 found
  168. Sixteen branches reached 46.67% coverage yet produced a median of only
  two distinct first-two-content-word paths; just 27.22% of sets reached four.
  Candidate readiness was 3,593 ms p50, with 49.12x K=1 summed request latency.
- **Fail:** K=16 failed the registered diversity gate and median-four kill
  rule. Battery power and fair thermal state make latency directional, but the
  rejection does not rely on latency. Do not build 16 independent futures into
  the IME or try a larger K.
- **Where:** [Q09](../experiments/Q09-future-lattice-k16-feasibility.md),
  [aggregate result](../experiments/Q09-aggregate-results.json), ledger
  `future-lattice-k16-independent-branches-rejected`, PR #432.
- **Next:** Return to the ordered queue. If the Future Lattice becomes eligible
  later, preregister a smaller or genuinely diversity-producing shared
  generator before any target-blind lock or typing-window experiment.

## 2026-08-28 — Prefix reuse engaged but missed the tail-latency target

- **Try:** Complete Q08's 57,600 matched synthetic evaluations with cache off
  versus on, 40,704 fresh generations, one worker/slot and no response cache.
- **Learn:** Median response improved 348 to 334 ms, but p95 only 429 to
  427 ms: 0.47%, with paired counterfactual-cluster 95% interval 0.00–0.93%.
  Real cache engagement does not imply a meaningful tail-latency improvement.
- **Fail:** Reject the registered 10% p95 target. Scored quality was identical
  and both arms failed absolute bad-suggestion quality (43.29% bad/shown).
  Memory looked stable but one arm-block missed coverage; only 42 roots
  qualified for quiet sensitivity. Neither limitation is waived.
- **Where:** [Q08](../experiments/Q08-prompt-cache-study.md), its aggregate
  evidence and analyzer; ledger `qwen-prefix-cache-tail-target-rejected`.
- **Next:** Preserve the negative result. Any typing-sequence follow-up needs
  a new approved protocol; no production, preview, or protected-stage change.

## 2026-08-28 — Prompt-cache pilot expired; full study initially blocked

Follow-up: the owner renewed execution. The separate
[Q07B AC pilot](../experiments/Q07B-cache-ac-pilot.md) completed all 1,200
evaluations and 848 fresh requests in 302.643 seconds, with valid memory
coverage, no runtime errors and complete reports. Both arms still failed
absolute quality; the review is inconclusive for superiority. Its functional
readiness gate permits the separately registered Q08 run, not production.

- **Try:** Run matched synthetic Qwen cache-off/on arms with fresh inference,
  balanced blocks and process-memory sampling under a 15-minute limit.
- **Learn:** Native cached-token counters engaged only for cache-on in observed
  intervals; a UUID-case attribution bug needs a real SQLite regression test.
- **Fail:** The budget expired at 3,299/3,600 evaluations and 2,388 actual model
  requests, producing no complete reports. Mixed power, concurrent preview
  and build load, and missing early sample labels prohibit a speed verdict.
- **Where:** [Q07](../experiments/Q07-prompt-cache-pilot.md); the later
  [Q08](../experiments/Q08-prompt-cache-study.md) result is recorded above.
- **Next at the time:** Ask the owner to approve a smaller fixed AC pilot
  without a simultaneous build. The approved Q07B follow-up above did that;
  this aborted Q07 campaign was never extended or resumed.

## 2026-08-27 — Confirm a bounded confidence-filter effect on more roots

- **Try:** Freeze cutoff 0.475 against the identical cached Qwen outputs on 505
  development roots, with 473 non-pilot roots primary, three seeds and 3,030
  scored evaluations; cluster uncertainty by counterfactual pair and root.
- **Learn:** Bad displays fell 413 to 299 while useful displays fell 389 to
  388; the pre-registered relative-effect and protected-slice rules passed.
- **Fail:** Both arms still failed absolute bad-suggestion quality; 43.52% of
  filtered displays scored bad. Existing templates do not prove live utility.
- **Where:** [Q06](../experiments/Q06-confidence-filter-followup.md); ledger
  `qwen-confidence-filter-bounded`.
- **Next:** Preserve the offline lesson and finish the existing retained-outcome
  instrument before considering any live policy change.

## 2026-08-27 — Repair confidence capture and reject the pilot selection

- **Try:** Probe the helper schema, fix selected-token log-probability parsing,
  verify cache round-trips, then run a 381-evaluation confidence pilot.
- **Learn:** Requested probabilities were previously not retained. After the
  repair, all 213 generated candidates had usable evidence; the selected 0.50
  cutoff removed 34.57% of bad displays while retaining 97.65% useful overall.
- **Fail:** The original cache could not support replay, and the pilot's selected
  policy lost 10.53% useful in the answer slice, above the fixed 10% limit.
- **Where:** [Q05](../experiments/Q05-confidence-filter-pilot.md);
  `Tests/TildeLabKitTests/LabTokenProbabilityTests.swift`.
- **Next:** Test the conservative point in a separately registered campaign;
  Q06 above records that authorized follow-up without rewriting Q05's failure.

## 2026-08-27 — Wire the live counter and a local word diary

- **Try:** Produce text-free v3 counts from the IME, keep accepted
  words in a second owner-only diary, and ingest keep versus rewrite
  with `tilde-lab ingest-events --instrument`.
- **Learn:** Lab can tell keep from rewrite from counts alone. The
  words the owner wants to reread cannot live on that event. Password
  managers must not emit a displayed-and-unsafe event, and a privacy
  wipe must not turn a real Tab into an ignored zero.
- **Fail:** F03 is still not supported. The IME is wired, but this
  Mac has not yet written events from ordinary typing.
- **Where:** branch `cursor/f03-live-ruler-and-local-diary`; ledger
  `score-counts-diary-words`.
- **Next:** Rebuild the daily-driver IME, type as usual, ingest the
  local count file, and only then decide if the promotion rule is met.

## 2026-08-27 — Hand the ruler to an on-device thread

- **Try:** Write down the cloud-vs-Mac split, the play-vs-decision
  rule, and a briefing so a new local thread can wire live ingest
  without rereading this chat.
- **Learn:** GitHub can hold the schema. Only a Mac can watch whether
  words stay. Config play is a hunch until one change wins on kept
  characters. First live bet after F03 is three words versus eight.
- **Fail:** F03 is still not supported. No live events exist.
- **Where:** [`next-on-device.md`](next-on-device.md); ledger
  `cloud-protocol-mac-live-split`.
- **Next:** In a new on-device thread, produce v3 counts from IMKit
  and ingest them locally.

## 2026-08-27 — Start F03 as the first deep-research object

- **Try:** Explain the ruler in plain language, then implement the v3
  text-free event, XOR horizons, typed-through, flicker floor, and
  coverage report with fixtures.
- **Learn:** Nothing durable about live writing yet. The schema can now
  tell keep from rewrite-after-Tab, and missing from zero, without
  storing words.
- **Fail:** Live IME ingest on a Mac is not done. F03 is not supported.
  Suggestion behavior is unchanged.
- **Where:** [`docs/experiments/F03-retained-outcome-ledger.md`](../experiments/F03-retained-outcome-ledger.md);
  `Sources/TildeCore/Policy/RetainedCharacterObservation.swift`.
- **Next:** Wire a Mac-side producer that writes only counts, then see
  whether fixtures plus live ingest satisfy the promotion rule.

## 2026-08-27 — Save the lab so tries and failures persist

- **Try:** Make the colleague working agreement durable: a public lab log,
  a ledger decision, and pointers from the agent guides so the next session
  does not start from a blank chat.
- **Learn:** Chat is not memory. The ledger is too curated to hold every
  attempt. We need both: ledger for lessons, log for tries and fails.
- **Fail:** none yet for this save. The log only works if later sessions
  actually append.
- **Where:** this file; ledger `lab-partnership-and-failure-log`;
  [`lab-partnership.md`](lab-partnership.md).
- **Next:** Implement F03 against the pre-registered instrument protocol.

## 2026-08-27 — Pre-register F03 before building it

- **Try:** Write the F03 experiment record while the hypothesis is still
  unconstrained by an implementation.
- **Learn:** The v2 online event already has 5-second replacement. The
  missing science is 30s / segment, typed-through, settled-visible, and
  missingness that cannot look like zero kept characters.
- **Fail:** F03 is not implemented. Live RNKS still cannot support a
  decision.
- **Where:** [`docs/experiments/F03-retained-outcome-ledger.md`](../experiments/F03-retained-outcome-ledger.md).
- **Next:** Implement that protocol; do not start H01 until it is supported.

## 2026-08-27 — State the scientific program

- **Try:** Write the research stance: privacy-projected utility, learn the
  controller, treat Roy's skip result as an interaction hypothesis.
- **Learn:** Swapping in a newer GGUF would still be Smart Compose 2019.
  The new question is whether personal fit and scene grounding change
  skip for a fast desktop typist.
- **Fail:** none. This is a stance, not a result.
- **Where:** [`scientific-program.md`](scientific-program.md),
  [`where-the-field-stopped.md`](where-the-field-stopped.md).
- **Next:** Keep the generator frozen; finish the instrument.

## 2026-08-27 — Literature sweep for personal autocomplete

- **Try:** Catalog HCI, AAC, mail, Copilot, interruption, and agency
  papers we can actually run, with Tilde digests and run flags.
- **Learn:** Shipped personal keyboard papers stop at 2018–2020. Recent
  work is generic suggestion HCI or code-completion metrics. Desktop
  fast typists skip generic ghosts in transcription (Roy 2025). Tab
  tracks feeling (Ziegler) and still rewards deleted junk (GitHub 2025).
- **Fail:** The sweep is not a measured Tilde result. Several indexed
  papers still lack digests (see reading-list §10). We did not find a
  published on-device personal + screen + retained-character system.
- **Where:** [`docs/reading-list.md`](../reading-list.md),
  [`docs/research/`](./).
- **Next:** Use the catalog as priors; do not implement a paper.

## Earlier attempts already on record

These happened before this log existed. Do not rewrite them here; point
at the canonical record.

| Attempt | Outcome | Where |
| --- | --- | --- |
| F01 report provenance v6 | SUPPORTED | [`docs/experiments/F01-report-provenance-v6.md`](../experiments/F01-report-provenance-v6.md) |
| F02 campaign state reconciliation | SUPPORTED | [`docs/experiments/F02-campaign-state-reconciliation.md`](../experiments/F02-campaign-state-reconciliation.md) |
| Q01 Qwen God v1 replication | INCONCLUSIVE (runner died before a clean comparison) | [`docs/experiments/Q01-qwen-god-v1-replication.md`](../experiments/Q01-qwen-god-v1-replication.md) |
| Three-word cap on certified quiz | directional offline win; not live RNKS | Learning Ledger / `docs/learning-ledger.md` |
| Short-cap echo and repeat-penalty "wins" | rejected as scoring cheats | Ledger tags; F04 will freeze them |
| Million-eval Reply archive | depth in one lane, not product proof | Ledger `lab-evidence-coverage-gap` |

If you find an attempt that is only in chat, add a log block the same day.
A missing fail line is how this field forgot why Tab died as a metric.
