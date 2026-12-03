#!/usr/bin/env bash
# Build only. This script never signs, installs, bootstraps, or restarts the
# broker. It refuses to run installation implicitly.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="${DESKFUSE_V2_AUDIO_ARCH:-universal}"
OUTPUT="$ROOT/target/v2-audio-broker"
APP_REQUIREMENT=""
CORE_REQUIREMENT=""
DEFAULT_CORE_REQUIREMENT='anchor apple and (identifier "com.apple.audio.coreaudiod" or identifier "com.apple.audio.Core-Audio-Driver-Service" or identifier "com.apple.audio.Core-Audio-Driver-Service.helper")'

usage() {
  cat <<'USAGE'
Usage: scripts/build-v2-audio-broker.sh [arm64|x86_64|universal] [--out DIR]
       [--app-requirement REQUIREMENT] [--core-requirement REQUIREMENT]

Builds target/v2-audio-broker/DeskFuseAudioBroker, validates the LaunchDaemon
plist, and writes digest-bound DeskFuseAudioBroker.build.json metadata. The
previous artifact is replaced only after staging succeeds. Only compilation and
staging are performed. No codesign, install, launchctl bootstrap, sudo, or
broker execution.

If the broker is signed after this script runs, re-record the metadata so its
broker_sha256 binds to the signed binary:
  scripts/v2-audio.py record-build --binary <signed-broker> \
    --output <metadata> --architecture <arch> \
    --app-requirement <requirement>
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

case "$OUTPUT" in
  /*) ;;
  *) OUTPUT="$ROOT/$OUTPUT" ;;
esac
OUTPUT="$(/usr/bin/python3 -c 'import os,sys; print(os.path.normpath(os.path.abspath(sys.argv[1])))' "$OUTPUT")"
if [[ "$OUTPUT" == "/" ]]; then
  echo "Refusing to use the filesystem root as --out" >&2
  exit 2
fi
if [[ -L "$OUTPUT" ]]; then
  echo "Refusing a symlink --out directory: $OUTPUT" >&2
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

mkdir -p "$OUTPUT"
STAGE="$(mktemp -d "$OUTPUT/.stage.XXXXXX")"
cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT

"$CC" \
  -std=c11 \
  -fblocks \
  -fvisibility=hidden \
  -fno-common \
  -Wall -Wextra -Werror \
  -mmacosx-version-min=14.0 \
  -isysroot "$SDKROOT" \
  "${ARCH_FLAGS[@]}" \
  -O2 -g \
  -I"$ROOT/AudioBroker" \
  -I"$ROOT/CAudioRing" \
  ${DEFINES[@]+"${DEFINES[@]}"} \
  "$ROOT/AudioBroker/DeskFuseAudioBroker.c" \
  -framework SystemConfiguration \
  -framework CoreFoundation \
  -framework CoreAudio \
  -o "$STAGE/DeskFuseAudioBroker"

chmod 755 "$STAGE/DeskFuseAudioBroker"
"$PLUTIL" -lint "$ROOT/AudioBroker/com.deskfuse.v2.audio.broker.plist" >/dev/null
/usr/bin/python3 "$ROOT/scripts/v2-audio.py" record-build \
  --output "$STAGE/DeskFuseAudioBroker.build.json" \
  --binary "$STAGE/DeskFuseAudioBroker" \
  --architecture "$ARCH" \
  --app-requirement "$APP_REQUIREMENT" \
  --core-requirement "${CORE_REQUIREMENT:-$DEFAULT_CORE_REQUIREMENT}"
"/bin/mv" "$STAGE/DeskFuseAudioBroker" "$OUTPUT/DeskFuseAudioBroker"
"/bin/mv" "$STAGE/DeskFuseAudioBroker.build.json" "$OUTPUT/DeskFuseAudioBroker.build.json"
echo "Built: $OUTPUT/DeskFuseAudioBroker"
"$FILE" "$OUTPUT/DeskFuseAudioBroker"
"$OTOOL" -L "$OUTPUT/DeskFuseAudioBroker"
echo "Build metadata: $OUTPUT/DeskFuseAudioBroker.build.json"
echo "Not signed, not installed, no launchctl bootstrap was requested."
