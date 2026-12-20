# Speak 3

**[speak-dictation.vercel.app](https://speak-dictation.vercel.app)** · **[Download for Mac](https://github.com/TheDude0007/speak/releases/latest/download/Speak-mac.zip)** · dictation free forever · on-device

Push-to-talk dictation for macOS 26. Hold a key, talk, let go: text appears at your cursor in any app.
Fully on-device. 2.3 MB. No account, no network, no telemetry.

## New in Speak 3

- **Voice Lock**: learns your voice on this Mac (per microphone) and leaves out words from other voices: a video, the TV, someone nearby.
- **Meaning Lock**: grammar cleanup may fix punctuation and wording, but never changes a negation, number, date or name. If it tries, your words are put back.
- **Raw Swap** (⌃⌘Z): flips the last dictation between cleaned up and exactly what was heard, in place.
- **Typing without the clipboard**: single lines are typed as key events; each insert is checked where the field can be read, and a route that didn't land in an app is skipped there from then on.
- **Never loses a word**: if the text can't land (no text box, focus moved), it's held and ⌃⌘V types it. If you switch apps mid-dictation, it goes back to the field you started in.
- **Password fields**: Speak won't listen in one, and stops and discards the audio if one takes focus.
- **Garbage guard**: unclear speech, or mostly another voice, is shown instead of typed.
- **Spell to teach**: "Garchar, spelled G A R C H A R" types and learns the word. Phrase learning from your fixes, and a never-learn list (menu → *Words Speak learned*).
- **Code projects**: identifiers and file names come from the project on disk ("index dot ts" → `index.ts`); in Claude Code, Codex, Gemini CLI and other terminal agents, files are tagged (`@src/index.ts`).
- **Hands-free safety**: after 2 minutes with no new words it warns, then stops.
- **Private by default**: history and voice profiles are encrypted (AES-256-GCM, key in the Keychain), the log holds no transcripts, card and ID numbers are masked in history, and the pop-up never appears in screenshots or screen sharing.

How it compares with Wispr Flow: `docs/v3-wispr-teardown.md` and [speak-dictation.vercel.app/vs-wispr-flow](https://speak-dictation.vercel.app/vs-wispr-flow).

## Use

| Gesture | Result |
|---|---|
| **Hold** the dictation key (default `fn`/🌐) | Records while held, types on release |
| **Double-tap** | Hands-free; tap once more to finish |
| **Select text, then hold** | **Edit Mode**: say the change ("make this more professional", "turn this into a list", "translate to Spanish") and the selection is rewritten in place |
| **Esc** | Cancel, nothing typed |
| **⌃⌘V** | Paste the last dictation again |
| Brush the key once / use it in a shortcut (fn+←) | Ignored |

### What it understands

- **"send it" / "press enter"** at the end types the text and presses Return (chat apps, terminals, AI prompts).
  "Can you send it to Sam" stays text.
- **Self-corrections**: "coffee at 2, actually 3" → "coffee at 3". "Tuesday, no wait, Wednesday" → "Wednesday".
  It only fires when both sides are the same kind of value (numbers/times, weekdays, months), so ordinary "actually" is never touched.
- **No period at the end** of a dictation (a word or phrase is typed bare; sentence breaks inside a longer dictation stay; `?` and `!` stay). Menu → *End each dictation with a period* turns it back on.
- **"new line"**, **"new paragraph"**, **"scratch that"**. Fillers (um, uh) are removed.
- **Snippets**: say just the trigger ("my signature") and the expansion is typed verbatim.

### What it adapts to

- **On-screen context**: names, jargon and code identifiers already in the field or window title (read via Accessibility,
  no screenshots) bias recognition for this dictation.
- **App styles**: casual in chat apps (lowercase starts, no closing period), code-aware in editors and terminals
  (spoken "get user name" → `getUserName` when that identifier is on screen), standard elsewhere. Override per app.
- **Learns from your corrections**: fix a misheard word by hand after dictating and Speak adds the right spelling
  to its vocabulary ("Learned “GEMNIsound”").
- **Whisper mode**: slow automatic gain (up to +18 dB) for quiet, close-mic speech.
- **Device changes** (AirPods connect, mic unplugged) mid-dictation are recovered without losing the session.
- **Silent mic**: "Didn't hear anything" instead of silently typing nothing.

Everything lives in `~/Library/Application Support/Speak/dictionary.json` (menu → *Edit dictionary, snippets & styles*):

```json
{
  "vocabulary":   ["GEMNIsound", "Garchar"],                 // biases recognition toward these spellings
  "replacements": { "gemini sound": "GEMNIsound" },          // spoken phrase -> exact output, anywhere
  "snippets":     { "my signature": "Best,\nYour Name" },    // whole utterance -> verbatim text
  "styles":       { "com.apple.mail": "standard", "com.tinyspeck.slackmacgap": "casual" },
  "instructions": "British spelling. Never use exclamation marks.", // Edit Mode + Claude polish preferences
  "learned":      ["Priya"]                                   // added automatically from your corrections
}
```

## Speed

**Live grammar.** On-device Apple Intelligence fixes punctuation and grammar. In 1.x it ran after you stopped
talking, so the wait grew with length (2 s for a 120-word dictation). Speak 2 punctuates the stable part of the
live transcript *while you talk*. At key-up only the last sentence plus the newest words are left. Every
stitched result must pass an order-aware word guard: content words are never added, dropped, swapped or moved.
If it fails, Speak falls back to the full pass.

| After you stop talking (same audio, real-time feed, M-series MacBook Pro) | 1.2.1 | **2.0** |
|---|---|---|
| 8 s / 30 words | 912 ms | **559 ms** |
| 16 s / 28 words (`desktop/tests/fixtures/pauses.wav`) | ~830 ms | **280 ms** |
| 34 s / 120 words | 2,051 ms | **362–472 ms** (flat: no longer grows with length) |

| Key press → microphone | 1.2.1 | **2.0** |
|---|---|---|
| `engine.start()` returns | 128–142 ms | **38–43 ms** (audio graph pre-built while idle; mic stays off) |
| first audio buffer | ~240 ms | **~143 ms** (the remaining ~100 ms is the mic hardware waking; *Instant start* makes it 0) |

## Versus Aqua Voice on this Mac (measured 2026-12-08)

| | Aqua Voice 0.22.38 | Speak 2 |
|---|---|---|
| App size | 573 MB | **1.6 MB** (≈360× smaller) |
| Memory, idle | 691 MB across 9 processes | **54 MB**, 1 process (≈13×) |
| CPU, idle | ~1.1% | **0.0%** |
| Mic start (Aqua's own `mic_timings.json`, n=1,539) | median 243 ms, p90 389 ms, worst 17.7 s | 143 ms first audio, 0 with instant start |
| Recognition | cloud websocket, account, word cap / paywall on free plan | on-device, offline, unlimited |
| Failure modes Aqua recorded on this Mac | "No internet" ×56, "Connection dropped" ×46, "Upgrade required" ×242, session time limits | none of these can happen |
| Edit Mode / Command Mode | cloud | on-device (Apple Intelligence), Claude optional |
| Telemetry | Sentry + PostHog | none |

## Options (menu bar)

- **Instant start**: keeps the mic open with a rolling 0.5 s memory buffer, so a word you start as you press the key isn't clipped. The orange mic indicator stays on. Off by default.
- **AI polish with Claude** (off by default): sends the *text only* to Claude, used for polish and for Edit Mode when on. Key in the Keychain; any error falls back to on-device.
- Every Speak 2 feature has its own toggle.

## Build

```sh
swift test               # 24 core tests (gestures, cleanup, commands, backtrack, styles, context, learning, guards, splicing)
scripts/build-app.sh     # release build, signs with your Apple Development cert, installs ~/Applications/Speak.app
Speak --transcribe f.wav --realtime [--no-live]   # headless pipeline + latency breakdown (SPEAK_STYLE, SPEAK_CONTEXT env)
Speak --edit "selected text" "spoken instruction" # Edit Mode on-device, timed
Speak --ax-selftest                               # AX paths against the focused text field (insert, context, learning, selection)
open -a Speak --args --mic-test 2 [--preload]     # live mic path + open latency, see ~/Library/Logs/Speak.log
```

## Layout

```
Sources/SpeakCore/   HotkeyMachine, TextCleaner, SmartJoin, PauseRepair + GrammarGuard,
                     VoiceCommands + Backtrack, WritingStyle, ContextHarvester, IdentifierMatcher,
                     EditLearner, Splice                                   — pure, tested
Sources/Speak/       main (menu bar + controller), Pipeline (live grammar), SpeechEngine, SmartGrammar (+ Edit Mode),
                     AudioCapture, HotkeyTap, GlobalHotKey, Inserter, HUD, Store, Polisher, Log
```
