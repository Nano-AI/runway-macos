#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

BUILD_CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
    BUILD_CONFIG="debug"
elif [[ "${1:-}" == "--release" || -z "${1:-}" ]]; then
    BUILD_CONFIG="release"
else
    echo "Usage: $0 [--release|--debug]" >&2
    exit 1
fi

APP_NAME="Runway"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
PLIST_SRC="$ROOT_DIR/Resources/Info.plist"
PLIST_DST="$CONTENTS_DIR/Info.plist"

echo "==> Building ${APP_NAME} (${BUILD_CONFIG})..."
cd "$ROOT_DIR"
swift build -c "$BUILD_CONFIG" --product "$APP_NAME"

BIN_DIR="$(swift build -c "$BUILD_CONFIG" --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: Built executable not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE" "$DIST_DIR/AgentStatus.app"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

cp "$PLIST_SRC" "$PLIST_DST"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
    echo "==> Copying SwiftPM resource bundle $(basename "$bundle")..."
    cp -R "$bundle" "$RESOURCES_DIR/"
done
shopt -u nullglob

echo "==> Validating Info.plist..."
plutil -lint "$PLIST_DST"

echo "==> Ad-hoc code signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Verifying signature..."
codesign --verify --verbose "$APP_BUNDLE"

echo "==> Done: ${APP_BUNDLE}"
