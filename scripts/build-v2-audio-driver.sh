#!/usr/bin/env bash
# Build only. This script never signs, installs, restarts coreaudiod, or touches
# /Library/Audio/Plug-Ins/HAL. It refuses to run installation implicitly.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="${DESKFUSE_V2_AUDIO_ARCH:-universal}"
OUTPUT="$ROOT/target/v2-audio-driver"
CONFIGURATION="release"

usage() {
  cat <<'EOF'
Usage: scripts/build-v2-audio-driver.sh [arm64|x86_64|universal] [--out DIR] [--debug]

Builds target/v2-audio-driver/DeskFuseV2AudioDriver.driver.
Only compilation and bundle staging are performed. No codesign, install,
sudo, coreaudiod restart, App launch, or system audio setting change.
EOF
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
    --debug)
      CONFIGURATION="debug"
      shift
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

if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == */CommandLineTools ]]; then
  for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-beta.app/Contents/Developer; do
    if [[ -d "$candidate" ]]; then
      export DEVELOPER_DIR="$candidate"
      break
    fi
  done
fi

CC="$(xcrun --sdk macosx --find clang)"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
PLUTIL="$(xcrun --find plutil)"
FILE="$(xcrun --find file)"
NM="$(xcrun --find nm)"
OTOOL="$(xcrun --find otool)"
DITTO="/usr/bin/ditto"

case "$CONFIGURATION" in
  debug) OPTIMIZATION=(-O0 -g) ;;
  *) OPTIMIZATION=(-O2 -g) ;;
esac

case "$ARCH" in
  arm64) ARCH_FLAGS=(-arch arm64) ;;
  x86_64) ARCH_FLAGS=(-arch x86_64) ;;
  universal) ARCH_FLAGS=(-arch arm64 -arch x86_64) ;;
esac

BUNDLE="$OUTPUT/DeskFuseV2AudioDriver.driver"
STAGE="$OUTPUT/.stage"
rm -rf "$STAGE" "$BUNDLE"
mkdir -p "$STAGE/Contents/MacOS"

"$DITTO" "$ROOT/native/macos/AudioDriver/Info.plist" "$STAGE/Contents/Info.plist"
printf 'BNDL????' > "$STAGE/Contents/PkgInfo"
"$PLUTIL" -lint "$STAGE/Contents/Info.plist" >/dev/null

"$CC" \
  -std=c11 \
  -fblocks \
  -fvisibility=hidden \
  -fno-common \
  -Wall -Wextra -Werror \
  -mmacosx-version-min=15.0 \
  -isysroot "$SDKROOT" \
  "${ARCH_FLAGS[@]}" \
  "${OPTIMIZATION[@]}" \
  -I"$ROOT/native/macos/AudioDriver" \
  -I"$ROOT/native/macos/CAudioRing/include" \
  -bundle \
  "$ROOT/native/macos/AudioDriver/DFVirtualMicrophoneDriver.c" \
  "$ROOT/native/macos/CAudioRing/deskfuse_audio_ring.c" \
  "$ROOT/native/macos/CAudioRing/deskfuse_audio_broker_client.c" \
  -framework CoreAudio \
  -framework CoreFoundation \
  -o "$STAGE/Contents/MacOS/DeskFuseV2AudioDriver"

chmod 755 "$STAGE/Contents/MacOS/DeskFuseV2AudioDriver"
/bin/mv "$STAGE" "$BUNDLE"

if ! "$NM" -gU "$BUNDLE/Contents/MacOS/DeskFuseV2AudioDriver" \
    | /usr/bin/grep -q 'DeskFuseV2AudioEntryPoint'; then
  echo "Missing exported DeskFuseV2AudioEntryPoint" >&2
  exit 1
fi

echo "Built: $BUNDLE"
"$FILE" "$BUNDLE/Contents/MacOS/DeskFuseV2AudioDriver"
"$OTOOL" -L "$BUNDLE/Contents/MacOS/DeskFuseV2AudioDriver"
echo "Not signed, not installed, no coreaudiod restart was requested."
