#!/usr/bin/env python3
"""Build/sign an isolated development .app. Never install, publish or change v1."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import uuid

import build_metadata

ROOT = Path(__file__).resolve().parent.parent
CACHE_ROOT = Path(os.environ.get("DESKFUSE_BUILD_CACHE_ROOT", str(ROOT / ".build/native-dev-app"))).resolve()
BUNDLE_ID = "cc.godd.deskfuse.v2.development"
PRODUCTION_BUNDLE_ID = "com.deskfuse.app"
# v2 native version file at repository root.
NATIVE_VERSION = (ROOT / "VERSION").read_text().strip()
APP_INTENTS_MODULE = "DeskFuseApp"
APP_INTENTS_DEPLOYMENT_TARGET = "14.0"
APP_INTENTS_EXPECTED_ACTIONS = {"RunWorkflowIntent", "RunWorkflowRuleIntent"}
APP_INTENTS_EXPECTED_ENTITIES = {"WorkflowEntity", "WorkflowRuleEntity"}

HELPER_PRODUCTS: dict[str, tuple[str, ...]] = {
    "DeskFuseOCRWorker": (
        "Package.swift",
        "CSQLite",
        "COpus",
        "DeskFuseCore",
        "DeskFuseOCR",
        "DeskFuseOCRWorker",
    ),
    "DeskFuseClipboardWorker": (
        "Package.swift",
        "CSQLite",
        "COpus",
        "DeskFuseCore",
        "DeskFuseClipboardWorker",
    ),
    "DeskFuseHIDRecoveryHelper": (
        "Package.swift",
        "CSQLite",
        "COpus",
        "DeskFuseCore",
        "DeskFuseHIDRecoveryHelper",
    ),
    "DeskFuseUpdateHelper": (
        "Package.swift",
        "CSQLite",
        "COpus",
        "CAudioRing",
        "DeskFuseCore",
        "DeskFuseAppSupport",
        "DeskFuseUpdateHelper",
    ),
    "DeskFuseRemoteAppDock": (
        "Package.swift",
        "DeskFuseRemoteAppDock",
    ),
    "deskfuse": (
        "Package.swift",
        "CSQLite",
        "COpus",
        "DeskFuseCore",
        "DeskFuseCLI",
    ),
}


INSTALLED_APP_BUNDLE = Path("/Applications/DeskFuse.app")


def ledger_root() -> Path:
    return Path.home() / "Library/Application Support/DeskFuse-release"


def installed_build_number(app_bundle: Path | None = None) -> int:
    bundle = INSTALLED_APP_BUNDLE if app_bundle is None else app_bundle
    return build_metadata.read_installed_build_number(bundle / "Contents/Resources/release.json")


def workspace_release_descriptor() -> dict[str, object]:
    return build_metadata.with_source_commit(build_metadata.read_workspace_release_base(ROOT, NATIVE_VERSION), ROOT)


def development_bundle_metadata(
    version_override: str | None, build_number_override: str | None
) -> tuple[str, str, dict[str, object]]:
    descriptor = workspace_release_descriptor()
    short_version = version_override or NATIVE_VERSION
    bundle_version = build_number_override or str(descriptor["build_number"])
    descriptor["version"] = short_version
    if build_number_override:
        try:
            descriptor["build_number"] = int(bundle_version)
        except ValueError:
            pass
        descriptor["release_id"] = str(uuid.uuid4())
    return short_version, bundle_version, descriptor


def prepare_lan_release_descriptor(
    temp_dir: Path,
    installed_app: Path | None = None,
) -> dict[str, object]:
    """Allocate a monotonically bumped build_number + fresh release_id for a LAN package."""
    installed_floor = installed_build_number(installed_app or INSTALLED_APP_BUNDLE)
    descriptor_path = temp_dir / "release.json"
    prepare_script = ROOT / "scripts/prepare-release.sh"
    script_build = 0
    if prepare_script.is_file():
        result = subprocess.run(
            [str(prepare_script), "--descriptor", str(descriptor_path)],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        if result.returncode == 0 and descriptor_path.is_file():
            payload = json.loads(descriptor_path.read_text(encoding="utf-8"))
            try:
                raw_build = payload.get("build_number", 0)
                if not isinstance(raw_build, bool):
                    script_build = int(raw_build)
            except Exception:
                script_build = 0
            if script_build > installed_floor:
                return build_metadata.with_source_commit(payload, ROOT)
    # Fallback when prepare-release.sh is unavailable (or below the installed app's
    # build_number): bump a local LAN ledger strictly above release.json, build-ledger,
    # native-lan-build-number, existing dist/ builds, and the installed DeskFuse.app.
    base = build_metadata.read_workspace_release_base(ROOT, NATIVE_VERSION)
    ledger_dir = ledger_root()
    ledger_dir.mkdir(parents=True, exist_ok=True)
    counter_path = ledger_dir / "native-lan-build-number"
    ledger_path = ledger_dir / "build-ledger"
    prev = max(int(base["build_number"]), script_build, installed_floor)
    if counter_path.is_file():
        try:
            prev = max(prev, int(counter_path.read_text(encoding="utf-8").strip()))
        except Exception:
            pass
    if ledger_path.is_file():
        try:
            for line in ledger_path.read_text(encoding="utf-8").splitlines():
                token = line.strip()
                if token.isdigit():
                    prev = max(prev, int(token))
        except Exception:
            pass
    dist_dir = ROOT / "dist"
    if dist_dir.is_dir():
        for entry in dist_dir.iterdir():
            match = re.search(r"-build(\d+)$", entry.name)
            if match:
                prev = max(prev, int(match.group(1)))
    next_build = prev + 1
    counter_path.write_text(f"{next_build}\n", encoding="utf-8")
    with ledger_path.open("a", encoding="utf-8") as handle:
        handle.write(f"{next_build}\n")
    return build_metadata.with_source_commit({
        "version": NATIVE_VERSION or str(base["version"]),
        "build_number": next_build,
        "release_id": str(uuid.uuid4()),
    }, ROOT)


def default_zip_name(short_version: str, bundle_version: str, arch_label: str) -> str:
    return f"DeskFuse-{short_version}-build{bundle_version}-{arch_label}.zip"


def default_zip_path(short_version: str, bundle_version: str, arch_label: str, root: Path = ROOT) -> Path:
    return root / "dist" / f"{short_version}-build{bundle_version}" / default_zip_name(
        short_version, bundle_version, arch_label
    )


def strip_executable(executable: Path, dsym_dir: Path | None) -> None:
    """Archive debug info as a dSYM (crash symbolication), then drop debug/local symbols (~40 MiB per app)."""
    if dsym_dir is not None:
        dsym_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(["dsymutil", str(executable), "-o", str(dsym_dir / f"{executable.name}.dSYM")], check=True)
    subprocess.run(["strip", "-S", "-x", str(executable)], check=True)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(65536):
            digest.update(chunk)
    return digest.hexdigest()


def hash_paths(paths: list[Path], extra: list[str] | None = None) -> str:
    digest = hashlib.sha256()
    for item in extra or []:
        digest.update(item.encode("utf-8"))
        digest.update(b"\0")
    for raw in sorted(paths):
        path = raw.resolve()
        if path.is_dir():
            for child in sorted(p for p in path.rglob("*") if p.is_file()):
                rel = str(child.relative_to(ROOT)) if child.is_relative_to(ROOT) else str(child)
                digest.update(rel.encode("utf-8"))
                digest.update(b"\0")
                with child.open("rb") as handle:
                    while chunk := handle.read(65536):
                        digest.update(chunk)
                digest.update(b"\0")
        elif path.is_file():
            rel = str(path.relative_to(ROOT)) if path.is_relative_to(ROOT) else str(path)
            digest.update(rel.encode("utf-8"))
            digest.update(b"\0")
            with path.open("rb") as handle:
                while chunk := handle.read(65536):
                    digest.update(chunk)
            digest.update(b"\0")
    return digest.hexdigest()


def latest_mtime_ns(paths: list[Path]) -> int:
    newest = 0
    for path in paths:
        if path.is_dir():
            for root_dir, dirnames, filenames in os.walk(path):
                dirnames[:] = [d for d in dirnames if not d.startswith(".")]
                for name in filenames:
                    try:
                        st = os.stat(os.path.join(root_dir, name))
                    except OSError:
                        continue
                    if st.st_mtime_ns > newest:
                        newest = st.st_mtime_ns
        elif path.is_file():
            try:
                st = path.stat()
            except OSError:
                continue
            if st.st_mtime_ns > newest:
                newest = st.st_mtime_ns
    return newest


def helper_is_up_to_date(product: str, binary: Path, build_key: str, stamp_dir: Path) -> bool:
    if not binary.is_file() or binary.stat().st_size == 0:
        return False
    stamp = stamp_dir / f"{product}.buildkey"
    if not stamp.is_file() or stamp.read_text(encoding="utf-8").strip() != build_key:
        return False
    package_root = ROOT
    inputs = [package_root / rel for rel in HELPER_PRODUCTS[product]]
    return latest_mtime_ns(inputs) <= binary.stat().st_mtime_ns


def write_helper_stamp(product: str, build_key: str, stamp_dir: Path) -> None:
    stamp_dir.mkdir(parents=True, exist_ok=True)
    (stamp_dir / f"{product}.buildkey").write_text(f"{build_key}\n", encoding="utf-8")


def prepare_signed_helper(
    helper_name: str,
    source_bin: Path,
    dest_bin: Path,
    dsym_dir: Path | None,
    sign_cmd: list[str],
) -> None:
    """Strip (and optionally archive dSYM) + codesign one helper, reusing a content-addressed cache."""
    cache_key = hashlib.sha256(
        "\0".join([
            helper_name,
            sha256_file(source_bin),
            " ".join(sign_cmd),
            "dsym" if dsym_dir is not None else "nodsym",
            "rpath-fixed-v1",
        ]).encode("utf-8")
    ).hexdigest()[:24]
    entry = CACHE_ROOT / "helpers" / f"{helper_name}-{cache_key}"
    cached_bin = entry / helper_name
    cached_dsym = entry / f"{helper_name}.dSYM"
    if cached_bin.is_file() and (dsym_dir is None or cached_dsym.is_dir()):
        shutil.copy2(cached_bin, dest_bin)
        os.chmod(dest_bin, 0o755)
        if dsym_dir is not None:
            dsym_dir.mkdir(parents=True, exist_ok=True)
            target_dsym = dsym_dir / f"{helper_name}.dSYM"
            if target_dsym.exists():
                shutil.rmtree(target_dsym)
            shutil.copytree(cached_dsym, target_dsym)
        return

    shutil.copy2(source_bin, dest_bin)
    os.chmod(dest_bin, 0o755)
    strip_executable(dest_bin, dsym_dir)
    subprocess.run(["python3", str(ROOT / "scripts/macos-rpaths.py"), "--fix", str(dest_bin)], check=True)
    subprocess.run([*sign_cmd, str(dest_bin)], check=True)

    entry.parent.mkdir(parents=True, exist_ok=True)
    tmp_entry = Path(tempfile.mkdtemp(prefix=f".{helper_name}-", dir=entry.parent))
    try:
        shutil.copy2(dest_bin, tmp_entry / helper_name)
        if dsym_dir is not None:
            shutil.copytree(dsym_dir / f"{helper_name}.dSYM", tmp_entry / f"{helper_name}.dSYM")
        if entry.exists():
            shutil.rmtree(entry)
        os.rename(tmp_entry, entry)
    finally:
        if tmp_entry.exists():
            shutil.rmtree(tmp_entry)


def bundle_running_processes(bundle: Path) -> list[tuple[int, str]]:
    if not bundle.exists():
        return []
    prefixes = {f"{bundle}/Contents/", f"{bundle.resolve()}/Contents/"}
    executables: set[str] = set()
    plist_path = bundle / "Contents/Info.plist"
    if plist_path.is_file():
        try:
            with plist_path.open("rb") as source:
                exe_name = plistlib.load(source).get("CFBundleExecutable")
                if isinstance(exe_name, str) and exe_name:
                    executables.add(str(bundle / "Contents/MacOS" / exe_name))
                    executables.add(str(bundle.resolve() / "Contents/MacOS" / exe_name))
        except Exception:
            pass
    for root in (bundle, bundle.resolve()):
        executables.add(str(root / "Contents/MacOS/DeskFuseNativeApp"))
        executables.add(str(root / "Contents/MacOS/deskfuse-app"))
    self_pid = os.getpid()
    matches: list[tuple[int, str]] = []
    for line in subprocess.check_output(["ps", "-axo", "pid=,command="], text=True).splitlines():
        parts = line.strip().split(maxsplit=1)
        if len(parts) != 2:
            continue
        try:
            pid = int(parts[0])
        except ValueError:
            continue
        if pid == self_pid:
            continue
        command = parts[1]
        if any(command.startswith(prefix) for prefix in prefixes) or any(
            command.startswith(exe) for exe in executables
        ):
            matches.append((pid, command))
    return matches


def ensure_bundle_not_running(bundle: Path) -> None:
    running = bundle_running_processes(bundle)
    if running:
        pid, command = running[0]
        raise SystemExit(
            f"App is running (pid {pid}): {command}; close it before rebuilding or pass --auto to stop and replace it."
        )


def stop_running_bundle(bundle: Path, timeout_sec: float = 15.0, poll_interval_sec: float = 0.2) -> bool:
    running = bundle_running_processes(bundle)
    if not running:
        return False
    pids = [pid for pid, _ in running]
    print(f"Stopping running app ({bundle}): pids {', '.join(str(pid) for pid in pids)}")
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + timeout_sec
    while True:
        remaining = bundle_running_processes(bundle)
        if not remaining:
            return True
        if time.monotonic() >= deadline:
            summary = ", ".join(f"{pid} ({cmd})" for pid, cmd in remaining)
            raise SystemExit(
                f"App did not exit within {timeout_sec:.0f}s ({summary}); keeping {bundle} unchanged."
            )
        time.sleep(poll_interval_sec)


def launch_app_bundle(bundle: Path) -> None:
    for attempt in (1, 2, 3):
        cmd = ["open", "-n", str(bundle)] if attempt == 1 else ["open", str(bundle)]
        result = subprocess.run(cmd, capture_output=True, text=True)
        output = ((result.stdout or "") + (result.stderr or "")).strip()
        if result.returncode == 0:
            if output:
                print(output)
            print(f"Launched app: {bundle}")
            return
        if ("error -600" not in output and "error: -600" not in output) or attempt == 3:
            raise SystemExit(
                f"Failed to launch {bundle} (exit {result.returncode}): {output or 'unknown error'}"
            )
        print("LaunchServices process registration pending (-600); retrying launch...")
        time.sleep(attempt)


def default_codesign_identity() -> str | None:
    env_identity = os.environ.get("CODESIGN_IDENTITY", "").strip()
    if env_identity:
        return env_identity
    pin = ROOT / ".codesign-identity"
    if pin.is_file():
        value = pin.read_text().strip()
        if value:
            return value
    return None


def resolve_codesign_command(sign_identity: str) -> tuple[list[str], str]:
    """Match scripts/macos-codesign.sh: only Developer ID uses hardened runtime + timestamp."""
    if sign_identity == "-":
        return ["codesign", "--force", "--sign", "-", "--timestamp=none"], "ad-hoc"
    listing = subprocess.check_output(
        ["security", "find-identity", "-v", "-p", "codesigning"], text=True
    )
    requested_upper = sign_identity.upper()
    matched_name = ""
    for line in listing.splitlines():
        stripped = line.strip()
        if not stripped or ")" not in stripped or '"' not in stripped:
            continue
        after_index = stripped.split(")", 1)[1].strip()
        parts = after_index.split(None, 1)
        if len(parts) < 2:
            continue
        cert_hash = parts[0].upper()
        name = parts[1].strip().strip('"')
        if cert_hash == requested_upper or name == sign_identity:
            matched_name = name
            break
    if matched_name.startswith("Developer ID Application:"):
        return ["codesign", "--force", "--strict", "--sign", sign_identity, "--timestamp", "--options", "runtime"], "developer-id"
    if matched_name.startswith("Apple Development:"):
        return ["codesign", "--force", "--strict", "--sign", sign_identity, "--timestamp=none"], "apple-development"
    raise SystemExit(
        f"Unrecognized codesign identity: {matched_name or sign_identity}. "
        "Expected an Apple Development or Developer ID Application identity."
    )


def _read_codesign_team_id(binary: Path) -> str | None:
    info = subprocess.run(
        ["codesign", "-dvv", str(binary)],
        capture_output=True,
        text=True,
    )
    for line in (info.stderr or "").splitlines():
        if line.startswith("TeamIdentifier="):
            value = line.split("=", 1)[1].strip()
            if re.fullmatch(r"[A-Z0-9]{10}", value):
                return value
    return None


def verify_signing_access(sign_identity: str, sign_cmd: list[str], signing_kind: str) -> str | None:
    """Fail fast before SwiftPM compilation if the login keychain or session cannot sign.
    Returns the 10-character Apple TeamIdentifier when signed with a team certificate.
    """
    if sign_identity == "-":
        return None
    if os.environ.get("DESKFUSE_SKIP_SIGNING_PREFLIGHT") == "1":
        return None
    with tempfile.TemporaryDirectory(prefix="deskfuse-signing-probe-") as probe_dir:
        probe = Path(probe_dir) / "probe"
        shutil.copyfile("/usr/bin/true", probe)
        os.chmod(probe, 0o755)
        result = subprocess.run([*sign_cmd, str(probe)], capture_output=True, text=True)
        if result.returncode == 0:
            return _read_codesign_team_id(probe)
        stderr_lines = [line.strip() for line in (result.stderr or "").splitlines() if line.strip()]
        reason = stderr_lines[-1] if stderr_lines else f"codesign exited with {result.returncode}"
    keychain_info = subprocess.run(
        ["security", "show-keychain-info"], capture_output=True, text=True
    )
    keychain_text = (keychain_info.stdout or "") + (keychain_info.stderr or "")
    ioreg = subprocess.run(
        ["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, text=True
    )
    screen_locked = "<key>CGSSessionScreenIsLocked</key><true/>" in "".join((ioreg.stdout or "").split())
    if screen_locked:
        cause = "macOS session is screen-locked; unlock the Mac and re-run."
    elif "User interaction is not allowed" in keychain_text:
        cause = (
            "login keychain is locked; run "
            "'security unlock-keychain ~/Library/Keychains/login.keychain-db' "
            "in a terminal on this Mac and re-run."
        )
    else:
        cause = "private key needs keychain approval; sign once interactively and choose Always Allow."
    raise SystemExit(
        f"Cannot sign with {sign_identity} ({signing_kind}): {reason}\n"
        f"Cause: {cause}"
    )


def bundle_finder_extension(
    contents: Path, host: dict, arch: str, team: str | None, sign: list[str], dsym_dir: Path | None,
) -> dict:
    """Sign the Finder extension before its containing app, matching the host's architecture(s)."""
    plugin = contents / "PlugIns/DeskFuseFinder.appex"
    binary = plugin / "Contents/MacOS/DeskFuseFinder"
    binary.parent.mkdir(parents=True)
    bundle_id = host["CFBundleIdentifier"]
    extension_info = {
        "CFBundleIdentifier": bundle_id + ".finder",
        "CFBundleName": "DeskFuse Finder",
        "CFBundleDisplayName": host["CFBundleDisplayName"],
        "CFBundleExecutable": binary.name,
        "CFBundlePackageType": "XPC!",
        "CFBundleVersion": host["CFBundleVersion"],
        "CFBundleShortVersionString": host["CFBundleShortVersionString"],
        "LSMinimumSystemVersion": host["LSMinimumSystemVersion"],
        "NSExtension": {
            "NSExtensionPointIdentifier": "com.apple.FinderSync",
            "NSExtensionPrincipalClass": "DeskFuseFinderSync",
        },
    }
    app_entitlements = plistlib.loads((ROOT / "resources/DeskFuse.entitlements").read_bytes())
    plugin_entitlements = {"com.apple.security.app-sandbox": True}
    # Keep the Unix socket path short and separate local development,
    # production and any custom bundle IDs.
    if team:
        suffix = hashlib.sha256(bundle_id.encode()).hexdigest()[:12]
        group = f"{team}.dfmenu.{suffix}"
        host["DeskFuseFinderGroup"] = extension_info["DeskFuseFinderGroup"] = group
        app_entitlements["com.apple.security.application-groups"] = [group]
        plugin_entitlements["com.apple.security.application-groups"] = [group]
    else:
        # Without a signing team, use the extension's own app container.
        host["DeskFuseFinderContainer"] = extension_info["CFBundleIdentifier"]
    (plugin / "Contents/Info.plist").write_bytes(plistlib.dumps(extension_info))
    with tempfile.TemporaryDirectory(prefix="deskfuse-finder-") as temporary:
        tmp = Path(temporary)
        slices = []
        for cpu in (["arm64", "x86_64"] if arch == "universal" else [arch]):
            output = tmp / cpu
            subprocess.run([
                "xcrun", "--sdk", "macosx", "swiftc", "-O", "-g", "-parse-as-library",
                "-target", f"{cpu}-apple-macos{host['LSMinimumSystemVersion']}",
                "-module-name", "DeskFuseFinder", "-D", "DESKFUSE_FINDER_SYNC", "-application-extension",
                "-Xlinker", "-e", "-Xlinker", "_DeskFuseFinderMain", "-l", "extension",
                str(ROOT / "DeskFuseApp/FinderMenuBridge.swift"), str(ROOT / "DeskFuseFinder/DeskFuseFinder.swift"),
                "-o", str(output),
            ], cwd=ROOT, check=True)
            slices.append(str(output))
        if len(slices) == 1:
            shutil.copy2(slices[0], binary)
        else:
            subprocess.run(["lipo", "-create", *slices, "-output", str(binary)], check=True)
        strip_executable(binary, dsym_dir)
        subprocess.run(["python3", str(ROOT / "scripts/macos-rpaths.py"), "--fix", str(binary)], check=True)
        entitlements = tmp / "Finder.entitlements"
        entitlements.write_bytes(plistlib.dumps(plugin_entitlements))
        subprocess.run([*sign, "--entitlements", str(entitlements), str(plugin)], check=True)
    return app_entitlements


def bundle_v2_audio_components(
    audio_tools: Path,
    arch: str | None,
    bundle_id: str,
    team_id: str | None,
    sign_cmd: list[str],
) -> None:
    """Bundle zero-dependency installer script and (for team-signed builds) signed broker + HAL driver."""
    audio_tools.mkdir(parents=True, exist_ok=True)
    manage_script = audio_tools / "manage-v2-audio.sh"
    shutil.copy2(ROOT / "resources/microphone/manage-v2-audio.sh", manage_script)
    os.chmod(manage_script, 0o755)
    plist_dest = audio_tools / "com.deskfuse.v2.audio.broker.plist"
    shutil.copy2(ROOT / "AudioBroker/com.deskfuse.v2.audio.broker.plist", plist_dest)

    if not team_id:
        return

    audio_arch = arch if arch in ("arm64", "x86_64", "universal") else (
        "arm64" if platform.machine() == "arm64" else "x86_64"
    )
    app_requirement = (
        f'anchor apple generic and certificate leaf[subject.OU] = "{team_id}" '
        f'and identifier "{bundle_id}"'
    )
    cache_key = hash_paths(
        [
            ROOT / "AudioDriver",
            ROOT / "AudioBroker",
            ROOT / "CAudioRing",
            ROOT / "scripts/build-v2-audio-driver.sh",
            ROOT / "scripts/build-v2-audio-broker.sh",
            ROOT / "scripts/v2-audio.py",
        ],
        extra=[audio_arch, bundle_id, team_id, app_requirement, " ".join(sign_cmd)],
    )[:24]
    cache_entry = CACHE_ROOT / "audio" / cache_key
    cached_broker = cache_entry / "DeskFuseAudioBroker"
    cached_meta = cache_entry / "DeskFuseAudioBroker.build.json"
    cached_driver = cache_entry / "DeskFuseV2AudioDriver.driver"
    if cached_broker.is_file() and cached_meta.is_file() and cached_driver.is_dir():
        shutil.copy2(cached_broker, audio_tools / "DeskFuseAudioBroker")
        os.chmod(audio_tools / "DeskFuseAudioBroker", 0o755)
        shutil.copy2(cached_meta, audio_tools / "DeskFuseAudioBroker.build.json")
        shutil.copytree(cached_driver, audio_tools / "DeskFuseV2AudioDriver.driver")
        return

    with tempfile.TemporaryDirectory(prefix="deskfuse-v2-audio-stage-") as stage_raw:
        stage = Path(stage_raw).resolve()
        driver_out = stage / "driver"
        broker_out = stage / "broker"
        subprocess.run(
            [str(ROOT / "scripts/build-v2-audio-driver.sh"), audio_arch, "--out", str(driver_out)],
            cwd=ROOT,
            check=True,
        )
        subprocess.run(
            [
                str(ROOT / "scripts/build-v2-audio-broker.sh"),
                audio_arch,
                "--out",
                str(broker_out),
                "--app-requirement",
                app_requirement,
            ],
            cwd=ROOT,
            check=True,
        )
        broker_bin = broker_out / "DeskFuseAudioBroker"
        broker_meta = broker_out / "DeskFuseAudioBroker.build.json"
        driver_bundle = driver_out / "DeskFuseV2AudioDriver.driver"

        subprocess.run(
            [*sign_cmd, "--identifier", "com.deskfuse.v2.audio.broker", str(broker_bin)],
            check=True,
        )
        subprocess.run([*sign_cmd, "--deep", str(driver_bundle)], check=True)
        subprocess.run(
            [
                "/usr/bin/python3",
                str(ROOT / "scripts/v2-audio.py"),
                "record-build",
                "--output",
                str(broker_meta),
                "--binary",
                str(broker_bin),
                "--driver",
                str(driver_bundle),
                "--architecture",
                audio_arch,
                "--app-requirement",
                app_requirement,
            ],
            cwd=ROOT,
            check=True,
        )
        subprocess.run(["codesign", "--verify", "--strict", str(broker_bin)], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(driver_bundle)], check=True)

        shutil.copy2(broker_bin, audio_tools / "DeskFuseAudioBroker")
        os.chmod(audio_tools / "DeskFuseAudioBroker", 0o755)
        shutil.copy2(broker_meta, audio_tools / "DeskFuseAudioBroker.build.json")
        shutil.copytree(driver_bundle, audio_tools / "DeskFuseV2AudioDriver.driver")

        cache_entry.parent.mkdir(parents=True, exist_ok=True)
        tmp_cache = Path(tempfile.mkdtemp(prefix=".audio-cache-", dir=cache_entry.parent))
        try:
            shutil.copy2(broker_bin, tmp_cache / "DeskFuseAudioBroker")
            shutil.copy2(broker_meta, tmp_cache / "DeskFuseAudioBroker.build.json")
            shutil.copytree(driver_bundle, tmp_cache / "DeskFuseV2AudioDriver.driver")
            if cache_entry.exists():
                shutil.rmtree(cache_entry)
            os.rename(tmp_cache, cache_entry)
        finally:
            if tmp_cache.exists():
                shutil.rmtree(tmp_cache)


def stable_app_intents_fallback_flags(scratch_path: Path) -> list[str]:
    """Stable fallback flags for older native SwiftPM build systems that do not auto-emit swiftconstvalues."""
    workspace = scratch_path / "appintents-fallback"
    workspace.mkdir(parents=True, exist_ok=True)
    protocols = workspace / "protocols.json"
    expected = json.dumps(["AppIntent", "AppEntity", "AppEnum", "AppShortcutsProvider"])
    if not protocols.is_file() or protocols.read_text(encoding="utf-8") != expected:
        protocols.write_text(expected, encoding="utf-8")
    const_values = workspace / "const-values"
    return [
        "-Xswiftc", "-const-gather-protocols-list", "-Xswiftc", str(protocols),
        "-Xswiftc", "-emit-const-values-path", "-Xswiftc", str(const_values),
    ]


def _app_intents_tool() -> Path:
    try:
        path = subprocess.check_output(
            ["xcrun", "--find", "appintentsmetadataprocessor"], text=True
        ).strip()
    except subprocess.CalledProcessError as error:
        raise SystemExit(
            "AppIntents metadata: xcrun could not find appintentsmetadataprocessor. "
            "Install a full Xcode toolchain before building this app."
        ) from error
    tool = Path(path)
    if not tool.is_file():
        raise SystemExit(
            "AppIntents metadata: appintentsmetadataprocessor is unavailable in the "
            "selected Xcode toolchain."
        )
    return tool


def _app_intents_target_triple(executable: Path) -> str:
    try:
        archs = subprocess.check_output(
            ["lipo", "-archs", str(executable)], text=True
        ).split()
        arch = "arm64" if "arm64" in archs else archs[0]
    except (subprocess.CalledProcessError, IndexError):
        arch = subprocess.check_output(
            ["swift", "-print-target-info"], text=True
        )
        arch = json.loads(arch)["target"]["unversionedTriple"].split("-")[0]
    return f"{arch}-apple-macosx{APP_INTENTS_DEPLOYMENT_TARGET}"


def _app_intents_const_values(scratch_path: Path, configuration: str) -> list[Path]:
    config_title = "Release" if configuration == "release" else "Debug"
    swiftbuild_dir = (
        scratch_path
        / "out/Intermediates.noindex/DeskFuseNative.build"
        / config_title
        / "DeskFuseNativeApp-p.build"
    )
    if swiftbuild_dir.is_dir():
        values = sorted(swiftbuild_dir.rglob("*.swiftconstvalues"))
        if values:
            return values
    # Fallback for classic SwiftPM native build layout.
    config_lower = configuration.lower()
    values = sorted(
        path for path in scratch_path.rglob("*.swiftconstvalues")
        if "DeskFuseNativeApp" in str(path) and config_lower in str(path).lower()
    )
    return values


def _validate_app_intents_metadata(metadata: Path) -> None:
    actions_data = metadata / "extract.actionsdata"
    version_data = metadata / "version.json"
    if not actions_data.is_file() or actions_data.stat().st_size == 0:
        raise SystemExit(
            f"AppIntents metadata: {actions_data} is missing or empty."
        )
    if not version_data.is_file() or version_data.stat().st_size == 0:
        raise SystemExit(
            f"AppIntents metadata: {version_data} is missing or empty."
        )
    payload = json.loads(actions_data.read_text())
    actions = payload.get("actions", {})
    entities = payload.get("entities", {})
    missing_actions = APP_INTENTS_EXPECTED_ACTIONS - actions.keys()
    missing_entities = APP_INTENTS_EXPECTED_ENTITIES - entities.keys()
    if missing_actions or missing_entities:
        raise SystemExit(
            "AppIntents metadata: missing actions "
            f"{sorted(missing_actions)} or entities {sorted(missing_entities)}."
        )
    for identifier in APP_INTENTS_EXPECTED_ACTIONS:
        qualified = actions[identifier].get("fullyQualifiedTypeName", "")
        if not qualified.startswith(f"{APP_INTENTS_MODULE}."):
            raise SystemExit(
                f"AppIntents metadata: {identifier} has unexpected type {qualified!r}."
            )
    shortcuts = {
        item.get("actionIdentifier")
        for item in payload.get("autoShortcuts", [])
        if isinstance(item, dict)
    }
    missing_shortcuts = APP_INTENTS_EXPECTED_ACTIONS - shortcuts
    if missing_shortcuts:
        raise SystemExit(
            "AppIntents metadata: AppShortcutsProvider did not emit shortcuts for "
            f"{sorted(missing_shortcuts)}."
        )


def extract_app_intents_metadata(
    scratch_path: Path,
    configuration: str,
    executable: Path,
    resources: Path,
) -> Path:
    """Extract the AppIntents bundle from real SwiftPM const values, caching unchanged outputs."""
    sources = sorted(
        path.resolve()
        for path in (ROOT / "DeskFuseApp").rglob("*.swift")
        if path.is_file()
    )
    if not sources:
        raise SystemExit("AppIntents metadata: DeskFuseApp Swift sources were not found.")
    const_values = _app_intents_const_values(scratch_path, configuration)
    if not const_values:
        raise SystemExit(
            "AppIntents metadata: SwiftPM did not emit any DeskFuseNativeApp "
            "*.swiftconstvalues files. Re-run a clean build with AppIntents const extraction."
        )

    target_triple = _app_intents_target_triple(executable)
    intent_sources = [p for p in sources if "AppIntent" in p.name or "Intent" in p.name]
    cache_key = hash_paths(
        const_values + intent_sources,
        extra=[APP_INTENTS_MODULE, APP_INTENTS_DEPLOYMENT_TARGET, target_triple],
    )[:24]
    cached_metadata = CACHE_ROOT / "appintents" / cache_key / "Metadata.appintents"
    metadata = resources / "Metadata.appintents"
    if cached_metadata.is_dir():
        resources.mkdir(parents=True, exist_ok=True)
        if metadata.exists():
            shutil.rmtree(metadata)
        shutil.copytree(cached_metadata, metadata)
        _validate_app_intents_metadata(metadata)
        return metadata

    tool = _app_intents_tool()
    toolchain_dir = tool.parents[2]
    sdk_root = subprocess.check_output(
        ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True
    ).strip()
    xcode_lines = subprocess.check_output(["xcodebuild", "-version"], text=True).splitlines()
    xcode_version = next(
        (line.split()[-1] for line in xcode_lines if line.startswith("Build version")),
        "0",
    )

    resources.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="deskfuse-appintents-lists-") as temporary:
        source_list = Path(temporary) / "sources.txt"
        const_list = Path(temporary) / "consts.txt"
        source_list.write_text("".join(f"{path}\n" for path in sources))
        const_list.write_text("".join(f"{path}\n" for path in const_values))
        subprocess.run(
            [
                str(tool),
                "--output", str(resources),
                "--toolchain-dir", str(toolchain_dir),
                "--module-name", APP_INTENTS_MODULE,
                "--sdk-root", sdk_root,
                "--xcode-version", xcode_version,
                "--platform-family", "macos",
                "--deployment-target", APP_INTENTS_DEPLOYMENT_TARGET,
                "--target-triple", target_triple,
                "--source-file-list", str(source_list),
                "--swift-const-vals-list", str(const_list),
                "--force",
            ],
            cwd=ROOT,
            check=True,
        )

    _validate_app_intents_metadata(metadata)
    cached_metadata.parent.parent.mkdir(parents=True, exist_ok=True)
    tmp_cache = Path(tempfile.mkdtemp(prefix=".appintents-", dir=cached_metadata.parent.parent))
    try:
        shutil.copytree(metadata, tmp_cache / "Metadata.appintents")
        if cached_metadata.parent.exists():
            shutil.rmtree(cached_metadata.parent)
        os.rename(tmp_cache, cached_metadata.parent)
    finally:
        if tmp_cache.exists():
            shutil.rmtree(tmp_cache)
    return metadata


def stage(name: str) -> None:
    """Stage marker rendered by scripts/build-tui.py; readable as-is in plain output."""
    print(f"==> {name}", flush=True)


def should_install_to_applications(*, install: bool, no_install: bool, auto_replace: bool, is_production: bool) -> bool:
    if no_install:
        return False
    return bool(install or (auto_replace and is_production))


def copy_licenses(resources: Path) -> None:
    for name in ("LICENSE", "PRIVACY.md", "THIRD_PARTY_NOTICES.md"):
        shutil.copy2(ROOT / name, resources / name)
    shutil.copy2(ROOT / "resources/icons/LICENSE", resources / "LICENSE-LUCIDE")
    shutil.copy2(ROOT / "third-party/opus/COPYING", resources / "LICENSE-OPUS")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--production", action="store_true",
                        help="Build DeskFuse.app with production bundle ID com.deskfuse.app, release version, and local team signing.")
    parser.add_argument("--lan", action="store_true",
                        help="Build a signed LAN internal DeskFuse.app (update-channel=lan, auto-bumped build_number, distributable .zip).")
    parser.add_argument("--channel", choices=["github", "lan", "manual", "development"], default=None,
                        help="Override Contents/Resources/update-channel (defaults to lan with --lan, github with --production, development otherwise).")
    parser.add_argument("--release-descriptor", type=Path, default=None,
                        help="Explicit release.json descriptor to embed into Contents/Resources/release.json.")
    parser.add_argument("--zip", action="store_true",
                        help="Package a development ZIP too (production and LAN builds produce a ZIP under dist/<version>-build<number>/ unless --no-zip is passed).")
    parser.add_argument("--no-zip", action="store_true",
                        help="Skip creating the distributable .zip archive (useful for rapid local --lan --install iterations).")
    parser.add_argument("--zip-output", type=Path, default=None,
                        help="Explicit path for the distributable .zip archive.")
    parser.add_argument("--install", action="store_true",
                        help="Atomically install the built DeskFuse.app into /Applications/DeskFuse.app (only with --production or --lan).")
    parser.add_argument("--no-install", action="store_true",
                        help="Keep the built app inside artifacts/ without replacing /Applications/DeskFuse.app (even with --production --auto).")
    parser.add_argument("--auto", action="store_true",
                        help="Build first, then stop any running instance, atomically replace it (implies --install for --production/--lan), and relaunch the new app.")
    parser.add_argument("--configuration", choices=["debug", "release"], default=None,
                        help="Swift build configuration. Defaults to release for --production and incremental debug (with -O2 C codecs) for --lan/dev.")
    parser.add_argument("--release", action="store_true",
                        help="Shorthand for --configuration release (full WMO optimization and dSYM archive).")
    parser.add_argument("--output", type=Path, default=None)
    parser.add_argument("--bundle-id", choices=[BUNDLE_ID, PRODUCTION_BUNDLE_ID], default=None,
                        help="Bundle ID; defaults to com.deskfuse.app with --production/--lan, otherwise cc.godd.deskfuse.v2.development.")
    parser.add_argument("--sign-identity", default=None,
                        help="codesign identity; defaults to .codesign-identity in --production/--lan mode, otherwise ad-hoc (-).")
    parser.add_argument("--allow-adhoc-production", action="store_true",
                        help="Allow temporary ad-hoc (-) signing for --production/--lan local smoke testing (will not share team TCC permissions).")
    parser.add_argument("--version", default=None, help="Override CFBundleShortVersionString.")
    parser.add_argument("--build-number", default=None, help="Override CFBundleVersion.")
    parser.add_argument("--arch", choices=["arm64", "x86_64", "universal"],
                        help="Build the chosen architecture(s); default is the native host architecture.")
    args = parser.parse_args()

    t_start = time.monotonic()
    is_lan = bool(args.lan)
    bundle_id = args.bundle_id or (PRODUCTION_BUNDLE_ID if (args.production or is_lan) else BUNDLE_ID)
    is_production = bundle_id == PRODUCTION_BUNDLE_ID
    channel = args.channel or ("lan" if is_lan else ("github" if is_production else "development"))
    default_output = ROOT / ("artifacts/v2-native/DeskFuse.app" if is_production else "artifacts/v2-native/DeskFuse Native Dev.app")
    output = (args.output or default_output).resolve()

    if args.release and args.configuration == "debug":
        raise SystemExit("Cannot pass both --release and --configuration debug.")
    if args.release:
        configuration = "release"
    elif args.configuration is not None:
        configuration = args.configuration
    elif args.production and not is_lan:
        configuration = "release"
    else:
        configuration = "debug"

    sign_identity = args.sign_identity
    if sign_identity is None:
        sign_identity = (default_codesign_identity() or "-") if is_production else "-"

    if is_production and sign_identity == "-" and not args.allow_adhoc_production:
        raise SystemExit(
            "The production bundle (com.deskfuse.app) requires a team-signed App; "
            "configure .codesign-identity, supply --sign-identity, or pass --allow-adhoc-production for temporary local testing."
        )
    if args.install and args.no_install:
        raise SystemExit("Cannot pass both --install and --no-install.")
    if args.install and not is_production:
        raise SystemExit("--install is only allowed for production/LAN DeskFuse.app bundles.")
    auto_replace = bool(args.auto)
    install_to_applications = should_install_to_applications(
        install=bool(args.install),
        no_install=bool(args.no_install),
        auto_replace=auto_replace,
        is_production=is_production,
    )
    make_zip = not args.no_zip and (args.zip or is_lan or is_production or args.zip_output is not None)
    print("==> 计划: " + " · ".join(
        ["检查与准备", "编译主程序", "编译辅助进程", "打包与签名"]
        + (["生成安装包"] if make_zip else [])
        + (["安装到应用程序"] if install_to_applications else [])
        + (["启动"] if auto_replace else [])
    ), flush=True)
    stage("检查与准备")
    subprocess.run([str(ROOT / "scripts/check-ui-tokens.sh")], check=True)  # crash-prone .help etc. never ship

    release_descriptor: dict[str, object] | None = None
    with tempfile.TemporaryDirectory(prefix="deskfuse-release-meta-") as meta_tmp:
        if is_production:
            if args.release_descriptor is not None:
                release_descriptor = build_metadata.with_source_commit(
                    json.loads(args.release_descriptor.read_text(encoding="utf-8")), ROOT
                )
            elif is_lan and args.build_number is None and args.version is None:
                release_descriptor = prepare_lan_release_descriptor(Path(meta_tmp))
                release_descriptor["version"] = NATIVE_VERSION
            else:
                release_descriptor = workspace_release_descriptor()
                release_descriptor["version"] = NATIVE_VERSION
            if args.version:
                release_descriptor["version"] = args.version
            if args.build_number:
                release_descriptor["build_number"] = int(args.build_number)
                release_descriptor["release_id"] = str(uuid.uuid4())
            short_version = str(release_descriptor["version"])
            bundle_version = str(release_descriptor["build_number"])
            app_name = "DeskFuse"
            executable_name = "deskfuse-app"
        else:
            short_version, bundle_version, release_descriptor = development_bundle_metadata(args.version, args.build_number)
            app_name = "DeskFuse Native Dev"
            executable_name = "DeskFuseNativeApp"

    sign, signing_kind = resolve_codesign_command(sign_identity)
    team_id = verify_signing_access(sign_identity, sign, signing_kind)
    build_flags = []
    for architecture in (["arm64", "x86_64"] if args.arch == "universal" else [args.arch] if args.arch else []):
        build_flags += ["--arch", architecture]
    if output.suffix != ".app" or output.parent == Path("/Applications"):
        raise SystemExit("Use an isolated .app path outside /Applications (pass --install to deploy to /Applications/DeskFuse.app).")
    if output.exists():
        with (output / "Contents/Info.plist").open("rb") as source:
            if plistlib.load(source).get("CFBundleIdentifier") != bundle_id:
                raise SystemExit("Refusing to replace a bundle with a different identifier.")
        if not auto_replace:
            ensure_bundle_not_running(output)
    if install_to_applications and not auto_replace:
        ensure_bundle_not_running(INSTALLED_APP_BUNDLE)

    # Isolate SwiftPM scratch dirs by configuration and arch so `swift test` and release/lan builds never thrash caches.
    arch_tag = args.arch or ("arm64" if platform.machine() == "arm64" else platform.machine())
    scratch_path = CACHE_ROOT / f"swift-{configuration}-{arch_tag}"
    scratch_path.mkdir(parents=True, exist_ok=True)
    # Keep C audio codecs (COpus/CAudioRing) optimized at -O2 even during fast incremental debug Swift builds.
    extra_cc_flags = ["-Xcc", "-O2"] if configuration == "debug" else []
    # Swift Build can stamp the deployment target as the linked SDK version; pass
    # the real macOS SDK version so AppKit/SwiftUI opt into macOS 26+ Liquid Glass
    # while keeping LSMinimumSystemVersion / minos at 14.0.
    sdk_version = subprocess.check_output(
        ["xcrun", "--sdk", "macosx", "--show-sdk-version"], text=True
    ).strip()
    linker_version_flags = [
        "-Xlinker", "-platform_version",
        "-Xlinker", "macos",
        "-Xlinker", APP_INTENTS_DEPLOYMENT_TARGET,
        "-Xlinker", sdk_version,
    ]
    base_swift_cmd = [
        "swift", "build",
        "--package-path", ".",
        "--scratch-path", str(scratch_path),
        "--configuration", configuration,
        *build_flags,
        *extra_cc_flags,
        *linker_version_flags,
    ]
    swiftbuild_bin_path = scratch_path / "out/Products" / ("Release" if configuration == "release" else "Debug")
    bin_path = swiftbuild_bin_path if (swiftbuild_bin_path / "DeskFuseNativeApp").is_file() else Path(
        subprocess.check_output([*base_swift_cmd, "--show-bin-path"], cwd=ROOT, text=True).strip()
    )
    t_swift_start = time.monotonic()
    stage("编译主程序")
    subprocess.run([*base_swift_cmd, "--product", "DeskFuseNativeApp"], cwd=ROOT, check=True)
    if not (bin_path / "DeskFuseNativeApp").is_file():
        bin_path = Path(
            subprocess.check_output([*base_swift_cmd, "--show-bin-path"], cwd=ROOT, text=True).strip()
        )
    if not _app_intents_const_values(scratch_path, configuration):
        # Fallback for older native SwiftPM toolchains that do not emit swiftconstvalues by default.
        fallback_flags = stable_app_intents_fallback_flags(scratch_path)
        base_swift_cmd = [*base_swift_cmd, *fallback_flags]
        subprocess.run([*base_swift_cmd, "--product", "DeskFuseNativeApp"], cwd=ROOT, check=True)

    helper_build_key = " ".join(base_swift_cmd)
    stamp_dir = scratch_path / ".helper-stamps"
    stage("编译辅助进程")
    for product in HELPER_PRODUCTS:
        target_bin = bin_path / product
        if helper_is_up_to_date(product, target_bin, helper_build_key, stamp_dir):
            continue
        subprocess.run([*base_swift_cmd, "--product", product], cwd=ROOT, check=True)
        write_helper_stamp(product, helper_build_key, stamp_dir)
    t_swift_elapsed = time.monotonic() - t_swift_start

    t_bundle_start = time.monotonic()
    stage("打包与签名")
    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".deskfuse-native-dev-", suffix=".app", dir=output.parent))
    backup = output.with_name(f".deskfuse-native-backup-{uuid.uuid4()}.app")
    dsym_dir = (
        output.parent / "dSYMs" / f"{short_version}-{bundle_version}"
        if (is_production and configuration == "release")
        else None
    )
    try:
        contents = staging / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        audio_tools = contents / "Resources/AudioTools"
        bundle_v2_audio_components(audio_tools, args.arch, bundle_id, team_id, sign)
        main_executable = contents / "MacOS" / executable_name
        shutil.copy2(bin_path / "DeskFuseNativeApp", main_executable)
        os.chmod(main_executable, 0o755)
        (contents / "Helpers").mkdir()
        for helper_name in HELPER_PRODUCTS:
            helper_dest = contents / "Helpers" / helper_name
            prepare_signed_helper(helper_name, bin_path / helper_name, helper_dest, dsym_dir, sign)
        # SwiftPM 把 DeskFuseApp 的资源（鼠标照片、品牌图标）打成独立 bundle，必须随 .app 一起复制。
        for resource_bundle in bin_path.glob("*_DeskFuseApp.bundle"):
            shutil.copytree(resource_bundle, contents / "Resources" / resource_bundle.name, dirs_exist_ok=True)
        icns = ROOT / "resources/generated/DeskFuse.icns"
        if icns.is_file():
            shutil.copy2(icns, contents / "Resources/DeskFuse.icns")
        copy_licenses(contents / "Resources")
        prev_install = ROOT / "config/previous-installation.json"
        if prev_install.is_file():
            shutil.copy2(prev_install, contents / "Resources/previous-installation.json")
        if release_descriptor is not None:
            release_descriptor = build_metadata.write_release_metadata(contents / "Resources", release_descriptor, channel, repo_root=ROOT)
        plist = {
            "CFBundleIdentifier": bundle_id, "CFBundleExecutable": executable_name,
            "CFBundleName": app_name, "CFBundleDisplayName": app_name,
            "NSHumanReadableCopyright": "© 2026 GodD6366 · MITNC-1.1",
            "CFBundleIconFile": "DeskFuse.icns",
            "CFBundlePackageType": "APPL", "CFBundleVersion": bundle_version, "CFBundleShortVersionString": short_version,
            "LSMinimumSystemVersion": "14.0", "LSUIElement": False,
            "NSHighResolutionCapable": True, "NSPrincipalClass": "NSApplication",
            "NSDesktopFolderUsageDescription": "DeskFuse 需要访问桌面，以读取你选择拖动或发送的文件，并保存你接收的文件。",
            "NSDocumentsFolderUsageDescription": "DeskFuse 需要访问文稿，以读取你选择拖动或发送的文件，并保存你接收的文件。",
            "NSDownloadsFolderUsageDescription": "DeskFuse 需要访问下载，以读取你选择拖动或发送的文件，并保存你接收的文件。",
            "NSRemovableVolumesUsageDescription": "DeskFuse 需要访问可移除宗卷，以读取你选择拖动或发送的文件，并保存你接收的文件。",
            "NSNetworkVolumesUsageDescription": "DeskFuse 需要访问网络宗卷，以读取你选择拖动或发送的文件，并保存你接收的文件。",
            "NSLocalNetworkUsageDescription": "在局域网发现和连接你允许配对的设备，以共享键鼠、剪贴板和文件。",
            "NSLocationWhenInUseUsageDescription": "DeskFuse 需要读取当前 Wi-Fi 名称，以应用你保存的家里或公司主控规则与屏幕排布；不会收集地理位置。",
            "NSLocationUsageDescription": "读取当前 Wi-Fi 名称以记住键鼠主控与屏幕排布，不收集地理位置。",
            "NSAudioCaptureUsageDescription": "仅在您开启共享且已配对设备请求播放时，将此 Mac 的系统声音发送给该设备。",
            "NSMicrophoneUsageDescription": "仅在你允许并启动音频会话后，采集所选麦克风发送到已配对设备的虚拟麦克风。",
            "NSBonjourServices": ["_deskfuse2._tcp"],
        }
        finder_team = team_id or _read_codesign_team_id(contents / "Helpers/deskfuse")
        if signing_kind != "ad-hoc" and not finder_team:
            raise SystemExit("Cannot determine the signing team for the Finder extension.")
        app_entitlements = bundle_finder_extension(contents, plist, arch_tag, finder_team, sign, dsym_dir)
        with (contents / "Info.plist").open("wb") as target:
            plistlib.dump(plist, target)
        subprocess.run(["plutil", "-lint", str(contents / "Info.plist")], check=True)
        extract_app_intents_metadata(
            scratch_path,
            configuration,
            main_executable,
            contents / "Resources",
        )
        strip_executable(main_executable, dsym_dir)  # after App Intents extraction, which reads the unstripped binary
        subprocess.run(["python3", str(ROOT / "scripts/macos-rpaths.py"), "--fix", str(main_executable)], check=True)
        with tempfile.TemporaryDirectory(prefix="deskfuse-app-sign-") as signing_dir:
            entitlements = Path(signing_dir) / "DeskFuse.entitlements"
            entitlements.write_bytes(plistlib.dumps(app_entitlements))
            subprocess.run([*sign, "--entitlements", str(entitlements), str(staging)], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(staging)], check=True)
        if output.exists():
            if auto_replace:
                stop_running_bundle(output)
            os.rename(output, backup)
        try:
            os.rename(staging, output)
        except BaseException:
            if backup.exists():
                os.rename(backup, output)
            raise
        if backup.exists():
            shutil.rmtree(backup)
        print(f"Built app ({channel}, {configuration}): {output}")
        if release_descriptor is not None:
            commit_suffix = f", commit {release_descriptor['commit']}" if release_descriptor.get("commit") else ""
            print(
                f"Release: {release_descriptor['version']} "
                f"(build {release_descriptor['build_number']}, id {release_descriptor['release_id']}{commit_suffix})"
            )
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    t_bundle_elapsed = time.monotonic() - t_bundle_start

    t_zip_elapsed = 0.0
    if make_zip:
        stage("生成安装包")
        t_zip_start = time.monotonic()
        arch_label = args.arch or ("arm64" if os.uname().machine == "arm64" else os.uname().machine)
        zip_path = (args.zip_output or default_zip_path(short_version, bundle_version, arch_label)).resolve()
        zip_path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".deskfuse-zip-", dir=zip_path.parent) as temporary:
            zip_tmp = Path(temporary) / zip_path.name
            subprocess.run(
                ["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(output), str(zip_tmp)],
                check=True,
            )
            os.replace(zip_tmp, zip_path)
        digest = sha256_file(zip_path)
        sha_path = zip_path.with_name(f"{zip_path.name}.sha256")
        sha_path.write_text(f"{digest}  {zip_path.name}\n", encoding="utf-8")
        print(f"Distributable zip: {zip_path}")
        print(f"SHA-256: {digest}")
        t_zip_elapsed = time.monotonic() - t_zip_start

    t_install_elapsed = 0.0
    if install_to_applications:
        stage("安装到应用程序")
        t_install_start = time.monotonic()
        target_app = INSTALLED_APP_BUNDLE
        if not auto_replace:
            ensure_bundle_not_running(target_app)
        install_stage = Path(tempfile.mkdtemp(prefix=".DeskFuse-install-", suffix=".app", dir=target_app.parent))
        install_backup = target_app.with_name(f".DeskFuse-backup-{uuid.uuid4()}.app")
        try:
            shutil.rmtree(install_stage)
            subprocess.run(["/usr/bin/ditto", str(output), str(install_stage)], check=True)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(install_stage)], check=True)
            if auto_replace:
                stop_running_bundle(target_app)
            if target_app.exists():
                os.rename(target_app, install_backup)
            try:
                os.rename(install_stage, target_app)
            except BaseException:
                if install_backup.exists():
                    os.rename(install_backup, target_app)
                raise
            if install_backup.exists():
                shutil.rmtree(install_backup)
            print(f"Installed app: {target_app}")
        finally:
            if install_stage.exists():
                shutil.rmtree(install_stage)
        t_install_elapsed = time.monotonic() - t_install_start

    if auto_replace:
        stage("启动")
        launch_target = INSTALLED_APP_BUNDLE if install_to_applications else output
        launch_app_bundle(launch_target)

    total_elapsed = time.monotonic() - t_start
    print(
        f"Timing: total={total_elapsed:.2f}s "
        f"(swift={t_swift_elapsed:.2f}s, bundle+sign={t_bundle_elapsed:.2f}s, "
        f"zip={t_zip_elapsed:.2f}s, install={t_install_elapsed:.2f}s)"
    )


if __name__ == "__main__":
    main()
