#!/usr/bin/env bash
set -euo pipefail

# Builds, signs (Hardened Runtime), notarizes, staples, and packages ResolveSync.app
# into a universal macOS DMG + Sparkle 2 appcast entry.
#
# Usage:
#   ./macos/scripts/package_dmg.sh 1.0.0
# Optional environment variables for Developer ID signing & Apple notarization:
#   DEVELOPER_ID_APP="Developer ID Application: Your Name (TEAMID)"
#   APPLE_ID="you@example.com"
#   APPLE_APP_PASSWORD="app-specific-password"
#   APPLE_TEAM_ID="TEAMID"

VERSION="${1:-0.1.0}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
mkdir -p "$DIST_DIR"

cd "$ROOT_DIR/macos"
xcodegen generate

xcodebuild \
    -project ResolveSync.xcodeproj \
    -scheme ResolveSync \
    -configuration Release \
    -derivedDataPath build \
    MARKETING_VERSION="$VERSION" \
    CODE_SIGNING_ALLOWED=NO \
    build

APP_PATH="$ROOT_DIR/macos/build/Build/Products/Release/ResolveSync.app"
DMG_PATH="$DIST_DIR/ResolveSync-${VERSION}-universal.dmg"

if [[ -n "${DEVELOPER_ID_APP:-}" ]]; then
    echo "==> Signing ResolveSync.app with Hardened Runtime..."
    codesign --force --deep --options runtime --timestamp \
        --entitlements "$ROOT_DIR/macos/Config/ResolveSync.entitlements" \
        --sign "$DEVELOPER_ID_APP" \
        "$APP_PATH"
    codesign --verify --deep --strict --verbose=2 "$APP_PATH"
fi

echo "==> Packaging DMG at $DMG_PATH..."
STAGING="$DIST_DIR/dmg-staging"
rm -rf "$STAGING" "$DMG_PATH"
mkdir -p "$STAGING"
cp -R "$APP_PATH" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

hdiutil create \
    -volname "ResolveSync ${VERSION}" \
    -srcfolder "$STAGING" \
    -ov -format UDZO \
    "$DMG_PATH"
rm -rf "$STAGING"

if [[ -n "${DEVELOPER_ID_APP:-}" && -n "${APPLE_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" ]]; then
    echo "==> Submitting DMG to Apple Notary Service..."
    codesign --force --timestamp --sign "$DEVELOPER_ID_APP" "$DMG_PATH"
    xcrun notarytool submit "$DMG_PATH" \
        --apple-id "$APPLE_ID" \
        --password "$APPLE_APP_PASSWORD" \
        --team-id "$APPLE_TEAM_ID" \
        --wait
    xcrun stapler staple "$DMG_PATH"
fi

DMG_BYTES=$(stat -f%z "$DMG_PATH" 2>/dev/null || stat -c%s "$DMG_PATH")
PUB_DATE=$(date -Ru)
cat > "$DIST_DIR/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>ResolveSync Updates</title>
    <item>
      <title>ResolveSync ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${VERSION}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure
        url="https://github.com/Vbizen/resolve-sync/releases/download/v${VERSION}/ResolveSync-${VERSION}-universal.dmg"
        length="${DMG_BYTES}"
        type="application/octet-stream" />
    </item>
  </channel>
</rss>
EOF

echo "==> Packaged: $DMG_PATH (${DMG_BYTES} bytes)"
