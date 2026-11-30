# Claude Code

Read [AGENTS.md](AGENTS.md). It is the single source of truth for Tilde's
product rules, architecture, and proof commands. The release app contains the
signed helper and input method but no GGUF; first-run asset setup downloads only
the pinned Gemma 4 E2B file into external app-owned storage. Release proof uses
an explicitly named `--proof-model` preseed and keeps the post-download runtime
egress check loopback-only. The owner-approved opt-in Cloud Pause Thinker
(`CloudPauseThinkerEnabled == true`) is strictly OFF by default, with zero
cloud subprocesses and zero user-derived network egress while OFF (matching the
Screen Memory covenant and loopback-only release egress proof). When explicitly
enabled by the user, only three locally scrubbed context sources — plus an
opt-in fourth source of locally scrubbed voice examples when
`CloudPauseSendsPersonalVoice` and Personal History are also enabled — may be
sent through the user's selected local authenticated CLI subscription
(`antigravity`/`agy acp` for Google Gemini 4 Hydrogen [default] / Neon /
Gemini 3.8 Flash / Claude Sonnet 5.5, or
`codex app-server` for OpenAI GPT-6.2 Sol) on empty-cursor / 500ms-pause
fallbacks (with owner-approved 250ms speculative pause prefetch behind a strict
500ms pause/reveal gate, and empty-cursor read-ahead prefetch when Screen
Memory is ON and detects an actionable unanswered incoming thread — storing
read-ahead and live empty-cursor replies strictly in a memory-only cache,
never persisted to disk, and cleared immediately on toggle-off, backend switch,
Screen Memory off, or memory-index delete): (1) locally scrubbed text before
cursor in
the focused field, (2) locally scrubbed active screen scene/conversation
context (only when Screen Memory is ON and neither sensitive nor excluded),
(3) top-K locally scrubbed relevant on-device Transcripted memory snippets, and
(4) (strictly opt-in, OFF by default) a `SecretRules`-scrubbed sample of the
writer's own past messages as style examples when
`CloudPauseSendsPersonalVoice` and Personal History are both ON (local paths
are also stripped unless rich context is ON).
**Personal History is never sent off-device** (even when Cloud Pause Thinker is
enabled), except as scrubbed style examples under the separate owner-approved
`CloudPauseSendsPersonalVoice` opt-in (OFF by default); raw unscrubbed text
and secrets are never sent, and local paths are never sent unless the
rich-context opt-in below is ON; macOS
Secure Event Input and excluded apps always fail closed; and at most one cloud
CLI child runs at a time (teardown is serialized before starting a replacement).
**Instructed replies:** with Cloud Pause ON, typing `@@ <instruction>` and a
plain Return is an explicit, user-invoked Cloud Pause request; the instruction
is sent with the same scrubbing as text before cursor (plus the draft before
`@@` and the usual gated sources; a sensitive scene is dropped, not sent) and
the prompt always writes a best attempt (no declines). The command stays
untouched until the reply is inserted while a marked spinner renders after it
at the caret, and once ready the verified command is replaced with the finished
message as real text via IMKit `insertText`, never sent (cleaning up any
trailing committed spinner frame; logging `"replacement-ignored"` without
inserting again if the host ignores `replacementRange`, or clearing only the
spinner and logging `"lost"` if verification fails). Escape, any other key, a
click, Secure Input (which also swallows Return), or a composition ending
removes only the spinner without rewriting the command or touching a non-empty
selection; a genuine decline or post-generation filter rejection shows a brief
gray marked-text note (`"declined-note"`), and an infrastructure failure or
timeout shows a distinct brief gray note (`"unreachable-note"`), cleared on
key, click, blur, or timeout; never read ahead or cached. The owner-approved
`@@` feel animates only marked text (plus the drawn voice meter below):
- an armed hint and runway while typing the command;
- the real step from app progress lines, in words with a sweeping highlight;
- the finished reply shown tinted for 160 ms after the untouched command,
  then landing through the single verified insert, followed by a small check
  that fades and is never inserted;
- one version only (no alternate take, no flip; one automatic retry when the
  filters reject a reply);
- the command marker is a pencil, `✎`, typed by the keyboard when Space
  summons it in an empty box (a typed `@@` remains an unadvertised fallback);
- `@@ <instruction>` right after a fresh reply rewrites it (`refineText`);
- text-free sent/failed events for the menu bar;
- the only allowed sounds: `@@` cues behind `InstructedReplySoundsEnabled`
  (ON by default, Cloud Pause ON only). Ghost accept sounds stay banned.

**Talk to @@** (`InstructedReplyVoiceEnabled`, owner-approved, OFF by default,
Cloud Pause ON only) is Tilde's only microphone use: holding Space after an
empty `@@` makes the app listen until Space is let go (a quick tap types the
space), and a plain Return listens hands-free until Return (Escape or any
other key cancels; 5-minute cap). It transcribes on-device with NVIDIA
Parakeet TDT 0.6B v2 (Core ML, pinned commit, 21 SHA-256-checked files
downloaded from huggingface.co only when the option is turned on; Apple's
`SpeechAnalyzer` until then), shows a drawn dot-matrix level meter right
after the pencil (the keyboard's own click-through window over a gap in the
marked line, holding only loudness numbers, placed only where the host's
answers are measured and never on a guess; a one-block text meter where a
host gives no place to draw) and everything heard so far in the marked line, never saves or sends audio, and sends only the scrubbed
transcript as a spoken instruction (`instructionIsSpoken`, up to 6,000
characters). Words count only once the microphone has heard sound at a
speaking level, so a quiet room sends nothing. Each listening session logs
one text-free `voice-meter` diagnostics line (app identifier, fixed tokens,
whole numbers).
**Speculative `@@`** (owner-approved): the instruction may be written ahead
on a typing pause, while talking, and while Space is still held, through the
exact same pipeline, at most 3 per `@@`, memory only; the real request is
served from one only on an exact match, and words written ahead reach the
provider even if the writer cancels. Replies end on an `<end>` line that the
client finishes on and every cleaner strips.
**Rich
context** (`CloudPauseSendsRichContext`, owner opt-in, OFF by default, effective
only with Cloud Pause ON): every cloud prompt surface is scrubbed with
`SecretRules.ScrubConfig.forPromptContext` and local paths are kept, so
structured secrets (card numbers, IBANs, SSNs, API-key shapes, JWTs, and PEM
keys) are still removed while emails, phone numbers, names, window titles,
and local paths may be sent; toggling it lazily wipes the read-ahead cache on
the next request so replies are never served across modes; OFF is exactly
today's scrubbing.
**OpenAI Codex (`codex app-server`)** runs in a dedicated Tilde-owned `0700`
`CODEX_HOME` (minimal `config.toml`, `history.persistence = "none"`, zero MCP
servers, interactive/agentic tools and features disabled) and private `0700`
empty `cwd`, rejecting server requests (`-32601`) and using fresh/scoped
ephemeral unsubscribed threads. **Google Antigravity (`antigravity`/`agy acp`)**
runs with `--stdio --sandbox --disable-telemetry
--include-default-customizations=false`, private `0700` empty `cwd`, empty
`clientCapabilities`, `mcpServers: []`, `mode: "default"`, rejecting all
server/permission requests (`-32601`), and closing ephemeral sessions
(`session/close`); it uses the user's `--gemini-dir ~/.gemini --app-data-dir
antigravity` profile for Google OAuth auth (so local ACP session/log metadata
may be written under `~/.gemini/antigravity` outside Tilde's Delete Learning
Data button, and read-only built-in agent capabilities that do not request
permission are constrained only by `--sandbox`, empty `cwd`, and prompt
instructions).

The owner-approved Reply Lab answer key (`ReplyLabCaptureEnabled`, OFF by
default, independent of Cloud Pause Thinker) keeps a local owner-only file
(the current file is capped at 200 MB and rotates once into
`reply-lab.previous.jsonl`, about 400 MB total) of served cloud and local
replies (with the scrubbed scene, context, model, timings, and for cloud the
exact scrubbed prompt and raw output), cloud attempts that showed nothing, the
writer's outcomes, and every message the writer sends with a plain Return
(scrubbed, never from excluded apps, Secure Input, or sensitive scenes;
instructed replies keep their scrubbed instruction, and rich-context lines use
the same scrub config the cloud saw). It is
never synced or sent, and Delete Learning Data and the Cloud Pause memory-index
delete both wipe both files.

For Tilde Lab or autocomplete research work, also read
[the staged research roadmap](docs/research-roadmap.md),
[the Learning Ledger contract](docs/learning-ledger.md),
[the experiment record template](docs/experiments/README.md),
[the lab partnership](docs/research/lab-partnership.md),
[the lab log](docs/research/lab-log.md), and
[the on-device F03 handoff](docs/research/next-on-device.md), and
[the 2026-09-01 platform audit](docs/research/platform-audit-2026-09-01.md).
The bundled
Learning Ledger JSON is authoritative for the active stage and ordered work
queue. Run one causal experiment at a time, use the exact same test for control
and treatment, do not start locked stages early, and capture every reusable
supported, rejected, or inconclusive result without checking in private text or
raw model output. After every attempt, append the lab log with try, learn, and
fail so the work cannot disappear into chat. If the next job is live
ingest or dogfood, read
[the on-device briefing](docs/research/next-on-device.md) and work on a
Mac. Do not treat a config poke as a decision-grade result.

Decision-grade comparisons require clean, complete v6 reports with a
registered hypothesis and an explicit supported/rejected/inconclusive review.
Legacy, dirty, incomplete, unregistered, and unreviewed reports stay readable
but must never advance a protected phase.

Start a new durable campaign without `--resume`. Use `--resume` only when
reconciled status reports `aborted`; failed and completed campaigns require a
new campaign ID. Reportless terminal failures may be reviewed as aggregate
failure artifacts but cannot create a comparison.
