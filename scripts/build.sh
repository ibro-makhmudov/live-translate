#!/bin/bash
# Builds LiveTranslate.app into ./build. Signing it again changes its identity for macOS,
# so after every rebuild the "System Audio Recording" permission is asked once more.
set -euo pipefail
cd "$(dirname "$0")/.."

BREW="$(brew --prefix)"
swift build -c release -Xcc "-I$BREW/include" -Xlinker "-L$BREW/lib"

APP=build/LiveTranslate.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/LiveTranslate" "$APP/Contents/MacOS/LiveTranslate"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.local.livetranslate</string>
  <key>CFBundleName</key><string>LiveTranslate</string>
  <key>CFBundleExecutable</key><string>LiveTranslate</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>LiveTranslate listens to the sound of your call to translate it into English. The audio is processed on this Mac only.</string>
  <key>NSMicrophoneUsageDescription</key><string>LiveTranslate listens to your microphone to translate your own speech. The audio is processed on this Mac only.</string>
</dict></plist>
PLIST
codesign --force --sign - --identifier dev.local.livetranslate "$APP"
echo "Built $APP"
