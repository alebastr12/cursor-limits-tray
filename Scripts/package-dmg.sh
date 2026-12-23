#!/usr/bin/env bash
# Build a drag-to-Applications .dmg (optionally signed and notarized).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
  VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo "0.2.39")"
  VERSION="${VERSION#v}"
fi

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  ./Scripts/build-app.sh
fi

DIST="$ROOT/dist"
APP="$DIST/TrayAILimits.app"
STAGE="$DIST/dmg-stage"
VOL="Tray AI limits"
DMG_TMP="$DIST/TrayAILimits-${VERSION}-tmp.dmg"
DMG="$DIST/TrayAILimits-${VERSION}.dmg"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  if ! xcrun stapler validate "$APP" >/dev/null 2>&1; then
    ./Scripts/notarize.sh "$APP"
  fi
fi

rm -rf "$STAGE" "$DMG_TMP" "$DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

# ~160MB RW image is plenty for this tiny binary; hdiutil will compact on convert.
SIZE_MB=64
hdiutil create \
  -volname "$VOL" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDRW \
  -size "${SIZE_MB}m" \
  "$DMG_TMP" >/dev/null

# Compact to compressed UDZO for distribution
hdiutil convert "$DMG_TMP" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -f "$DMG_TMP"
rm -rf "$STAGE"

IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}')}"
if [[ "$IDENTITY" == Developer\ ID\ Application:* ]]; then
  codesign --force --timestamp --sign "$IDENTITY" "$DMG" >/dev/null
fi

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  ./Scripts/notarize.sh "$DMG"
fi

# Stable alias
cp -f "$DMG" "$DIST/TrayAILimits-macOS.dmg"

echo "Built $DMG"
echo "Also: $DIST/TrayAILimits-macOS.dmg"
ls -lh "$DMG" "$DIST/TrayAILimits-macOS.dmg"
