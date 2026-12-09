#!/bin/zsh
# Builds a shareable zip: universal (Apple Silicon + Intel), signed, with install notes.
# Usage: scripts/package.sh   ->  build/Speak-<version>.zip
set -euo pipefail
cd "${0:A:h}/.."
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)

swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/Speak
STAGE=build/share/Speak
rm -rf build/share && mkdir -p "$STAGE/Speak.app/Contents/MacOS" "$STAGE/Speak.app/Contents/Resources"
cp "$BIN" "$STAGE/Speak.app/Contents/MacOS/Speak"
cp Resources/Info.plist "$STAGE/Speak.app/Contents/Info.plist"
[[ -f build/AppIcon.icns ]] || scripts/build-app.sh --no-install >/dev/null
cp build/AppIcon.icns "$STAGE/Speak.app/Contents/Resources/AppIcon.icns"

# Prefer Developer ID (no warning after notarization); else Apple Development.
IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')
[[ -n "$IDENTITY" ]] || IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/{print $2; exit}')
codesign --force --options runtime --timestamp=none --sign "${IDENTITY:--}" \
  --entitlements Resources/Speak.entitlements "$STAGE/Speak.app"
codesign --verify --strict "$STAGE/Speak.app"

cat > "$STAGE/How to install.txt" <<TXT
Speak ${VERSION}: hold a key, talk, let go. Text appears wherever you're typing.
Free and open source. Your voice never leaves your Mac. Requires macOS 26 (Tahoe).

INSTALL
1. Drag Speak.app into your Applications folder.
2. Double-click Speak. macOS says it "cannot be verified": click Done.
   (Speak is a free app from an independent developer, not from the App Store.)
3. Open System Settings > Privacy & Security, scroll down, click "Open Anyway"
   next to Speak and confirm. You only do this once.
4. Speak opens a setup window: click Allow for Microphone and Accessibility.
5. Click the practice box, hold fn and talk. Let go and your words appear.

TIPS
- If fn opens the emoji picker, click "Fix fn key" in the setup window, or pick
  another key from the waveform icon in the menu bar.
- Turn on Apple Intelligence (System Settings) for smart punctuation and voice editing.
- Select text and hold fn to edit it by voice. End with "send it" to press Return.
- Menu bar icon > Check for updates.

https://github.com/TheDude0007/speak
TXT

OUT=build/Speak-${VERSION}.zip
rm -f "$OUT"
ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$OUT"
rm -rf build/share   # zip only; no loose copy of the app left behind
cp "$OUT" build/Speak-mac.zip   # stable name for the "latest" download link
echo "Signed with: ${IDENTITY:-ad-hoc}"
ls -lh "$OUT"
