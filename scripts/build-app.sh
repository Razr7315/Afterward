#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Afterward.app"
ZIP="$ROOT/dist/Afterward-0.1.0-macOS.zip"

cd "$ROOT"
swift build -c release

rm -rf "$ROOT/dist"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/Afterward" "$APP/Contents/MacOS/Afterward"
cp "$ROOT/Packaging/Info.plist" "$APP/Contents/Info.plist"

# Apple Silicon requires code pages to carry a signature. This ad-hoc signature
# has no developer identity and does not bypass Gatekeeper or notarization.
codesign --force --deep --sign - "$APP"

plutil -lint "$APP/Contents/Info.plist"
codesign --verify --deep --strict "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

echo "Built: $APP"
echo "Share: $ZIP"
