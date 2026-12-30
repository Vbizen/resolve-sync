#!/usr/bin/env bash
set -euo pipefail

# ResolveSync one-line macOS installer (Apple Silicon + Intel, macOS 14+)
#
# Usage (latest official release):
#   curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash
#
# Options:
#   --version <tag>       Install a specific GitHub release tag (e.g. v0.9.1 or v0.9.0)
#   --local <file>        Install from a local .dmg or .zip file (skips download)
#   --ci-branch <branch>  Download & install latest successful CI build via GitHub CLI (`gh`)
#   --name <AppName>      Custom app bundle name (e.g. "ResolveSync 0.9.1") for side-by-side install
#   --dir <directory>     Target install directory (default: /Applications)
#   --no-launch           Do not launch ResolveSync after installing
#   -h, --help            Show this help message

REPO="Vbizen/resolve-sync"
VERSION="${RESOLVESYNC_VERSION:-}"
LOCAL_FILE=""
CI_BRANCH=""
APP_NAME="ResolveSync"
INSTALL_DIR="/Applications"
LAUNCH_AFTER=1

usage() {
    cat <<'EOF'
ResolveSync macOS Installer

Usage:
  curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash
  curl -fsSL https://raw.githubusercontent.com/Vbizen/resolve-sync/main/scripts/install_macos.sh | bash -s -- [options]

Options:
  --version <tag>       Install a specific GitHub release tag (e.g. v0.9.1)
  --local <path>        Install from an already-downloaded .dmg or .zip
  --ci-branch <branch>  Download latest green GitHub Actions artifact for <branch> (requires `gh`)
  --name <AppName>      Install as "<AppName>.app" (useful for side-by-side testing)
  --dir <directory>     Install directory (default: /Applications)
  --no-launch           Skip opening the app after installation
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            VERSION="${2:?--version requires a tag (e.g. v0.9.1)}"
            shift 2
            ;;
        --local)
            LOCAL_FILE="${2:?--local requires a .dmg or .zip file path}"
            shift 2
            ;;
        --ci-branch)
            CI_BRANCH="${2:?--ci-branch requires a branch name (e.g. release/v0.9.1)}"
            shift 2
            ;;
        --name)
            APP_NAME="${2:?--name requires an app name}"
            APP_NAME="${APP_NAME%.app}"
            shift 2
            ;;
        --dir)
            INSTALL_DIR="${2:?--dir requires a directory path}"
            shift 2
            ;;
        --no-launch)
            LAUNCH_AFTER=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: ResolveSync is a native macOS application (macOS 14 Sonoma or later)." >&2
    exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/resolvesync-install.XXXXXX")"
MOUNT_POINT=""

cleanup() {
    if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]]; then
        hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null || hdiutil detach "$MOUNT_POINT" -force -quiet 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

extract_json_urls() {
    # Zero-dependency extraction of browser_download_url strings from GitHub Release JSON
    grep -Eo '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+"' \
        | sed -E 's/^"browser_download_url"[[:space:]]*:[[:space:]]*"([^"]+)"$/\1/'
}

extract_tag_name() {
    grep -Eo '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' \
        | head -n 1 \
        | sed -E 's/^"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)"$/\1/'
}

find_app_bundle() {
    local search_root="$1"
    find "$search_root" -maxdepth 4 -type d -name "*.app" | head -n 1
}

ARCHIVE_PATH=""
EXPECTED_SHA_URL=""

if [[ -n "$LOCAL_FILE" ]]; then
    if [[ ! -e "$LOCAL_FILE" ]]; then
        echo "Error: Local file not found: $LOCAL_FILE" >&2
        exit 1
    fi
    ARCHIVE_PATH="$LOCAL_FILE"
    echo "==> Using local archive: $ARCHIVE_PATH"
elif [[ -n "$CI_BRANCH" ]]; then
    if ! command -v gh >/dev/null 2>&1; then
        echo "Error: --ci-branch requires GitHub CLI ('gh'). Install with 'brew install gh' and run 'gh auth login'." >&2
        exit 1
    fi
    echo "==> Looking up latest successful CI build on branch '$CI_BRANCH'..."
    RUN_ID="$(gh run list -R "$REPO" --branch "$CI_BRANCH" --status success --limit 1 --json databaseId --jq '.[0].databaseId')"
    if [[ -z "$RUN_ID" || "$RUN_ID" == "null" ]]; then
        echo "Error: No successful CI run found for branch '$CI_BRANCH'." >&2
        exit 1
    fi
    echo "==> Downloading ResolveSync-macos-universal artifact from CI run $RUN_ID..."
    gh run download "$RUN_ID" -R "$REPO" -n ResolveSync-macos-universal -D "$TMP_DIR/ci"
    ARCHIVE_PATH="$(find "$TMP_DIR/ci" -maxdepth 2 -type f -name "*.zip" | head -n 1)"
    if [[ -z "$ARCHIVE_PATH" ]]; then
        echo "Error: Could not find ResolveSync .zip inside downloaded CI artifact." >&2
        exit 1
    fi
else
    if [[ -n "$VERSION" ]]; then
        [[ "$VERSION" == v* ]] || VERSION="v${VERSION}"
        API_URL="https://api.github.com/repos/${REPO}/releases/tags/${VERSION}"
        echo "==> Fetching ResolveSync release ${VERSION}..."
    else
        API_URL="https://api.github.com/repos/${REPO}/releases/latest"
        echo "==> Fetching latest ResolveSync release..."
    fi

    RELEASE_JSON="$(curl -fsSL -H "Accept: application/vnd.github+json" "$API_URL")"
    RESOLVED_TAG="$(printf '%s\n' "$RELEASE_JSON" | extract_tag_name)"
    ALL_URLS="$(printf '%s\n' "$RELEASE_JSON" | extract_json_urls)"

    DOWNLOAD_URL="$(printf '%s\n' "$ALL_URLS" | grep -E 'ResolveSync-.*-universal\.dmg$' | head -n 1 || true)"
    if [[ -z "$DOWNLOAD_URL" ]]; then
        DOWNLOAD_URL="$(printf '%s\n' "$ALL_URLS" | grep -E 'ResolveSync-.*-universal\.zip$' | head -n 1 || true)"
    fi
    if [[ -z "$DOWNLOAD_URL" ]]; then
        DOWNLOAD_URL="$(printf '%s\n' "$ALL_URLS" | grep -E '\.(dmg|zip)$' | head -n 1 || true)"
    fi
    if [[ -z "$DOWNLOAD_URL" ]]; then
        echo "Error: Could not find a macOS .dmg or .zip asset in release ${RESOLVED_TAG:-unknown}." >&2
        exit 1
    fi

    ARCHIVE_NAME="$(basename "$DOWNLOAD_URL")"
    EXPECTED_SHA_URL="$(printf '%s\n' "$ALL_URLS" | grep -F "${ARCHIVE_NAME}.sha256" | head -n 1 || true)"
    ARCHIVE_PATH="$TMP_DIR/$ARCHIVE_NAME"

    echo "==> Downloading ${ARCHIVE_NAME} (${RESOLVED_TAG:-latest})..."
    curl -fL --progress-bar "$DOWNLOAD_URL" -o "$ARCHIVE_PATH"

    if [[ -n "$EXPECTED_SHA_URL" ]]; then
        echo "==> Verifying SHA-256 checksum..."
        EXPECTED_SHA="$(curl -fsSL "$EXPECTED_SHA_URL" | awk '{print $1}')"
        ACTUAL_SHA="$(shasum -a 256 "$ARCHIVE_PATH" | awk '{print $1}')"
        if [[ -n "$EXPECTED_SHA" && "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
            echo "Error: SHA-256 mismatch! Expected $EXPECTED_SHA, got $ACTUAL_SHA." >&2
            exit 1
        fi
        echo "    SHA-256 verified: $ACTUAL_SHA"
    fi
fi

SOURCE_APP=""
case "$ARCHIVE_PATH" in
    *.dmg|*.DMG)
        MOUNT_POINT="$TMP_DIR/dmg-mount"
        mkdir -p "$MOUNT_POINT"
        echo "==> Mounting DMG..."
        hdiutil attach "$ARCHIVE_PATH" -mountpoint "$MOUNT_POINT" -nobrowse -readonly -quiet
        SOURCE_APP="$(find_app_bundle "$MOUNT_POINT")"
        ;;
    *.zip|*.ZIP)
        UNZIP_DIR="$TMP_DIR/unzip"
        mkdir -p "$UNZIP_DIR"
        echo "==> Extracting ZIP..."
        ditto -x -k "$ARCHIVE_PATH" "$UNZIP_DIR"
        SOURCE_APP="$(find_app_bundle "$UNZIP_DIR")"
        # Handle double-zipped GitHub Actions artifacts gracefully
        if [[ -z "$SOURCE_APP" ]]; then
            INNER_ZIP="$(find "$UNZIP_DIR" -maxdepth 2 -type f -name "*.zip" | head -n 1 || true)"
            if [[ -n "$INNER_ZIP" ]]; then
                mkdir -p "$TMP_DIR/unzip2"
                ditto -x -k "$INNER_ZIP" "$TMP_DIR/unzip2"
                SOURCE_APP="$(find_app_bundle "$TMP_DIR/unzip2")"
            fi
        fi
        ;;
    *.app)
        SOURCE_APP="$ARCHIVE_PATH"
        ;;
    *)
        echo "Error: Unsupported archive format: $ARCHIVE_PATH (expected .dmg or .zip)" >&2
        exit 1
        ;;
esac

if [[ -z "$SOURCE_APP" || ! -d "$SOURCE_APP" ]]; then
    echo "Error: Could not locate ResolveSync.app inside archive." >&2
    exit 1
fi

DEST_APP="${INSTALL_DIR}/${APP_NAME}.app"
mkdir -p "$INSTALL_DIR"

if [[ -w "$INSTALL_DIR" ]]; then
    SUDO_CMD=""
else
    echo "==> Administrator permission required to install into ${INSTALL_DIR}..."
    SUDO_CMD="sudo"
fi

STAGED_APP="${INSTALL_DIR}/.${APP_NAME}.installing.$$.app"
BACKUP_APP="${INSTALL_DIR}/.${APP_NAME}.previous.$$.app"

echo "==> Installing to ${DEST_APP}..."
$SUDO_CMD rm -rf "$STAGED_APP" "$BACKUP_APP"
$SUDO_CMD ditto "$SOURCE_APP" "$STAGED_APP"
$SUDO_CMD xattr -cr "$STAGED_APP"

if [[ -d "$DEST_APP" ]]; then
    $SUDO_CMD mv "$DEST_APP" "$BACKUP_APP"
fi

if $SUDO_CMD mv "$STAGED_APP" "$DEST_APP"; then
    $SUDO_CMD rm -rf "$BACKUP_APP"
else
    echo "Error: Failed to move new app into place; restoring previous installation..." >&2
    if [[ -d "$BACKUP_APP" ]]; then
        $SUDO_CMD mv "$BACKUP_APP" "$DEST_APP"
    fi
    $SUDO_CMD rm -rf "$STAGED_APP"
    exit 1
fi

INSTALLED_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$DEST_APP/Contents/Info.plist" 2>/dev/null || echo 'unknown')"
ARCH_INFO="$(lipo -info "$DEST_APP/Contents/MacOS/ResolveSync" 2>/dev/null || true)"
SIGN_STATUS="verified"
if ! codesign --verify --deep --strict "$DEST_APP" 2>/dev/null; then
    SIGN_STATUS="warning (signature check returned non-zero)"
fi

echo ""
echo "✓ Installed ${APP_NAME}.app (v${INSTALLED_VER}) to ${DEST_APP}"
echo "  Bundle signature: ${SIGN_STATUS}"
if [[ -n "$ARCH_INFO" ]]; then
    echo "  ${ARCH_INFO}"
fi

if [[ "$LAUNCH_AFTER" -eq 1 ]]; then
    echo "==> Launching ${APP_NAME}..."
    open "$DEST_APP"
fi
