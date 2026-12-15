#!/bin/zsh
# Builds "Clicker Receiver.app" (menu-bar app), installs it in ~/Applications and starts it.
# It registers itself to start at login on first launch.
set -euo pipefail
cd "$(dirname "$0")"

NAME="Clicker Receiver"
APP="build/$NAME.app"
DEST="$HOME/Applications/$NAME.app"
ICON_SRC="../ios/Clicker/Assets.xcassets/AppIcon.appiconset/icon-1024.png"

rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 ClickerReceiver.swift \
  -o "$APP/Contents/MacOS/ClickerReceiver"

# App icon (same artwork as the iPhone app)
ICONSET=build/AppIcon.iconset && mkdir -p $ICONSET
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICON_SRC" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ICON_SRC" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns $ICONSET -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>com.sahbifaidi.clicker.receiver</string>
  <key>CFBundleExecutable</key><string>ClickerReceiver</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Clicker Receiver connects to the Clicker app on your iPhone over Bluetooth.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Clicker Receiver changes the Mac's volume when you use the sound buttons on your iPhone.</string>
</dict>
</plist>
EOF

# Sign with the Apple Development certificate if there is one, so macOS keeps the
# Bluetooth/Accessibility/Screen Recording permissions across rebuilds.
# (by certificate hash: the same name can appear twice in the keychain)
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Signed with: ${IDENTITY:-ad-hoc}"

# Install and (re)start
pkill -x ClickerReceiver 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$DEST" && cp -R "$APP" "$DEST"
open "$DEST"
echo "Installed and started: $DEST"
