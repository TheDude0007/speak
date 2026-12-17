#!/bin/zsh
# Records four short takes of YOUR voice through Speak's own mic path, to tune Voice Lock.
# Audio stays on this Mac in a private temp folder (mode 700); nothing is uploaded.
# Usage: scripts/voice-study.sh [output-dir]
set -u
OUT=${1:-${TMPDIR:-/tmp/}speak-voice-study}
ROOT="${0:A:h}/.."
APP="${ROOT:A}/build/Speak.app"   # a test copy; your everyday Speak is left alone
LOG="$HOME/Library/Logs/Speak-mictest.wav"
if [[ ! -x "$APP/Contents/MacOS/Speak" ]]; then
  print "✗ No test copy of Speak yet. Run: scripts/build-app.sh --no-install"; exit 1
fi
mkdir -p "$OUT" && chmod 700 "$OUT"

countdown() { for i in 3 2 1; do print -n "$i… "; sleep 1; done; print "GO"; }

take() {  # name seconds instructions [background-voice-cmd]
  local name=$1 secs=$2 what=$3 bg=${4:-}
  print "\n━━━ Take: $name ($secs s) ━━━"
  print "$what"
  sleep 4; countdown
  rm -f "$LOG"
  open -n -W -a "$APP" --args --mic-test "$secs" &
  local rec=$!
  if [[ -n $bg ]]; then (eval "$bg") & fi
  wait $rec
  sleep 0.5
  if [[ -f $LOG ]]; then mv "$LOG" "$OUT/$name.wav"; chmod 600 "$OUT/$name.wav"; print "✓ saved $name"
  else print "✗ $name: nothing recorded. Stopping here, no need to do the other takes."; exit 1; fi
  python3 -I - "$OUT/$name.wav" <<'PY' || { print "✗ $name is silent. Allow Speak in System Settings > Privacy & Security > Microphone, then run this again."; exit 1; }
import array, sys
d = open(sys.argv[1], "rb").read()
i = d.find(b"data")
b = d[i + 8:] if i >= 0 else b""
a = array.array("h", b[:len(b) // 2 * 2])
sys.exit(0 if a and max(abs(x) for x in a) > 200 else 1)
PY
}

print "Voice study: 4 takes, about 1½ minutes. Sit where you normally dictate."
take normal 15 "Speak normally, like dictating a message. Say anything, e.g. what you did today."
take soft 14 "First half at normal volume. Then trail off: say the second half QUIETLY, like an aside, turned slightly away."
take room 18 "Say one sentence, then STOP talking while the Mac plays another voice. When it finishes, say one more sentence." \
  "sleep 5; say -v Daniel -r 185 'Did anyone see the game last night? It was absolutely unbelievable, honestly.'"
take over 15 "Keep talking the whole time, even while the Mac plays another voice under you." \
  "sleep 3; say -v Daniel -r 185 'So the meeting moved to Thursday, and nobody told the design team about the new budget at all.'"
print "\nDone. Recordings: $OUT"
