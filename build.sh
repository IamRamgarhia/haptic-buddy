#!/bin/bash
# Builds HapticBuddy.app (menu-bar app) on a Mac with Xcode command line tools.
set -e
cd "$(dirname "$0")"
swift build -c release
APP=HapticBuddy.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/release/HapticBuddy "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>HapticBuddy</string>
<key>CFBundleIdentifier</key><string>local.hapticbuddy</string>
<key>CFBundleExecutable</key><string>HapticBuddy</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSScreenCaptureUsageDescription</key><string>Used to listen to game audio and turn it into controller vibration.</string>
</dict></plist>
PL
# Sign with a stable identity so macOS keeps the Screen Recording / Input Monitoring permission
# across rebuilds (ad-hoc signatures change every build, which silently voids the permission).
# Override with SIGN_ID="..." ./build.sh
ID="${SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)}"
if [ -n "$ID" ]; then
  codesign --force --deep -s "$ID" "$APP"
  echo "Signed with: $ID"
else
  codesign --force --deep -s - "$APP"
  echo "WARNING: no signing identity found, ad-hoc signed. macOS will ask for permissions again after each rebuild."
fi
echo "Built $APP. Run: open $APP"
