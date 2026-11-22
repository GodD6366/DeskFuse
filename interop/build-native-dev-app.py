#!/usr/bin/env python3
"""Build/sign an isolated development .app. Never install, publish or change v1."""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "cc.godd.deskfuse.v2.development"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/v2-native/DeskFuse Native Dev.app")
    args = parser.parse_args()
    output = args.output.resolve()
    if output.suffix != ".app" or output.parent == Path("/Applications"):
        raise SystemExit("Use an isolated development .app path outside /Applications.")
    if output.exists():
        with (output / "Contents/Info.plist").open("rb") as source:
            if plistlib.load(source).get("CFBundleIdentifier") != BUNDLE_ID:
                raise SystemExit("Refusing to replace a bundle with a different identifier.")
        executable = str(output / "Contents/MacOS/DeskFuseNativeApp")
        for line in subprocess.check_output(["ps", "-axo", "pid=,command="], text=True).splitlines():
            parts = line.strip().split(maxsplit=1)
            if len(parts) == 2 and parts[1].startswith(executable):
                raise SystemExit(f"Development app is running (pid {parts[0]}); close it before rebuilding.")
    subprocess.run(["swift", "build", "--package-path", "native/macos", "--configuration", "release", "--product", "DeskFuseNativeApp"], cwd=ROOT, check=True)
    subprocess.run(["swift", "build", "--package-path", "native/macos", "--configuration", "release", "--product", "DeskFuseOCRWorker"], cwd=ROOT, check=True)
    subprocess.run(["swift", "build", "--package-path", "native/macos", "--configuration", "release", "--product", "DeskFuseClipboardWorker"], cwd=ROOT, check=True)
    subprocess.run(["swift", "build", "--package-path", "native/macos", "--configuration", "release", "--product", "DeskFuseHIDRecoveryHelper"], cwd=ROOT, check=True)
    bin_path = Path(subprocess.check_output(["swift", "build", "--package-path", "native/macos", "--configuration", "release", "--show-bin-path"], cwd=ROOT, text=True).strip())
    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".deskfuse-native-dev-", suffix=".app", dir=output.parent))
    backup = output.with_name(f".deskfuse-native-backup-{uuid.uuid4()}.app")
    try:
        contents = staging / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        shutil.copy2(bin_path / "DeskFuseNativeApp", contents / "MacOS/DeskFuseNativeApp")
        (contents / "Helpers").mkdir()
        worker = contents / "Helpers/DeskFuseOCRWorker"
        shutil.copy2(bin_path / "DeskFuseOCRWorker", worker)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(worker)], check=True)
        clipboardWorker = contents / "Helpers/DeskFuseClipboardWorker"
        shutil.copy2(bin_path / "DeskFuseClipboardWorker", clipboardWorker)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(clipboardWorker)], check=True)
        hidHelper = contents / "Helpers/DeskFuseHIDRecoveryHelper"
        shutil.copy2(bin_path / "DeskFuseHIDRecoveryHelper", hidHelper)
        os.chmod(hidHelper, 0o755)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(hidHelper)], check=True)
        plist = {
            "CFBundleIdentifier": BUNDLE_ID, "CFBundleExecutable": "DeskFuseNativeApp",
            "CFBundleName": "DeskFuse Native Dev", "CFBundleDisplayName": "DeskFuse Native Dev",
            "CFBundlePackageType": "APPL", "CFBundleVersion": "0", "CFBundleShortVersionString": "0.0.0",
            "LSMinimumSystemVersion": "15.0", "LSUIElement": True,
            "NSHighResolutionCapable": True, "NSPrincipalClass": "NSApplication",
            "NSLocalNetworkUsageDescription": "在局域网发现和连接你允许配对的设备，以共享键鼠、剪贴板和文件。",
            "NSMicrophoneUsageDescription": "仅在你允许并启动音频会话后，采集所选麦克风发送到已配对设备的虚拟麦克风。",
            "NSBonjourServices": ["_deskfuse2._tcp"],
        }
        with (contents / "Info.plist").open("wb") as target:
            plistlib.dump(plist, target)
        subprocess.run(["plutil", "-lint", str(contents / "Info.plist")], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(staging)], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(staging)], check=True)
        if output.exists():
            os.rename(output, backup)
        try:
            os.rename(staging, output)
        except BaseException:
            if backup.exists():
                os.rename(backup, output)
            raise
        if backup.exists():
            shutil.rmtree(backup)
        print(f"Development app: {output}")
    finally:
        if staging.exists():
            shutil.rmtree(staging)


if __name__ == "__main__":
    main()
