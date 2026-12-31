#!/bin/sh
# Builds FarsightVNC.app (macOS) from the Swift package.
# Usage: scripts/make-app.sh [debug|release]   → build/FarsightVNC.app
set -eu
CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
swift build -c "$CONFIG" --product FarsightVNC
BIN="$(swift build -c "$CONFIG" --show-bin-path)/FarsightVNC"
APP="$ROOT/build/FarsightVNC.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FarsightVNC"
cp "$ROOT/Apps/macOS/Info.plist" "$APP/Contents/Info.plist"
# Ad-hoc signature so Gatekeeper and the Keychain accept the local build.
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
