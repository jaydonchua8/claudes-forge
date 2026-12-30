#!/bin/sh
# Builds NotchForge.app and installs it to ~/Applications.
set -e
cd "$(dirname "$0")"
APP=build/NotchForge.app
rm -rf build
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/NotchForge" Sources/main.swift Sources/ClaudeWatch.swift Sources/Voice.swift Sources/Talk.swift Sources/Office.swift Sources/Ideas.swift
mkdir -p "$APP/Contents/Resources"
cp office/index.html "$APP/Contents/Resources/office.html"
rm -f "$HOME/.notchforge/office.html"   # a tried-out version is now the real one
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>dev.jaydon.notchforge</string>
  <key>CFBundleName</key><string>NotchForge</string>
  <key>CFBundleExecutable</key><string>NotchForge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>So you can hold F5 and talk to Claude. Your voice is turned into text on this Mac.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Turns what you say while holding F5 into text, on this Mac.</string>
</dict>
</plist>
EOF
codesign --force -s - "$APP" >/dev/null 2>&1
mkdir -p "$HOME/Applications"
pkill -x NotchForge 2>/dev/null || true
rm -rf "$HOME/Applications/NotchForge.app"
cp -R "$APP" "$HOME/Applications/NotchForge.app"
# macOS ties the Accessibility and Microphone permissions to the exact build. Clear this app's old entries so it asks again.
tccutil reset Microphone dev.jaydon.notchforge >/dev/null 2>&1 || true
tccutil reset Accessibility dev.jaydon.notchforge >/dev/null 2>&1 || true
echo "built $HOME/Applications/NotchForge.app"
