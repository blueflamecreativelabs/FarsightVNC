#!/bin/sh
# Builds FarsightVNC.app (macOS) from the Swift package.
# Usage: scripts/make-app.sh [debug|release]   → build/FarsightVNC.app
# Set SIGN_IDENTITY="Developer ID Application: …" to sign with the hardened runtime and
# FarsightVNC-Direct.entitlements (no iCloud or Keychain groups: those need a provisioning
# profile, so use the Xcode project for them). Otherwise it is signed with your Apple
# Development identity when you have one (see below), or ad-hoc.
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

# An Apple Development identity (free with any Apple ID: Xcode → Settings → Accounts →
# Manage Certificates) carries a team ID. The login keychain keys "Always Allow" to that team,
# so saved passwords stay available across rebuilds. Self-signed and ad-hoc signatures have
# no team, so the keychain tracks each build by its hash and asks again after every rebuild.
DEV_IDENTITY="${DEV_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n 's/.*\([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' | head -n 1)}"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp \
    --entitlements "$ROOT/Apps/macOS/FarsightVNC-Direct.entitlements" --sign "$SIGN_IDENTITY" "$APP"
elif [ -n "$DEV_IDENTITY" ]; then
  codesign --force --sign "$DEV_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($VERSION)"
