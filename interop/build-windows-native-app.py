#!/usr/bin/env python3
"""Build, package, and atomically install the native Windows DeskFuse app.

Mirrors interop/build-native-dev-app.py conventions so `scripts/build.sh` and
`scripts/build.sh --lan` work identically on Windows and macOS.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
import zipfile

ROOT = Path(__file__).resolve().parent.parent
CACHE_ROOT = Path(os.environ.get("DESKFUSE_BUILD_CACHE_ROOT", str(ROOT / ".build/windows-native"))).resolve()
NATIVE_VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
WINDOWS_SRC = ROOT / "native/windows"
UI_CSPROJ = WINDOWS_SRC / "ui/DeskFuse.Windows.csproj"
APP_EXE_NAME = "DeskFuseWin.exe"
VCPKG_TRIPLET = "x64-windows-static"


def resolve_source_commit(repo_root: Path | None = None) -> str | None:
    """Return `<sha>` (or `<sha>-dirty` if uncommitted changes exist), or None if unavailable."""
    root = ROOT if repo_root is None else repo_root
    try:
        sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"],
            cwd=root,
            text=True,
            encoding="utf-8",
            errors="replace",
            stderr=subprocess.DEVNULL,
        ).strip().lower()
    except Exception:
        return None
    if not sha:
        return None
    try:
        status = subprocess.check_output(
            ["git", "status", "--porcelain"],
            cwd=root,
            text=True,
            encoding="utf-8",
            errors="replace",
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return sha
    return f"{sha}-dirty" if status.strip() else sha


def with_source_commit(descriptor: dict[str, object], repo_root: Path | None = None) -> dict[str, object]:
    result = dict(descriptor)
    commit = resolve_source_commit(repo_root)
    if commit:
        result["commit"] = commit
    return result


def _read_workspace_release_base() -> dict[str, object]:
    release_json = ROOT / "release.json"
    if release_json.is_file():
        try:
            payload = json.loads(release_json.read_text(encoding="utf-8"))
            version = str(payload.get("version", "")).strip()
            build_number = int(payload.get("build_number", 0))
            release_id = str(payload.get("release_id", "")).strip().lower()
            if version and build_number > 0 and release_id:
                return {
                    "version": version,
                    "build_number": build_number,
                    "release_id": release_id,
                }
        except Exception:
            pass
    return {
        "version": NATIVE_VERSION or "0.0.0",
        "build_number": 1,
        "release_id": str(uuid.uuid4()),
    }


def workspace_release_descriptor() -> dict[str, object]:
    return with_source_commit(_read_workspace_release_base())


def ledger_root() -> Path:
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        return Path(local_app_data) / "DeskFuse-release"
    return Path.home() / "AppData/Local/DeskFuse-release"


def default_install_dir() -> Path:
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        return Path(local_app_data) / "Programs/DeskFuse"
    return Path.home() / "AppData/Local/Programs/DeskFuse"


def installed_build_number(install_dir: Path) -> int:
    release_json = install_dir / "release.json"
    if not release_json.is_file():
        return 0
    try:
        payload = json.loads(release_json.read_text(encoding="utf-8-sig"))
        if not isinstance(payload, dict):
            return 0
        raw_build = payload.get("build_number", 0)
        if isinstance(raw_build, bool):
            return 0
        build_number = int(raw_build)
        return build_number if build_number > 0 else 0
    except Exception:
        return 0


def prepare_lan_release_descriptor(install_dir: Path | None = None) -> dict[str, object]:
    """Allocate a monotonically bumped build_number + fresh release_id for a LAN package."""
    base = _read_workspace_release_base()
    ledger_dir = ledger_root()
    ledger_dir.mkdir(parents=True, exist_ok=True)
    counter_path = ledger_dir / "native-lan-build-number"
    ledger_path = ledger_dir / "build-ledger"

    prev = int(base["build_number"])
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

    install_dirs = [default_install_dir()]
    if install_dir is not None:
        install_dirs.append(install_dir)
    for candidate in install_dirs:
        prev = max(prev, installed_build_number(candidate))

    next_build = prev + 1
    counter_path.write_text(f"{next_build}\n", encoding="utf-8")
    with ledger_path.open("a", encoding="utf-8") as handle:
        handle.write(f"{next_build}\n")

    return with_source_commit({
        "version": NATIVE_VERSION or str(base["version"]),
        "build_number": next_build,
        "release_id": str(uuid.uuid4()),
    })


def default_zip_name(short_version: str, bundle_version: str, arch_label: str = "windows-x64") -> str:
    return f"DeskFuse-{short_version}-build{bundle_version}-{arch_label}.zip"


def default_zip_path(short_version: str, bundle_version: str, arch_label: str = "windows-x64", root: Path = ROOT) -> Path:
    return root / "dist" / f"{short_version}-build{bundle_version}" / default_zip_name(
        short_version, bundle_version, arch_label
    )


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(65536):
            digest.update(chunk)
    return digest.hexdigest()


def find_vs_installation() -> Path | None:
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / (
        "Microsoft Visual Studio/Installer/vswhere.exe"
    )
    if vswhere.is_file():
        try:
            out = subprocess.check_output(
                [
                    str(vswhere),
                    "-latest",
                    "-products",
                    "*",
                    "-requires",
                    "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
                    "-property",
                    "installationPath",
                ],
                text=True,
                stderr=subprocess.DEVNULL,
            ).strip()
            if out and Path(out).is_dir():
                return Path(out)
        except Exception:
            pass

    for edition in ("BuildTools", "Community", "Professional", "Enterprise"):
        for base in (
            Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")),
            Path(os.environ.get("ProgramFiles", r"C:\Program Files")),
        ):
            candidate = base / f"Microsoft Visual Studio/2022/{edition}"
            if candidate.is_dir():
                return candidate
    return None


def find_cmake_and_ctest(vs_root: Path | None) -> tuple[Path, Path]:
    if vs_root is not None:
        vs_cmake_dir = vs_root / "Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin"
        if (vs_cmake_dir / "cmake.exe").is_file() and (vs_cmake_dir / "ctest.exe").is_file():
            return vs_cmake_dir / "cmake.exe", vs_cmake_dir / "ctest.exe"
    cmake = shutil.which("cmake")
    ctest = shutil.which("ctest")
    if cmake and ctest:
        return Path(cmake), Path(ctest)
    raise SystemExit("error: cmake.exe / ctest.exe not found (install Visual Studio 2022 C++ Build Tools)")


def find_vcpkg_root(vs_root: Path | None) -> Path | None:
    candidates: list[Path] = []
    if os.environ.get("VCPKG_ROOT"):
        candidates.append(Path(os.environ["VCPKG_ROOT"]))
    if vs_root is not None:
        candidates.append(vs_root / "VC/vcpkg")
    candidates.extend([
        Path(r"C:\vcpkg"),
        Path.home() / "vcpkg",
    ])
    for cand in candidates:
        if (cand / "vcpkg.exe").is_file() and (cand / "scripts/buildsystems/vcpkg.cmake").is_file():
            return cand
    return None


def restore_cached_vcpkg_openssl(installed_dir: Path) -> bool:
    """Fast offline restore from local vcpkg binary cache if matching static OpenSSL exists."""
    local_app_data = os.environ.get("LOCALAPPDATA")
    if not local_app_data:
        return False
    archives_root = Path(local_app_data) / "vcpkg/archives"
    if not archives_root.is_dir():
        return False
    target = installed_dir / VCPKG_TRIPLET
    for zip_path in sorted(archives_root.rglob("*.zip"), key=lambda p: p.stat().st_mtime, reverse=True):
        try:
            with zipfile.ZipFile(zip_path) as zf:
                if "CONTROL" not in zf.namelist():
                    continue
                ctrl = zf.read("CONTROL").decode("utf-8", "ignore")
                if "Package: openssl\n" not in ctrl and "Package: openssl\r\n" not in ctrl:
                    continue
                if f"Architecture: {VCPKG_TRIPLET}" not in ctrl:
                    continue
                names = set(zf.namelist())
                if "lib/libssl.lib" not in names or "include/openssl/ssl.h" not in names:
                    continue
                print(f"Restoring OpenSSL ({VCPKG_TRIPLET}) from local vcpkg cache: {zip_path.name}")
                target.mkdir(parents=True, exist_ok=True)
                zf.extractall(target)
                return (target / "lib/libssl.lib").is_file() and (target / "include/openssl/ssl.h").is_file()
        except Exception:
            continue
    return False


def ensure_vcpkg_openssl(vcpkg_root: Path | None, installed_dir: Path) -> Path | None:
    if os.environ.get("OPENSSL_ROOT_DIR"):
        env_prefix = Path(os.environ["OPENSSL_ROOT_DIR"])
        if (env_prefix / "include/openssl/ssl.h").is_file():
            return env_prefix

    target = installed_dir / VCPKG_TRIPLET
    if (target / "lib/libssl.lib").is_file() and (target / "include/openssl/ssl.h").is_file():
        return target

    if restore_cached_vcpkg_openssl(installed_dir):
        return target

    if vcpkg_root is None:
        return None

    manifest_dir = CACHE_ROOT / "vcpkg-manifest"
    manifest_dir.mkdir(parents=True, exist_ok=True)
    installed_dir.mkdir(parents=True, exist_ok=True)
    manifest = {
        "name": "deskfuse-windows",
        "version-string": NATIVE_VERSION or "0.11.0",
        "dependencies": ["openssl"],
    }
    (manifest_dir / "vcpkg.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"Installing OpenSSL ({VCPKG_TRIPLET}) via vcpkg manifest mode into {installed_dir} ...")
    subprocess.run(
        [
            str(vcpkg_root / "vcpkg.exe"),
            "x-update-baseline",
            "--add-initial-baseline",
            f"--x-manifest-root={manifest_dir}",
        ],
        cwd=ROOT,
        check=True,
    )
    subprocess.run(
        [
            str(vcpkg_root / "vcpkg.exe"),
            "install",
            f"--triplet={VCPKG_TRIPLET}",
            f"--x-manifest-root={manifest_dir}",
            f"--x-install-root={installed_dir}",
        ],
        cwd=ROOT,
        check=True,
    )
    return target


def stage(name: str) -> None:
    """Stage marker rendered by scripts/build-tui.py; readable as-is in plain output."""
    print(f"==> {name}", flush=True)


def build_native_core(
    configuration: str,
    run_tests: bool,
) -> Path:
    stage("准备工具链")
    vs_root = find_vs_installation()
    cmake_exe, ctest_exe = find_cmake_and_ctest(vs_root)
    vcpkg_root = find_vcpkg_root(vs_root)

    build_dir = CACHE_ROOT / "cmake-build"
    installed_dir = CACHE_ROOT / "vcpkg_installed"

    cmake_cfg = "Release" if configuration == "release" else "Debug"
    configure_cmd = [
        str(cmake_exe),
        "-S",
        str(WINDOWS_SRC),
        "-B",
        str(build_dir),
        "-G",
        "Visual Studio 17 2022",
        "-A",
        "x64",
        "-DCMAKE_POLICY_DEFAULT_CMP0091=NEW",
    ]

    openssl_prefix = ensure_vcpkg_openssl(vcpkg_root, installed_dir)
    if openssl_prefix is not None:
        configure_cmd.extend([
            f"-DOPENSSL_ROOT_DIR={openssl_prefix}",
            "-DOPENSSL_USE_STATIC_LIBS=TRUE",
            f"-DCMAKE_MSVC_RUNTIME_LIBRARY={'MultiThreaded' if cmake_cfg == 'Release' else 'MultiThreadedDebug'}",
        ])

    cache_file = build_dir / "CMakeCache.txt"
    if not cache_file.is_file():
        print("Configuring C++23 native core ...")
        subprocess.run(configure_cmd, cwd=ROOT, check=True)

    stage("编译 C++ 核心")
    print(f"Building C++23 native targets ({cmake_cfg}) ...")
    subprocess.run(
        [
            str(cmake_exe),
            "--build",
            str(build_dir),
            "--config",
            cmake_cfg,
            "--target",
            "dfw_native",
            "DeskFuseSelfTest",
            "dfw-tests",
            "--parallel",
        ],
        cwd=ROOT,
        check=True,
    )

    if run_tests:
        stage("运行 C++ 测试")
        print("Running native C++ tests (ctest) ...")
        subprocess.run(
            [
                str(ctest_exe),
                "--test-dir",
                str(build_dir),
                "-C",
                cmake_cfg,
                "--output-on-failure",
            ],
            cwd=ROOT,
            check=True,
        )

    return build_dir / cmake_cfg


def write_release_metadata(
    staging_dir: Path,
    release_descriptor: dict[str, object],
    channel: str,
    repo_root: Path | None = None,
) -> dict[str, object]:
    descriptor = dict(release_descriptor)
    if not descriptor.get("commit"):
        descriptor = with_source_commit(descriptor, repo_root=repo_root)
    (staging_dir / "release.json").write_text(
        json.dumps(descriptor, indent=2) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    (staging_dir / "update-channel").write_text(f"{channel}\n", encoding="utf-8", newline="\n")
    return descriptor


def publish_winui_app(
    native_bin_dir: Path,
    staging_dir: Path,
    configuration: str,
    release_descriptor: dict[str, object],
    channel: str,
) -> None:
    dotnet_cfg = "Release" if configuration == "release" else "Debug"
    version = str(release_descriptor["version"])
    build_num = int(release_descriptor["build_number"])
    file_version = f"{version}.{build_num}"

    stage("发布 WinUI 界面")
    print(f"Publishing WinUI 3 app ({dotnet_cfg}, v{file_version}) ...")
    subprocess.run(
        [
            "dotnet",
            "publish",
            str(UI_CSPROJ),
            "-c",
            dotnet_cfg,
            "-r",
            "win-x64",
            "-o",
            str(staging_dir),
            "--self-contained",
            "true",
            "-p:WindowsAppSDKSelfContained=true",
            f"-p:Version={version}",
            f"-p:FileVersion={file_version}",
            f"-p:AssemblyVersion={version}.0",
        ],
        cwd=ROOT,
        check=True,
    )

    for artifact in ("dfw_native.dll", "DeskFuseSelfTest.exe"):
        src = native_bin_dir / artifact
        if not src.is_file():
            raise SystemExit(f"error: expected native binary missing: {src}")
        shutil.copy2(src, staging_dir / artifact)

    readme = WINDOWS_SRC / "README.md"
    if readme.is_file():
        shutil.copy2(readme, staging_dir / "README.md")

    for license_name in ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "THIRD_PARTY_NOTICES.md"):
        src = ROOT / license_name
        if src.is_file():
            shutil.copy2(src, staging_dir / license_name)

    write_release_metadata(staging_dir, release_descriptor, channel)


def stop_running_install(install_dir: Path, timeout_sec: float = 12.0) -> bool:
    """Stop any DeskFuse processes running from install_dir (or matching DeskFuseWin)."""
    resolved = str(install_dir.resolve()).replace("'", "''")
    ps_script = f"""
$targetDir = '{resolved}'
$procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {{
    $_.ProcessName -in @('DeskFuseWin', 'DeskFuse', 'DeskFuse.Windows') -and (
        -not $_.Path -or $_.Path.StartsWith($targetDir, [System.StringComparison]::OrdinalIgnoreCase)
    )
}})
if ($procs.Count -eq 0) {{
    Write-Output 'NONE'
    exit 0
}}
foreach ($p in $procs) {{
    try {{
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $quitName = "Local\\DeskFuse.Windows.V2.$sid.$($p.SessionId).Quit"
        $ev = [System.Threading.EventWaitHandle]::OpenExisting($quitName)
        $ev.Set() | Out-Null
        $ev.Dispose()
    }} catch {{}}
    try {{ $p.CloseMainWindow() | Out-Null }} catch {{}}
}}
Start-Sleep -Milliseconds 800
foreach ($p in $procs) {{
    if (-not $p.HasExited) {{
        try {{ Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }} catch {{}}
    }}
}}
$deadline = [DateTime]::UtcNow.AddSeconds({timeout_sec})
while ([DateTime]::UtcNow -lt $deadline) {{
    $alive = @($procs | Where-Object {{ -not $_.HasExited }})
    if ($alive.Count -eq 0) {{
        Write-Output "STOPPED:$($procs.Count)"
        exit 0
    }}
    Start-Sleep -Milliseconds 150
}}
Write-Error "Timed out stopping DeskFuse processes in $targetDir"
exit 1
"""
    res = subprocess.run(
        ["powershell.exe", "-NoProfile", "-Command", ps_script],
        capture_output=True,
        text=True,
        check=True,
    )
    return "STOPPED:" in res.stdout


def atomic_replace_dir(source_dir: Path, target_dir: Path) -> None:
    """Stage beside target_dir and atomically swap, rolling back if replacement fails."""
    target_dir.parent.mkdir(parents=True, exist_ok=True)
    nonce = uuid.uuid4().hex[:10]
    staged_target = target_dir.with_name(f".{target_dir.name}.staging-{nonce}")
    backup_target = target_dir.with_name(f".{target_dir.name}.backup-{nonce}")

    shutil.copytree(source_dir, staged_target)
    try:
        if target_dir.exists():
            os.rename(target_dir, backup_target)
        try:
            os.rename(staged_target, target_dir)
        except BaseException:
            if backup_target.exists() and not target_dir.exists():
                os.rename(backup_target, target_dir)
            raise
    finally:
        if staged_target.exists():
            shutil.rmtree(staged_target, ignore_errors=True)
    if backup_target.exists():
        shutil.rmtree(backup_target, ignore_errors=True)


def register_windows_shortcuts_and_metadata(
    install_dir: Path,
    release_descriptor: dict[str, object],
    create_desktop_shortcut: bool = False,
) -> None:
    exe_path = str((install_dir / APP_EXE_NAME).resolve()).replace("'", "''")
    icon_path = str((install_dir / "Assets/DeskFuse.ico").resolve()).replace("'", "''")
    work_dir = str(install_dir.resolve()).replace("'", "''")
    version = str(release_descriptor["version"])
    build_num = int(release_descriptor["build_number"])
    display_ver = f"{version} (build {build_num})"
    desktop_flag = "$true" if create_desktop_shortcut else "$false"

    ps_script = f"""
$ErrorActionPreference = 'Stop'
$exe = '{exe_path}'
$icon = '{icon_path}'
$work = '{work_dir}'
$shell = New-Object -ComObject WScript.Shell

$startMenuLnk = Join-Path $env:APPDATA 'Microsoft\\Windows\\Start Menu\\Programs\\DeskFuse.lnk'
$sc = $shell.CreateShortcut($startMenuLnk)
$sc.TargetPath = $exe
$sc.WorkingDirectory = $work
$sc.Description = 'DeskFuse'
if (Test-Path $icon) {{ $sc.IconLocation = "$icon,0" }}
$sc.Save()

$deskLnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'DeskFuse.lnk'
if ({desktop_flag} -or (Test-Path $deskLnk)) {{
    $dsc = $shell.CreateShortcut($deskLnk)
    $dsc.TargetPath = $exe
    $dsc.WorkingDirectory = $work
    $dsc.Description = 'DeskFuse'
    if (Test-Path $icon) {{ $dsc.IconLocation = "$icon,0" }}
    $dsc.Save()
}}

$regPath = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\DeskFuse'
New-Item -Path $regPath -Force | Out-Null
Set-ItemProperty -Path $regPath -Name 'DisplayName' -Value 'DeskFuse'
Set-ItemProperty -Path $regPath -Name 'DisplayVersion' -Value '{display_ver}'
Set-ItemProperty -Path $regPath -Name 'Publisher' -Value 'DeskFuse'
Set-ItemProperty -Path $regPath -Name 'InstallLocation' -Value $work
if (Test-Path $icon) {{
    Set-ItemProperty -Path $regPath -Name 'DisplayIcon' -Value $icon
}} else {{
    Set-ItemProperty -Path $regPath -Name 'DisplayIcon' -Value $exe
}}
Set-ItemProperty -Path $regPath -Name 'NoModify' -Value 1 -Type DWord
Set-ItemProperty -Path $regPath -Name 'NoRepair' -Value 1 -Type DWord

try {{
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class ShellIconRefresh {{
    [DllImport("shell32.dll")]
    public static extern void SHChangeNotify(uint wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
}}
"@ -ErrorAction SilentlyContinue
    [ShellIconRefresh]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)
}} catch {{}}
"""
    subprocess.run(
        ["powershell.exe", "-NoProfile", "-Command", ps_script],
        check=True,
    )


def launch_installed_app(install_dir: Path) -> None:
    exe_path = install_dir / APP_EXE_NAME
    if not exe_path.is_file():
        raise SystemExit(f"error: installed executable missing: {exe_path}")
    exe_escaped = str(exe_path.resolve()).replace("'", "''")
    work_escaped = str(install_dir.resolve()).replace("'", "''")
    subprocess.run(
        [
            "powershell.exe",
            "-NoProfile",
            "-Command",
            f"Start-Process -FilePath '{exe_escaped}' -WorkingDirectory '{work_escaped}'",
        ],
        check=True,
    )


def create_zip_archive(source_dir: Path, zip_path: Path) -> str:
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".deskfuse-zip-", dir=zip_path.parent) as tmp:
        tmp_zip = Path(tmp) / zip_path.name
        with zipfile.ZipFile(tmp_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for file_path in sorted(source_dir.rglob("*")):
                if file_path.is_file():
                    rel = file_path.relative_to(source_dir)
                    zf.write(file_path, arcname=str(Path("DeskFuse") / rel))
        os.replace(tmp_zip, zip_path)
    digest = sha256_file(zip_path)
    sha_path = zip_path.with_name(f"{zip_path.name}.sha256")
    sha_path.write_text(f"{digest}  {zip_path.name}\n", encoding="utf-8", newline="\n")
    return digest


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Build, zip, and atomically install DeskFuse for Windows."
    )
    parser.add_argument("--lan", action="store_true", help="Build versioned LAN release with auto-bumped build number.")
    parser.add_argument("--auto", action="store_true", help="Stop running local installation, replace it, and relaunch.")
    parser.add_argument("--configuration", choices=("debug", "release"), default=None)
    parser.add_argument("--channel", choices=("development", "lan", "production"), default=None)
    parser.add_argument("--no-zip", action="store_true", help="Skip creating distributable zip under dist/.")
    parser.add_argument("--no-install", action="store_true", help="Skip installing/replacing local Windows installation.")
    parser.add_argument("--no-launch", action="store_true", help="Do not launch app after replacing local installation.")
    parser.add_argument("--skip-tests", action="store_true", help="Skip running ctest dfw-tests.")
    parser.add_argument("--desktop-shortcut", action="store_true", help="Also create/update Desktop shortcut.")
    parser.add_argument("--install-dir", type=Path, default=None, help="Override local install directory.")
    parser.add_argument("--zip-output", type=Path, default=None, help="Override output zip path.")
    parser.add_argument("--output", type=Path, default=None, help="Override staged output directory.")
    # Accept macOS-specific passthrough flags gracefully so `scripts/build.sh --lan ...` never fails awkwardly
    parser.add_argument("--allow-adhoc-production", action="store_true", help=argparse.SUPPRESS)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    if sys.platform != "win32":
        raise SystemExit("error: build-windows-native-app.py must run on Windows")

    args = parse_args(sys.argv[1:] if argv is None else argv)
    t_total = time.monotonic()

    is_lan = args.lan
    configuration = args.configuration or ("release" if is_lan else "debug")
    channel = args.channel or ("lan" if is_lan else "development")
    install_local = (is_lan or args.auto) and not args.no_install
    auto_replace = args.auto or is_lan
    make_zip = not args.no_zip and (is_lan or args.zip_output is not None)
    launch = install_local and auto_replace and not args.no_launch
    print("==> 计划: " + " · ".join(
        ["准备工具链", "编译 C++ 核心"]
        + ([] if args.skip_tests else ["运行 C++ 测试"])
        + ["发布 WinUI 界面"]
        + (["生成安装包"] if make_zip else [])
        + (["安装"] if install_local else [])
        + (["启动"] if launch else [])
    ), flush=True)

    native_bin_dir = build_native_core(configuration=configuration, run_tests=not args.skip_tests)

    if is_lan:
        release_descriptor = prepare_lan_release_descriptor(install_dir=args.install_dir)
    else:
        release_descriptor = workspace_release_descriptor()

    short_version = str(release_descriptor["version"])
    bundle_version = str(release_descriptor["build_number"])

    output_dir = (
        args.output
        if args.output is not None
        else (ROOT / "artifacts/v2-native" / ("DeskFuse-Windows-x64" if is_lan else "DeskFuse-Windows-Dev"))
    ).resolve()
    output_dir.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix=".deskfuse-win-stage-", dir=output_dir.parent) as tmp_stage:
        staging_dir = Path(tmp_stage)
        publish_winui_app(
            native_bin_dir=native_bin_dir,
            staging_dir=staging_dir,
            configuration=configuration,
            release_descriptor=release_descriptor,
            channel=channel,
        )
        atomic_replace_dir(staging_dir, output_dir)

    print(f"Built app ({channel}, {configuration}): {output_dir}")
    commit_suffix = f", commit {release_descriptor['commit']}" if release_descriptor.get("commit") else ""
    print(f"Release: {short_version} (build {bundle_version}, id {release_descriptor['release_id']}{commit_suffix})")

    if make_zip:
        stage("生成安装包")
        zip_path = (args.zip_output or default_zip_path(short_version, bundle_version, "windows-x64")).resolve()
        digest = create_zip_archive(output_dir, zip_path)
        print(f"Distributable zip: {zip_path}")
        print(f"SHA-256: {digest}")

    if install_local:
        stage("安装")
        target_dir = (args.install_dir or default_install_dir()).resolve()
        if auto_replace:
            stopped = stop_running_install(target_dir)
            if stopped:
                print(f"Stopped running DeskFuse in {target_dir}")
        atomic_replace_dir(output_dir, target_dir)
        register_windows_shortcuts_and_metadata(
            target_dir,
            release_descriptor,
            create_desktop_shortcut=args.desktop_shortcut,
        )
        print(f"Installed locally: {target_dir}")
        print(f"Executable: {target_dir / APP_EXE_NAME}")
        if launch:
            stage("启动")
            launch_installed_app(target_dir)
            print(f"Launched: {target_dir / APP_EXE_NAME}")

    print(f"Done in {time.monotonic() - t_total:.1f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
