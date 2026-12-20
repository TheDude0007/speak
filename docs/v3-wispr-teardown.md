# Wispr Flow 1.6.1869 teardown (Dec 20)

Sources: Wispr's own help pages (IDE use, live transcript), its settings and pricing
screens, the app's shipped code (main bundle, 12 MB), its native helper
("Wispr Flow Companion") and the input method bundled inside it. Nothing was run.

REA static analysis of the main bundle (app.asar sha256 0a2cda8e…, evidence
ev_f765faf4…): the whole 12 MB bundle parsed, 2,616 modules, 13,769 findings;
semantic coverage is partial (budget limits), so absence of a fact is not proof.
Six natively signed files differ from the archive's declared hashes (expected
after code signing).

## What Wispr is building, from its own switch list

The main bundle carries 285 named feature switches with their defaults. The
dictation ones tell us where they think dictation is still broken:

| Switch | Default | What it is |
|---|---|---|
| input-method-insertion | off | A real macOS input method (WisprInputMethod.app, `insertText:replacementRange:`) that types text into the field with no clipboard |
| paste-boundary-verification | off | After pasting, check the focused field actually got the text |
| failed-paste-notification | on | Tell you when the paste didn't land |
| coding-cli-detection | off | Spot claude, codex, gemini, aider, cline, cursor-agent, opencode, qwen running in a terminal |
| terminal-as-ai-prompts | off | Treat terminals as AI prompt boxes |
| trailing-boundary-nbsp | off | Keep the space between dictated text and the text after the caret |
| secure-input-system-check | off | Check macOS Secure Input before dictating |
| dictionary-phrase-learning | off | Learn whole phrases (not single words) from your corrections |
| nonsense-transcription-toast | off | An AI check that warns when a transcript makes no sense |
| owner-voiceprint-shadow | off | Your-voice detection, in "shadow" testing; clips go to an internal review server |
| auto-detect-instruct-mode | off | Guess whether you're dictating or giving a command |
| field-owned-caret-context | off | Read the caret position from the field itself |
| ide-file-names-out-of-ax-context | on | Pull IDE file names separately for file tagging |

Most of what they are still testing, Speak either already ships or can ship on-device.

## What Wispr sends off the machine with each dictation

Observed in the request builder: the app, the text before / selected / after
the caret, nearby on-screen text, the window's accessibility HTML, the list of
apps you dictated into, plus your audio. The local database also has columns for
audio, a screenshot and OCR'd words per dictation. Speak sends none of this.

Not dictation, but worth knowing: its "automations" feature starts OpenAI's
Codex with `sandbox_mode="danger-full-access"` and `approval_policy="never"`.

## Keep (rebuilt Speak's way: on-device, nothing stored in plain text)

1. **Code-aware dictation.** Read visible identifiers and file names from the
   front editor (Cursor, VS Code, Windsurf, Xcode) and give them to the
   recognizer as context words, and to Meaning Lock as protected names. "index
   dot ts" becomes `index.ts`, "user ID" becomes `userId` when that name is on screen.
2. **Coding-agent terminals.** When Claude Code, Codex, Gemini CLI etc. are
   running: plain text only, no list or markdown formatting, long text pasted
   in pieces the CLI won't drop.
3. **Paste check.** After any paste, read the field back. If the text isn't
   there, keep it on the clipboard and say "⌃⌘V to paste it".
4. **No-clipboard typing (input method).** The best insertion route there is.
   Wispr built it and left it off. Speak can ship it as an opt-in.
5. **Secure Input.** When a password field has Secure Input on: don't insert,
   don't keep history.
6. **Phrase learning.** Extend edit learning from single words to phrases.
7. **Garbage guard.** If the recognizer's confidence is very low and Voice Lock
   says it wasn't you, show it instead of typing it.
8. **Spacing at both edges** of the insertion (Speak's SmartJoin already does the
   left side).

## Ditch

- Notetaker: meeting recording, speaker naming, live transcript, search, export.
- Connectors (Gmail, Slack, Calendar), MCP access to your notes, Ask Anything.
- Screenshots, OCR and window HTML as "context".
- Cloud sync, team workspace, leaderboards, streaks, weekly word limits.
- Focus Mode (blocking apps and sites), todos, "memory", automations.
- Its "Paste last transcript" (Cmd+Ctrl+V): Speak already has ⌃⌘V.

## From the Notetaker docs: the one idea worth taking

Wispr labels speech "You" (mic) and "Them" (meeting audio) and warns that
"speech containing more than one voice can sometimes carry your name". That is
the same problem Voice Lock solves word by word, on-device, today.
