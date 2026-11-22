#!/usr/bin/env python3
"""Build/sign an isolated development .app. Never install, publish or change v1."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "cc.godd.deskfuse.v2.development"
APP_INTENTS_MODULE = "DeskFuseApp"
APP_INTENTS_DEPLOYMENT_TARGET = "15.0"
APP_INTENTS_EXPECTED_ACTIONS = {"RunWorkflowIntent", "RunWorkflowRuleIntent"}
APP_INTENTS_EXPECTED_ENTITIES = {"WorkflowEntity", "WorkflowRuleEntity"}


def prepare_app_intents_build() -> tuple[list[str], tempfile.TemporaryDirectory]:
    """Ask SwiftPM's compiler jobs to emit AppIntents const-value metadata."""
    workspace = tempfile.TemporaryDirectory(prefix="deskfuse-appintents-")
    protocols = Path(workspace.name) / "protocols.json"
    protocols.write_text(
        json.dumps(["AppIntent", "AppEntity", "AppEnum", "AppShortcutsProvider"])
    )
    const_values = Path(workspace.name) / "const-values"
    return (
        [
            "-Xswiftc", "-const-gather-protocols-list", "-Xswiftc", str(protocols),
            "-Xswiftc", "-emit-const-values-path", "-Xswiftc", str(const_values),
        ],
        workspace,
    )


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


def _app_intents_const_values(bin_path: Path) -> list[Path]:
    build_root = next(
        (path for path in [bin_path, *bin_path.parents] if path.name == ".build"),
        None,
    )
    if build_root is None:
        raise SystemExit(
            f"AppIntents metadata: SwiftPM build root was not found above {bin_path}."
        )
    values = sorted(
        path for path in build_root.rglob("*.swiftconstvalues")
        if "DeskFuseNativeApp" in str(path) and "release" in str(path).lower()
    )
    if not values:
        raise SystemExit(
            "AppIntents metadata: SwiftPM did not emit any DeskFuseNativeApp "
            "*.swiftconstvalues files. Re-run a clean release build with "
            "-const-gather-protocols-list and -emit-const-values-path."
        )
    return values


def extract_app_intents_metadata(bin_path: Path, executable: Path, resources: Path) -> Path:
    """Extract the AppIntents bundle from real SwiftPM const values."""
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
    sources = sorted(
        path.resolve()
        for path in (ROOT / "native/macos/DeskFuseApp").rglob("*.swift")
        if path.is_file()
    )
    if not sources:
        raise SystemExit("AppIntents metadata: DeskFuseApp Swift sources were not found.")
    const_values = _app_intents_const_values(bin_path)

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
                "--target-triple", _app_intents_target_triple(executable),
                "--source-file-list", str(source_list),
                "--swift-const-vals-list", str(const_list),
                "--force",
            ],
            cwd=ROOT,
            check=True,
        )

    metadata = resources / "Metadata.appintents"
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
    return metadata


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/v2-native/DeskFuse Native Dev.app")
    parser.add_argument("--bundle-id", choices=[BUNDLE_ID, "com.deskfuse.app"], default=BUNDLE_ID,
                        help="Use com.deskfuse.app only for an isolated, team-signed audio acceptance build.")
    parser.add_argument("--sign-identity", default="-", help="codesign identity; default is ad-hoc, never a release.")
    parser.add_argument("--arch", choices=["arm64", "x86_64", "universal"],
                        help="Build the chosen architecture(s); default is the native host architecture.")
    args = parser.parse_args()
    if args.bundle_id == "com.deskfuse.app" and args.sign_identity == "-":
        raise SystemExit("The production audio broker requires a team-signed App; supply --sign-identity.")
    sign = ["codesign", "--force", "--sign", args.sign_identity]
    sign += ["--timestamp=none"] if args.sign_identity == "-" else ["--timestamp", "--options", "runtime"]
    build_flags = []
    for architecture in (["arm64", "x86_64"] if args.arch == "universal" else [args.arch] if args.arch else []):
        build_flags += ["--arch", architecture]
    output = args.output.resolve()
    if output.suffix != ".app" or output.parent == Path("/Applications"):
        raise SystemExit("Use an isolated development .app path outside /Applications.")
    if output.exists():
        with (output / "Contents/Info.plist").open("rb") as source:
            if plistlib.load(source).get("CFBundleIdentifier") != args.bundle_id:
                raise SystemExit("Refusing to replace a bundle with a different identifier.")
        executable = str(output / "Contents/MacOS/DeskFuseNativeApp")
        for line in subprocess.check_output(["ps", "-axo", "pid=,command="], text=True).splitlines():
            parts = line.strip().split(maxsplit=1)
            if len(parts) == 2 and parts[1].startswith(executable):
                raise SystemExit(f"Development app is running (pid {parts[0]}); close it before rebuilding.")
    intent_metadata_args, intent_metadata_workspace = prepare_app_intents_build()
    try:
        for product in ["DeskFuseNativeApp", "DeskFuseOCRWorker", "DeskFuseClipboardWorker", "DeskFuseHIDRecoveryHelper"]:
            metadata_args = intent_metadata_args if product == "DeskFuseNativeApp" else []
            subprocess.run(["swift", "build", "--package-path", "native/macos", "--configuration", "release", *build_flags, *metadata_args, "--product", product], cwd=ROOT, check=True)
    finally:
        intent_metadata_workspace.cleanup()
    bin_path = Path(subprocess.check_output(["swift", "build", "--package-path", "native/macos", "--configuration", "release", *build_flags, "--show-bin-path"], cwd=ROOT, text=True).strip())
    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".deskfuse-native-dev-", suffix=".app", dir=output.parent))
    backup = output.with_name(f".deskfuse-native-backup-{uuid.uuid4()}.app")
    try:
        contents = staging / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        audio_tools = contents / "Resources/AudioTools"
        (audio_tools / "scripts").mkdir(parents=True)
        (audio_tools / "native/macos/AudioBroker").mkdir(parents=True)
        shutil.copy2(ROOT / "scripts/v2-audio.py", audio_tools / "scripts/v2-audio.py")
        shutil.copy2(ROOT / "native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist",
                     audio_tools / "native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist")
        shutil.copy2(ROOT / "docs/v2-native/AUDIO_INSTALL_LIFECYCLE.md", audio_tools / "AUDIO_INSTALL_LIFECYCLE.md")
        shutil.copy2(bin_path / "DeskFuseNativeApp", contents / "MacOS/DeskFuseNativeApp")
        (contents / "Helpers").mkdir()
        worker = contents / "Helpers/DeskFuseOCRWorker"
        shutil.copy2(bin_path / "DeskFuseOCRWorker", worker)
        subprocess.run([*sign, str(worker)], check=True)
        clipboardWorker = contents / "Helpers/DeskFuseClipboardWorker"
        shutil.copy2(bin_path / "DeskFuseClipboardWorker", clipboardWorker)
        subprocess.run([*sign, str(clipboardWorker)], check=True)
        hidHelper = contents / "Helpers/DeskFuseHIDRecoveryHelper"
        shutil.copy2(bin_path / "DeskFuseHIDRecoveryHelper", hidHelper)
        os.chmod(hidHelper, 0o755)
        subprocess.run([*sign, str(hidHelper)], check=True)
        plist = {
            "CFBundleIdentifier": args.bundle_id, "CFBundleExecutable": "DeskFuseNativeApp",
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
        extract_app_intents_metadata(
            bin_path,
            contents / "MacOS/DeskFuseNativeApp",
            contents / "Resources",
        )
        subprocess.run([*sign, str(staging)], check=True)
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
