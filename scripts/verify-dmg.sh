#!/usr/bin/env bash
# Read-only verifier for a packaged v2 DeskFuse DMG.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: DMG verification must run on Darwin" >&2
  exit 1
fi

for command_name in hdiutil codesign lipo otool python3; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "error: required command not found: $command_name" >&2
    exit 127
  fi
done

MACOS_ARCH="${DESKFUSE_MACOS_ARCH:-arm64}"
case "$MACOS_ARCH" in
  arm64) EXPECTED_ARCH="arm64"; ARTIFACT_SUFFIX="arm64" ;;
  x86_64) EXPECTED_ARCH="x86_64"; ARTIFACT_SUFFIX="x86_64" ;;
  *) echo "error: DESKFUSE_MACOS_ARCH must be arm64 or x86_64" >&2; exit 2 ;;
esac

DMG_PATH="${1:-${DMG_PATH:-$ROOT_DIR/dist/DeskFuse-$ARTIFACT_SUFFIX.dmg}}"
if [[ ! -f "$DMG_PATH" ]]; then
  echo "error: DMG not found: $DMG_PATH" >&2
  exit 1
fi

hdiutil verify "$DMG_PATH" >/dev/null
MOUNT_POINT="$(mktemp -d "${TMPDIR:-/tmp}/deskfuse-dmg.XXXXXX")"
ATTACHED=0
cleanup() {
  if [[ "$ATTACHED" -eq 1 ]]; then
    hdiutil detach "$MOUNT_POINT" -quiet || true
  fi
  rmdir "$MOUNT_POINT" 2>/dev/null || true
}
trap cleanup EXIT

hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_POINT" >/dev/null
ATTACHED=1

APP_BUNDLE="$MOUNT_POINT/DeskFuse.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
BINARY_PATH="$CONTENTS_DIR/MacOS/deskfuse-app"
INFO_PLIST="$CONTENTS_DIR/Info.plist"

[[ -d "$APP_BUNDLE" ]] || { echo "error: DeskFuse.app missing from DMG" >&2; exit 1; }
[[ -x "$BINARY_PATH" ]] || { echo "error: deskfuse-app missing or not executable" >&2; exit 1; }
[[ -f "$INFO_PLIST" ]] || { echo "error: Info.plist missing" >&2; exit 1; }
[[ -L "$MOUNT_POINT/Applications" && "$(readlink "$MOUNT_POINT/Applications")" == "/Applications" ]] || {
  echo "error: Applications shortcut missing or wrong target" >&2
  exit 1
}
[[ -f "$MOUNT_POINT/.background/installer-background.tiff" ]] || {
  echo "error: installer background missing" >&2
  exit 1
}
if [[ "${DESKFUSE_DMG_FINDER_LAYOUT:-1}" != "0" ]]; then
  [[ -f "$MOUNT_POINT/.DS_Store" ]] || { echo "error: Finder layout missing" >&2; exit 1; }
fi
[[ ! -e "$CONTENTS_DIR/Resources/DeskFuse.entitlements" ]] || {
  echo "error: entitlements must not be shipped in Contents/Resources" >&2
  exit 1
}

python3 - "$MOUNT_POINT" <<'PYLAYOUT'
import pathlib, sys
mount = pathlib.Path(sys.argv[1])
visible = {path.name for path in mount.iterdir() if not path.name.startswith('.')}
if visible != {'DeskFuse.app', 'Applications'}:
    raise SystemExit(f"error: unexpected DMG contents: {visible}")
PYLAYOUT

for resource in DeskFuse.icns LICENSE PRIVACY.md THIRD_PARTY_NOTICES.md LICENSE-LUCIDE LICENSE-OPUS previous-installation.json release.json update-channel; do
  [[ -s "$CONTENTS_DIR/Resources/$resource" ]] || { echo "error: bundle resource missing: $resource" >&2; exit 1; }
done

shopt -s nullglob
resource_bundles=("$CONTENTS_DIR/Resources/"*_DeskFuseApp.bundle)
shopt -u nullglob
if [[ "${#resource_bundles[@]}" -lt 1 ]]; then
  echo "error: SwiftPM DeskFuseApp resource bundle missing" >&2
  exit 1
fi

UPDATE_CHANNEL="$(cat "$CONTENTS_DIR/Resources/update-channel")"
case "$UPDATE_CHANNEL" in
  lan|github|manual) ;;
  *) echo "error: invalid update channel: $UPDATE_CHANNEL" >&2; exit 1 ;;
esac

python3 - "$CONTENTS_DIR/Resources/Metadata.appintents/extract.actionsdata" "$CONTENTS_DIR/Resources/Metadata.appintents/version.json" <<'PYINTENTS'
import json, pathlib, sys
actions_path, version_path = map(pathlib.Path, sys.argv[1:3])
if not actions_path.is_file() or not actions_path.stat().st_size:
    raise SystemExit("error: App Intents actionsdata missing")
if not version_path.is_file() or not version_path.stat().st_size:
    raise SystemExit("error: App Intents version.json missing")
text = json.dumps(json.loads(actions_path.read_text()), ensure_ascii=False)
for required in ("RunWorkflowIntent", "RunWorkflowRuleIntent", "WorkflowEntity", "WorkflowRuleEntity"):
    if required not in text:
        raise SystemExit(f"error: App Intents metadata missing {required}")
PYINTENTS

HELPER_BINARIES=(
  "$CONTENTS_DIR/Helpers/DeskFuseOCRWorker"
  "$CONTENTS_DIR/Helpers/DeskFuseClipboardWorker"
  "$CONTENTS_DIR/Helpers/DeskFuseHIDRecoveryHelper"
  "$CONTENTS_DIR/Helpers/DeskFuseUpdateHelper"
  "$CONTENTS_DIR/Helpers/DeskFuseRemoteAppDock"
  "$CONTENTS_DIR/Helpers/deskfuse"
  "$CONTENTS_DIR/PlugIns/DeskFuseFinder.appex/Contents/MacOS/DeskFuseFinder"
)
ALL_BINARIES=("$BINARY_PATH" "${HELPER_BINARIES[@]}")
for bin in "${ALL_BINARIES[@]}"; do
  [[ -x "$bin" ]] || { echo "error: missing executable: $bin" >&2; exit 1; }
  arch="$(lipo -archs "$bin")"
  [[ "$arch" == "$EXPECTED_ARCH" ]] || { echo "error: expected $EXPECTED_ARCH for $bin, got $arch" >&2; exit 1; }
  codesign --verify --strict "$bin"
done

python3 "$ROOT_DIR/scripts/macos-rpaths.py" "${ALL_BINARIES[@]}"

python3 - "${ALL_BINARIES[@]}" <<'PYMACHO'
import re, subprocess, sys
for binary in sys.argv[1:]:
    load = subprocess.check_output(["otool", "-l", binary], text=True)
    versions = re.findall(r"\bminos\s+(\d+\.\d+)", load)
    if not versions or any(tuple(map(int, v.split("."))) > (14, 0) for v in versions):
        raise SystemExit(f"error: unsupported deployment target in {binary}: {versions}")
    sdks = re.findall(r"\bsdk\s+(\d+\.\d+)", load)
    if binary.endswith("/deskfuse-app") and (not sdks or any(int(v.split(".")[0]) < 26 for v in sdks)):
        raise SystemExit(f"error: Liquid Glass requires macOS 26+ SDK: {sdks}")
    links = subprocess.check_output(["otool", "-L", binary], text=True)
    foreign = [
        line.strip().split(" (", 1)[0]
        for line in links.splitlines()[1:]
        if line.strip() and not line.strip().startswith(("/System/Library/", "/usr/lib/"))
    ]
    if foreign:
        raise SystemExit(f"error: non-system dynamic library in {binary}: {foreign}")
    if binary.endswith("/deskfuse-app") and "SwiftUI.framework" not in links:
        raise SystemExit("error: SwiftUI.framework dependency missing")
    print(f"Mach-O: {binary.rsplit('/', 1)[-1]} minos={versions[0]} sdk={sdks[0] if sdks else 'unknown'}")
PYMACHO

AUDIO_TOOLS="$CONTENTS_DIR/Resources/AudioTools"
[[ -x "$AUDIO_TOOLS/manage-v2-audio.sh" ]] || { echo "error: manage-v2-audio.sh missing" >&2; exit 1; }
[[ -s "$AUDIO_TOOLS/com.deskfuse.v2.audio.broker.plist" ]] || { echo "error: audio broker plist missing" >&2; exit 1; }

codesign --verify --deep --strict "$APP_BUNDLE"

SIGNING_INFO="$(codesign -dv --verbose=4 "$APP_BUNDLE" 2>&1)"
SIGNING_AUTHORITY="$(printf '%s\n' "$SIGNING_INFO" | sed -n 's/^Authority=//p' | head -n 1)"
TEAM_ID="$(printf '%s\n' "$SIGNING_INFO" | sed -n 's/^TeamIdentifier=//p' | head -n 1)"
RUNTIME_FLAG="$(printf '%s\n' "$SIGNING_INFO" | sed -n 's/^CodeDirectory.*flags=//p' | head -n 1)"
if [[ -n "$SIGNING_AUTHORITY" && "$TEAM_ID" != "not set" ]]; then
  SIGNING_STATUS="$SIGNING_AUTHORITY (Team ID $TEAM_ID)"
else
  SIGNING_STATUS="ad-hoc"
fi

if [[ "$SIGNING_STATUS" != "ad-hoc" ]]; then
  BROKER_BIN="$AUDIO_TOOLS/DeskFuseAudioBroker"
  BROKER_META="$AUDIO_TOOLS/DeskFuseAudioBroker.build.json"
  DRIVER_BUNDLE="$AUDIO_TOOLS/DeskFuseV2AudioDriver.driver"
  DRIVER_BIN="$DRIVER_BUNDLE/Contents/MacOS/DeskFuseV2AudioDriver"
  [[ -x "$BROKER_BIN" && -s "$BROKER_META" && -x "$DRIVER_BIN" ]] || {
    echo "error: team-signed package must bundle signed audio broker and HAL driver" >&2
    exit 1
  }
  [[ "$(lipo -archs "$BROKER_BIN")" == "$EXPECTED_ARCH" ]] || { echo "error: audio broker arch mismatch" >&2; exit 1; }
  [[ "$(lipo -archs "$DRIVER_BIN")" == "$EXPECTED_ARCH" ]] || { echo "error: audio driver arch mismatch" >&2; exit 1; }
  codesign --verify --strict "$BROKER_BIN"
  codesign --verify --deep --strict "$DRIVER_BUNDLE"
  python3 - "$BROKER_BIN" "$BROKER_META" "$DRIVER_BIN" <<'PYAUDIO'
import hashlib, json, pathlib, re, subprocess, sys
broker_bin, broker_meta, driver_bin = map(pathlib.Path, sys.argv[1:4])
meta = json.loads(broker_meta.read_text())
actual_sha = hashlib.sha256(broker_bin.read_bytes()).hexdigest()
if meta.get("broker_sha256") != actual_sha:
    raise SystemExit("error: DeskFuseAudioBroker.build.json sha256 does not match signed broker")
for binary in (broker_bin, driver_bin):
    load = subprocess.check_output(["otool", "-l", str(binary)], text=True)
    versions = re.findall(r"\bminos\s+(\d+\.\d+)", load)
    if not versions or any(tuple(map(int, v.split("."))) > (14, 0) for v in versions):
        raise SystemExit(f"error: unsupported deployment target in audio component {binary}: {versions}")
    links = subprocess.check_output(["otool", "-L", str(binary)], text=True)
    foreign = [
        line.strip().split(" (", 1)[0]
        for line in links.splitlines()[1:]
        if line.strip() and not line.strip().startswith(("/System/Library/", "/usr/lib/"))
    ]
    if foreign:
        raise SystemExit(f"error: audio component links non-system library: {foreign}")
print("AudioTools: signed broker + HAL driver verified")
PYAUDIO
fi

if [[ "$SIGNING_STATUS" != "ad-hoc" && "$SIGNING_AUTHORITY" == Developer\ ID\ Application:* ]]; then
  if [[ "$RUNTIME_FLAG" != *runtime* ]]; then
    echo "error: Developer ID app is missing hardened runtime" >&2
    exit 1
  fi
  if ! printf '%s\n' "$SIGNING_INFO" | grep -q '^Timestamp='; then
    echo "error: Developer ID app is missing secure timestamp" >&2
    exit 1
  fi
fi

if [[ "${DESKFUSE_REQUIRE_NOTARIZE:-0}" == "1" ]]; then
  if [[ "$SIGNING_AUTHORITY" != Developer\ ID\ Application:* ]]; then
    echo "error: notarized package must be signed with Developer ID Application" >&2
    exit 1
  fi
  xcrun stapler validate "$DMG_PATH"
fi

python3 - "$APP_BUNDLE" "$INFO_PLIST" "$CONTENTS_DIR/Resources/release.json" <<'PYPLIST'
import json, plistlib, re, subprocess, sys, uuid
app_bundle, info_plist, release_json = sys.argv[1:4]
entitlements = plistlib.loads(
    subprocess.run(["codesign", "-d", "--entitlements", ":-", app_bundle], capture_output=True, check=True).stdout
)
if entitlements.get("com.apple.security.device.audio-input") is not True:
    raise SystemExit("error: microphone entitlement missing")
with open(info_plist, "rb") as source:
    info = plistlib.load(source)
expected = {
    "CFBundleDisplayName": "DeskFuse",
    "CFBundleName": "DeskFuse",
    "CFBundleIconFile": "DeskFuse.icns",
    "CFBundleIdentifier": "com.deskfuse.app",
    "CFBundleExecutable": "deskfuse-app",
    "LSMinimumSystemVersion": "14.0",
}
for key, value in expected.items():
    if info.get(key) != value:
        raise SystemExit(f"error: unexpected {key}: {info.get(key)!r} != {value!r}")
if info.get("LSUIElement") is not False:
    raise SystemExit(f"error: LSUIElement must be false, got {info.get('LSUIElement')!r}")
for key in ("NSLocalNetworkUsageDescription", "NSMicrophoneUsageDescription"):
    if not info.get(key):
        raise SystemExit(f"error: missing {key}")
if "_deskfuse2._tcp" not in (info.get("NSBonjourServices") or []):
    raise SystemExit("error: missing _deskfuse2._tcp Bonjour service")
release = json.loads(open(release_json, encoding="utf-8").read())
required_fields = {"version", "build_number", "release_id"}
allowed_fields = required_fields | {"commit"}
if not required_fields.issubset(release) or not set(release).issubset(allowed_fields):
    raise SystemExit("error: invalid bundled release.json fields")
if "commit" in release and (
    not isinstance(release["commit"], str)
    or not re.fullmatch(r"[0-9a-f]{40,64}(?:-dirty)?", release["commit"])
):
    raise SystemExit("error: invalid bundled release.json commit")
if type(release["build_number"]) is not int or release["build_number"] <= 0:
    raise SystemExit("error: invalid bundled build_number")
if release["version"] != info["CFBundleShortVersionString"] or str(release["build_number"]) != info["CFBundleVersion"]:
    raise SystemExit("error: release.json disagrees with Info.plist")
if not uuid.UUID(release["release_id"]).int:
    raise SystemExit("error: empty release_id")
commit_info = f", commit {release['commit']}" if "commit" in release else ""
print(f"release: {release['version']} build {release['build_number']} ({release['release_id']}{commit_info})")
PYPLIST

echo "verified: $DMG_PATH"
echo "architecture: $EXPECTED_ARCH"
echo "update channel: $UPDATE_CHANNEL"
echo "signing: $SIGNING_STATUS"
if [[ "${DESKFUSE_REQUIRE_NOTARIZE:-0}" == "1" ]]; then
  echo "notarization: stapled ticket validated"
fi
