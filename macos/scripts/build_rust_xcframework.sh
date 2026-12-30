#!/usr/bin/env bash
set -euo pipefail

# Builds a universal macOS (arm64 + x86_64) XCFramework for `sync-ffi` and
# regenerates Swift UniFFI bindings into `macos/Generated/`.
# Run on macOS with Xcode Command Line Tools + rustup targets installed:
#   rustup target add aarch64-apple-darwin x86_64-apple-darwin

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"

# Ensure all Rust, C/C++ (AAF shim), and SIMD assembly (blake3) object files match
# the Xcode project's macOS 14.0 Sonoma minimum deployment target on newer SDK hosts.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export CMAKE_OSX_DEPLOYMENT_TARGET="${CMAKE_OSX_DEPLOYMENT_TARGET:-14.0}"

echo "==> Building resolve_sync_core for aarch64-apple-darwin (macOS ${MACOSX_DEPLOYMENT_TARGET}+)..."
cargo build --release -p sync-ffi --lib --target aarch64-apple-darwin

echo "==> Building resolve_sync_core for x86_64-apple-darwin (macOS ${MACOSX_DEPLOYMENT_TARGET}+)..."
cargo build --release -p sync-ffi --lib --target x86_64-apple-darwin

echo "==> Regenerating Swift UniFFI bindings..."
rm -rf macos/Generated
mkdir -p macos/Generated
HOST_TRIPLE="$(rustc -vV | awk '/^host:/ {print $2}')"
cargo run -p sync-ffi --bin uniffi-bindgen -- generate \
    --library "target/${HOST_TRIPLE}/release/libresolve_sync_core.dylib" \
    --language swift \
    --out-dir macos/Generated

echo "==> Creating universal static library with lipo..."
UNIV_DIR="target/universal-macos/release"
mkdir -p "$UNIV_DIR"
lipo -create \
    target/aarch64-apple-darwin/release/libresolve_sync_core.a \
    target/x86_64-apple-darwin/release/libresolve_sync_core.a \
    -output "$UNIV_DIR/libresolve_sync_core.a"

echo "==> Packaging ResolveSyncCore.xcframework..."
HEADERS_DIR="target/universal-macos/headers"
rm -rf "$HEADERS_DIR" macos/Frameworks/ResolveSyncCore.xcframework
mkdir -p "$HEADERS_DIR" macos/Frameworks
cp macos/Generated/resolve_sync_coreFFI.h "$HEADERS_DIR/"
cp macos/Generated/resolve_sync_coreFFI.modulemap "$HEADERS_DIR/module.modulemap"

xcodebuild -create-xcframework \
    -library "$UNIV_DIR/libresolve_sync_core.a" \
    -headers "$HEADERS_DIR" \
    -output macos/Frameworks/ResolveSyncCore.xcframework

echo "==> Bundling pure-Python pyaaf2==1.7.1 for native linked-media .aaf export..."
rm -rf macos/Resources/aaf_vendor
mkdir -p macos/Resources/aaf_vendor
python3 -m pip install --no-deps --upgrade --target macos/Resources/aaf_vendor pyaaf2==1.7.1

echo "==> Done! Run 'cd macos && xcodegen generate && open ResolveSync.xcodeproj'"
