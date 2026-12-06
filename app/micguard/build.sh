#!/bin/zsh
# Separate build for micguard (does not touch the Agents app build).
set -e
cd "${0:A:h}"
APP=${APP_OUT:-MicGuard.app}
mkdir -p $APP/Contents/MacOS
cat > $APP/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.micguard</string>
<key>CFBundleName</key><string>MicGuard</string>
<key>CFBundleExecutable</key><string>micguard</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSMicrophoneUsageDescription</key><string>MicGuard listens for "hey Codex / Claude / Grok" and mutes the Mac mic so only the iPhone Agents app hears you.</string>
<key>NSAudioCaptureUsageDescription</key><string>MicGuard listens to what the Mac speakers play so it can cancel that echo from the wake-word mic.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>MicGuard recognizes the wake words on-device.</string>
</dict></plist>
P
# 20261026-devchange: tiny ObjC shim so NSException from AVAudioEngine (installTap/start) is catchable.
mkdir -p tmp
xcrun clang -c -fobjc-arc -O2 -target arm64-apple-macos26.0 src/ObjCCatch.m -o tmp/ObjCCatch.o
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos26.0 -import-objc-header src/ObjCCatch.h src/main.swift src/reftap.swift tmp/ObjCCatch.o -o $APP/Contents/MacOS/micguard \
  -framework AVFoundation -framework Speech -framework CoreAudio -framework AppKit -framework Foundation
codesign --force --sign "Apple Development: YOUR NAME (YOUR_TEAM_ID)" --identifier com.example.micguard $APP
echo built
