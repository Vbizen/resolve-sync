#!/usr/bin/env bash
set -euo pipefail

# Builds, signs (Developer ID + Hardened Runtime if configured, otherwise ad-hoc),
# optionally notarizes, and packages ResolveSync.app into a universal macOS DMG + ZIP
# plus a Sparkle 2 appcast.xml for GitHub Releases.
#
# Usage:
#   ./macos/scripts/package_dmg.sh 0.9.1
# Optional environment variables for Developer ID signing, notarization, and Sparkle EdDSA:
#   DEVELOPER_ID_APP="Developer ID Application: Your Name (TEAMID)"
#   APPLE_ID="you@example.com"
#   APPLE_APP_PASSWORD="app-specific-password"
#   APPLE_TEAM_ID="TEAMID"
#   SPARKLE_ED_SIGNATURE="base64-ed25519-signature-of-dmg"

VERSION="${1:-0.9.1}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
mkdir -p "$DIST_DIR"

cd "$ROOT_DIR/macos"
xcodegen generate

xcodebuild \
    -project ResolveSync.xcodeproj \
    -scheme ResolveSync \
    -configuration Release \
    -destination "generic/platform=macOS" \
    -derivedDataPath build \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$VERSION" \
    CODE_SIGNING_ALLOWED=NO \
    build

APP_PATH="$ROOT_DIR/macos/build/Build/Products/Release/ResolveSync.app"
ARCHS_INFO="$(lipo -info "$APP_PATH/Contents/MacOS/ResolveSync")"
echo "==> Verified binary architectures: $ARCHS_INFO"
echo "$ARCHS_INFO" | grep -q "arm64"
echo "$ARCHS_INFO" | grep -q "x86_64"
DMG_PATH="$DIST_DIR/ResolveSync-${VERSION}-universal.dmg"
ZIP_PATH="$DIST_DIR/ResolveSync-${VERSION}-universal.zip"

if [[ -n "${DEVELOPER_ID_APP:-}" ]]; then
    echo "==> Signing ResolveSync.app with Developer ID + Hardened Runtime..."
    codesign --force --deep --options runtime --timestamp \
        --entitlements "$ROOT_DIR/macos/Config/ResolveSync.entitlements" \
        --sign "$DEVELOPER_ID_APP" \
        "$APP_PATH"
    codesign --verify --deep --strict --verbose=2 "$APP_PATH"
else
    echo "==> Ad-hoc signing ResolveSync.app (open-source community build)..."
    codesign --force --deep --sign - "$APP_PATH"
fi

echo "==> Packaging ZIP at $ZIP_PATH..."
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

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

echo "==> Generating SHA-256 checksums..."
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG_PATH")" > "$(basename "$DMG_PATH").sha256")
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$ZIP_PATH")" > "$(basename "$ZIP_PATH").sha256")

DMG_BYTES=$(stat -f%z "$DMG_PATH" 2>/dev/null || stat -c%s "$DMG_PATH")
PUB_DATE=$(date -Ru)
RELEASE_URL="https://github.com/Vbizen/resolve-sync/releases/tag/v${VERSION}"
DMG_URL="https://github.com/Vbizen/resolve-sync/releases/download/v${VERSION}/ResolveSync-${VERSION}-universal.dmg"

if [[ -n "${SPARKLE_ED_SIGNATURE:-}" ]]; then
    cat > "$DIST_DIR/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>ResolveSync Updates</title>
    <link>https://github.com/Vbizen/resolve-sync/releases</link>
    <item>
      <title>ResolveSync ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <link>${RELEASE_URL}</link>
      <sparkle:version>${VERSION}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure
        url="${DMG_URL}"
        length="${DMG_BYTES}"
        type="application/octet-stream"
        sparkle:edSignature="${SPARKLE_ED_SIGNATURE}" />
    </item>
  </channel>
</rss>
EOF
else
    # Open-source ad-hoc build: publish a Sparkle 2 informational update pointing
    # straight to the GitHub Release DMG so users get native update notifications
    # without unsigned-archive validation errors.
    cat > "$DIST_DIR/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>ResolveSync Updates</title>
    <link>https://github.com/Vbizen/resolve-sync/releases</link>
    <item>
      <title>ResolveSync ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <link>${RELEASE_URL}</link>
      <sparkle:version>${VERSION}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <sparkle:informationalUpdate />
      <description><![CDATA[<p>ResolveSync <strong>v${VERSION}</strong> is now available on GitHub Releases. Click <em>Learn More</em> to download the latest Universal macOS DMG.</p>]]></description>
    </item>
  </channel>
</rss>
EOF
fi

echo "==> Packaged: $DMG_PATH (${DMG_BYTES} bytes) and $ZIP_PATH"
