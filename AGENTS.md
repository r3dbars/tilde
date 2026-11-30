# Tilde Agent Guide

Tilde is an open-source macOS input method for quiet, local autocomplete. The
owner daily-drives it. Every change should make suggestions faster, more useful,
safer, or simpler.

## Product rules

- Suggestions must help more than they interrupt. Silence and noise are both
  failures.
- Privacy is a hard requirement. Tilde may retain writing locally when it
  provides direct user benefit. Personal writing data remains on the user's
  device, is controlled by the user, and is never transmitted for inference,
  analytics, or training — except under the strictly opt-in owner-approved
  Cloud Pause Thinker exception below when explicitly enabled by the user
  (`CloudPauseThinkerEnabled == true`). **Personal History is never sent
  off-device**, even when Cloud Pause Thinker is enabled, unless the owner
  also turns on the separate owner-approved opt-in
  `CloudPauseSendsPersonalVoice` (strictly OFF by default; 2026-11-27 owner
  directive), which may add a `SecretRules`- and local-path-scrubbed sample
  of the writer's own past messages to Cloud Pause prompts as style examples
  (a fourth source). While Cloud Pause
  Thinker is OFF (the default, and the mode exercised by the loopback-only
  release egress proof), zero cloud subprocesses launch and zero user-derived
  network egress occurs; setup-time network requests are limited to the
  user-selected fixed, immutable Gemma 4 E2B or Qwen 3.5 9B model asset and
  carry no user-derived request data. Never print personal writing data in logs
  or scripts.
- Opt-in Cloud Pause Thinker exception (owner-approved): strictly OFF by
  default, with zero cloud subprocesses and zero user-derived network egress
  when OFF (preserving 100% local operation and the loopback-only release
  egress proof). When explicitly enabled by the user
  (`CloudPauseThinkerEnabled == true`), only these three locally scrubbed
  context sources — plus an opt-in fourth source of locally scrubbed voice
  examples when `CloudPauseSendsPersonalVoice` and Personal History are also
  enabled — may be sent through the user's selected local authenticated
  CLI subscription (`antigravity`/`agy acp` for Google Gemini 4 Hydrogen
  [default], Gemini 4 Neon, Gemini 3.8 Flash, or Claude Sonnet 5.5, or
  `codex app-server` for OpenAI GPT-6.2 Sol) on
  empty-cursor / 500ms-pause fallbacks (with owner-approved 250ms speculative
  pause prefetch behind a strict 500ms pause/reveal gate, and
  empty-cursor read-ahead prefetch in the background when Screen Memory is ON
  and detects an actionable unanswered incoming thread — with read-ahead and
  live empty-cursor replies stored strictly in a memory-only cache, never
  persisted to disk, and cleared immediately on toggle-off, backend switch,
  Screen Memory off, or memory-index delete):
  1. locally scrubbed text before cursor in the focused field,
  2. locally scrubbed active screen scene/conversation context (only when
     Screen Memory is ON and neither sensitive nor excluded),
  3. top-K locally scrubbed relevant on-device Transcripted memory snippets, and
  4. (strictly opt-in, OFF by default) a `SecretRules`-scrubbed sample of the
     writer's own past messages as style examples when
     `CloudPauseSendsPersonalVoice` and Personal History are both ON (local
     paths are also stripped unless rich context is ON).
  **Personal History is never sent off-device** (even when Cloud Pause Thinker
  is enabled), except as scrubbed style examples under the separate
  owner-approved `CloudPauseSendsPersonalVoice` opt-in (OFF by default). Raw
  unscrubbed text and secrets are never sent, and local paths are never sent
  unless the owner turns on the rich-context opt-in below;
  local `SecretRules` scrubbing, macOS Secure Event Input, and excluded-app
  gates always fail closed, and at most one active cloud CLI child process may
  run at a time (teardown is serialized before starting a replacement backend).
  - **Instructed replies (owner-approved, 2026-11-28):** while Cloud Pause
    Thinker is ON, the writer may type `@@ <instruction>` in any field that is
    not excluded and press plain Return. This is an explicit, user-invoked
    Cloud Pause request: the instruction text is sent with exactly the same
    `SecretRules` scrubbing as text before cursor, together with the draft
    typed before `@@` and the usual sources under their usual gates (scene
    only when Screen Memory is ON and not excluded; a sensitive scene does not
    block the request but is dropped from the prompt and never recorded;
    memories; voice examples only under `CloudPauseSendsPersonalVoice`). The
    prompt always writes a best attempt following the instruction (no declines
    or placeholder brackets). The command text stays untouched in the field
    until the reply is inserted while a marked-text spinner renders after it at
    the caret; once the reply is ready, Tilde clears the spinner, verifies the
    command text and draft tail, and replaces the command (cleaning up any
    trailing committed spinner frame) with the finished message as real text
    through IMKit (`insertText`), never sent — logging a text-free
    `"replacement-ignored"` stage without inserting again if the host ignored
    `replacementRange`, or clearing only the spinner and logging `"lost"` if
    verification fails. Escape, any other key, a click, Secure Input, or a
    composition ending removes only the spinner (never rewriting the untouched
    command and never touching a non-empty selection); Return under Secure
    Input mid-request is swallowed after removing the spinner. If the reply is
    still declined or filtered empty after generation, Tilde shows a brief
    (~2.5 s) gray marked-text note (`"declined-note"`), never inserted as real
    text and cleared on any key, click, blur, or timeout; an infrastructure
    failure or timeout shows a distinct brief gray note (`"unreachable-note"`)
    under the same gates. It is a live turn only: never read ahead, never
    cached.
  - **`@@` feel (owner-approved, 2026-11-28):** the input method animates
    only its own marked text, never committed text. While the writer types
    `@@`, an armed hint and a trailing `⏎` sit after the caret. They are
    never acceptable, and every key clears them first. With Cloud Pause OFF
    the hint is a local-only "needs Cloud Pause" note. With Cloud Pause ON, a
    plain Return on an empty `@@` is swallowed, never sent.

    The waiting spinner's words come only from the app's real progress
    lines:
    - `reading`: only when a conversation is in the prompt
    - `notes`: only when memories are
    - `drafting`: when the cloud call starts

    The finished reply shows in one marked frame after the still-untouched
    command, tinted for 160 ms ("ink dries"), then lands through the same
    single verified `insertText`. A small check then follows the landed
    reply as marked text and fades within a second; it never delays the
    landing and is never inserted. Escape, a click, focus
    loss, or Secure Input in that instant restores exactly as above.

    One version only (owner decision, 2026-11-29): the prompt asks for a
    single message, a reply carries no alternate take, and there is no flip.
    Should a model still write several versions, the first that passes every
    filter is served. When the filters reject a reply, the app asks the model
    once more before showing the note; after a fact-check rejection that
    retry adds one fixed line asking for only the names, numbers, dates,
    and times the writer gave (nothing from the rejected reply is sent). A different result comes from asking
    again. Typing `@@ <instruction>` right after a fresh, unedited
    reply rewrites that reply: `refineText` is scrubbed like the instruction
    and counts as grounding, and the reply plus command are replaced in one
    verified insert.

    After a send or a failure, the keyboard sends a text-free
    `InstructedReplyEvent` (fixed tokens and an elapsed time only), so the
    menu bar can flash a check or show a red dot and
    `Last @@: <reason> (<n> s, <backend>)`.
  - **Talk to @@ (owner-approved voice option, 2026-11-28):**
    `InstructedReplyVoiceEnabled` (menu and Settings "Talk to @@"),
    strictly OFF by default and effective only while Cloud Pause Thinker is
    ON. With it on, holding Space after an empty `@@` listens until Space
    is let go (owner-approved push-to-talk, 2026-11-29), and a plain Return
    on an empty `@@` listens hands-free until the next Return; the armed
    hint says "hold space to talk". This is the only microphone use in
    Tilde:
    - Tap or hold: input methods never receive key ups in practice, and
      the window server reports Space as up to them, so a hold is read
      from macOS key repeat. Space after an empty `@@` is swallowed; its
      first auto-repeat starts listening, and listening sends once the
      repeats stop for max(150 ms, 4 × the writer's repeat interval). No
      repeat within the writer's initial repeat delay + 150 ms, a key up,
      or any other key makes it a tap that types the space as usual. A
      delivered Space key up or a window server reading of "down" is
      still honored where available. Only Space key ups are ever claimed;
      every other key up goes to the host.
    - The app (never the keyboard) holds the microphone, only between the
      start and the session's end, never ahead of time, and never while
      reading ahead. The listen connection closing turns it off.
    - Speech is transcribed on this Mac by NVIDIA Parakeet TDT 0.6B v2
      (English, CC-BY-4.0, Core ML conversion by FluidInference) through
      Tilde's own small runner (`ParakeetRecognizer`; no third-party
      package). Turning the option on downloads exactly the 21 pinned files
      (464,413,247 bytes) of `FluidInference/parakeet-tdt-0.6b-v2-coreml`
      at commit `ee09c569f73759e6d44c9bd16766f477b2b36d39` from
      huggingface.co into the app-owned model folder, each checked by size
      and SHA-256 and promoted only once all verify. The download carries
      no user data and never happens while the option is OFF. Until it
      lands, Apple's on-device `SpeechAnalyzer` / `SpeechTranscriber` is the
      fallback (macOS may download its own speech model; no user data).
      Audio stays in memory, is never written to disk, and never leaves the
      Mac. Speech past 12 s is cut at its quietest 100 ms and each part is
      transcribed once; live words re-read the open window. After 200 ms of
      quiet the open window is read once more, and letting go reuses that
      read instead of a final pass when nothing louder than 26 dB below the
      loudest frame came after it (quieter speech counts as silence).
    - The keyboard marks a live line after the untouched `@@`: the voice
      meter, everything heard so far (live lines carry the whole transcript
      up to 6,000 UTF-8 bytes, then its newest words; the marked line grows
      and wraps with the field), and (hands-free only) `⏎`.
    - **The meter is drawn (owner decision, 2026-11-29):** a small dot
      matrix (15 by 7; one calm row of dots while quiet, opening up and
      down with the voice and scrolling right to left, 60 frames a second)
      painted by the keyboard in its own click-through window over a gap
      the line reserves right after the pencil, before the words: four
      figure spaces and then an invisible end mark (a word joiner, which
      has no width in any font). That window shows only while the writer
      talks, takes no input, and holds nothing but loudness numbers.
    - **Where the gap is (measured, never assumed).** Native hosts are
      asked for the gap's rectangle, believed only for the range asked
      about, and for the line it is on (the answer that stands where the
      gap starts). Chromium and Electron hosts are asked only where
      single characters are, never for a range (that cancels the marked
      line, and the held Space is then typed into the box). Characters
      are counted from the start of the marked line, not of the field
      (the other way is tried when the first shows no gap, and the one
      that worked is asked first). Their answers must show the gap's own
      shape on one line: equal figure-space steps, then the end mark's
      empty step. Where that empty step falls says how far ahead the host
      answers; a first answer that is no use (some editors answer for the
      caret's character with an old caret position) is skipped. Once two
      lines agree, a line asks only two questions to confirm it, and
      measures in full again when anything moved.
    - **Chromium answers one text change late**, so a line that does not
      change keeps old positions. Until the meter has its place every
      listening line differs from the last by one invisible mark at its
      end, and every third line after that, so the place is found within
      about 0.15 s of starting and follows a page that moves under a
      silent writer.
    - **Nothing is drawn on a guess.** The dots show only where this very
      line's answers confirm the gap and the place is sound: between 1.2
      and 3.2 line heights wide (a font whose figure space is a sliver has
      no room for dots), wholly on one screen, and inside an on-screen
      window of the app being typed in (window sizes and owners only, no
      titles or contents; no permission needed). A line without such a
      place shows an empty gap. Four such lines in a row, and at least a
      second since the session first looked, give that session the text
      meter. The window takes itself down when it has not been re-placed
      for 2.5 seconds, and only the session that put it up can take it
      down, so dots are never left behind or removed by a stale session.
      With nothing heard, letting go keeps the listening line as it is
      until the transcript arrives (never a bare, invisible gap).
    - The keyboard cannot see the page it draws over, so every dot is a
      disc in the accent indigo (`#6366F1`, the tone that reads on white
      and on black alike); in dark mode loud dots add a white center and
      a soft halo, in light mode they deepen slightly.
    - **Per-app scoreboard:** each listening session that tried to draw
      the meter logs one `voice-meter` diagnostics line: the app's bundle
      identifier, `drawn`, `text` or `unplaced`, whether the host is
      Chromium, lines looked for and lines placed, how far ahead the host
      answers, and two sizes in whole points (figure space and line
      height). Never text, never a position on screen, and nothing while
      Cloud Pause is off.
    - **A quiet room is not speech.** A speech model handed near-silence
      makes up small talk. Words reach the listening line, anything
      written ahead, and the sent instruction only once the microphone
      has heard three buffers in a row at a speaking level (-45 dB below
      full scale or louder), or the transcript is six words or more (so a
      very soft voice is never thrown away); otherwise the listen ends as
      no speech. `voice-timing` also logs the loudest moment as whole
      decibels below full scale (a number, never audio).
    - Letting go, Return, a listening line, and the let-go timer all fail
      closed under Secure Input: nothing is marked, asked, or sent.
    - The text meter (the fallback) is one block standing after the words
      heard so far (block elements ▁–█, as tall as the loudest of the
      voice's five speech bands from one small on-device FFT; it rises
      gently and falls back slowly, 20 frames a second). Hosts draw marked
      text in their own color, so it carries no color of its own.
    - Each listening line carries six levels, 0–8: the five smoothed
      speech bands, then the moment's own loudness measured against the
      loudest recent syllable (`VoiceLoudnessScale`), which is what the
      drawn meter follows. Numbers only on the wire, never text or audio.
      Letting go of Space or Return sends, Escape cancels, and any other
      key, a click, focus loss, or Secure Input cancels and drops
      everything heard. Excluded apps and Secure Input fail closed.
    - Listening stops on its own after 5 minutes and sends what it heard
      (a countdown shows in the last 30 s); silence never ends it.
    - The transcript becomes the instruction of an ordinary instructed
      reply (`instructionIsSpoken`, up to 6,000 characters instead of
      1,000), scrubbed exactly like a typed instruction. The prompt treats it
      as a brain dump: intent and facts, not wording. Reply Lab keeps only
      that scrubbed instruction, never audio.
    - Nothing heard, no microphone access, or no on-device speech shows a
      brief gray note after the `@@`, never inserted.
    - Diagnostics carry fixed stage tokens only, never audio or transcript
      text.
  - **Speculative `@@` (owner-approved, 2026-11-29):** to have the reply
    ready when the writer sends, the instruction may be written ahead:
    after a 0.45 s pause while typing an `@@` instruction, when live words
    hold still for 0.4 s while talking, and when the transcript settles
    while Space is still held (`writesAheadWhileHolding`). For a spoken
    `@@`, the listen request carries the draft and field session to the app
    over the local owner-only socket (never logged) so the app can build the
    same request; the draft and words leave the Mac only through the
    instructed-reply pipeline below. Every speculation runs that exact
    pipeline: the same Cloud Pause, Secure Input, excluded-app, and identity
    gates; the same `SecretRules` scrubbing of draft, instruction, scene,
    memories, and voice examples (`forPromptContext` only under the
    rich-context opt-in); the same prompt and serving filters; and the same
    selected local CLI. At most 3 per `@@`, one at a time, memory only (never
    persisted), 60 s lifetime. The real request is served from one only when
    app, field, draft, refine text, spoken flag, and instruction match
    (ignoring whitespace runs and trailing punctuation; matched by hash, so
    no instruction text is kept for matching), after re-checking Cloud
    Pause, Secure Input, and excluded apps. Consequence the owner accepted:
    scrubbed words written ahead have reached the cloud provider even if the
    writer then cancels (nothing is shown or inserted). Reply Lab records a
    speculation only if it is used, under the real reply's ID; an unused one
    leaves no record or attempt. Never for a refine of a fresh reply.
    Speculation outcomes and every stage timing are logged as numbers and
    fixed tokens only (`instructed-reply-speculation`,
    `instructed-reply-timing`, `instructed-reply-latency`).
  - **Identity (owner decisions, 2026-11-29):** the command marker is a
    pencil, `✎`, typed by the keyboard when Space summons it; the menu bar
    icon is a pencil too. The armed hint keeps its wording. While writing,
    the line shows only the real step ("reading the thread", "checking your
    notes", "writing") with a highlight sweeping across it, and an ellipsis
    before any step is known. While listening, a drawn dot matrix right
    after the pencil moves with the voice (owner decision, 2026-11-29,
    replacing the three small lines; a one-block text meter is the
    fallback where a host gives no place to draw). The declined note reads "I need a bit more to go on". A typed
    `@@` is still parsed as a marker, as an unadvertised fallback for hosts
    where Space cannot summon; there is no other mid-message trigger.
  - **Space in an empty box summons the pencil (owner-approved, 2026-11-29):**
    with Cloud Pause ON, plain Space in a completely empty, eligible text
    box (caret at 0, nothing marked, length 0) makes the keyboard type
    `✎` itself and arm the command. With Talk to `@@` on, that same Space
    then decides tap (`✎ `, command mode) or hold (listen); with it off,
    the Space is the command's space. One Backspace on a summoned command
    that is still just the marker (with or without its space) removes all
    of it. Never in a box with any text, under Secure Input, in
    excluded apps, or in code editors and terminals
    (`InstructedReplySummonPolicy`). Nothing is sent by summoning; a typed
    `@@` keeps working everywhere.
  - **The command owns the caret:** while an `@@` hint or runway, a reply
    being written, a listening line, or a tap-or-hold Space is up, no ghost
    suggestion may be shown (a suggestion that arrives is dismissed, stage
    `ghost-blocked`). If the runway is ever lost mid-command, the next typed
    key reads the field and brings it back. On Chromium/Electron hosts the
    runway is what keeps Return from reaching the page before Tilde.
  - **End marker:** every instructed reply ends on a line containing only
    `<end>`; the Antigravity client finishes the turn the moment it streams
    in (the CLI's own turn-done lags ~0.6 s on Claude models), never reuses
    that session as warm or standby, and every cleaner strips the marker
    and anything after it, so it never reaches the writer on any backend.
  - **Fact check sources:** the instructed-reply grounding check counts the
    same scrubbed window title the prompt showed the model (nothing new is
    sent), alongside the instruction, draft, scene, memories, and refine
    text. A number the writer gave in words grounds its digits ("a hundred
    percent" supports "100", "seven thirty" supports "7:30", "twenty twenty
    six" supports "2026", "the fifth" supports "5th"); a number the writer
    never gave stays unsupported.
  - **Rich context (owner opt-in, 2026-11-28):** `CloudPauseSendsRichContext`,
    strictly OFF by default and effective only while Cloud Pause Thinker is
    ON. When ON, every cloud prompt surface (text before cursor, scene and
    window title, memories, voice examples, and instructed-reply instructions
    and drafts, on live, read-ahead, and instructed requests alike) is
    scrubbed with `SecretRules.ScrubConfig.forPromptContext` instead of
    `.forPersistence`, and local paths are no longer stripped: structured
    secrets (card numbers, IBANs, SSNs, API-key shapes, JWTs, and PEM keys)
    are still removed, while emails, phone numbers, names, window titles, and
    local paths may be sent. A reply prefetched under one setting is never
    served under the other, and changing it lazily wipes the memory-only
    read-ahead cache on the next request. The on-device memory index itself
    stays `.forPersistence`-scrubbed. When OFF, scrubbing is exactly as before.
  Backend-specific isolation boundaries:
  - **OpenAI Codex (`codex app-server`):** runs inside a dedicated Tilde-owned
    `0700` `CODEX_HOME` (with minimal `config.toml`,
    `history.persistence = "none"`, zero MCP servers, interactive/agentic tools
    and features disabled) and a private `0700` empty `cwd`, rejecting all
    JSON-RPC server requests with `-32601` and using fresh/scoped ephemeral
    unsubscribed threads.
  - **Google Antigravity (`antigravity`/`agy acp`):** runs with `--stdio
    --sandbox --disable-telemetry --include-default-customizations=false`, a
    private `0700` empty `cwd`, empty `clientCapabilities`, `mcpServers: []`,
    `mode: "default"`, rejecting all JSON-RPC server and permission requests
    with `-32601`, and closing ephemeral sessions (`session/close`) on
    rotation, abort, or teardown. Note that Antigravity ACP uses the user's
    `--gemini-dir ~/.gemini --app-data-dir antigravity` profile for Google
    OAuth authentication, so local ACP session/log metadata may be written
    under `~/.gemini/antigravity` outside Tilde's own Delete Learning Data
    button, and read-only built-in agent capabilities that do not request
    permission are constrained only by `--sandbox`, the empty `cwd`, and prompt
    instructions.
- Owner-approved Reply Lab answer key (2026-11-27 owner directive, widened
  to v2 on 2026-11-28): `ReplyLabCaptureEnabled`, strictly OFF by default and
  independent of Cloud Pause Thinker. When on, Tilde appends a local
  owner-only (`0600`) JSON Lines file (`ReplyLabStore`; the current file is
  capped at 200 MB and rotates once into `reply-lab.previous.jsonl`, about
  400 MB total) holding: each served reply, cloud or local, with the
  `SecretRules`-scrubbed scene and context it answered, the model or backend
  that produced it, its timings, and for cloud replies the exact scrubbed
  prompt and raw output; each Tier-2 cloud attempt that showed nothing, with
  its stage (text only once it passed every privacy and scene gate); the
  writer's outcome for each reply (shown, accepted word/all, dismissed, typed
  past, and the scrubbed text sent within 10 minutes); and each message the
  writer sent with a plain Return that cleared the field, with or without help,
  linked to the replies accepted while writing it and the scrubbed scene it
  answered. Instructed replies are recorded with their scrubbed instruction,
  and a line whose cloud prompt used the rich-context opt-in is scrubbed with
  the same `.forPromptContext` config the cloud saw, so replay matches. It
  exists so the owner's real moments can later replay, race, and train
  candidate models. Excluded apps, Secure Input, and sensitive scenes are
  never recorded. It is never synced, sent anywhere, or written to
  diagnostics, and Delete Learning Data and the Cloud Pause memory-index
  delete both wipe both files.
- The product is the input method. Render with IMKit marked text in the focused
  app; do not add an Accessibility/overlay insertion path. Reading screen
  text through the Accessibility API is permitted under the same Screen
  Memory covenant and gates as OCR — it is a faster, exact source of the
  same on-device, memory-only data, never an insertion mechanism.
- Inference is app-owned. The signed `llama-server` helper remains inside the
  app, while the selected pinned GGUF is downloaded into external, app-owned
  storage and verified before use. Users must not install Ollama,
  llama.cpp, Python, or a separate model server.
- Screen Memory covenant (supersedes the old blanket OCR/Screen Recording
  ban; 2026-08-16 owner directive made Screen Memory required, not opt-in):
  Tilde may capture on-device screen text under these non-negotiables —
  on-device capture and storage, zero cloud sync, and zero user-derived network
  egress in the default local mode (where the only permitted network phase is
  the selected fixed model-asset download). The sole owner-approved exception
  is the opt-in Cloud Pause Thinker (`CloudPauseThinkerEnabled == true`,
  strictly OFF by default) defined above: when explicitly enabled by the user,
  only locally scrubbed active screen scene/conversation context (when Screen
  Memory is ON and neither sensitive nor excluded — never raw screen captures,
  and never Personal History except scrubbed style examples under the separate
  `CloudPauseSendsPersonalVoice` opt-in) may be included alongside locally
  scrubbed text before cursor and top-K locally scrubbed on-device Transcripted
  memory snippets on empty-cursor / 500ms-pause fallbacks and the writer's
  explicit `@@` instructed replies (with owner-approved
  250ms speculative pause prefetch behind a strict 500ms pause/reveal gate, and
  empty-cursor read-ahead prefetch on actionable unanswered incoming threads,
  storing read-ahead and live empty-cursor replies in the same memory-only
  cache — never persisted to disk and cleared immediately on toggle-off,
  backend switch, Screen Memory off, or memory-index delete — strictly subject
  to Screen Memory ON and all Secure Input, excluded-app, `SecretRules`, and
  Personal-History gates, including the separate `CloudPauseSendsPersonalVoice`
  opt-in); while
  Cloud Pause Thinker is
  OFF (the default, and the mode exercised by the loopback-only release egress
  proof), zero cloud subprocesses launch and zero user-derived network egress
  occurs. The release egress proof runs a packaged capture/redaction stimulus
  inside the observed release-proof process — a synthetic conversation is
  classified, carried into the scene-bearing prompt, completed over loopback,
  and redaction must redact or fail closed — so the gate actually exercises
  Screen Memory's code paths;
  redaction runs before persistence and fails closed, so a redactor error
  drops the capture rather than storing it raw; capture is excluded whenever
  macOS Secure Event Input is active, or any visible window — not just the
  frontmost one, since capture is full-display — belongs to an app on the
  exclusion list (shared with Personal History); no raw screen text may
  appear in logs, diagnostics, or any report; and owner-visible controls are
  mandatory — a master toggle (ON by default for new installs; an existing
  install's explicit choice persists), per-app exclusions, a visible storage
  meter, and one-click delete-everything. Screen Recording permission is
  required for Tilde to suggest at all: while the toggle is off or the OS
  permission is missing, Tilde answers every completion request with
  silence instead of a suggestion — a deliberate all-or-nothing product
  decision, not a bug — and the menu bar carries a persistent, honest status
  line with a one-click path to grant access or open System Settings, plus a
  first-launch explanation dialog offering the same two actions. Do not add
  cloud sync, ghost-suggestion accept sounds, or hidden telemetry. The only
  sounds are the owner-approved `@@` workflow cues (2026-11-28). They are
  short, synthesized on-device, and played by the input method only while
  Cloud Pause is ON and `InstructedReplySoundsEnabled` (ON by default; menu
  "Sounds for @@") is on, never under Secure Input. Personal History must remain
  explicit, local, and user-controlled (subject only to the separate opt-in
  `CloudPauseSendsPersonalVoice` exception above). Screen Memory must
  remain explicit, local, and user-controlled (subject to the opt-in Cloud
  Pause Thinker exception above).
- Show app, helper, and model status in the menu, and record input-method and
  runtime failures in privacy-safe diagnostics.

The official app offers exactly two production models. Gemma 4 E2B Q4_K_M is
the lower-resource default: revision
`3762686d74ff8db6c98f8d3c389f56fbdf994d5a`, file
`gemma-4-E2B.Q4_K_M.gguf`, exactly `3427861984` bytes, SHA-256
`389c868898bffed97fd178646f88562cafecc6f60983a636bac53b131fd068a2`.
Qwen 3.5 9B Base Q4_K_M is the higher-resource option: revision
`ec5c6b42ca313fc71afe4a40b068d3f7026bf4f6`, file
`Qwen3.5-9B-Base.Q4_K_M.gguf`, exactly `5629109312` bytes, SHA-256
`4171d5fec62a373744ca4f01ec9e2378c092a65f480c039e9c679d910351fda2`.
The asset phase may request only the selected matching immutable Hugging Face
resolve URL; it must never include user text or screen content.

## Architecture

- The repository has two product concepts only: Tilde is the shipped input
  method; Tilde Lab is the development-only system used to test and improve it.
  Do not introduce a third Tilde testing brand. Internal Lab executables and
  libraries remain Tilde Lab components.
- `Sources/TildeCore` is pure deterministic Swift. Suggestion
  decisions belong here with focused tests. It has no AppKit, IMKit, process,
  socket, or file-system work.
- `Sources/InlineGhostIME` owns keystrokes, bounded document context, marked
  text, and acceptance. Keep it responsive and thin.
- `Sources/TildeApp` owns the local Unix socket, signed llama helper,
  external model download/verification/lifecycle, input-method installation,
  menu, and redacted diagnostics. It is the only owner of persistent Personal
  History; ordinary completion requests and unaccepted model responses remain
  memory-only, except when the owner explicitly turns on the local-only Reply
  Lab answer key (`ReplyLabCaptureEnabled`, strictly OFF by default) defined
  above.
- `Sources/TildeLabKit`, `Sources/TildeLab`, `Sources/TildeLabCLI`, and
  `Sources/TildeLabRunner` are development-only. They may depend on
  `TildeCore`; `TildeApp` and `InlineGhostIME` must never depend on them.
- Prefer deleting or merging policy over adding another gate. Independent
  thresholds compound into a silent product.
- Add or update tests with every behavior change.

## Research program

- The Learning Ledger is Tilde Lab's durable research brain. Its bundled JSON at
  `Sources/TildeLabKit/Fixtures/learning-ledger-v1.json` is the source of truth
  for the active stage, the ordered executable queue, accumulated decisions,
  and promotion gates. Tilde Lab and the runner must render that same record.
- `docs/research-roadmap.md` explains the longer hypothesis graph and exit
  gates. `docs/experiments/README.md` defines the public pre-registration and
  result format. Read both before planning or running decision-grade research.
- Work one causal question at a time. Do not implement a locked stage merely
  because it appears in the roadmap. Move it into the executable queue only
  when dependencies and the preceding exit gate are satisfied, or when the
  owner explicitly changes the program.
- Freeze the control, treatment, corpus and split, model and helper hashes,
  prompt, scoring policy, runtime controls, primary metric, hard gates,
  promotion rule, and kill rule before the result is known. Compare candidates
  on the exact same test.
- Record supported, rejected, inconclusive, and superseded findings with equal
  care. Add a ledger entry only for a reusable lesson or decision, and keep raw
  personal writing, screen text, prompts, candidates, model output, local
  paths, and private corpus material out of Git.
- Work as the methods colleague in
  [`docs/research/lab-partnership.md`](docs/research/lab-partnership.md).
  After every research attempt, append
  [`docs/research/lab-log.md`](docs/research/lab-log.md) with try, learn, and
  fail — including rejected, incomplete, and "we stopped" work. The log is
  the attempt; the ledger is the lesson. Do not let a result live only in
  chat. Cloud threads own protocol and fixtures. Live F03 ingest is a Mac
  thread; start from
  [`docs/research/next-on-device.md`](docs/research/next-on-device.md).
  Playing with a config is a hunch, not a decision.
- Decision-grade comparisons require clean, complete v6 reports with a
  registered hypothesis and an explicit supported/rejected/inconclusive
  review. Legacy, dirty, incomplete, unregistered, and unreviewed reports stay
  readable but must never advance a protected phase.
- Start a new durable campaign without `--resume`. Use `--resume` only after
  reconciled status reports `aborted`; completed and failed campaigns require a
  new campaign ID. Treat an aggregate terminal-failure artifact as accountable
  failure evidence, never as a substitute comparison.
- A Lab result is evidence, not authorization to alter production. Production
  changes still require protected validation, sealed holdout, isolated preview,
  meaningful live dogfood, real IMKit interaction proof, and explicit owner
  approval.

## Proof

- Pre-merge: `./script/proof.sh fast`
- Structural change:
  `PROOF_STRUCTURAL_CHANGE=1 PROOF_DIFF_BASE=origin/main ./script/proof.sh fast`
- Release, on macOS: `./script/package_app.sh` with the pinned inputs shown by
  `./script/package_app.sh --help`

The release driver's no-embedded-GGUF bundle check, helper/IME signatures,
external Gemma and Qwen proof-model preseeds, runtime, signing, notarization, Gatekeeper, and
post-download open-socket observation lanes are blocking. The model download is
a separate selected-model phase restricted to the two immutable Hugging Face URLs and
does not carry user-derived data. Open-socket observation is not packet capture.
Keep deterministic proof separate from manual editor compatibility proof.

Do not add a script without a real caller or a document without a durable
reader. Root `AGENTS.md` and `CLAUDE.md` are the only agent guides.
