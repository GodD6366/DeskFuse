#!/usr/bin/env bash
# Package v2 native DeskFuse.app, app zip, and DMG for a single macOS architecture.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: macOS packaging must run on Darwin" >&2
  exit 1
fi

for command_name in swift python3 codesign hdiutil lipo otool ditto shasum security; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "error: required command not found: $command_name" >&2
    exit 127
  fi
done

PACKAGE_MODE="homebrew"
usage() {
  echo "usage: scripts/package-macos.sh [--homebrew|--manual] (target arch via DESKFUSE_MACOS_ARCH=arm64|x86_64)" >&2
  exit 2
}
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --homebrew) PACKAGE_MODE="homebrew" ;;
    --manual) PACKAGE_MODE="manual" ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
  shift
done

MACOS_ARCH="${DESKFUSE_MACOS_ARCH:-arm64}"
case "$MACOS_ARCH" in
  arm64|x86_64) ;;
  *) echo "error: DESKFUSE_MACOS_ARCH must be arm64 or x86_64" >&2; exit 2 ;;
esac

source "$ROOT_DIR/scripts/codesign-identity.sh"
source "$ROOT_DIR/scripts/macos-codesign.sh"
deskfuse_resolve_signing_kind
REQUIRE_NOTARIZE="${DESKFUSE_REQUIRE_NOTARIZE:-0}"
SKIP_NOTARIZE="${DESKFUSE_SKIP_NOTARIZE:-0}"
if [[ "$REQUIRE_NOTARIZE" == "1" ]]; then
  if [[ "$SIGNING_KIND" != "developer-id" ]]; then
    echo "error: DESKFUSE_REQUIRE_NOTARIZE=1 requires a Developer ID Application signing identity (got $SIGNING_KIND)" >&2
    exit 1
  fi
  if ! deskfuse_notarize_credentials_ready; then
    echo "error: DESKFUSE_REQUIRE_NOTARIZE=1 requires notarization credentials (see docs/NOTARIZE.md)" >&2
    exit 1
  fi
fi
deskfuse_verify_signing_access

RELEASE_METADATA="${RELEASE_METADATA:-$ROOT_DIR/release.json}"
python3 "$ROOT_DIR/scripts/release.py" validate --descriptor "$RELEASE_METADATA"

APP_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$RELEASE_METADATA")"
BUILD_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build_number"])' "$RELEASE_METADATA")"
DMG_ASSET="$(python3 "$ROOT_DIR/scripts/distribution-config.py" --value "assets.$MACOS_ARCH")"
APP_ZIP="DeskFuse-${APP_VERSION}-${MACOS_ARCH}.zip"
UPDATE_CHANNEL="github"
if [[ "$PACKAGE_MODE" == "manual" ]]; then
  UPDATE_CHANNEL="manual"
fi

DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
mkdir -p "$DIST_DIR"
DIST_DIR="$(cd "$DIST_DIR" && pwd)"
DMG_PATH="${DMG_PATH:-$DIST_DIR/$DMG_ASSET}"
DMG_PATH="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$DMG_PATH")"

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deskfuse-v2-package.XXXXXX")"
DMG_SOURCE_DIR="$STAGING_DIR/dmg-root"
APP_BUNDLE="$DMG_SOURCE_DIR/DeskFuse.app"
RW_DMG="$STAGING_DIR/DeskFuse-rw.dmg"
MOUNT_POINT="$(mktemp -d "${TMPDIR:-/tmp}/deskfuse-dmg-layout.XXXXXX")"
ATTACHED=0

cleanup() {
  if [[ "$ATTACHED" -eq 1 ]]; then
    hdiutil detach "$MOUNT_POINT" -quiet || true
  fi
  rmdir "$MOUNT_POINT" 2>/dev/null || true
  if [[ "${DESKFUSE_KEEP_STAGING:-0}" == "1" ]]; then
    echo "staging kept: $STAGING_DIR" >&2
  else
    rm -rf "$STAGING_DIR"
  fi
}
trap cleanup EXIT

echo "packaging DeskFuse ${APP_VERSION} (build ${BUILD_VERSION}) for ${MACOS_ARCH} [channel=${UPDATE_CHANNEL}, signing=${SIGNING_KIND}]"

# Ensure DeskFuse.icns and dmg-background.tiff exist even on clean CI checkouts.
"$ROOT_DIR/scripts/generate-assets.sh"

mkdir -p "$DMG_SOURCE_DIR/.background" "$STAGING_DIR/build"
BUILD_APP_BUNDLE="$STAGING_DIR/build/DeskFuse.app"
build_args=(
  --production
  --release
  --channel "$UPDATE_CHANNEL"
  --arch "$MACOS_ARCH"
  --release-descriptor "$RELEASE_METADATA"
  --sign-identity "$CODESIGN_IDENTITY"
  --no-zip
  --output "$BUILD_APP_BUNDLE"
)
if [[ "$CODESIGN_IDENTITY" == "-" ]]; then
  build_args+=(--allow-adhoc-production)
fi
python3 "$ROOT_DIR/interop/build-native-dev-app.py" "${build_args[@]}"
mv "$BUILD_APP_BUNDLE" "$APP_BUNDLE"

codesign --verify --deep --strict "$APP_BUNDLE"

# Initial app zip (rebuilt after stapling when notarization runs).
STAGED_ZIP="$STAGING_DIR/$APP_ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$STAGED_ZIP"

cp "$ROOT_DIR/resources/generated/dmg-background.tiff" "$DMG_SOURCE_DIR/.background/installer-background.tiff"
ln -s /Applications "$DMG_SOURCE_DIR/Applications"

hdiutil create \
  -volname "DeskFuse $APP_VERSION ($BUILD_VERSION)" \
  -srcfolder "$DMG_SOURCE_DIR" \
  -ov \
  -format UDRW \
  "$RW_DMG" >/dev/null

if [[ "${DESKFUSE_DMG_FINDER_LAYOUT:-1}" != "0" ]]; then
  hdiutil attach "$RW_DMG" -noverify -readwrite -mountpoint "$MOUNT_POINT" >/dev/null
  ATTACHED=1
  if ! osascript - "$MOUNT_POINT" "$MOUNT_POINT/.background/installer-background.tiff" <<'APPLESCRIPT'
on run argv
  set mounted_folder to POSIX file (item 1 of argv) as alias
  set background_file to POSIX file (item 2 of argv) as alias
  tell application "Finder"
    set installer_window to make new Finder window
    set target of installer_window to mounted_folder
    activate
    delay 0.5
    set current view of installer_window to icon view
    set toolbar visible of installer_window to false
    set statusbar visible of installer_window to false
    set bounds of installer_window to {120, 120, 1040, 708}
    set viewOptions to the icon view options of installer_window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set text size of viewOptions to 13
    set background picture of viewOptions to background_file
    set position of item "DeskFuse.app" of installer_window to {250, 262}
    set position of item "Applications" of installer_window to {670, 262}
    update mounted_folder without registering applications
    delay 1.5
    close installer_window
  end tell
end run
APPLESCRIPT
  then
    echo "error: Finder layout automation failed; retry with DESKFUSE_DMG_FINDER_LAYOUT=0 for headless packaging" >&2
    exit 1
  fi
  for ((layout_wait = 0; layout_wait < 40; layout_wait++)); do
    [[ -s "$MOUNT_POINT/.DS_Store" ]] && break
    sleep 0.5
  done
  if [[ ! -s "$MOUNT_POINT/.DS_Store" ]]; then
    echo "error: Finder did not persist DMG layout; use DESKFUSE_DMG_FINDER_LAYOUT=0 for headless packaging" >&2
    exit 1
  fi
  hdiutil detach "$MOUNT_POINT" -quiet
  ATTACHED=0
fi

FINAL_DMG="$STAGING_DIR/$DMG_ASSET"
hdiutil convert "$RW_DMG" -ov -format UDZO -o "$FINAL_DMG" >/dev/null

if [[ "$SIGNING_KIND" == "developer-id" ]]; then
  codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$FINAL_DMG"
fi

DESKFUSE_MACOS_ARCH="$MACOS_ARCH" DESKFUSE_REQUIRE_NOTARIZE=0 "$ROOT_DIR/scripts/verify-dmg.sh" "$FINAL_DMG"

NOTARIZED=false
if [[ "$SIGNING_KIND" == "developer-id" ]] && deskfuse_notarize_credentials_ready && [[ "$SKIP_NOTARIZE" != "1" ]]; then
  "$ROOT_DIR/scripts/notarize-macos.sh" "$FINAL_DMG"
  NOTARIZED=true
  DESKFUSE_MACOS_ARCH="$MACOS_ARCH" DESKFUSE_REQUIRE_NOTARIZE=1 "$ROOT_DIR/scripts/verify-dmg.sh" "$FINAL_DMG"
  # Staple the same signed app so website / Homebrew zip downloads carry an offline ticket.
  xcrun stapler staple "$APP_BUNDLE"
  xcrun stapler validate "$APP_BUNDLE"
  codesign --verify --deep --strict "$APP_BUNDLE"
  rm -f "$STAGED_ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$STAGED_ZIP"
else
  echo "notarization: not performed"
fi

deskfuse_write_signing_status "$DIST_DIR" "$NOTARIZED"
mv "$FINAL_DMG" "$DMG_PATH"
mv "$STAGED_ZIP" "$DIST_DIR/$APP_ZIP"
if [[ ! "$RELEASE_METADATA" -ef "$DIST_DIR/release.json" ]]; then
  cp "$RELEASE_METADATA" "$DIST_DIR/release.json"
fi

(
  cd "$DIST_DIR"
  shasum -a 256 "${DMG_PATH#"$DIST_DIR/"}" "$APP_ZIP" release.json
) > "$STAGING_DIR/SHA256SUMS"
mv "$STAGING_DIR/SHA256SUMS" "$DIST_DIR/SHA256SUMS"

printf 'release: %s build %s (%s)\n' "$APP_VERSION" "$BUILD_VERSION" "$MACOS_ARCH"
printf 'app zip: %s\n' "$DIST_DIR/$APP_ZIP"
printf 'dmg: %s\n' "$DMG_PATH"
shasum -a 256 "$DMG_PATH" "$DIST_DIR/$APP_ZIP"
