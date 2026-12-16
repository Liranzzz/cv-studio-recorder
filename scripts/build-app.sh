#!/bin/bash
# Builds "build/CV Studio Recorder.app" (menu-bar app bundle with Info.plist, URL scheme and icon).
# Set SIGN_IDENTITY="Developer ID Application: ..." to sign with a real identity; defaults to ad-hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/CV Studio Recorder.app"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/CVStudioRecorder"

[ -f Support/AppIcon.icns ] || swift scripts/make-icon.swift Support/AppIcon.icns

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/CVStudioRecorder"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"

echo "Built $APP"
echo "Install: cp -R \"$APP\" /Applications/ && open \"/Applications/CV Studio Recorder.app\""
