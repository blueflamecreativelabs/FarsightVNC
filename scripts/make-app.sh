#!/bin/sh
# Builds FarsightVNC.app (macOS) from the Swift package.
# Usage: scripts/make-app.sh [debug|release]   → build/FarsightVNC.app
# Set SIGN_IDENTITY="Developer ID Application: …" to sign with the hardened runtime and
# FarsightVNC-Direct.entitlements (no iCloud or Keychain groups: those need a provisioning
# profile, so use the Xcode project for them); otherwise the app is ad-hoc signed for local use.
set -eu
CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION="$(tr -d '[:space:]' < VERSION)"
swift build -c "$CONFIG" --product FarsightVNC
BIN="$(swift build -c "$CONFIG" --show-bin-path)/FarsightVNC"
APP="$ROOT/build/FarsightVNC.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FarsightVNC"
cp "$ROOT/Apps/macOS/Info.plist" "$APP/Contents/Info.plist"
PLIST="$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$PLIST"

# Icon, accent colour and brand mark from the shared asset catalog (falls back to the .icns).
if xcrun --find actool >/dev/null 2>&1; then
  xcrun actool "$ROOT/Apps/Shared/Assets.xcassets" --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 14.0 --app-icon AppIcon --accent-color AccentColor \
    --output-partial-info-plist "$ROOT/build/assets-info.plist" >/dev/null
else
  cp "$ROOT/Apps/macOS/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp \
    --entitlements "$ROOT/Apps/macOS/FarsightVNC-Direct.entitlements" --sign "$SIGN_IDENTITY" "$APP"
else
  # Ad-hoc signature so Gatekeeper and the Keychain accept the local build.
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($VERSION)"
