#!/usr/bin/env bash
# Build only. This script never signs, installs, launches, or probes hardware.
# It compiles an independent snapshot of the HID++ core plus the recovery
# helper so the helper can be reviewed before Package.swift is updated.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="${DESKFUSE_V2_HID_HELPER_ARCH:-universal}"
OUTPUT="$ROOT/target/v2-hid-helper"

usage() {
  cat <<'USAGE'
Usage: scripts/build-v2-hid-helper.sh [arm64|x86_64|universal] [--out DIR]

Builds target/v2-hid-helper/DeskFuseHIDRecoveryHelper and a small build
metadata file. Only compilation is performed: no codesign, no install, no
IOHIDManager start, no device write, and the helper is never executed.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    arm64|x86_64|universal)
      ARCH="$1"
      shift
      ;;
    --out)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      OUTPUT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$ARCH" in
  arm64|x86_64|universal) ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

[[ -n "$OUTPUT" ]] || { echo "Empty --out" >&2; exit 2; }
case "$OUTPUT" in
  /*) ;;
  *) OUTPUT="$ROOT/$OUTPUT" ;;
esac
OUTPUT="$(/usr/bin/python3 -c 'import os,sys; print(os.path.normpath(os.path.abspath(sys.argv[1])))' "$OUTPUT")"
if [[ "$OUTPUT" == "/" || -L "$OUTPUT" ]]; then
  echo "Refusing unsafe --out: $OUTPUT" >&2
  exit 2
fi

if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == */CommandLineTools ]]; then
  for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-beta.app/Contents/Developer; do
    if [[ -d "$candidate" ]]; then
      export DEVELOPER_DIR="$candidate"
      break
    fi
  done
fi

SWIFTC="$(xcrun --find swiftc)"
SDKROOT="$(xcrun --show-sdk-path)"
LIPO="$(xcrun --find lipo)"
FILE="$(xcrun --find file)"
OTOOL="$(xcrun --find otool)"

CORE_SOURCES=(
  "$ROOT"/DeskFuseCore/Concurrency/Mutex.swift
  "$ROOT"/DeskFuseCore/HIDPP/*.swift
  "$ROOT"/DeskFuseCore/Mouse/MouseProfile.swift
  "$ROOT"/DeskFuseCore/Mouse/MouseIntentResolver.swift
  "$ROOT"/DeskFuseCore/Mouse/MouseIntentState.swift
  "$ROOT"/DeskFuseCore/Input/NativePairingClock.swift
  "$ROOT"/DeskFuseCore/Input/InputTypes.swift
  "$ROOT"/DeskFuseCore/Input/InputExecutionThread.swift
  "$ROOT"/DeskFuseCore/Input/InputReceiver.swift
  "$ROOT"/DeskFuseCore/Input/MacInputEnvironment.swift
  "$ROOT"/DeskFuseCore/Input/MacCapsLockState.swift
  "$ROOT"/DeskFuseCore/Input/MacSyntheticInput.swift
  "$ROOT"/DeskFuseCore/Input/MacInputCapture.swift
  "$ROOT"/DeskFuseCore/Input/MacInputSink.swift
)
HELPER_SOURCES=("$ROOT"/DeskFuseHIDRecoveryHelper/*.swift)

mkdir -p "$OUTPUT"
STAGE="$(mktemp -d "$OUTPUT/.stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

build_arch() {
  local arch="$1"
  local target="${arch}-apple-macos14.0"
  local arch_dir="$STAGE/$arch"
  local module_dir="$arch_dir/module"
  local library="$arch_dir/libDeskFuseCore.a"
  local binary="$arch_dir/DeskFuseHIDRecoveryHelper"

  mkdir -p "$module_dir"

  "$SWIFTC" \
    -emit-library -static \
    -emit-module \
    -emit-module-path "$module_dir/DeskFuseCore.swiftmodule" \
    -module-name DeskFuseCore \
    -swift-version 6 \
    -warnings-as-errors \
    -target "$target" \
    -sdk "$SDKROOT" \
    "${CORE_SOURCES[@]}" \
    -o "$library"

  "$SWIFTC" \
    -emit-executable \
    -module-name DeskFuseHIDRecoveryHelper \
    -swift-version 6 \
    -warnings-as-errors \
    -target "$target" \
    -sdk "$SDKROOT" \
    -I "$module_dir" \
    -L "$arch_dir" \
    -lDeskFuseCore \
    -framework IOKit \
    -framework CoreGraphics \
    -framework AppKit \
    "${HELPER_SOURCES[@]}" \
    -o "$binary"

  chmod 755 "$binary"
}

if [[ "$ARCH" == "universal" ]]; then
  build_arch arm64
  build_arch x86_64
  "$LIPO" -create \
    "$STAGE/arm64/DeskFuseHIDRecoveryHelper" \
    "$STAGE/x86_64/DeskFuseHIDRecoveryHelper" \
    -output "$STAGE/DeskFuseHIDRecoveryHelper"
else
  build_arch "$ARCH"
  /bin/cp "$STAGE/$ARCH/DeskFuseHIDRecoveryHelper" \
    "$STAGE/DeskFuseHIDRecoveryHelper"
fi

chmod 755 "$STAGE/DeskFuseHIDRecoveryHelper"
built_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$STAGE/DeskFuseHIDRecoveryHelper.build.json" <<EOF
{
  "architecture": "$ARCH",
  "builtAt": "$built_at",
  "signed": false,
  "installed": false,
  "executed": false,
  "packageSwiftUpdated": false
}
EOF

/bin/mv "$STAGE/DeskFuseHIDRecoveryHelper" "$OUTPUT/DeskFuseHIDRecoveryHelper"
/bin/mv "$STAGE/DeskFuseHIDRecoveryHelper.build.json" "$OUTPUT/DeskFuseHIDRecoveryHelper.build.json"

echo "Built: $OUTPUT/DeskFuseHIDRecoveryHelper"
"$FILE" "$OUTPUT/DeskFuseHIDRecoveryHelper"
"$OTOOL" -L "$OUTPUT/DeskFuseHIDRecoveryHelper"
echo "Build metadata: $OUTPUT/DeskFuseHIDRecoveryHelper.build.json"
echo "Not signed, not installed, not executed; Package.swift was not modified."
