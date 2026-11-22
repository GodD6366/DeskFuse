#!/usr/bin/env bash
# Destructive installation helper. It is intentionally guarded and was not run
# while producing the virtual-microphone implementation. The artifact must be
# signed before this script will accept it. Distribution/notarization checks
# belong to the later installer workflow; this script does not establish them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/target/v2-audio-broker/DeskFuseAudioBroker"
PLIST_SOURCE="$ROOT/native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist"
TARGET="/Library/PrivilegedHelperTools/com.deskfuse.v2.audio.broker"
PLIST_TARGET="/Library/LaunchDaemons/com.deskfuse.v2.audio.broker.plist"
LABEL="system/com.deskfuse.v2.audio.broker"

if [[ "${1:-}" != "--confirm-install" ]]; then
  cat >&2 <<'USAGE'
Refusing to modify the system without --confirm-install.

This installs a root LaunchDaemon and grants the virtual-microphone broker a
Mach service. It is not part of the build or test flow. Run only after signing
and notarization, and only on a machine you are prepared to modify.
USAGE
  exit 2
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "install-v2-audio-broker.sh must run as root" >&2
  exit 1
fi
if [[ ! -x "$SOURCE" ]]; then
  echo "Missing $SOURCE; run scripts/build-v2-audio-broker.sh first" >&2
  exit 1
fi

/usr/bin/codesign --verify --strict "$SOURCE" >/dev/null

/usr/bin/install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
/usr/bin/install -o root -g wheel -m 755 "$SOURCE" "$TARGET"
/usr/bin/install -o root -g wheel -m 644 "$PLIST_SOURCE" "$PLIST_TARGET"
/usr/bin/plutil -lint "$PLIST_TARGET" >/dev/null

/usr/bin/launchctl bootout "$LABEL" 2>/dev/null || true
/usr/bin/launchctl bootstrap system "$PLIST_TARGET"
/usr/bin/launchctl enable "$LABEL"
/usr/bin/launchctl kickstart -k "$LABEL"

echo "Installed $LABEL. This script does not verify or configure the code-signing requirements."
