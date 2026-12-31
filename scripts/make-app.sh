#!/bin/sh
# Builds FarsightVNC.app (macOS) from the Swift package.
# Usage: scripts/make-app.sh [debug|release]   → build/FarsightVNC.app
# Set SIGN_IDENTITY="Developer ID Application: …" to sign with the hardened runtime and
# FarsightVNC-Direct.entitlements (no iCloud or Keychain groups: those need a provisioning
# profile, so use the Xcode project for them). Otherwise it is signed with the local identity
# from scripts/make-local-signing-cert.sh when present, or ad-hoc.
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

LOCAL_IDENTITY="${LOCAL_SIGN_IDENTITY:-Farsight Local Signing}"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp \
    --entitlements "$ROOT/Apps/macOS/FarsightVNC-Direct.entitlements" --sign "$SIGN_IDENTITY" "$APP"
elif security find-certificate -c "$LOCAL_IDENTITY" >/dev/null 2>&1; then
  # Same certificate every build (scripts/make-local-signing-cert.sh), so the Keychain keeps
  # recognising the app and "Always Allow" sticks across rebuilds.
  codesign --force --sign "$LOCAL_IDENTITY" "$APP"
else
  # Ad-hoc signature: runs locally, but every build looks new to the Keychain, which asks for
  # your login password again. Run scripts/make-local-signing-cert.sh once to avoid that.
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($VERSION)"
