#!/usr/bin/env bash
# Build only. This script never signs, installs, bootstraps, or restarts the
# broker. It refuses to run installation implicitly.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="${DESKFUSE_V2_AUDIO_ARCH:-universal}"
OUTPUT="$ROOT/target/v2-audio-broker"
APP_REQUIREMENT=""
CORE_REQUIREMENT=""

usage() {
  cat <<'USAGE'
Usage: scripts/build-v2-audio-broker.sh [arm64|x86_64|universal] [--out DIR]
       [--app-requirement REQUIREMENT] [--core-requirement REQUIREMENT]

Builds target/v2-audio-broker/DeskFuseAudioBroker and stages the LaunchDaemon
plist. Only compilation and staging are performed. No codesign, install,
launchctl bootstrap, sudo, or broker execution.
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
    --app-requirement)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      APP_REQUIREMENT="$2"
      shift 2
      ;;
    --core-requirement)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      CORE_REQUIREMENT="$2"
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
OTOOL="$(xcrun --find otool)"

case "$ARCH" in
  arm64) ARCH_FLAGS=(-arch arm64) ;;
  x86_64) ARCH_FLAGS=(-arch x86_64) ;;
  universal) ARCH_FLAGS=(-arch arm64 -arch x86_64) ;;
esac

escape_c_string() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

DEFINES=()
if [[ -n "$APP_REQUIREMENT" ]]; then
  DEFINES+=("-DDFAB_APP_PEER_REQUIREMENT=\"$(escape_c_string "$APP_REQUIREMENT")\"")
else
  echo "Warning: no --app-requirement supplied; the built broker will refuse to serve until rebuilt with a team-pinned requirement." >&2
fi
if [[ -n "$CORE_REQUIREMENT" ]]; then
  DEFINES+=("-DDFAB_CORE_PEER_REQUIREMENT=\"$(escape_c_string "$CORE_REQUIREMENT")\"")
fi

STAGE="$OUTPUT/.stage"
rm -rf "$STAGE" "$OUTPUT/DeskFuseAudioBroker"
mkdir -p "$STAGE"

"$CC" \
  -std=c11 \
  -fblocks \
  -fvisibility=hidden \
  -fno-common \
  -Wall -Wextra -Werror \
  -mmacosx-version-min=15.0 \
  -isysroot "$SDKROOT" \
  "${ARCH_FLAGS[@]}" \
  -O2 -g \
  -I"$ROOT/native/macos/AudioBroker" \
  -I"$ROOT/native/macos/CAudioRing" \
  ${DEFINES[@]+"${DEFINES[@]}"} \
  "$ROOT/native/macos/AudioBroker/DeskFuseAudioBroker.c" \
  -framework SystemConfiguration \
  -framework CoreFoundation \
  -o "$STAGE/DeskFuseAudioBroker"

chmod 755 "$STAGE/DeskFuseAudioBroker"
/bin/mv "$STAGE/DeskFuseAudioBroker" "$OUTPUT/DeskFuseAudioBroker"
"$PLUTIL" -lint "$ROOT/native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist" >/dev/null
echo "Built: $OUTPUT/DeskFuseAudioBroker"
"$FILE" "$OUTPUT/DeskFuseAudioBroker"
"$OTOOL" -L "$OUTPUT/DeskFuseAudioBroker"
echo "Not signed, not installed, no launchctl bootstrap was requested."
