# Speak 2: competitor research and measurements (2026-12-08)

## Aqua Voice 0.22.38 (installed and running on this Mac)

Static look at the bundle (`app.asar`, 28.8 MB) and the app's own settings file (feature flags and counters only;
no personal content was read). Nothing from Aqua is used in Speak.

Dictation features found (string evidence in `app.asar`):

| Aqua feature | Evidence | Speak 2 |
|---|---|---|
| **Edit Mode**: "Select text and hold [SHORTCUT], then say the change to edit text in place." | `EditModeAnnouncement`, `EditModeNudge`, `editModeEnabled`, `EditModeConnectionError` ("Edit wasn't applied: Aqua couldn't connect") | Same gesture, on-device (FoundationModels), works offline; optional Claude |
| **"Send it" voice command** (paid "Max" plan) | `SendItAnnouncement`, `confirmedVoiceCommandPhrase`, bridge `SEND_SHORTCUT` | "send it" / "press enter", free, with a sentence-context rule so "can you send it" stays text |
| **Learned from your edit** | "Learned from your edit", "Words you fix after dictation show up here", "Dictionary full" | `EditLearner`: LCS diff of what was typed vs what the field holds after your fix |
| **Deep context** (screen capture permission) | `deepContext`, `requestScreenCapturePermission` | On-screen context through Accessibility text only, no screenshots, nothing sent |
| **Casual style in chat apps** | "Use lowercase text in casual messaging apps like Slack, iMessage, Discord" | `WritingStyle.casual` per bundle id |
| Paste last transcript | hotkey `Meta+Control+KeyV` → `paste_last_transcript` | ⌃⌘V (Carbon hot key, swallowed) |
| Streaming / realtime mode (paid) | `streamingMode`, `STREAMING_DICTATION` entitlement | live transcript in the HUD; live *grammar* (new) |
| Silence detection | `AllSilenceDetected`, `SilenceDetectedMidSession` | "Didn't hear anything" when peak level is silent |
| Mic changed | `MicrophoneChanged` notification (shown 26× here) | AVAudioEngine config-change recovery mid-dictation |
| Custom instructions / use case | `customInstructions`, `useCase` | `instructions` in dictionary.json (Edit Mode + Claude) |

Counters in Aqua's own settings on this Mac show the cost of a cloud design: `UpgradeRequired` shown 242×,
`NoInternet` 56×, `ConnectionDropped` 46×, `ConnectionError` 9×, `SessionExpired` 9×, `SessionDurationWarning` 12×.
`mic_timings.json`: 1,539 mic starts, median 243 ms, p90 389 ms, max 17.7 s.

## Wispr Flow (not installed; public docs and reviews)

Sources: wisprflow.ai/features, docs.wisprflow.ai (Smart Formatting & Backtrack), tldv.io and zapier.com reviews.

| Wispr feature | Speak 2 |
|---|---|
| **Backtrack** ("coffee at 2 actually 3" → "coffee at 3"; Wispr notes it can drop words you wanted) | Deterministic `Backtrack`: fires only when both sides are the same value type, so it can't eat normal speech |
| **Command Mode** (select + speak; paid, experimental) | Edit Mode (above) |
| **Snippets** (voice shortcuts) | `snippets`: whole-utterance only, inserted verbatim |
| **Dictionary auto-learn** | `EditLearner` |
| **Styles** per app category | `WritingStyle` + per-app overrides |
| **Whisper mode** | Whisper mode: slow AGC up to +18 dB above the noise floor |
| Variable/file names in IDEs | `IdentifierMatcher` with identifiers harvested from the screen |
| Cloud processing, screenshots for context | Everything on-device |

## Speak-only innovations

1. **Live grammar**: speculative on-device punctuation during speech, incremental (each pass = last sentence +
   new words), stitched only on exact word-prefix match, verified by an order-aware guard
   (`GrammarGuard.strict`: content words may not change; only articles/conjunctions/prepositions/copulas may be
   added or dropped, ≤1 per 12 words). Post-speech wait no longer grows with length.
2. **Order-aware grammar guard** (also fixes a 1.x hole): the bag-of-words guard let the model swap
   "rename get username to fetch user profile" into the reverse. Now rejected (`testGuardKeepsOrder`).
3. **Pre-built audio graph**: tap/converter/graph prepared while idle without mic I/O (verified:
   `kAudioDevicePropertyDeviceIsRunningSomewhere` = 0 while idle); key-down calls only `engine.start()`.
4. **End-of-speech flush**: 300 ms of silence is fed at key-up so the last word, still being spoken as the key
   is released, is committed instead of dropped (it was dropped in the benchmark before this).
5. **Permissive content-transformation guardrails** for the on-device model: your own dictated words
   (profanity included) are punctuated, not refused. Output is length-capped relative to the input.
6. **Edit Mode safety**: fix-type instructions must pass the word guard (text inside the selection can't hijack
   them), and rewrites can't come back >3× longer unless you asked for expansion.
7. **Electron/Chromium AX on demand** (`AXManualAccessibility`) so selection, context and learning work in Slack,
   VS Code, Chrome, Cursor.
8. **Async logger** with one open handle (1.x did a stat + open + close per line on the main thread, and logged every
   modifier key).

## Measurements

Headless: `Speak --transcribe f.wav --realtime [--no-live]`, real-time 20 ms feed, same binary.
Test audio: `desktop/tests/fixtures/*.wav` plus `say -r 170` clips (30 and 120 words).

| | 1.2.1 path (`--no-live`) | 2.0 |
|---|---|---|
| 30 words | 874–919 ms | 559–565 ms |
| 28 words, thinking pauses | ~830 ms | 280–399 ms |
| 120 words | 2,004–2,051 ms | 362–472 ms |
| mic `start()` | 128–142 ms | 38–43 ms |
| first audio after key-down | 235–248 ms | 141–148 ms |
| AX snapshot (selection) | n/a | 0.7–1.3 ms |
| Edit Mode rewrite (on-device) | n/a | 330–560 ms typical |
