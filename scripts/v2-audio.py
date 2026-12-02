#!/usr/bin/env python3
"""Install, inspect, uninstall, and roll back the DeskFuse v2 audio components.

The default action is a read-only plan. Only install/uninstall/rollback with
--confirm and an effective uid of 0 write to the system. Files are staged on the
same volume as their targets and replaced with a receipt-backed transaction.
launchctl and coreaudiod are touched only when --apply is also present.

An interrupted transaction is reported by status/plan and reconciled by the
explicit root-only `recover --confirm` command. Recovery never overwrites a
target changed by another writer; it preserves the journal and refuses instead.
"""
from __future__ import annotations

import argparse
import ctypes
import datetime
import fcntl
import grp
import hashlib
import json
import os
import plistlib
import pwd
import re
import secrets
import shutil
import stat
import struct
import subprocess
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple


TOOL_ID = "deskfuse-v2-audio"
TOOL_SCHEMA = 1
JOURNAL_SCHEMA = 2
ROOT = Path(__file__).resolve().parent.parent

DEFAULT_BROKER_SOURCE = ROOT / "target" / "v2-audio-broker" / "DeskFuseAudioBroker"
DEFAULT_DRIVER_SOURCE = ROOT / "target" / "v2-audio-driver" / "DeskFuseV2AudioDriver.driver"
DEFAULT_BROKER_PLIST_SOURCE = (
    ROOT / "AudioBroker" / "com.deskfuse.v2.audio.broker.plist"
)
DEFAULT_BUILD_INFO = (
    ROOT / "target" / "v2-audio-broker" / "DeskFuseAudioBroker.build.json"
)

BROKER_TARGET = Path("/Library/PrivilegedHelperTools/com.deskfuse.v2.audio.broker")
PLIST_TARGET = Path("/Library/LaunchDaemons/com.deskfuse.v2.audio.broker.plist")
DRIVER_TARGET = Path("/Library/Audio/Plug-Ins/HAL/DeskFuseV2AudioDriver.driver")
STATE_ROOT = Path("/Library/Application Support/DeskFuseV2Audio")
BACKUPS_ROOT = STATE_ROOT / "backups"
STAGING_ROOT = STATE_ROOT / "staging"
LOGS_ROOT = Path("/Library/Logs/DeskFuseV2Audio")
LOG_FILE = LOGS_ROOT / "install.log"
STATE_FILE = STATE_ROOT / "state.json"
JOURNAL_FILE = STATE_ROOT / "journal.json"
LOCK_FILE = STATE_ROOT / ".lock"

BROKER_LABEL = "com.deskfuse.v2.audio.broker"
BROKER_SERVICE_APP = "com.deskfuse.v2.audio.broker.app"
BROKER_SERVICE_CORE = "com.deskfuse.v2.audio.broker.coreaudio"
DRIVER_BUNDLE_ID = "com.deskfuse.v2.audio.driver"
DRIVER_EXECUTABLE = "DeskFuseV2AudioDriver"
DRIVER_ENTRY_POINT = "DeskFuseV2AudioEntryPoint"
DRIVER_FACTORY_UUID = "8C4E2B71-5D3A-4F96-A0C7-2E9B6D1483F5"
DRIVER_TYPE_UUID = "443ABAB8-E7B3-491A-B985-BEB9187030DB"
APP_IDENTIFIER = "com.deskfuse.app"
V1_BUNDLE_ID = "com.deskfuse.microphone.driver"

LEGACY_CORE_REQUIREMENT = 'identifier "com.apple.audio.coreaudiod" and anchor apple'
DEFAULT_CORE_REQUIREMENT = (
    'anchor apple and (identifier "com.apple.audio.coreaudiod" or '
    'identifier "com.apple.audio.Core-Audio-Driver-Service" or '
    'identifier "com.apple.audio.Core-Audio-Driver-Service.helper")'
)
APP_REQUIREMENT_RE = re.compile(
    r'^anchor\s+apple\s+generic\s+and\s+'
    r'certificate\s+leaf\[subject\.OU\]\s*=\s*"([A-Z0-9]{10})"\s+and\s+'
    r'identifier\s+"' + re.escape(APP_IDENTIFIER) + r'"$'
)

MH_EXECUTE = 2
MH_BUNDLE = 8
MH_PIE = 0x00200000
CPU_ARCH_ABI64 = 0x01000000
CPU_TYPE_X86_64 = CPU_ARCH_ABI64 | 7
CPU_TYPE_ARM64 = CPU_ARCH_ABI64 | 12

MAX_COMPONENT_BYTES = 64 * 1024 * 1024
MAX_TREE_FILES = 512
MAX_PLIST_BYTES = 64 * 1024
MAX_RECEIPT_BYTES = 1024 * 1024
MAX_HISTORY = 32
MAX_BACKUPS = 16
BACKUP_ID_RE = re.compile(r"^\d{8}T\d{6}Z-[a-z-]+-[0-9a-f]{8}$")

CODESIGN = Path("/usr/bin/codesign")
LAUNCHCTL = Path("/bin/launchctl")
KILLALL = Path("/usr/bin/killall")

COMPONENT_ORDER = ("broker", "plist", "driver")
COMPONENT_SPECS = {
    "broker": (BROKER_TARGET, "file"),
    "plist": (PLIST_TARGET, "file"),
    "driver": (DRIVER_TARGET, "tree"),
}
COMPONENT_MODES = {"broker": 0o755, "plist": 0o644, "driver": 0o755}


class LifecycleError(Exception):
    """A refusal or failed filesystem transaction."""


def _now() -> str:
    return datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat()


def _tail(text: str, limit: int = 1600) -> str:
    text = (text or "").strip()
    if len(text) <= limit:
        return text
    return text[-limit:]


def _issue(level: str, code: str, message: str) -> Dict[str, str]:
    return {"level": level, "code": code, "message": message}


def _add_issue(issues: List[Dict[str, str]], level: str, code: str, message: str) -> None:
    issues.append(_issue(level, code, message))


def _blockers(issues: Sequence[Dict[str, str]]) -> List[Dict[str, str]]:
    return [item for item in issues if item["level"] == "blocker"]


def _warnings(issues: Sequence[Dict[str, str]]) -> List[Dict[str, str]]:
    return [item for item in issues if item["level"] == "warning"]


def _root_ids() -> Tuple[int, int]:
    return pwd.getpwnam("root").pw_uid, grp.getgrnam("wheel").gr_gid


def _sysctl_int(name: str) -> Optional[int]:
    try:
        libc = ctypes.CDLL(None, use_errno=True)
    except OSError:
        return None
    size = ctypes.c_size_t(ctypes.sizeof(ctypes.c_int))
    value = ctypes.c_int(0)
    result = libc.sysctlbyname(
        name.encode("utf-8"),
        ctypes.byref(value),
        ctypes.byref(size),
        None,
        0,
    )
    if result != 0:
        return None
    return int(value.value)


def _sysctl_string(name: str) -> Optional[str]:
    try:
        libc = ctypes.CDLL(None, use_errno=True)
    except OSError:
        return None
    size = ctypes.c_size_t(0)
    if libc.sysctlbyname(name.encode("utf-8"), None, ctypes.byref(size), None, 0) != 0:
        return None
    if size.value == 0 or size.value > 4096:
        return None
    buffer = ctypes.create_string_buffer(size.value)
    if (
        libc.sysctlbyname(
            name.encode("utf-8"),
            buffer,
            ctypes.byref(size),
            None,
            0,
        )
        != 0
    ):
        return None
    return buffer.value.decode("utf-8", "replace").strip("\x00")


def _version_tuple(value: Any) -> Optional[Tuple[int, int, int]]:
    if not isinstance(value, str) or not re.fullmatch(r"\d+(?:\.\d+){0,2}", value):
        return None
    parts = [int(part) for part in value.split(".")]
    parts.extend([0] * (3 - len(parts)))
    return parts[0], parts[1], parts[2]


def _macos_version() -> Optional[Tuple[int, int, int]]:
    return _version_tuple(_sysctl_string("kern.osproductversion") or "")


def _safe_absolute_path(raw: str, label: str) -> Path:
    if not raw or "\x00" in raw or "\n" in raw or "\r" in raw:
        raise LifecycleError(f"{label}: path contains forbidden characters")
    path = Path(raw)
    if not path.is_absolute():
        raise LifecycleError(f"{label}: path must be absolute: {raw}")
    normalized = os.path.normpath(raw)
    if raw != "/" and raw.rstrip("/") != normalized:
        raise LifecycleError(f"{label}: path is not canonical: {raw}")
    if normalized == "/":
        raise LifecycleError(f"{label}: refusing to use the filesystem root")
    if len(normalized) > 4096:
        raise LifecycleError(f"{label}: path is too long")
    return Path(normalized)


def _assert_no_symlink_components(path: Path) -> None:
    current = Path("/")
    for part in path.parts[1:]:
        current = current / part
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(info.st_mode):
            raise LifecycleError(f"symlink path component is not accepted: {current}")


def _read_limited(path: Path, limit: int) -> bytes:
    _assert_no_symlink_components(path)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(path), flags)
    except FileNotFoundError:
        raise LifecycleError(f"missing file: {path}")
    except OSError as error:
        raise LifecycleError(f"cannot open {path}: {error}")
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise LifecycleError(f"not a regular file: {path}")
        if info.st_size > limit:
            raise LifecycleError(f"file exceeds {limit} bytes: {path}")
        chunks: List[bytes] = []
        remaining = limit + 1
        while remaining > 0:
            chunk = os.read(fd, min(1024 * 1024, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
        if len(data) > limit:
            raise LifecycleError(f"file exceeds {limit} bytes: {path}")
        return data
    finally:
        os.close(fd)


def _sha256_file(path: Path) -> str:
    _assert_no_symlink_components(path)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(path), flags)
    except OSError as error:
        raise LifecycleError(f"cannot open {path}: {error}")
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise LifecycleError(f"not a regular file: {path}")
        if info.st_size > MAX_COMPONENT_BYTES:
            raise LifecycleError(f"component exceeds {MAX_COMPONENT_BYTES} bytes: {path}")
        digest = hashlib.sha256()
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        return digest.hexdigest()
    finally:
        os.close(fd)


def _mode_string(mode: int) -> str:
    return format(stat.S_IMODE(mode), "04o")


def _file_meta(path: Path) -> Dict[str, Any]:
    _assert_no_symlink_components(path)
    info = os.lstat(path)
    if stat.S_ISLNK(info.st_mode):
        raise LifecycleError(f"symlink is not accepted: {path}")
    if not stat.S_ISREG(info.st_mode):
        raise LifecycleError(f"not a regular file: {path}")
    if info.st_size > MAX_COMPONENT_BYTES:
        raise LifecycleError(f"component exceeds {MAX_COMPONENT_BYTES} bytes: {path}")
    return {
        "kind": "file",
        "sha256": _sha256_file(path),
        "size": info.st_size,
        "mode": _mode_string(info.st_mode),
        "uid": info.st_uid,
        "gid": info.st_gid,
    }


def _tree_manifest(path: Path) -> Dict[str, Any]:
    _assert_no_symlink_components(path)
    root_info = os.lstat(path)
    if stat.S_ISLNK(root_info.st_mode):
        raise LifecycleError(f"symlink is not accepted: {path}")
    if not stat.S_ISDIR(root_info.st_mode):
        raise LifecycleError(f"not a directory: {path}")

    entries: Dict[str, Dict[str, Any]] = {}
    total_size = 0
    file_count = 0
    for directory, dirnames, filenames in os.walk(path, followlinks=False):
        directory_path = Path(directory)
        for name in list(dirnames):
            entry_path = directory_path / name
            info = os.lstat(entry_path)
            if stat.S_ISLNK(info.st_mode):
                raise LifecycleError(f"symlink inside bundle is not accepted: {entry_path}")
            if not stat.S_ISDIR(info.st_mode):
                raise LifecycleError(f"unsupported directory entry: {entry_path}")
            relative = entry_path.relative_to(path).as_posix()
            entries[relative] = {
                "kind": "dir",
                "mode": _mode_string(info.st_mode),
                "uid": info.st_uid,
                "gid": info.st_gid,
            }
        for name in filenames:
            entry_path = directory_path / name
            info = os.lstat(entry_path)
            if stat.S_ISLNK(info.st_mode):
                raise LifecycleError(f"symlink inside bundle is not accepted: {entry_path}")
            if not stat.S_ISREG(info.st_mode):
                raise LifecycleError(f"unsupported file type in bundle: {entry_path}")
            if info.st_size > MAX_COMPONENT_BYTES:
                raise LifecycleError(f"bundle file is too large: {entry_path}")
            file_count += 1
            total_size += info.st_size
            if file_count > MAX_TREE_FILES or total_size > MAX_COMPONENT_BYTES:
                raise LifecycleError("bundle exceeds size or file-count limit")
            relative = entry_path.relative_to(path).as_posix()
            entries[relative] = {
                "kind": "file",
                "sha256": _sha256_file(entry_path),
                "size": info.st_size,
                "mode": _mode_string(info.st_mode),
                "uid": info.st_uid,
                "gid": info.st_gid,
            }
    return {"entries": entries, "file_count": file_count, "total_size": total_size}


def _tree_digest(manifest: Dict[str, Any]) -> str:
    digest = hashlib.sha256()
    entries = manifest["entries"]
    for relative in sorted(entries):
        entry = entries[relative]
        digest.update(entry["kind"].encode("utf-8"))
        digest.update(b"\x00")
        digest.update(relative.encode("utf-8"))
        digest.update(b"\x00")
        digest.update(str(entry.get("sha256", "")).encode("ascii"))
        digest.update(b"\x00")
        digest.update(str(entry.get("size", "")).encode("ascii"))
        digest.update(b"\n")
    return digest.hexdigest()


def _component_meta(path: Path, kind: str) -> Dict[str, Any]:
    if kind == "file":
        return _file_meta(path)
    if kind == "tree":
        manifest = _tree_manifest(path)
        return {
            "kind": "tree",
            "sha256": _tree_digest(manifest),
            "file_count": manifest["file_count"],
            "total_size": manifest["total_size"],
            "mode": _mode_string(os.lstat(path).st_mode),
            "uid": os.lstat(path).st_uid,
            "gid": os.lstat(path).st_gid,
        }
    raise LifecycleError(f"unsupported component kind: {kind}")


def _component_digest(path: Path, kind: str) -> str:
    return _component_meta(path, kind)["sha256"]


def _tree_policy_state(path: Path) -> Dict[str, bool]:
    result = {"mode_changed": False, "foreign_owner": False, "unsafe": False}
    for directory, dirnames, filenames in os.walk(path):
        directory_path = Path(directory)
        entries = [directory_path] + [directory_path / name for name in dirnames + filenames]
        for entry in entries:
            info = os.lstat(entry)
            if stat.S_ISLNK(info.st_mode):
                result["unsafe"] = True
                continue
            if info.st_uid != 0 or info.st_gid != 0:
                result["foreign_owner"] = True
            mode = stat.S_IMODE(info.st_mode)
            if stat.S_ISDIR(info.st_mode):
                if mode != 0o755 or mode & 0o022:
                    result["mode_changed"] = True
            elif stat.S_ISREG(info.st_mode):
                if mode not in (0o644, 0o755) or mode & 0o022:
                    result["mode_changed"] = True
    return result


def _assert_file_security(path: Path, executable: bool) -> None:
    _assert_no_symlink_components(path)
    info = os.lstat(path)
    if stat.S_ISLNK(info.st_mode):
        raise LifecycleError(f"symlink is not accepted: {path}")
    if not stat.S_ISREG(info.st_mode):
        raise LifecycleError(f"not a regular file: {path}")
    if info.st_nlink != 1:
        raise LifecycleError(f"hard-linked source is not accepted: {path}")
    if info.st_mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX):
        raise LifecycleError(f"setuid/setgid/sticky source is not accepted: {path}")
    if info.st_mode & 0o022:
        raise LifecycleError(f"group/world-writable source is not accepted: {path}")
    if executable and not (info.st_mode & 0o100):
        raise LifecycleError(f"source is not owner-executable: {path}")


def _assert_tree_security(path: Path) -> None:
    _assert_no_symlink_components(path)
    root_info = os.lstat(path)
    if not stat.S_ISDIR(root_info.st_mode):
        raise LifecycleError(f"not a directory: {path}")
    total_size = 0
    file_count = 0
    for directory, dirnames, filenames in os.walk(path, followlinks=False):
        directory_path = Path(directory)
        for name in dirnames:
            entry_path = directory_path / name
            info = os.lstat(entry_path)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
                raise LifecycleError(f"unsupported directory entry: {entry_path}")
            if info.st_mode & 0o022:
                raise LifecycleError(f"group/world-writable directory is not accepted: {entry_path}")
        for name in filenames:
            entry_path = directory_path / name
            info = os.lstat(entry_path)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
                raise LifecycleError(f"unsupported file type: {entry_path}")
            if info.st_nlink != 1:
                raise LifecycleError(f"hard-linked bundle file is not accepted: {entry_path}")
            if info.st_mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX):
                raise LifecycleError(f"setuid/setgid/sticky bundle file is not accepted: {entry_path}")
            if info.st_mode & 0o022:
                raise LifecycleError(f"group/world-writable bundle file is not accepted: {entry_path}")
            total_size += info.st_size
            file_count += 1
            if total_size > MAX_COMPONENT_BYTES or file_count > MAX_TREE_FILES:
                raise LifecycleError("bundle exceeds size or file-count limit")


def _source_path(raw: str, label: str) -> Path:
    path = _safe_absolute_path(raw, label)
    _assert_no_symlink_components(path)
    if not os.path.lexists(str(path)):
        raise LifecycleError(f"{label}: source does not exist: {path}")
    return path


def _parse_macho(path: Path) -> Dict[str, Any]:
    data = _read_limited(path, MAX_COMPONENT_BYTES)
    if len(data) < 8:
        raise LifecycleError(f"not a Mach-O file: {path}")

    def arch_name(cputype: int) -> Optional[str]:
        if cputype == CPU_TYPE_ARM64:
            return "arm64"
        if cputype == CPU_TYPE_X86_64:
            return "x86_64"
        return None

    def thin_header(offset: int, slice_size: int) -> Tuple[int, int, int, Tuple[int, int, int]]:
        if offset + 32 > len(data):
            raise LifecycleError(f"truncated Mach-O header: {path}")
        magic_le = struct.unpack_from("<I", data, offset)[0]
        magic_be = struct.unpack_from(">I", data, offset)[0]
        if magic_le in (0xFEEDFACF, 0xFEEDFACE):
            endian = "<"
        elif magic_be in (0xFEEDFACF, 0xFEEDFACE):
            endian = ">"
        else:
            raise LifecycleError(f"unsupported Mach-O magic in {path}")
        cputype = struct.unpack_from(endian + "I", data, offset + 4)[0]
        filetype = struct.unpack_from(endian + "I", data, offset + 12)[0]
        flags = struct.unpack_from(endian + "I", data, offset + 24)[0]
        header_size = 32 if magic_le == 0xFEEDFACF or magic_be == 0xFEEDFACF else 28
        ncmds, command_bytes = struct.unpack_from(endian + "II", data, offset + 16)
        command_end = offset + header_size + command_bytes
        if ncmds > 4096 or command_end > offset + slice_size:
            raise LifecycleError(f"invalid Mach-O load command bounds: {path}")
        cursor = offset + header_size
        minimum = None
        for _ in range(ncmds):
            if cursor + 8 > command_end:
                raise LifecycleError(f"truncated Mach-O load command: {path}")
            command, length = struct.unpack_from(endian + "II", data, cursor)
            if length < 8 or cursor + length > command_end:
                raise LifecycleError(f"invalid Mach-O load command size: {path}")
            packed = None
            if command == 0x32:  # LC_BUILD_VERSION
                if length < 24:
                    raise LifecycleError(f"truncated LC_BUILD_VERSION: {path}")
                platform_id, packed = struct.unpack_from(endian + "II", data, cursor + 8)
                if platform_id != 1:
                    raise LifecycleError(f"component is not built for macOS: {path}")
            elif command == 0x24:  # LC_VERSION_MIN_MACOSX
                if length < 16:
                    raise LifecycleError(f"truncated LC_VERSION_MIN_MACOSX: {path}")
                packed = struct.unpack_from(endian + "I", data, cursor + 8)[0]
            if packed is not None:
                version = (packed >> 16, (packed >> 8) & 255, packed & 255)
                minimum = max(minimum or version, version)
            cursor += length
        if cursor != command_end or minimum is None:
            raise LifecycleError(f"missing or malformed macOS deployment target: {path}")
        return cputype, filetype, flags, minimum

    magic_be = struct.unpack_from(">I", data, 0)[0]
    magic_le = struct.unpack_from("<I", data, 0)[0]
    fat = magic_be in (0xCAFEBABE, 0xCAFEBABF) or magic_le in (0xCAFEBABE, 0xCAFEBABF)
    if not fat:
        cputype, filetype, flags, minimum = thin_header(0, len(data))
        name = arch_name(cputype)
        if name is None:
            raise LifecycleError(f"unsupported CPU type 0x{cputype:08x}: {path}")
        return {
            "archs": [name],
            "filetypes": [filetype],
            "pie": bool(flags & MH_PIE),
            "fat": False,
            "slices": [{"arch": name, "offset": 0, "size": len(data), "minimum_os": minimum}],
        }

    big_endian = magic_be in (0xCAFEBABE, 0xCAFEBABF)
    endian = ">" if big_endian else "<"
    is_64 = (magic_be if big_endian else magic_le) == 0xCAFEBABF
    count = struct.unpack_from(endian + "I", data, 4)[0]
    if count == 0 or count > 16:
        raise LifecycleError(f"unsupported fat architecture count: {path}")
    archs: List[str] = []
    filetypes: List[int] = []
    slices: List[Dict[str, Any]] = []
    pie = True
    for index in range(count):
        if is_64:
            base = 8 + index * 32
            if base + 32 > len(data):
                raise LifecycleError(f"truncated fat_arch_64: {path}")
            cputype = struct.unpack_from(endian + "I", data, base)[0]
            offset = struct.unpack_from(endian + "Q", data, base + 8)[0]
            size = struct.unpack_from(endian + "Q", data, base + 16)[0]
        else:
            base = 8 + index * 20
            if base + 20 > len(data):
                raise LifecycleError(f"truncated fat_arch: {path}")
            cputype = struct.unpack_from(endian + "I", data, base)[0]
            offset = struct.unpack_from(endian + "I", data, base + 8)[0]
            size = struct.unpack_from(endian + "I", data, base + 12)[0]
        if offset + size > len(data) or size < 32:
            raise LifecycleError(f"fat slice is outside the file: {path}")
        name = arch_name(cputype)
        if name is None:
            raise LifecycleError(f"unsupported CPU type 0x{cputype:08x}: {path}")
        slice_cpu, filetype, flags, minimum = thin_header(offset, size)
        if slice_cpu != cputype:
            raise LifecycleError(f"fat slice CPU does not match its header: {path}")
        archs.append(name)
        filetypes.append(filetype)
        slices.append({"arch": name, "offset": offset, "size": size, "minimum_os": minimum})
        pie = pie and bool(flags & MH_PIE)
    if len(set(archs)) != len(archs):
        raise LifecycleError(f"duplicate architecture in fat binary: {path}")
    return {
        "archs": archs,
        "filetypes": filetypes,
        "pie": pie,
        "fat": True,
        "slices": slices,
    }


def _validate_macho_minimum(macho: Dict[str, Any], label: str, issues: List[Dict[str, str]]) -> None:
    host = _macos_version()
    if host is None:
        _add_issue(issues, "blocker", "HOST_OS_UNKNOWN", "cannot determine host macOS version")
        return
    for item in macho["slices"]:
        minimum = tuple(item["minimum_os"])
        if minimum < (15, 0, 0) or minimum > host:
            _add_issue(issues, "blocker", "COMPONENT_DEPLOYMENT_TARGET",
                       f"{label} {item['arch']} requires macOS {minimum}; host is {host}, supported floor is 15.0")


def _host_arch() -> str:
    machine = os.uname().machine
    translated = _sysctl_int("sysctl.proc_translated")
    if machine == "arm64" or (machine == "x86_64" and translated == 1):
        return "arm64"
    if machine == "x86_64":
        return "x86_64"
    return machine


def _requirement_missing_slices(
    data: bytes,
    macho: Dict[str, Any],
    requirement: str,
) -> List[str]:
    encoded = requirement.encode("utf-8")
    missing: List[str] = []
    for item in macho.get("slices", []):
        offset = int(item["offset"])
        size = int(item["size"])
        if encoded not in data[offset:offset + size]:
            missing.append(str(item["arch"]))
    return missing


def _run(argv: Sequence[str], timeout: int = 15) -> subprocess.CompletedProcess:
    environment = os.environ.copy()
    environment["LC_ALL"] = "C"
    try:
        return subprocess.run(
            list(argv),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            env=environment,
            check=False,
        )
    except FileNotFoundError:
        raise LifecycleError(f"missing command: {argv[0]}")
    except subprocess.TimeoutExpired:
        raise LifecycleError(f"command timed out: {' '.join(argv)}")


def _codesign_inspect(
    path: Path,
    expected_identifier: Optional[str],
    expected_team: Optional[str],
    identifier_is_required: bool,
    issues: List[Dict[str, str]],
) -> Optional[Dict[str, Any]]:
    if not CODESIGN.exists():
        _add_issue(issues, "blocker", "CODESIGN_MISSING", f"missing {CODESIGN}")
        return None
    verify = _run([str(CODESIGN), "--verify", "--strict", str(path)])
    if verify.returncode != 0:
        _add_issue(
            issues,
            "blocker",
            "SIGNATURE_INVALID",
            f"codesign --verify --strict failed for {path}: {_tail(verify.stderr or verify.stdout)}",
        )
        return None
    display = _run([str(CODESIGN), "-d", "--verbose=4", str(path)])
    text = (display.stdout or "") + (display.stderr or "")
    if display.returncode != 0:
        _add_issue(
            issues,
            "blocker",
            "SIGNATURE_UNREADABLE",
            f"cannot read code signature metadata for {path}: {_tail(text)}",
        )
        return None
    values: Dict[str, Any] = {"authorities": []}
    for line in text.splitlines():
        if line.startswith("Authority="):
            values["authorities"].append(line[len("Authority="):])
        for key in ("Identifier", "TeamIdentifier", "Format", "Timestamp", "flags"):
            prefix = key + "="
            if line.startswith(prefix):
                values[key] = line[len(prefix):]
    team_value = values.get("TeamIdentifier")
    if not team_value or team_value == "not set":
        _add_issue(
            issues,
            "blocker",
            "SIGNATURE_TEAM_MISSING",
            f"signature for {path} has no TeamIdentifier",
        )
        values["TeamIdentifier"] = None
    if not any(
        authority.startswith(("Developer ID Application:", "Apple Development:"))
        for authority in values["authorities"]
    ):
        _add_issue(
            issues,
            "blocker",
            "SIGNATURE_NOT_DEVELOPER_ID",
            f"signature for {path} is not a Developer ID Application or Apple Development signature",
        )
    identifier = values.get("Identifier")
    if expected_identifier and identifier != expected_identifier:
        level = "blocker" if identifier_is_required else "warning"
        _add_issue(
            issues,
            level,
            "SIGNATURE_IDENTIFIER",
            f"signature identifier for {path} is {identifier!r}, expected {expected_identifier!r}",
        )
    team = values.get("TeamIdentifier")
    if expected_team and team and team != expected_team:
        _add_issue(
            issues,
            "blocker",
            "SIGNATURE_TEAM_MISMATCH",
            f"signature team for {path} is {team}, App requirement pins {expected_team}",
        )
    if not values.get("Timestamp"):
        _add_issue(
            issues,
            "warning",
            "SIGNATURE_TIMESTAMP_MISSING",
            f"signature for {path} has no secure timestamp; notarization is not established",
        )
    values["verification_scope"] = (
        "local codesign --verify --strict only; not notarization, Gatekeeper acceptance, "
        "or a real App/coreaudiod peer-requirement test"
    )
    return values


def _read_plist(path: Path) -> Dict[str, Any]:
    data = _read_limited(path, MAX_PLIST_BYTES)
    try:
        value = plistlib.loads(data)
    except Exception as error:
        raise LifecycleError(f"invalid plist {path}: {error}")
    if not isinstance(value, dict):
        raise LifecycleError(f"plist root is not a dictionary: {path}")
    return value


def _validate_broker_plist(path: Path, issues: List[Dict[str, str]]) -> Dict[str, Any]:
    _assert_file_security(path, executable=False)
    value = _read_plist(path)
    allowed = {
        "Label",
        "ProgramArguments",
        "MachServices",
        "RunAtLoad",
        "KeepAlive",
        "ThrottleInterval",
        "ProcessType",
        "Umask",
    }
    extra = sorted(set(value) - allowed)
    missing = sorted(allowed - set(value))
    if extra:
        _add_issue(issues, "blocker", "BROKER_PLIST_EXTRA_KEYS", f"unexpected keys: {extra}")
    if missing:
        _add_issue(issues, "blocker", "BROKER_PLIST_MISSING_KEYS", f"missing keys: {missing}")
    if value.get("Label") != BROKER_LABEL:
        _add_issue(issues, "blocker", "BROKER_PLIST_LABEL", f"Label must be {BROKER_LABEL}")
    if value.get("ProgramArguments") != [str(BROKER_TARGET)]:
        _add_issue(
            issues,
            "blocker",
            "BROKER_PLIST_PROGRAM",
            f"ProgramArguments must be exactly [{str(BROKER_TARGET)}]",
        )
    expected_services = {BROKER_SERVICE_APP: True, BROKER_SERVICE_CORE: True}
    if value.get("MachServices") != expected_services:
        _add_issue(
            issues,
            "blocker",
            "BROKER_PLIST_SERVICES",
            f"MachServices must be exactly {expected_services}",
        )
    if value.get("RunAtLoad") is not True:
        _add_issue(issues, "blocker", "BROKER_PLIST_RUNATLOAD", "RunAtLoad must be true")
    if value.get("KeepAlive") is not True:
        _add_issue(issues, "blocker", "BROKER_PLIST_KEEPALIVE", "KeepAlive must be true")
    if value.get("ThrottleInterval") != 5:
        _add_issue(issues, "blocker", "BROKER_PLIST_THROTTLE", "ThrottleInterval must be 5")
    if value.get("ProcessType") != "Background":
        _add_issue(issues, "blocker", "BROKER_PLIST_PROCESSTYPE", "ProcessType must be Background")
    if value.get("Umask") != 0o077:
        _add_issue(issues, "blocker", "BROKER_PLIST_UMASK", "Umask must be 077 (63)")
    return value


def _validate_driver_info(path: Path, issues: List[Dict[str, str]]) -> Dict[str, Any]:
    _assert_file_security(path, executable=False)
    value = _read_plist(path)
    if value.get("CFBundleIdentifier") != DRIVER_BUNDLE_ID:
        _add_issue(
            issues,
            "blocker",
            "DRIVER_BUNDLE_ID",
            f"CFBundleIdentifier must be {DRIVER_BUNDLE_ID}",
        )
    if value.get("CFBundleExecutable") != DRIVER_EXECUTABLE:
        _add_issue(
            issues,
            "blocker",
            "DRIVER_EXECUTABLE",
            f"CFBundleExecutable must be {DRIVER_EXECUTABLE}",
        )
    if value.get("CFBundlePackageType") != "BNDL":
        _add_issue(issues, "blocker", "DRIVER_PACKAGE_TYPE", "CFBundlePackageType must be BNDL")
    if value.get("CFBundleSignature") != "????":
        _add_issue(issues, "blocker", "DRIVER_SIGNATURE_FIELD", "CFBundleSignature must be ????")
    version = value.get("CFBundleShortVersionString")
    if not isinstance(version, str) or not re.fullmatch(r"2\.\d+\.\d+", version):
        _add_issue(
            issues,
            "blocker",
            "DRIVER_VERSION",
            "CFBundleShortVersionString must be a 2.x.y version",
        )
    minimum = value.get("LSMinimumSystemVersion")
    minimum_tuple = _version_tuple(minimum)
    if minimum_tuple is None or minimum_tuple < (15, 0, 0):
        _add_issue(
            issues,
            "blocker",
            "DRIVER_MINIMUM_OS",
            "LSMinimumSystemVersion must be a 15.0-or-later version string",
        )
    if value.get("CFBundleSupportedPlatforms") != ["MacOSX"]:
        _add_issue(
            issues,
            "blocker",
            "DRIVER_PLATFORMS",
            "CFBundleSupportedPlatforms must be exactly [MacOSX]",
        )
    if value.get("CFPlugInFactories") != {DRIVER_FACTORY_UUID: DRIVER_ENTRY_POINT}:
        _add_issue(
            issues,
            "blocker",
            "DRIVER_FACTORY",
            f"CFPlugInFactories must map {DRIVER_FACTORY_UUID} to {DRIVER_ENTRY_POINT}",
        )
    if value.get("CFPlugInTypes") != {DRIVER_TYPE_UUID: [DRIVER_FACTORY_UUID]}:
        _add_issue(
            issues,
            "blocker",
            "DRIVER_TYPE",
            f"CFPlugInTypes must map {DRIVER_TYPE_UUID} to [{DRIVER_FACTORY_UUID}]",
        )
    if value.get("AudioServerPlugIn_MachServices") != [BROKER_SERVICE_CORE]:
        _add_issue(
            issues,
            "blocker",
            "DRIVER_MACH_SERVICES",
            f"AudioServerPlugIn_MachServices must declare only {BROKER_SERVICE_CORE}",
        )
    if value.get("sandboxSafe") is not True:
        _add_issue(issues, "blocker", "DRIVER_SANDBOX_SAFE", "sandboxSafe must be true")
    if value.get("NSPrincipalClass") != "":
        _add_issue(
            issues,
            "blocker",
            "DRIVER_PRINCIPAL_CLASS",
            "NSPrincipalClass must be an empty string",
        )
    return value


def _validate_app_requirement(requirement: str) -> str:
    if not requirement:
        raise LifecycleError(
            "broker App peer requirement is empty; the broker would refuse to serve"
        )
    if len(requirement) > 1024 or "\n" in requirement or "\x00" in requirement:
        raise LifecycleError("App peer requirement has invalid length or characters")
    match = APP_REQUIREMENT_RE.fullmatch(requirement)
    if not match:
        raise LifecycleError(
            "App peer requirement must be the canonical team-pinned form: "
            'anchor apple generic and certificate leaf[subject.OU] = "TEAMID" '
            f'and identifier "{APP_IDENTIFIER}"'
        )
    return match.group(1)


def _validate_core_requirement(requirement: str, *, existing_receipt: bool = False) -> None:
    if not requirement:
        raise LifecycleError("coreaudiod peer requirement is empty")
    if existing_receipt and requirement == LEGACY_CORE_REQUIREMENT:
        return
    if requirement != DEFAULT_CORE_REQUIREMENT:
        raise LifecycleError(
            "coreaudiod peer requirement must be exactly "
            f"{DEFAULT_CORE_REQUIREMENT!r}"
        )


def _read_build_info(
    path: Path, issues: List[Dict[str, str]]
) -> Optional[Dict[str, Any]]:
    if not os.path.lexists(str(path)):
        _add_issue(
            issues,
            "blocker",
            "BUILD_INFO_MISSING",
            f"broker build metadata is missing: {path}; rebuild with the current build script "
            "or pass --app-requirement explicitly",
        )
        return None
    try:
        _assert_file_security(path, executable=False)
        data = json.loads(_read_limited(path, 64 * 1024))
    except (LifecycleError, json.JSONDecodeError) as error:
        _add_issue(issues, "blocker", "BUILD_INFO_INVALID", str(error))
        return None
    if not isinstance(data, dict) or data.get("schema") != 1:
        _add_issue(issues, "blocker", "BUILD_INFO_SCHEMA", "build metadata schema must be 1")
        return None
    if data.get("artifact") != "DeskFuseAudioBroker":
        _add_issue(
            issues,
            "blocker",
            "BUILD_INFO_ARTIFACT",
            "build metadata artifact must be DeskFuseAudioBroker",
        )
    for key in ("app_requirement", "core_requirement"):
        if not isinstance(data.get(key), str):
            _add_issue(
                issues,
                "blocker",
                "BUILD_INFO_FIELD",
                f"build metadata field {key} must be a string",
            )
    architecture = data.get("architecture")
    if architecture not in ("arm64", "x86_64", "universal"):
        _add_issue(
            issues,
            "blocker",
            "BUILD_INFO_ARCH",
            "build metadata architecture must be arm64, x86_64, or universal",
        )
    digest = data.get("broker_sha256")
    if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
        _add_issue(
            issues,
            "blocker",
            "BUILD_INFO_DIGEST_MISSING",
            "build metadata has no broker_sha256; rebuild or re-record metadata for the exact "
            "signed broker binary",
        )
    return data


def _resolve_requirements(
    args: argparse.Namespace,
    issues: List[Dict[str, str]],
) -> Tuple[Optional[str], Optional[str], str, Optional[Dict[str, Any]]]:
    try:
        build_info_path = _safe_absolute_path(args.build_info, "build metadata")
    except LifecycleError as error:
        _add_issue(issues, "blocker", "BUILD_INFO_PATH", str(error))
        build_info_path = Path(args.build_info)
    app_override = getattr(args, "app_requirement", None)
    core_override = getattr(args, "core_requirement", None)
    if os.path.lexists(str(build_info_path)):
        info = _read_build_info(build_info_path, issues)
    else:
        info = None
        if not app_override:
            _add_issue(
                issues,
                "blocker",
                "BUILD_INFO_MISSING",
                f"broker build metadata is missing: {build_info_path}; rebuild with the "
                "current build script or pass --app-requirement explicitly",
            )
    app_requirement: Optional[str] = None
    core_requirement: Optional[str] = None
    source = "build-info"
    if info is not None:
        raw_app = info.get("app_requirement")
        raw_core = info.get("core_requirement")
        app_requirement = raw_app if isinstance(raw_app, str) else None
        core_requirement = (
            raw_core if isinstance(raw_core, str) and raw_core else DEFAULT_CORE_REQUIREMENT
        )
        if app_override and app_override != app_requirement:
            _add_issue(
                issues,
                "blocker",
                "REQUIREMENT_MISMATCH",
                "--app-requirement does not match the broker build metadata",
            )
        if core_override and core_override != core_requirement:
            _add_issue(
                issues,
                "blocker",
                "CORE_REQUIREMENT_MISMATCH",
                "--core-requirement does not match the broker build metadata",
            )
    else:
        app_requirement = app_override
        core_requirement = core_override or DEFAULT_CORE_REQUIREMENT
        source = "explicit-override" if app_override else "missing"
    if not app_requirement:
        _add_issue(
            issues,
            "blocker",
            "APP_REQUIREMENT_EMPTY",
            "broker App peer requirement is empty; the broker would refuse to serve and "
            "this install must not be reported as usable",
        )
        return None, core_requirement, source, info
    try:
        _validate_app_requirement(app_requirement)
    except LifecycleError as error:
        _add_issue(issues, "blocker", "APP_REQUIREMENT_INVALID", str(error))
    if core_requirement:
        try:
            _validate_core_requirement(core_requirement)
        except LifecycleError as error:
            _add_issue(issues, "blocker", "CORE_REQUIREMENT_INVALID", str(error))
    return app_requirement, core_requirement, source, info


def _validate_broker(
    args: argparse.Namespace, issues: List[Dict[str, str]]
) -> Tuple[Optional[Dict[str, Any]], Optional[str], Optional[str], Optional[str]]:
    component: Optional[Dict[str, Any]] = None
    team: Optional[str] = None
    (
        app_requirement,
        core_requirement,
        requirement_source,
        build_info,
    ) = _resolve_requirements(args, issues)
    try:
        source = _source_path(args.broker_source, "broker")
        _assert_file_security(source, executable=True)
        meta = _component_meta(source, "file")
        macho = _parse_macho(source)
        _validate_macho_minimum(macho, "broker", issues)
        if any(filetype != MH_EXECUTE for filetype in macho["filetypes"]):
            _add_issue(
                issues,
                "blocker",
                "BROKER_FILETYPE",
                "broker Mach-O slices must all be MH_EXECUTE",
            )
        host = _host_arch()
        if host not in macho["archs"]:
            _add_issue(
                issues,
                "blocker",
                "BROKER_ARCH",
                f"broker architectures {macho['archs']} do not include host {host}",
            )
        if set(macho["archs"]) - {"arm64", "x86_64"}:
            _add_issue(issues, "blocker", "BROKER_ARCH_UNKNOWN", "broker has an unsupported architecture")
        if not macho["pie"]:
            _add_issue(issues, "blocker", "BROKER_NOT_PIE", "broker must be position-independent")
        if len(macho["archs"]) == 1:
            _add_issue(
                issues,
                "warning",
                "BROKER_SINGLE_ARCH",
                f"broker is single-architecture ({macho['archs'][0]}); release packages normally use universal",
            )
        data = _read_limited(source, MAX_COMPONENT_BYTES)
        if build_info is not None:
            recorded_digest = build_info.get("broker_sha256")
            if isinstance(recorded_digest, str) and recorded_digest != meta["sha256"]:
                _add_issue(
                    issues,
                    "blocker",
                    "BUILD_INFO_DIGEST_MISMATCH",
                    "broker build metadata is bound to a different binary digest; re-record "
                    "metadata after the final signing step",
                )
            recorded_arch = build_info.get("architecture")
            expected_archs = {
                "arm64": {"arm64"},
                "x86_64": {"x86_64"},
                "universal": {"arm64", "x86_64"},
            }.get(recorded_arch)
            if expected_archs is not None and set(macho["archs"]) != expected_archs:
                _add_issue(
                    issues,
                    "blocker",
                    "BUILD_INFO_ARCH_MISMATCH",
                    f"build metadata architecture {recorded_arch} does not match broker "
                    f"architectures {macho['archs']}",
                )
        if app_requirement:
            try:
                team = _validate_app_requirement(app_requirement)
            except LifecycleError:
                team = None
            missing = _requirement_missing_slices(data, macho, app_requirement)
            if missing:
                _add_issue(
                    issues,
                    "blocker",
                    "APP_REQUIREMENT_NOT_EMBEDDED",
                    "the configured App peer requirement is missing from broker slice(s) "
                    f"{missing}; rebuild the broker with the same --app-requirement",
                )
        if core_requirement:
            missing = _requirement_missing_slices(data, macho, core_requirement)
            if missing:
                _add_issue(
                    issues,
                    "blocker",
                    "CORE_REQUIREMENT_NOT_EMBEDDED",
                    "the configured coreaudiod peer requirement is missing from broker slice(s) "
                    f"{missing}",
                )
        signature = _codesign_inspect(
            source,
            BROKER_LABEL,
            team,
            identifier_is_required=False,
            issues=issues,
        )
        component = {
            "key": "broker",
            "source": str(source),
            "target": str(BROKER_TARGET),
            "kind": "file",
            "meta": meta,
            "archs": macho["archs"],
            "signature": signature,
            "version": "broker",
            "requirements": {
                "app": app_requirement,
                "core": core_requirement,
                "source": requirement_source,
            },
        }
    except LifecycleError as error:
        _add_issue(issues, "blocker", "BROKER_INVALID", str(error))
    return component, app_requirement, core_requirement, team


def _validate_plist(
    args: argparse.Namespace, issues: List[Dict[str, str]]
) -> Optional[Dict[str, Any]]:
    try:
        source = _source_path(args.broker_plist, "broker plist")
        _validate_broker_plist(source, issues)
        meta = _component_meta(source, "file")
        return {
            "key": "plist",
            "source": str(source),
            "target": str(PLIST_TARGET),
            "kind": "file",
            "meta": meta,
            "archs": [],
            "signature": None,
            "version": "1",
            "requirements": {},
        }
    except LifecycleError as error:
        _add_issue(issues, "blocker", "BROKER_PLIST_INVALID", str(error))
        return None


def _validate_driver(
    args: argparse.Namespace,
    issues: List[Dict[str, str]],
    expected_team: Optional[str],
) -> Optional[Dict[str, Any]]:
    try:
        source = _source_path(args.driver_source, "driver")
        _assert_tree_security(source)
        if not (source / "Contents").is_dir():
            raise LifecycleError("driver bundle has no Contents directory")
        info_path = source / "Contents" / "Info.plist"
        executable_path = source / "Contents" / "MacOS" / DRIVER_EXECUTABLE
        if not info_path.is_file() or info_path.is_symlink():
            raise LifecycleError("driver bundle is missing Contents/Info.plist")
        if not executable_path.is_file() or executable_path.is_symlink():
            raise LifecycleError(
                f"driver bundle is missing Contents/MacOS/{DRIVER_EXECUTABLE}"
            )
        info = _validate_driver_info(info_path, issues)
        driver_minimum = _version_tuple(info.get("LSMinimumSystemVersion"))
        host_version = _macos_version()
        if driver_minimum is not None and host_version is not None and host_version < driver_minimum:
            _add_issue(
                issues,
                "blocker",
                "DRIVER_MINIMUM_OS_HOST",
                "driver LSMinimumSystemVersion "
                f"{info.get('LSMinimumSystemVersion')} is newer than host macOS "
                f"{'.'.join(str(part) for part in host_version)}",
            )
        _assert_file_security(executable_path, executable=True)
        macho = _parse_macho(executable_path)
        _validate_macho_minimum(macho, "driver", issues)
        if any(filetype != MH_BUNDLE for filetype in macho["filetypes"]):
            _add_issue(
                issues,
                "blocker",
                "DRIVER_FILETYPE",
                "driver Mach-O slices must all be MH_BUNDLE",
            )
        host = _host_arch()
        if host not in macho["archs"]:
            _add_issue(
                issues,
                "blocker",
                "DRIVER_ARCH",
                f"driver architectures {macho['archs']} do not include host {host}",
            )
        if len(macho["archs"]) == 1:
            _add_issue(
                issues,
                "warning",
                "DRIVER_SINGLE_ARCH",
                f"driver is single-architecture ({macho['archs'][0]}); release packages normally use universal",
            )
        pkg_info = source / "Contents" / "PkgInfo"
        if pkg_info.exists():
            _assert_file_security(pkg_info, executable=False)
            if _read_limited(pkg_info, 16) != b"BNDL????":
                _add_issue(
                    issues,
                    "blocker",
                    "DRIVER_PKGINFO",
                    "Contents/PkgInfo must contain BNDL????",
                )
        else:
            _add_issue(
                issues,
                "warning",
                "DRIVER_PKGINFO_MISSING",
                "Contents/PkgInfo is missing",
            )
        signature = _codesign_inspect(
            source,
            DRIVER_BUNDLE_ID,
            expected_team,
            identifier_is_required=True,
            issues=issues,
        )
        meta = _component_meta(source, "tree")
        return {
            "key": "driver",
            "source": str(source),
            "target": str(DRIVER_TARGET),
            "kind": "tree",
            "meta": meta,
            "archs": macho["archs"],
            "signature": signature,
            "version": info.get("CFBundleShortVersionString", "unknown"),
            "requirements": {},
        }
    except LifecycleError as error:
        _add_issue(issues, "blocker", "DRIVER_INVALID", str(error))
        return None


def _receipt_component_valid(value: Any, key: str) -> bool:
    if not isinstance(value, dict):
        return False
    target, kind = COMPONENT_SPECS[key]
    if value.get("path") != str(target) or value.get("kind") != kind:
        return False
    digest = value.get("sha256")
    if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
        return False
    if not isinstance(value.get("mode"), str):
        return False
    return True


def _backup_path(record: Dict[str, Any]) -> Path:
    raw = record.get("path")
    if not isinstance(raw, str):
        raise LifecycleError("backup record has no path")
    parts = Path(raw).parts
    if len(parts) != 2 or parts[0] != "backups" or parts[1] in (".", ".."):
        raise LifecycleError(f"invalid backup path: {raw}")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", parts[1]):
        raise LifecycleError(f"invalid backup id: {parts[1]}")
    path = STATE_ROOT / raw
    try:
        common = os.path.commonpath([str(path), str(BACKUPS_ROOT)])
    except ValueError:
        raise LifecycleError("backup path escapes the backup root")
    if common != str(BACKUPS_ROOT):
        raise LifecycleError("backup path escapes the backup root")
    _assert_no_symlink_components(path.parent)
    return path


def _validate_receipt(receipt: Any) -> None:
    if not isinstance(receipt, dict):
        raise LifecycleError("receipt root is not an object")
    if receipt.get("schema") != 1 or receipt.get("tool") != TOOL_ID:
        raise LifecycleError("receipt schema/tool mismatch")
    state = receipt.get("state")
    if state not in ("installed", "uninstalled"):
        raise LifecycleError(f"receipt state is invalid: {state!r}")
    requirements = receipt.get("requirements")
    if not isinstance(requirements, dict):
        raise LifecycleError("receipt requirements are missing")
    app_requirement = requirements.get("app")
    if not isinstance(app_requirement, str) or not app_requirement:
        raise LifecycleError("receipt App requirement is empty")
    _validate_app_requirement(app_requirement)
    core_requirement = requirements.get("core")
    if not isinstance(core_requirement, str) or not core_requirement:
        raise LifecycleError("receipt coreaudiod requirement is empty")
    _validate_core_requirement(core_requirement, existing_receipt=True)
    current = receipt.get("current")
    if state == "installed":
        if not isinstance(current, dict):
            raise LifecycleError("receipt current state is missing")
        components = current.get("components")
        if not isinstance(components, dict) or set(components) != set(COMPONENT_ORDER):
            raise LifecycleError("receipt current components are incomplete")
        for key in COMPONENT_ORDER:
            if not _receipt_component_valid(components[key], key):
                raise LifecycleError(f"receipt component {key} is invalid")
    else:
        if current not in (None, {}) and not isinstance(current, dict):
            raise LifecycleError("receipt current state is invalid")
        if isinstance(current, dict) and current.get("components"):
            raise LifecycleError("uninstalled receipt still has current components")
    backups = receipt.get("backups", [])
    if not isinstance(backups, list) or len(backups) > MAX_BACKUPS:
        raise LifecycleError("receipt backup list is invalid")
    for record in backups:
        if not isinstance(record, dict):
            raise LifecycleError("backup record is not an object")
        backup_path = _backup_path(record)
        if record.get("id") != backup_path.name:
            raise LifecycleError("backup id does not match its path")
        backup_requirements = record.get("requirements")
        if backup_requirements is not None:
            if not isinstance(backup_requirements, dict):
                raise LifecycleError("backup requirements are invalid")
            backup_app = backup_requirements.get("app")
            backup_core = backup_requirements.get("core")
            if not isinstance(backup_app, str) or not isinstance(backup_core, str):
                raise LifecycleError("backup requirements are incomplete")
            _validate_app_requirement(backup_app)
            _validate_core_requirement(backup_core, existing_receipt=True)
        components = record.get("components")
        if not isinstance(components, dict):
            raise LifecycleError("backup record has no components")
        for key, value in components.items():
            if key not in COMPONENT_SPECS or not _receipt_component_valid(value, key):
                raise LifecycleError(f"backup component {key} is invalid")
    history = receipt.get("history", [])
    if not isinstance(history, list) or len(history) > MAX_HISTORY:
        raise LifecycleError("receipt history is invalid")
    activation = receipt.get("activation")
    if activation is not None and not isinstance(activation, dict):
        raise LifecycleError("receipt activation is invalid")


def _read_receipt(require_root: bool = True) -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
    if not os.path.lexists(str(STATE_FILE)):
        return None, None
    try:
        _assert_no_symlink_components(STATE_FILE)
        info = os.lstat(STATE_FILE)
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
            raise LifecycleError("receipt is not a regular file")
        if info.st_uid != 0:
            raise LifecycleError("receipt is not owned by root")
        if stat.S_IMODE(info.st_mode) & 0o022:
            raise LifecycleError("receipt is group/world-writable")
        data = json.loads(_read_limited(STATE_FILE, MAX_RECEIPT_BYTES))
        _validate_receipt(data)
        return data, None
    except (LifecycleError, json.JSONDecodeError, OSError) as error:
        if require_root:
            return None, str(error)
        return None, str(error)


JOURNAL_PHASES = {
    "applying",
    "committed",
    "restoring",
    "restore-failed",
    "restored",
}
COMPONENT_PHASES = {"pending", "applied", "removed", "restored"}


def _validate_journal(journal: Any) -> None:
    if not isinstance(journal, dict):
        raise LifecycleError("journal root is not an object")
    if journal.get("schema") != JOURNAL_SCHEMA:
        raise LifecycleError(
            f"journal schema {journal.get('schema')!r} is not the supported schema "
            f"{JOURNAL_SCHEMA}; inspect {JOURNAL_FILE} manually"
        )
    transaction = journal.get("txn")
    if not isinstance(transaction, str) or not re.fullmatch(r"[0-9a-f]{16}", transaction):
        raise LifecycleError("journal transaction id is invalid")
    if journal.get("action") not in ("install", "upgrade", "repair", "uninstall", "rollback"):
        raise LifecycleError("journal action is invalid")
    if journal.get("phase") not in JOURNAL_PHASES:
        raise LifecycleError("journal phase is invalid")
    expected_state = journal.get("expected_state")
    if expected_state not in ("installed", "uninstalled"):
        raise LifecycleError("journal expected state is invalid")
    components = journal.get("components")
    if not isinstance(components, dict) or set(components) != set(COMPONENT_ORDER):
        raise LifecycleError("journal components are incomplete")
    for key in COMPONENT_ORDER:
        item = components[key]
        if not isinstance(item, dict):
            raise LifecycleError(f"journal component {key} is not an object")
        target, kind = COMPONENT_SPECS[key]
        if item.get("path") != str(target) or item.get("kind") != kind:
            raise LifecycleError(f"journal component {key} does not match its fixed target")
        if item.get("phase") not in COMPONENT_PHASES:
            raise LifecycleError(f"journal component {key} phase is invalid")
        for field in ("before", "after"):
            record = item.get(field)
            if record is None:
                continue
            if not _receipt_component_valid(record, key):
                raise LifecycleError(f"journal component {key} {field} record is invalid")
        if expected_state == "uninstalled" and item.get("after") is not None:
            raise LifecycleError(f"journal component {key} has an unexpected new digest")
        if expected_state == "installed" and item.get("after") is None:
            raise LifecycleError(f"journal component {key} has no new digest")
    backup = journal.get("backup")
    if backup is not None:
        if not isinstance(backup, dict):
            raise LifecycleError("journal backup record is invalid")
        backup_path = _backup_path(backup)
        if backup.get("id") != backup_path.name:
            raise LifecycleError("journal backup id does not match its path")
    previous = journal.get("previous_receipt")
    if previous is not None:
        _validate_receipt(previous)


def _read_journal() -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
    if not os.path.lexists(str(JOURNAL_FILE)):
        return None, None
    try:
        _assert_no_symlink_components(JOURNAL_FILE)
        info = os.lstat(JOURNAL_FILE)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0:
            raise LifecycleError("journal is not a root-owned regular file")
        if stat.S_IMODE(info.st_mode) & 0o022:
            raise LifecycleError("journal is group/world-writable")
        data = json.loads(_read_limited(JOURNAL_FILE, MAX_RECEIPT_BYTES))
        _validate_journal(data)
        return data, None
    except (LifecycleError, json.JSONDecodeError, OSError) as error:
        return None, str(error)


def _target_state(
    key: str,
    receipt: Optional[Dict[str, Any]],
) -> Dict[str, Any]:
    target, kind = COMPONENT_SPECS[key]
    result: Dict[str, Any] = {
        "key": key,
        "path": str(target),
        "kind": kind,
        "state": "missing",
    }
    try:
        _assert_no_symlink_components(target.parent)
        info = os.lstat(target)
    except FileNotFoundError:
        return result
    except (LifecycleError, OSError) as error:
        result["state"] = "unsafe-path"
        result["error"] = str(error)
        return result
    if stat.S_ISLNK(info.st_mode):
        result["state"] = "symlink"
        return result
    if kind == "file" and not stat.S_ISREG(info.st_mode):
        result["state"] = "wrong-type"
        return result
    if kind == "tree" and not stat.S_ISDIR(info.st_mode):
        result["state"] = "wrong-type"
        return result
    result["mode"] = _mode_string(info.st_mode)
    result["uid"] = info.st_uid
    result["gid"] = info.st_gid
    if receipt and receipt.get("state") == "installed":
        recorded = receipt["current"]["components"].get(key)
        if recorded:
            result["recorded_sha256"] = recorded["sha256"]
            try:
                result["sha256"] = _component_digest(target, kind)
            except (LifecycleError, OSError) as error:
                result["state"] = "modified"
                result["error"] = str(error)
                return result
            if result["sha256"] != recorded["sha256"]:
                result["state"] = "modified"
            elif info.st_uid != 0 or info.st_gid != 0:
                result["state"] = "foreign-owner"
            else:
                result["state"] = "owned"
                if result.get("mode") != recorded.get("mode"):
                    result["mode_changed"] = True
                if kind == "tree":
                    try:
                        policy = _tree_policy_state(target)
                    except OSError as error:
                        result["state"] = "modified"
                        result["error"] = str(error)
                    else:
                        if policy["unsafe"]:
                            result["state"] = "modified"
                        if policy["foreign_owner"]:
                            result["state"] = "foreign-owner"
                        if policy["mode_changed"]:
                            result["mode_changed"] = True
                if key == "driver":
                    executable = target / "Contents" / "MacOS" / DRIVER_EXECUTABLE
                    try:
                        executable_info = os.lstat(executable)
                    except OSError:
                        result["state"] = "modified"
                    else:
                        if (
                            stat.S_ISLNK(executable_info.st_mode)
                            or not stat.S_ISREG(executable_info.st_mode)
                            or not (executable_info.st_mode & 0o100)
                        ):
                            result["mode_changed"] = True
        else:
            result["state"] = "unowned"
    else:
        result["state"] = "unowned"
    return result


def _action_for(
    receipt: Optional[Dict[str, Any]],
    states: Dict[str, Dict[str, Any]],
    components: Dict[str, Dict[str, Any]],
    issues: List[Dict[str, str]],
) -> str:
    if _blockers(issues):
        return "refuse"
    if receipt and receipt.get("state") == "installed":
        if any(state["state"] == "modified" for state in states.values()):
            return "refuse"
        if all(state["state"] == "owned" for state in states.values()):
            if any(state.get("mode_changed") for state in states.values()):
                return "repair"
            recorded = receipt["current"]["components"]
            if all(
                key in components
                and components[key]["meta"]["sha256"] == recorded[key]["sha256"]
                for key in COMPONENT_ORDER
            ):
                return "already-installed"
            return "upgrade"
        if any(state["state"] == "missing" for state in states.values()):
            return "repair"
    if receipt and receipt.get("state") == "uninstalled":
        if any(state["state"] != "missing" for state in states.values()):
            return "refuse"
    if any(state["state"] != "missing" for state in states.values()):
        return "refuse"
    return "install"


def _preflight(args: argparse.Namespace) -> Dict[str, Any]:
    issues: List[Dict[str, str]] = []
    host_os = _macos_version()
    if host_os is None:
        _add_issue(
            issues,
            "warning",
            "HOST_OS_UNKNOWN",
            "cannot determine the macOS product version; driver minimum OS was not compared",
        )
    elif host_os < (15, 0, 0):
        _add_issue(
            issues,
            "blocker",
            "HOST_OS_TOO_OLD",
            f"macOS {'.'.join(str(part) for part in host_os)} is older than 15.0",
        )
    receipt, receipt_error = _read_receipt(require_root=True)
    if receipt_error:
        _add_issue(issues, "blocker", "RECEIPT_INVALID", receipt_error)
    journal, journal_error = _read_journal()
    if journal_error:
        _add_issue(issues, "blocker", "JOURNAL_INVALID", journal_error)
    elif journal:
        _add_issue(
            issues,
            "blocker",
            "INTERRUPTED_TRANSACTION",
            f"an unfinished transaction journal exists: {JOURNAL_FILE}; run "
            f"`{Path(sys.argv[0]).name} recover --confirm` (add --apply to reactivate) "
            "to reconcile it before writing",
        )
    broker, app_requirement, core_requirement, team = _validate_broker(args, issues)
    plist = _validate_plist(args, issues)
    driver = _validate_driver(args, issues, team)
    components: Dict[str, Dict[str, Any]] = {}
    for component in (broker, plist, driver):
        if component is not None:
            components[component["key"]] = component
    states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
    state_device: Optional[int] = None
    try:
        state_device = _device_of_existing(STATE_ROOT)
    except (LifecycleError, OSError) as error:
        _add_issue(
            issues,
            "blocker",
            "STATE_ROOT_UNSAFE",
            f"cannot inspect state directory {STATE_ROOT}: {error}",
        )
    for root in (BACKUPS_ROOT, STAGING_ROOT, LOGS_ROOT):
        try:
            root_device = _device_of_existing(root)
        except (LifecycleError, OSError) as error:
            _add_issue(
                issues,
                "blocker",
                "STATE_ROOT_UNSAFE",
                f"cannot inspect state directory {root}: {error}",
            )
            continue
        if state_device is not None and root_device != state_device:
            _add_issue(
                issues,
                "blocker",
                "VOLUME_MISMATCH",
                f"state directory {root} is on a different volume",
            )
    for key in COMPONENT_ORDER:
        parent = COMPONENT_SPECS[key][0].parent
        try:
            _assert_ancestors_secure(parent)
            parent_device = _device_of_existing(parent)
        except (LifecycleError, OSError) as error:
            _add_issue(
                issues,
                "blocker",
                "TARGET_PARENT_UNSAFE",
                f"{key} target ancestors are unsafe: {error}",
            )
            continue
        if state_device is not None and parent_device != state_device:
            _add_issue(
                issues,
                "blocker",
                "VOLUME_MISMATCH",
                f"{key} target is on a different volume from the state/staging directories",
            )
    for key, state in states.items():
        if state["state"] == "symlink":
            _add_issue(issues, "blocker", "TARGET_SYMLINK", f"{key} target is a symlink: {state['path']}")
        elif state["state"] == "wrong-type":
            _add_issue(issues, "blocker", "TARGET_TYPE", f"{key} target has the wrong type: {state['path']}")
        elif state["state"] == "unsafe-path":
            _add_issue(
                issues,
                "blocker",
                "TARGET_UNSAFE_PATH",
                f"{key} target path is unsafe: {state.get('error')}",
            )
        elif state["state"] == "modified":
            _add_issue(
                issues,
                "blocker",
                "TARGET_MODIFIED",
                f"{key} target no longer matches the installed receipt; refusing to overwrite it",
            )
        elif state["state"] == "foreign-owner":
            _add_issue(
                issues,
                "blocker",
                "TARGET_FOREIGN_OWNER",
                f"{key} target is not owned by root:wheel",
            )
        elif state["state"] == "unowned":
            _add_issue(
                issues,
                "blocker",
                "TARGET_UNOWNED",
                f"{key} target exists without an ownership receipt: {state['path']}",
            )
        if state.get("mode_changed"):
            _add_issue(
                issues,
                "warning",
                "TARGET_MODE_CHANGED",
                f"{key} target mode {state.get('mode')} differs from receipt; install will repair ownership modes",
            )
    action = _action_for(receipt, states, components, issues)
    if action == "refuse" and not _blockers(issues):
        _add_issue(issues, "blocker", "TARGET_STATE", "target state does not allow this operation")
    if action == "repair":
        _add_issue(
            issues,
            "warning",
            "REPAIR",
            "one or more installed components are missing; install will repair owned components",
        )
    if action == "already-installed":
        if not getattr(args, "apply", False):
            _add_issue(
                issues,
                "info",
                "NOOP",
                "the requested source is already installed; no file write is needed",
            )
    _add_issue(
        issues,
        "warning",
        "VERIFICATION_SCOPE",
        "codesign --verify is a local structural check only; notarization, stapling, Gatekeeper "
        "acceptance, and live App/coreaudiod requirement matching are not established",
    )
    if not getattr(args, "apply", False):
        _add_issue(
            issues,
            "info",
            "APPLY_NOT_REQUESTED",
            "launchctl and coreaudiod will not be touched without explicit --apply",
        )
    else:
        _add_issue(
            issues,
            "info",
            "APPLY_ACTIONS",
            "after the file transaction: launchctl bootout/bootstrap/enable/kickstart the fixed "
            "broker label, then killall coreaudiod; failures are recorded but do not roll back files",
        )
    _add_issue(
        issues,
        "info",
        "V1_UNTOUCHED",
        f"the v1 driver identity {V1_BUNDLE_ID} is outside this tool's target set",
    )
    return {
        "schema": 1,
        "tool": TOOL_ID,
        "action": action,
        "host_arch": _host_arch(),
        "host_os": ".".join(str(part) for part in host_os) if host_os else None,
        "root_required": True,
        "apply_requested": bool(getattr(args, "apply", False)),
        "components": components,
        "target_states": states,
        "receipt": receipt,
        "journal": journal,
        "requirements": {"app": app_requirement, "core": core_requirement},
        "issues": issues,
        "blockers": _blockers(issues),
        "warnings": _warnings(issues),
        "paths": {
            "state_root": str(STATE_ROOT),
            "backups": str(BACKUPS_ROOT),
            "staging": str(STAGING_ROOT),
            "log": str(LOG_FILE),
            "broker": str(BROKER_TARGET),
            "plist": str(PLIST_TARGET),
            "driver": str(DRIVER_TARGET),
        },
    }


def _ensure_directory(path: Path, mode: int, enforce_owner: bool) -> None:
    _assert_no_symlink_components(path)
    current = Path("/")
    root_uid, root_gid = _root_ids()
    for part in path.parts[1:]:
        current = current / part
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            os.mkdir(current, mode)
            os.chown(current, root_uid, root_gid)
            os.chmod(current, mode)
            _fsync_directory(current.parent)
            continue
        if stat.S_ISLNK(info.st_mode):
            raise LifecycleError(f"symlink path component is not accepted: {current}")
        if not stat.S_ISDIR(info.st_mode):
            raise LifecycleError(f"path component is not a directory: {current}")
        if enforce_owner and (info.st_uid != root_uid or info.st_gid != root_gid):
            raise LifecycleError(f"directory is not owned by root:wheel: {current}")
    if enforce_owner:
        info = os.lstat(path)
        os.chown(path, root_uid, root_gid)
        if stat.S_IMODE(info.st_mode) != mode:
            os.chmod(path, mode)


def _ensure_parent_directory(path: Path) -> None:
    """Create a target parent without changing an existing parent's mode."""
    _assert_no_symlink_components(path)
    root_uid, root_gid = _root_ids()
    current = Path("/")
    for part in path.parts[1:]:
        current = current / part
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            os.mkdir(current, 0o755)
            os.chown(current, root_uid, root_gid)
            os.chmod(current, 0o755)
            _fsync_directory(current.parent)
            continue
        if stat.S_ISLNK(info.st_mode):
            raise LifecycleError(f"symlink path component is not accepted: {current}")
        if not stat.S_ISDIR(info.st_mode):
            raise LifecycleError(f"path component is not a directory: {current}")
        if info.st_uid != root_uid or info.st_gid != root_gid:
            raise LifecycleError(f"directory is not owned by root:wheel: {current}")
        if stat.S_IMODE(info.st_mode) & 0o022:
            raise LifecycleError(f"directory is group/world-writable: {current}")


def _assert_ancestors_secure(path: Path) -> None:
    _assert_no_symlink_components(path)
    root_uid, root_gid = _root_ids()
    current = Path("/")
    info = os.lstat(current)
    if (
        not stat.S_ISDIR(info.st_mode)
        or info.st_uid != root_uid
        or info.st_gid != root_gid
        or stat.S_IMODE(info.st_mode) & 0o022
    ):
        raise LifecycleError("filesystem root is not a root:wheel directory")
    for part in path.parts[1:]:
        current = current / part
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(info.st_mode):
            raise LifecycleError(f"symlink path component is not accepted: {current}")
        if not stat.S_ISDIR(info.st_mode):
            raise LifecycleError(f"path component is not a directory: {current}")
        if info.st_uid != root_uid or info.st_gid != root_gid:
            raise LifecycleError(f"directory is not owned by root:wheel: {current}")
        if stat.S_IMODE(info.st_mode) & 0o022:
            raise LifecycleError(f"directory is group/world-writable: {current}")


def _device_of_existing(path: Path) -> int:
    _assert_no_symlink_components(path)
    current = path
    while True:
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            if current == Path("/"):
                raise LifecycleError(f"cannot find an existing ancestor for {path}")
            current = current.parent
            continue
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
            raise LifecycleError(f"not a directory: {current}")
        return info.st_dev


def _sync_regular_file(fd: int) -> None:
    os.fsync(fd)
    if sys.platform == "darwin":
        # Flush the drive cache as well as the kernel's file buffers.
        fcntl.fcntl(fd, getattr(fcntl, "F_FULLFSYNC", 51))


def _fsync_directory(path: Path) -> None:
    try:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    except OSError as error:
        raise LifecycleError(f"cannot open directory for fsync {path}: {error}")
    try:
        os.fsync(fd)
    except OSError as error:
        raise LifecycleError(f"directory fsync failed for {path}: {error}")
    finally:
        os.close(fd)


def _prepare_write_directories(ensure_targets: bool = True) -> None:
    root_uid, root_gid = _root_ids()
    _ensure_directory(STATE_ROOT, 0o755, enforce_owner=True)
    _ensure_directory(BACKUPS_ROOT, 0o700, enforce_owner=True)
    _ensure_directory(STAGING_ROOT, 0o700, enforce_owner=True)
    _ensure_directory(LOGS_ROOT, 0o755, enforce_owner=True)
    if ensure_targets:
        for target, _kind in COMPONENT_SPECS.values():
            _ensure_parent_directory(target.parent)
    else:
        for target, _kind in COMPONENT_SPECS.values():
            _assert_ancestors_secure(target.parent)
    state_device = _device_of_existing(STATE_ROOT)
    for target, _kind in COMPONENT_SPECS.values():
        if state_device != _device_of_existing(target.parent):
            raise LifecycleError(
                f"staging volume differs from target volume for {target}; refusing a cross-volume replacement"
            )
    if os.path.lexists(str(LOG_FILE)):
        info = os.lstat(LOG_FILE)
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
            raise LifecycleError(f"log path is not a regular file: {LOG_FILE}")
        if info.st_uid != root_uid:
            raise LifecycleError(f"log file is not owned by root: {LOG_FILE}")
        if stat.S_IMODE(info.st_mode) & 0o022:
            raise LifecycleError(f"log file is group/world-writable: {LOG_FILE}")
    else:
        fd = os.open(
            str(LOG_FILE),
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0),
            0o600,
        )
        try:
            os.fchown(fd, root_uid, root_gid)
            os.fchmod(fd, 0o600)
        finally:
            os.close(fd)
    if os.path.lexists(str(LOCK_FILE)):
        info = os.lstat(LOCK_FILE)
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
            raise LifecycleError(f"lock path is not a regular file: {LOCK_FILE}")
        if info.st_uid != root_uid:
            raise LifecycleError(f"lock file is not owned by root: {LOCK_FILE}")
        if stat.S_IMODE(info.st_mode) & 0o022:
            raise LifecycleError(f"lock file is group/world-writable: {LOCK_FILE}")


class _StateLock:
    def __enter__(self) -> "_StateLock":
        import fcntl

        self._fd = os.open(
            str(LOCK_FILE),
            os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0),
            0o600,
        )
        try:
            fcntl.flock(self._fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(self._fd)
            raise LifecycleError("another v2 audio lifecycle operation holds the state lock")
        return self

    def __exit__(self, exc_type: Any, exc_value: Any, traceback: Any) -> None:
        import fcntl

        try:
            fcntl.flock(self._fd, fcntl.LOCK_UN)
        finally:
            os.close(self._fd)


def _log(transaction: str, message: str) -> None:
    try:
        _ensure_directory(LOGS_ROOT, 0o755, enforce_owner=True)
        fd = os.open(
            str(LOG_FILE),
            os.O_WRONLY | os.O_APPEND | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0),
            0o600,
        )
        try:
            data = f"{_now()} {transaction} {message}\n".encode("utf-8")
            remaining = memoryview(data)
            while remaining:
                written = os.write(fd, remaining)
                if written <= 0:
                    break
                remaining = remaining[written:]
            os.fsync(fd)
        finally:
            os.close(fd)
    except (LifecycleError, OSError) as error:
        print(f"warning: cannot write lifecycle log: {error}", file=sys.stderr)


def _copy_component(source: Path, destination: Path, kind: str) -> None:
    if os.path.lexists(str(destination)):
        raise LifecycleError(f"staging destination already exists: {destination}")
    if kind == "file":
        _assert_file_security(source, executable=False)
        source_fd = os.open(str(source), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        try:
            info = os.fstat(source_fd)
            _copy_regular_from_fd(source_fd, destination, info, 0o755)
        finally:
            os.close(source_fd)
        _fsync_directory(destination.parent)
        return
    if kind == "tree":
        _assert_tree_security(source)
        _copy_tree_safe(source, destination)
        return
    raise LifecycleError(f"unsupported component kind: {kind}")


def _copy_backup_component(source: Path, destination: Path, kind: str) -> None:
    """Copy an installed target for backup without imposing install-source modes.

    The installed target may have had its modes relaxed by an operator or an
    older installer. Backup still rejects symlinks, hard links, special files,
    and oversized objects; modes are normalized on the destination.
    """
    if os.path.lexists(str(destination)):
        raise LifecycleError(f"backup destination already exists: {destination}")
    if kind == "file":
        _assert_no_symlink_components(source)
        try:
            source_fd = os.open(
                str(source),
                os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0),
            )
        except OSError as error:
            raise LifecycleError(f"cannot open backup source {source}: {error}")
        try:
            _copy_regular_from_fd(
                source_fd,
                destination,
                os.fstat(source_fd),
                0o600,
                strict_source=False,
            )
        finally:
            os.close(source_fd)
        _fsync_directory(destination.parent)
        return
    if kind == "tree":
        _copy_tree_safe(source, destination, strict_source=False)
        return
    raise LifecycleError(f"unsupported component kind: {kind}")


def _copy_regular_from_fd(
    source_fd: int,
    destination: Path,
    info: os.stat_result,
    mode: int,
    strict_source: bool = True,
) -> int:
    if not stat.S_ISREG(info.st_mode):
        raise LifecycleError(f"not a regular file: {destination}")
    if info.st_nlink != 1:
        raise LifecycleError(f"hard-linked source is not accepted: {destination}")
    if strict_source:
        if info.st_mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX):
            raise LifecycleError(f"setuid/setgid/sticky source is not accepted: {destination}")
        if info.st_mode & 0o022:
            raise LifecycleError(f"group/world-writable source is not accepted: {destination}")
    if info.st_size > MAX_COMPONENT_BYTES:
        raise LifecycleError(f"component exceeds {MAX_COMPONENT_BYTES} bytes: {destination}")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    destination_fd = os.open(str(destination), flags, 0o600)
    try:
        total = 0
        while True:
            chunk = os.read(source_fd, 1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_COMPONENT_BYTES:
                raise LifecycleError(f"component exceeds {MAX_COMPONENT_BYTES} bytes: {destination}")
            remaining = memoryview(chunk)
            while remaining:
                written = os.write(destination_fd, remaining)
                if written <= 0:
                    raise LifecycleError(f"short write: {destination}")
                remaining = remaining[written:]
        os.fchmod(destination_fd, mode or (0o755 if info.st_mode & 0o100 else 0o644))
        _sync_regular_file(destination_fd)
        return total
    finally:
        os.close(destination_fd)


def _copy_tree_safe(
    source: Path,
    destination: Path,
    strict_source: bool = True,
) -> None:
    file_count = 0
    total_size = 0
    created_destination = False
    stack: List[Tuple[int, Path, int]] = []
    try:
        os.mkdir(str(destination), 0o755)
        created_destination = True
        os.chmod(destination, 0o755)
        root_fd = os.open(
            str(source),
            os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
        )
        stack = [(root_fd, destination, 0)]
        while stack:
            directory_fd, target_directory, depth = stack.pop()
            try:
                for name in os.listdir(directory_fd):
                    info = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
                    entry_target = target_directory / name
                    if stat.S_ISLNK(info.st_mode):
                        raise LifecycleError(f"symlink inside bundle is not accepted: {entry_target}")
                    if stat.S_ISDIR(info.st_mode):
                        if depth >= 16:
                            raise LifecycleError("bundle directory depth exceeds limit")
                        child_fd = os.open(
                            name,
                            os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
                            dir_fd=directory_fd,
                        )
                        try:
                            os.mkdir(str(entry_target), 0o755)
                            os.chmod(entry_target, 0o755)
                        except BaseException:
                            os.close(child_fd)
                            raise
                        stack.append((child_fd, entry_target, depth + 1))
                        continue
                    if not stat.S_ISREG(info.st_mode):
                        raise LifecycleError(f"unsupported file type in bundle: {entry_target}")
                    file_fd = os.open(
                        name,
                        os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0),
                        dir_fd=directory_fd,
                    )
                    try:
                        copied = _copy_regular_from_fd(
                            file_fd,
                            entry_target,
                            os.fstat(file_fd),
                            0,
                            strict_source=strict_source,
                        )
                    finally:
                        os.close(file_fd)
                    file_count += 1
                    total_size += copied
                    if file_count > MAX_TREE_FILES or total_size > MAX_COMPONENT_BYTES:
                        raise LifecycleError("bundle exceeds size or file-count limit")
            finally:
                os.close(directory_fd)
        for directory, _dirnames, _filenames in os.walk(destination):
            _fsync_directory(Path(directory))
    except BaseException:
        for remaining_fd, _target, _depth in stack:
            try:
                os.close(remaining_fd)
            except OSError:
                pass
        if created_destination:
            shutil.rmtree(destination, ignore_errors=True)
        raise


def _apply_tree_modes(path: Path) -> None:
    if stat.S_ISLNK(os.lstat(path).st_mode):
        raise LifecycleError(f"symlink is not accepted: {path}")
    os.chmod(path, 0o755)
    for directory, dirnames, filenames in os.walk(path):
        directory_path = Path(directory)
        if stat.S_ISLNK(os.lstat(directory_path).st_mode):
            raise LifecycleError(f"symlink is not accepted: {directory_path}")
        os.chmod(directory_path, 0o755)
        for name in dirnames:
            entry = directory_path / name
            if stat.S_ISLNK(os.lstat(entry).st_mode):
                raise LifecycleError(f"symlink is not accepted: {entry}")
            os.chmod(entry, 0o755)
        for name in filenames:
            entry = directory_path / name
            info = os.lstat(entry)
            if stat.S_ISLNK(info.st_mode):
                raise LifecycleError(f"symlink is not accepted: {entry}")
            if stat.S_ISREG(info.st_mode):
                os.chmod(entry, 0o755 if info.st_mode & 0o100 else 0o644)


def _apply_ownership(path: Path, kind: str, mode: int = 0) -> None:
    root_uid, root_gid = _root_ids()
    if kind == "file":
        if stat.S_ISLNK(os.lstat(path).st_mode):
            raise LifecycleError(f"symlink is not accepted: {path}")
        os.chown(path, root_uid, root_gid, follow_symlinks=False)
        os.chmod(path, mode or 0o644)
        return
    if kind == "tree":
        os.chown(path, root_uid, root_gid, follow_symlinks=False)
        _apply_tree_modes(path)
        for directory, dirnames, filenames in os.walk(path):
            directory_path = Path(directory)
            if stat.S_ISLNK(os.lstat(directory_path).st_mode):
                raise LifecycleError(f"symlink is not accepted: {directory_path}")
            os.chown(directory_path, root_uid, root_gid, follow_symlinks=False)
            for name in dirnames:
                entry = directory_path / name
                if stat.S_ISLNK(os.lstat(entry).st_mode):
                    raise LifecycleError(f"symlink is not accepted: {entry}")
                os.chown(entry, root_uid, root_gid, follow_symlinks=False)
            for name in filenames:
                entry = directory_path / name
                info = os.lstat(entry)
                if stat.S_ISLNK(info.st_mode):
                    raise LifecycleError(f"symlink is not accepted: {entry}")
                os.chown(entry, root_uid, root_gid, follow_symlinks=False)
        return
    raise LifecycleError(f"unsupported component kind: {kind}")


def _remove_path(path: Path) -> None:
    if not os.path.lexists(str(path)):
        return
    info = os.lstat(path)
    if stat.S_ISLNK(info.st_mode):
        raise LifecycleError(f"refusing to remove a symlink: {path}")
    if stat.S_ISDIR(info.st_mode):
        shutil.rmtree(path)
    else:
        os.unlink(path)
    _fsync_directory(path.parent)


def _current_digest(path: Path, kind: str) -> Optional[str]:
    if not os.path.lexists(str(path)):
        return None
    return _component_digest(path, kind)


def _rename_exclusive(source: Path, target: Path) -> None:
    """Move without replacing an object created after preflight (macOS)."""
    libc = ctypes.CDLL(None, use_errno=True)
    try:
        rename = libc.renamex_np
    except AttributeError:
        raise LifecycleError("renamex_np is required for exclusive component moves")
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(os.fsencode(source), os.fsencode(target), 0x00000004) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(target))


def _install_replace(
    staged: Path,
    target: Path,
    kind: str,
    expected_old: Optional[str],
    expected_new: str,
    label: str,
) -> None:
    if not os.path.lexists(str(target)):
        if expected_old is not None:
            raise LifecycleError(f"{label}: target disappeared before replacement: {target}")
        _rename_exclusive(staged, target)
        _verify_component(target, kind, expected_new)
        _fsync_directory(target.parent)
        return
    info = os.lstat(target)
    if stat.S_ISLNK(info.st_mode):
        raise LifecycleError(f"{label}: refusing to replace a symlink: {target}")
    if kind == "file" and not stat.S_ISREG(info.st_mode):
        raise LifecycleError(f"{label}: target is not a regular file: {target}")
    if kind == "tree" and not stat.S_ISDIR(info.st_mode):
        raise LifecycleError(f"{label}: target is not a directory: {target}")
    current = _component_digest(target, kind)
    if expected_old is None:
        raise LifecycleError(f"{label}: target appeared after preflight: {target}")
    if current != expected_old:
        raise LifecycleError(
            f"{label}: target changed after preflight (expected {expected_old}, "
            f"found {current}); refusing to overwrite it"
        )

    displaced = staged.parent / (staged.name + ".old")
    if os.path.lexists(str(displaced)):
        raise LifecycleError(f"{label}: quarantine path already exists: {displaced}")
    _rename_exclusive(target, displaced)
    try:
        displaced_info = os.lstat(displaced)
        if (displaced_info.st_dev, displaced_info.st_ino, displaced_info.st_uid, displaced_info.st_gid) != (info.st_dev, info.st_ino, info.st_uid, info.st_gid):
            raise LifecycleError(f"{label}: target identity changed during replacement")
        displaced_digest = _component_digest(displaced, kind)
    except (LifecycleError, OSError):
        _rename_exclusive(displaced, target)
        raise
    if displaced_digest != expected_old:
        _rename_exclusive(displaced, target)
        raise LifecycleError(
            f"{label}: target changed during replacement; restored the original object"
        )
    try:
        _rename_exclusive(staged, target)
    except BaseException:
        _rename_exclusive(displaced, target)
        raise
    try:
        _verify_component(target, kind, expected_new)
    except BaseException:
        _rename_exclusive(target, staged)
        _rename_exclusive(displaced, target)
        raise
    _remove_path(displaced)
    _fsync_directory(target.parent)


def _remove_target_verified(key: str, expected_digest: str, transaction: str) -> None:
    target, kind = COMPONENT_SPECS[key]
    if not os.path.lexists(str(target)):
        raise LifecycleError(f"{key}: target disappeared before removal: {target}")
    info = os.lstat(target)
    current = _component_digest(target, kind)
    if current != expected_digest:
        raise LifecycleError(
            f"{key}: target changed before removal (expected {expected_digest}, "
            f"found {current}); refusing to delete it"
        )
    quarantine_root = STAGING_ROOT / transaction
    _ensure_directory(quarantine_root, 0o700, enforce_owner=True)
    quarantine = quarantine_root / f"removed-{key}"
    if os.path.lexists(str(quarantine)):
        raise LifecycleError(f"{key}: quarantine path already exists: {quarantine}")
    _rename_exclusive(target, quarantine)
    try:
        moved = os.lstat(quarantine)
        if (moved.st_dev, moved.st_ino, moved.st_uid, moved.st_gid) != (info.st_dev, info.st_ino, info.st_uid, info.st_gid):
            raise LifecycleError(f"{key}: target identity changed during removal")
        quarantined = _component_digest(quarantine, kind)
    except (LifecycleError, OSError):
        _rename_exclusive(quarantine, target)
        raise
    if quarantined != expected_digest:
        _rename_exclusive(quarantine, target)
        raise LifecycleError(
            f"{key}: target changed during removal; restored the original object"
        )
    _remove_path(quarantine)
    _fsync_directory(target.parent)


def _verify_component(path: Path, kind: str, digest: str) -> None:
    actual = _component_digest(path, kind)
    if actual != digest:
        raise LifecycleError(f"digest mismatch after copy for {path}: {actual} != {digest}")


def _component_record(path: Path, kind: str) -> Dict[str, Any]:
    meta = _component_meta(path, kind)
    result: Dict[str, Any] = {
        "path": str(path),
        "kind": kind,
        "sha256": meta["sha256"],
        "mode": meta["mode"],
        "uid": meta.get("uid", 0),
        "gid": meta.get("gid", 0),
    }
    if kind == "tree":
        result["file_count"] = meta["file_count"]
        result["total_size"] = meta["total_size"]
    else:
        result["size"] = meta["size"]
    return result


def _backup_id(reason: str) -> str:
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    return f"{stamp}-{reason}-{secrets.token_hex(4)}"


def _create_backup(
    keys: Sequence[str],
    components: Dict[str, Dict[str, Any]],
    reason: str,
    requirements: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    identifier = _backup_id(reason)
    directory = BACKUPS_ROOT / identifier
    _ensure_directory(directory, 0o700, enforce_owner=True)
    records: Dict[str, Dict[str, Any]] = {}
    for key in keys:
        target, kind = COMPONENT_SPECS[key]
        recorded = components[key]
        destination = directory / key
        _copy_backup_component(target, destination, kind)
        _apply_ownership(destination, kind, COMPONENT_MODES[key] if kind == "file" else 0)
        _verify_component(destination, kind, recorded["sha256"])
        record = dict(recorded)
        record["path"] = str(target)
        records[key] = record
    backup = {
        "id": identifier,
        "path": f"backups/{identifier}",
        "created_at": _now(),
        "reason": reason,
        "components": records,
        "requirements": requirements,
    }
    _write_json(directory / "backup.json", backup, 0o600)
    return backup


def _prune_backups(retained: Sequence[Dict[str, Any]], transaction: str) -> None:
    if not os.path.isdir(BACKUPS_ROOT):
        return
    retained_ids = {str(record.get("id")) for record in retained}
    try:
        _assert_no_symlink_components(BACKUPS_ROOT)
        names = os.listdir(BACKUPS_ROOT)
    except (LifecycleError, OSError) as error:
        _log(transaction, f"backup pruning skipped: {error}")
        return
    removed: List[str] = []
    for name in names:
        if name in retained_ids or not BACKUP_ID_RE.fullmatch(name):
            continue
        path = BACKUPS_ROOT / name
        try:
            info = os.lstat(path)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
                continue
            shutil.rmtree(path)
            removed.append(name)
        except OSError as error:
            _log(transaction, f"cannot prune old backup {name}: {error}")
    if removed:
        try:
            _fsync_directory(BACKUPS_ROOT)
        except (LifecycleError, OSError) as error:
            _log(transaction, f"cannot fsync backups after pruning: {error}")
        _log(transaction, f"pruned old backups: {', '.join(removed)}")


def _cleanup_staging(transaction: str) -> None:
    path = STAGING_ROOT / transaction
    if not os.path.lexists(str(path)):
        return
    try:
        _remove_path(path)
    except (LifecycleError, OSError) as error:
        _log(transaction, f"cannot remove transaction staging directory: {error}")


def _prune_staging(transaction: str) -> None:
    if os.path.lexists(str(JOURNAL_FILE)) or not os.path.isdir(STAGING_ROOT):
        return
    try:
        _assert_no_symlink_components(STAGING_ROOT)
        names = os.listdir(STAGING_ROOT)
    except (LifecycleError, OSError) as error:
        _log(transaction, f"staging pruning skipped: {error}")
        return
    for name in names:
        if name == transaction or not re.fullmatch(r"[0-9a-f]{16}", name):
            continue
        path = STAGING_ROOT / name
        try:
            info = os.lstat(path)
            if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
                continue
            shutil.rmtree(path)
        except OSError as error:
            _log(transaction, f"cannot prune stale staging {name}: {error}")


def _select_rollback_backup(backups: Sequence[Dict[str, Any]]) -> Tuple[int, Dict[str, Any]]:
    for index in range(len(backups) - 1, -1, -1):
        candidate = backups[index]
        if set(candidate.get("components", {})) == set(COMPONENT_ORDER):
            return index, candidate
    raise LifecycleError("no retained backup contains all v2 components")


def _write_json(path: Path, value: Any, mode: int, owner_root: bool = True) -> None:
    _assert_no_symlink_components(path.parent)
    if os.path.lexists(str(path)) and os.path.islink(path):
        raise LifecycleError(f"refusing to replace a symlink: {path}")
    temporary = path.parent / f".{path.name}.{secrets.token_hex(6)}.tmp"
    data = json.dumps(value, indent=2, sort_keys=True).encode("utf-8") + b"\n"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(temporary), flags, mode)
    try:
        remaining = memoryview(data)
        while remaining:
            written = os.write(fd, remaining)
            if written <= 0:
                raise LifecycleError(f"short write: {temporary}")
            remaining = remaining[written:]
        if owner_root:
            root_uid, root_gid = _root_ids()
            os.fchown(fd, root_uid, root_gid)
        os.fchmod(fd, mode)
        _sync_regular_file(fd)
    finally:
        os.close(fd)
    try:
        os.replace(str(temporary), str(path))
    except BaseException:
        try:
            os.unlink(str(temporary))
        except OSError:
            pass
        raise
    _fsync_directory(path.parent)


def _write_journal(journal: Dict[str, Any]) -> None:
    _write_json(JOURNAL_FILE, journal, 0o644)


def _clear_journal() -> None:
    if not os.path.lexists(str(JOURNAL_FILE)):
        return
    info = os.lstat(JOURNAL_FILE)
    if stat.S_ISLNK(info.st_mode):
        raise LifecycleError(f"refusing to remove a symlink: {JOURNAL_FILE}")
    os.unlink(JOURNAL_FILE)
    _fsync_directory(JOURNAL_FILE.parent)


def _blueprint(
    action: str,
    receipt: Optional[Dict[str, Any]],
    backup: Optional[Dict[str, Any]],
    transaction: str,
    expected_state: str,
    after_components: Optional[Dict[str, Dict[str, Any]]] = None,
) -> Dict[str, Any]:
    before_components = (
        receipt.get("current", {}).get("components", {})
        if receipt and receipt.get("state") == "installed"
        else {}
    )
    components: Dict[str, Dict[str, Any]] = {}
    for key in COMPONENT_ORDER:
        target, kind = COMPONENT_SPECS[key]
        after = after_components.get(key) if after_components else None
        components[key] = {
            "path": str(target),
            "kind": kind,
            "phase": "pending",
            "before": before_components.get(key),
            "after": after,
        }
    return {
        "schema": JOURNAL_SCHEMA,
        "txn": transaction,
        "action": action,
        "phase": "applying",
        "expected_state": expected_state,
        "created_at": _now(),
        "previous_receipt": receipt,
        "backup": backup,
        "components": components,
    }


def _planned_record(key: str, meta: Dict[str, Any]) -> Dict[str, Any]:
    target, kind = COMPONENT_SPECS[key]
    return {
        "path": str(target),
        "kind": kind,
        "sha256": meta["sha256"],
        "mode": _mode_string(COMPONENT_MODES[key]),
        "uid": 0,
        "gid": 0,
    }


def _journal_mark(
    journal: Dict[str, Any],
    phase: Optional[str] = None,
    key: Optional[str] = None,
    component_phase: Optional[str] = None,
) -> None:
    if phase is not None:
        journal["phase"] = phase
    if key is not None and component_phase is not None:
        journal["components"][key]["phase"] = component_phase
    _write_journal(journal)


def _clear_journal_committed(transaction: str, state: str) -> None:
    try:
        _clear_journal()
    except (LifecycleError, OSError) as error:
        raise LifecycleError(
            f"files and receipt are committed (state={state}, last_txn={transaction}), "
            f"but journal cleanup failed: {error}; run `recover --confirm` to claim the "
            "committed transaction after verification"
        )


def _finish_commit(journal: Dict[str, Any], transaction: str, state: str) -> None:
    try:
        _journal_mark(journal, phase="committed")
    except (LifecycleError, OSError):
        pass
    _clear_journal_committed(transaction, state)


def _activate(applied: bool) -> Dict[str, Any]:
    if not applied:
        return {"requested": False, "ok": None, "steps": []}
    if not LAUNCHCTL.exists() or not KILLALL.exists():
        return {
            "requested": True,
            "ok": False,
            "error": "missing launchctl or killall",
            "steps": [],
        }
    steps: List[Dict[str, Any]] = []

    def step(name: str, argv: Sequence[str], ignore_failure: bool) -> bool:
        try:
            result = _run(argv)
        except LifecycleError as error:
            steps.append({"name": name, "returncode": None, "stderr": str(error)})
            return False
        steps.append(
            {
                "name": name,
                "returncode": result.returncode,
                "stderr": _tail(result.stderr or result.stdout, 800),
            }
        )
        return ignore_failure or result.returncode == 0

    bootout = _bootout()
    steps.extend(bootout.get("steps", []))
    if not bootout.get("ok"):
        return {
            "requested": True,
            "ok": False,
            "steps": steps,
            "error": bootout.get("error") or "launchctl bootout failed",
        }
    if not step(
        "bootstrap",
        [str(LAUNCHCTL), "bootstrap", "system", str(PLIST_TARGET)],
        False,
    ):
        return {"requested": True, "ok": False, "steps": steps}
    if not step(
        "enable",
        [str(LAUNCHCTL), "enable", f"system/{BROKER_LABEL}"],
        False,
    ):
        return {"requested": True, "ok": False, "steps": steps}
    if not step(
        "kickstart",
        [str(LAUNCHCTL), "kickstart", "-k", f"system/{BROKER_LABEL}"],
        False,
    ):
        return {"requested": True, "ok": False, "steps": steps}
    try:
        killed = _run([str(KILLALL), "coreaudiod"])
    except LifecycleError as error:
        steps.append({"name": "killall-coreaudiod", "returncode": None, "stderr": str(error)})
        return {"requested": True, "ok": False, "steps": steps}
    steps.append(
        {
            "name": "killall-coreaudiod",
            "returncode": killed.returncode,
            "stderr": _tail(killed.stderr or killed.stdout, 800),
        }
    )
    return {
        "requested": True,
        "ok": _killall_succeeded(killed),
        "steps": steps,
    }


def _killall_succeeded(result: subprocess.CompletedProcess) -> bool:
    if result.returncode == 0:
        return True
    text = ((result.stderr or "") + (result.stdout or "")).lower()
    return "no matching" in text or "not found" in text or "no such process" in text


def _bootout() -> Dict[str, Any]:
    if not LAUNCHCTL.exists():
        return {"ok": False, "steps": [], "error": "missing launchctl"}
    try:
        result = _run([str(LAUNCHCTL), "bootout", f"system/{BROKER_LABEL}"])
    except LifecycleError as error:
        return {"ok": False, "steps": [], "error": str(error)}
    text = ((result.stderr or "") + (result.stdout or "")).lower()
    already_stopped = (
        result.returncode != 0
        and any(
            marker in text
            for marker in (
                "no such process",
                "could not find service",
                "service not found",
                "not currently loaded",
                "no such service",
            )
        )
    )
    ok = result.returncode == 0 or already_stopped
    return {
        "ok": ok,
        "already_stopped": already_stopped,
        "error": None
        if ok
        else f"launchctl bootout failed with {result.returncode}: {_tail(result.stderr or result.stdout, 800)}",
        "steps": [
            {
                "name": "bootout",
                "returncode": result.returncode,
                "stderr": _tail(result.stderr or result.stdout, 800),
            }
        ],
    }


def _kill_coreaudiod() -> Dict[str, Any]:
    if not KILLALL.exists():
        return {"ok": False, "steps": [], "error": "missing killall"}
    try:
        result = _run([str(KILLALL), "coreaudiod"])
    except LifecycleError as error:
        return {"ok": False, "steps": [], "error": str(error)}
    return {
        "ok": _killall_succeeded(result),
        "steps": [
            {
                "name": "killall-coreaudiod",
                "returncode": result.returncode,
                "stderr": _tail(result.stderr or result.stdout, 800),
            }
        ],
    }


def _receipt_for_components(
    components: Dict[str, Dict[str, Any]],
    requirements: Dict[str, Any],
    backups: List[Dict[str, Any]],
    history: List[Dict[str, Any]],
    label: str,
    transaction: str,
) -> Dict[str, Any]:
    return {
        "schema": 1,
        "tool": TOOL_ID,
        "tool_schema": TOOL_SCHEMA,
        "state": "installed",
        "updated_at": _now(),
        "last_txn": transaction,
        "label": label,
        "requirements": requirements,
        "current": {
            "label": label,
            "installed_at": _now(),
            "components": components,
        },
        "backups": backups[-MAX_BACKUPS:],
        "history": history[-MAX_HISTORY:],
    }


def _history_entry(action: str, details: Dict[str, Any]) -> Dict[str, Any]:
    return {"at": _now(), "action": action, **details}


def _component_snapshot(
    components: Dict[str, Dict[str, Any]]
) -> Dict[str, Dict[str, Any]]:
    result: Dict[str, Dict[str, Any]] = {}
    for key, component in components.items():
        record = _component_record(Path(component["target"]), component["kind"])
        record["version"] = component.get("version")
        record["signature"] = component.get("signature")
        result[key] = record
    return result


def _restore_transaction(
    backup: Optional[Dict[str, Any]],
    keys: Sequence[str],
    transaction: str,
    new_digests: Optional[Dict[str, str]] = None,
    journal: Optional[Dict[str, Any]] = None,
) -> Tuple[bool, List[str]]:
    errors: List[str] = []
    _ensure_directory(STAGING_ROOT / transaction, 0o700, enforce_owner=True)
    directory = _backup_path(backup) if backup else None
    for key in reversed(keys):
        target, kind = COMPONENT_SPECS[key]
        if journal is not None:
            item = journal["components"][key]
            before = item.get("before")
            after = item.get("after")
        else:
            before = backup.get("components", {}).get(key) if backup else None
            digest = (new_digests or {}).get(key)
            after = (
                {
                    "path": str(target),
                    "kind": kind,
                    "sha256": digest,
                    "mode": _mode_string(COMPONENT_MODES[key]),
                    "uid": 0,
                    "gid": 0,
                }
                if digest
                else None
            )
        before_digest = before["sha256"] if before else None
        after_digest = after["sha256"] if after else None
        try:
            current = _current_digest(target, kind)
        except (LifecycleError, OSError) as error:
            errors.append(f"{key}: cannot inspect target: {error}")
            continue
        if current is None:
            if before_digest is None:
                continue
        elif before_digest is not None and current == before_digest:
            if journal is not None:
                journal["components"][key]["phase"] = "restored"
            continue
        elif after_digest is not None and current == after_digest:
            pass
        else:
            errors.append(
                f"{key}: target was changed by another writer; refusing to overwrite it"
            )
            continue
        if before_digest is None:
            try:
                _remove_target_verified(key, after_digest or "", transaction)
                if journal is not None:
                    journal["components"][key]["phase"] = "restored"
            except (LifecycleError, OSError) as error:
                errors.append(f"{key}: cannot remove new component: {error}")
            continue
        if directory is None:
            errors.append(f"{key}: backup directory is missing; cannot restore")
            continue
        source = directory / key
        stage = STAGING_ROOT / transaction / f"restore-{key}"
        if os.path.lexists(str(stage)):
            try:
                _remove_path(stage)
            except (LifecycleError, OSError) as error:
                errors.append(f"{key}: cannot clear stale staging path {stage}: {error}")
                continue
        try:
            _copy_backup_component(source, stage, kind)
            _apply_ownership(stage, kind, COMPONENT_MODES[key] if kind == "file" else 0)
            _verify_component(stage, kind, before_digest)
            _install_replace(
                stage,
                target,
                kind,
                expected_old=current,
                expected_new=before_digest,
                label=f"restore {key}",
            )
            _apply_ownership(target, kind, COMPONENT_MODES[key] if kind == "file" else 0)
            _verify_component(target, kind, before_digest)
            if journal is not None:
                journal["components"][key]["phase"] = "restored"
        except (LifecycleError, OSError) as error:
            errors.append(f"{key}: {error}")
    return not errors, errors


def _install_stage(
    components: Dict[str, Dict[str, Any]],
    transaction: str,
) -> Dict[str, Path]:
    stage_root = STAGING_ROOT / transaction
    _ensure_directory(stage_root, 0o700, enforce_owner=True)
    staged: Dict[str, Path] = {}
    for key in COMPONENT_ORDER:
        component = components[key]
        destination = stage_root / key
        kind = component["kind"]
        _copy_component(Path(component["source"]), destination, kind)
        _apply_ownership(destination, kind, COMPONENT_MODES[key] if kind == "file" else 0)
        _verify_component(destination, kind, component["meta"]["sha256"])
        staged[key] = destination
    return staged


def _check_install_allowed(plan: Dict[str, Any]) -> None:
    if _blockers(plan["blockers"]):
        raise LifecycleError("preflight has blockers; no system write was attempted")
    if plan["action"] not in ("install", "upgrade", "repair", "already-installed"):
        raise LifecycleError(f"action {plan['action']} does not allow install")


def _execute_install(plan: Dict[str, Any], args: argparse.Namespace) -> Dict[str, Any]:
    _check_install_allowed(plan)
    if plan["action"] == "already-installed" and not args.apply:
        return {"action": "noop", "changed": False, "activation": {"requested": False}}
    transaction = secrets.token_hex(8)
    _prepare_write_directories()
    with _StateLock():
        current = _preflight(args)
        _check_install_allowed(current)
        plan = current
        if plan["action"] == "already-installed" and not args.apply:
            return {"action": "noop", "changed": False, "activation": {"requested": False}}
        if plan["action"] == "already-installed":
            activation = _activate(True)
            stored_activation = _store_activation(transaction, activation)
            _log(transaction, f"activate existing install ok={activation.get('ok')}")
            return {
                "action": "activate",
                "changed": False,
                "transaction": transaction,
                "activation": activation,
                "receipt": stored_activation,
            }
        components = plan["components"]
        if set(components) != set(COMPONENT_ORDER):
            raise LifecycleError("not all v2 audio components passed preflight")
        staged = _install_stage(components, transaction)
        receipt = plan["receipt"]
        states = plan["target_states"]
        owned_keys = [key for key in COMPONENT_ORDER if states[key]["state"] == "owned"]
        backup = None
        if receipt and receipt.get("state") == "installed" and owned_keys:
            backup = _create_backup(
                owned_keys,
                receipt["current"]["components"],
                f"pre-{plan['action']}",
                receipt["requirements"] if receipt else plan["requirements"],
            )
        latest_states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
        if any(state["state"] not in ("owned", "missing") for state in latest_states.values()):
            raise LifecycleError("target changed after preflight; refusing to replace it")
        new_digests = {
            key: components[key]["meta"]["sha256"] for key in COMPONENT_ORDER
        }
        after_components = {
            key: _planned_record(key, components[key]["meta"]) for key in COMPONENT_ORDER
        }
        journal = _blueprint(
            plan["action"],
            receipt,
            backup,
            transaction,
            "installed",
            after_components,
        )
        for key in COMPONENT_ORDER:
            if latest_states[key]["state"] == "missing":
                journal["components"][key]["before"] = None
        _write_journal(journal)
        _log(
            transaction,
            f"begin {plan['action']} backup={backup['path'] if backup else 'none'}",
        )
        new_receipt: Optional[Dict[str, Any]] = None
        try:
            for key in COMPONENT_ORDER:
                component = components[key]
                state = latest_states[key]
                _install_replace(
                    staged[key],
                    Path(component["target"]),
                    component["kind"],
                    expected_old=state.get("sha256") if state["state"] == "owned" else None,
                    expected_new=component["meta"]["sha256"],
                    label=f"install {key}",
                )
                _apply_ownership(
                    Path(component["target"]),
                    component["kind"],
                    COMPONENT_MODES[key] if component["kind"] == "file" else 0,
                )
                _verify_component(
                    Path(component["target"]),
                    component["kind"],
                    component["meta"]["sha256"],
                )
                _journal_mark(journal, key=key, component_phase="applied")
                _log(transaction, f"installed {key}")
            backup_list = list(receipt.get("backups", [])) if receipt else []
            if backup:
                backup_list.append(backup)
            history = list(receipt.get("history", [])) if receipt else []
            history.append(
                _history_entry(
                    plan["action"],
                    {
                        "txn": transaction,
                        "label": f"{components['driver']['version']}+{components['broker']['meta']['sha256'][:8]}",
                        "backup": backup["path"] if backup else None,
                    },
                )
            )
            new_receipt = _receipt_for_components(
                _component_snapshot(components),
                plan["requirements"],
                backup_list,
                history,
                f"{components['driver']['version']}+{components['broker']['meta']['sha256'][:8]}",
                transaction,
            )
            _write_receipt(new_receipt)
        except BaseException as error:
            try:
                restore_ok, restore_errors = _restore_transaction(
                    backup,
                    COMPONENT_ORDER,
                    transaction,
                    new_digests,
                    journal=journal,
                )
            except (LifecycleError, OSError) as restore_error:
                restore_ok = False
                restore_errors = [f"restore setup failed: {restore_error}"]
            if restore_ok:
                receipt_error = _restore_previous_receipt(journal, transaction)
                if receipt_error:
                    restore_errors.append(f"receipt restore: {receipt_error}")
                try:
                    if not receipt_error:
                        _clear_journal()
                except (LifecycleError, OSError) as cleanup_error:
                    restore_errors.append(f"journal cleanup: {cleanup_error}")
            else:
                try:
                    _journal_mark(journal, phase="restore-failed")
                except (LifecycleError, OSError):
                    pass
            _log(
                transaction,
                f"failed {plan['action']}: {error}; restore_ok={restore_ok}",
            )
            if not isinstance(error, Exception):
                if not restore_ok:
                    print(
                        "error: automatic restore failed; journal and targets were preserved: "
                        + "; ".join(restore_errors),
                        file=sys.stderr,
                    )
                raise
            suffix = ""
            if not restore_ok:
                suffix = "; restore errors: " + "; ".join(restore_errors)
            raise LifecycleError(f"install transaction failed: {error}{suffix}")
        _finish_commit(journal, transaction, "installed")
        if new_receipt is not None and receipt is not None:
            _prune_backups(new_receipt.get("backups", []), transaction)
        _cleanup_staging(transaction)
        _prune_staging(transaction)
        activation = _activate(args.apply)
        if args.apply:
            new_receipt = _store_activation(transaction, activation)
        _log(transaction, f"success {plan['action']} activation={activation.get('ok')}")
        return {
            "action": plan["action"],
            "changed": True,
            "transaction": transaction,
            "activation": activation,
            "backup": backup,
            "receipt": new_receipt,
        }


def _write_receipt(receipt: Dict[str, Any]) -> None:
    _validate_receipt(receipt)
    _write_json(STATE_FILE, receipt, 0o644)


def _clear_receipt() -> None:
    if not os.path.lexists(str(STATE_FILE)):
        return
    info = os.lstat(STATE_FILE)
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        raise LifecycleError(f"refusing to remove unsafe receipt path: {STATE_FILE}")
    os.unlink(STATE_FILE)
    _fsync_directory(STATE_FILE.parent)


def _restore_previous_receipt(
    journal: Dict[str, Any],
    transaction: str,
) -> Optional[str]:
    previous = journal.get("previous_receipt")
    current, error = _read_receipt()
    try:
        if previous is not None:
            if current != previous:
                _write_receipt(previous)
            return None
        if current is not None and current.get("last_txn") == transaction:
            _clear_receipt()
    except (LifecycleError, OSError) as restore_error:
        return str(restore_error)
    return error


def _store_activation(transaction: str, activation: Dict[str, Any]) -> Dict[str, Any]:
    stored, error = _read_receipt()
    if stored is None:
        raise LifecycleError(f"cannot reread receipt after activation: {error}")
    if stored.get("state") != "installed":
        raise LifecycleError("receipt is no longer installed after activation")
    stored["activation"] = activation
    history = list(stored.get("history", []))
    history.append(
        _history_entry(
            "activate" if activation.get("ok") else "activate-failed",
            {"txn": transaction, "ok": activation.get("ok")},
        )
    )
    stored["history"] = history[-MAX_HISTORY:]
    _write_receipt(stored)
    return stored


def _execute_uninstall(
    receipt: Dict[str, Any],
    args: argparse.Namespace,
) -> Dict[str, Any]:
    if receipt.get("state") != "installed":
        raise LifecycleError("receipt state is not installed")
    states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
    blockers = [
        key
        for key, state in states.items()
        if state["state"] in ("symlink", "wrong-type", "modified", "foreign-owner", "unsafe-path")
    ]
    if blockers:
        raise LifecycleError(
            "refusing to uninstall because target state is not owned: " + ", ".join(blockers)
        )
    transaction = secrets.token_hex(8)
    _prepare_write_directories(ensure_targets=False)
    _ensure_directory(STAGING_ROOT / transaction, 0o700, enforce_owner=True)
    with _StateLock():
        journal, journal_error = _read_journal()
        if journal_error or journal:
            raise LifecycleError(
                f"unfinished transaction journal exists or is unreadable: {journal_error or JOURNAL_FILE}"
            )
        receipt, error = _read_receipt()
        if receipt is None:
            raise LifecycleError(f"cannot reread receipt: {error}")
        if receipt.get("state") != "installed":
            raise LifecycleError("receipt state changed before uninstall")
        states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
        if any(
            state["state"] in ("symlink", "wrong-type", "modified", "foreign-owner", "unsafe-path")
            for state in states.values()
        ):
            raise LifecycleError("target changed before uninstall; refusing to remove it")
        existing_keys = [key for key in COMPONENT_ORDER if states[key]["state"] == "owned"]
        backup = None
        if existing_keys:
            backup = _create_backup(
                existing_keys,
                receipt["current"]["components"],
                "pre-uninstall",
                receipt["requirements"],
            )
        latest_states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
        if any(state["state"] not in ("owned", "missing") for state in latest_states.values()):
            raise LifecycleError("target changed before removal; refusing to delete it")
        journal = _blueprint(
            "uninstall",
            receipt,
            backup,
            transaction,
            "uninstalled",
            None,
        )
        for key in COMPONENT_ORDER:
            if states[key]["state"] == "missing":
                journal["components"][key]["before"] = None
        _write_journal(journal)
        _log(transaction, f"begin uninstall backup={backup['path'] if backup else 'none'}")
        activation: Dict[str, Any] = {"requested": False, "ok": None, "steps": []}
        if args.apply:
            try:
                bootout = _bootout()
                activation = {
                    "requested": True,
                    "ok": bool(bootout.get("ok")),
                    "steps": list(bootout.get("steps", [])),
                    "error": bootout.get("error"),
                }
                if not bootout.get("ok"):
                    try:
                        _clear_journal()
                    except (LifecycleError, OSError) as cleanup_error:
                        raise LifecycleError(
                            f"cannot bootout {BROKER_LABEL}; refusing to remove files, and journal "
                            f"cleanup also failed: {cleanup_error}. Run `recover --confirm`."
                        )
                    raise LifecycleError(
                        f"cannot bootout {BROKER_LABEL}; refusing to remove files while apply failed"
                    )
            except BaseException:
                try:
                    _clear_journal()
                except (LifecycleError, OSError):
                    pass
                raise
        try:
            for key in reversed(COMPONENT_ORDER):
                if states[key]["state"] == "owned":
                    _remove_target_verified(
                        key,
                        states[key]["sha256"],
                        transaction,
                    )
                    _journal_mark(journal, key=key, component_phase="removed")
                    _log(transaction, f"removed {key}")
            for key in COMPONENT_ORDER:
                if os.path.lexists(str(COMPONENT_SPECS[key][0])):
                    raise LifecycleError(f"target still exists after uninstall: {COMPONENT_SPECS[key][0]}")
            backups = list(receipt.get("backups", []))
            if backup:
                backups.append(backup)
            history = list(receipt.get("history", []))
            history.append(_history_entry("uninstall", {"txn": transaction}))
            new_receipt = {
                "schema": 1,
                "tool": TOOL_ID,
                "tool_schema": TOOL_SCHEMA,
                "state": "uninstalled",
                "updated_at": _now(),
                "last_txn": transaction,
                "requirements": receipt["requirements"],
                "current": None,
                "backups": backups[-MAX_BACKUPS:],
                "history": history[-MAX_HISTORY:],
                "activation": activation,
            }
            _write_receipt(new_receipt)
        except BaseException as error:
            try:
                restore_ok, restore_errors = _restore_transaction(
                    backup,
                    COMPONENT_ORDER,
                    transaction,
                    journal=journal,
                )
            except (LifecycleError, OSError) as restore_error:
                restore_ok = False
                restore_errors = [f"restore setup failed: {restore_error}"]
            if restore_ok:
                receipt_error = _restore_previous_receipt(journal, transaction)
                if receipt_error:
                    restore_errors.append(f"receipt restore: {receipt_error}")
                try:
                    if not receipt_error:
                        _clear_journal()
                except (LifecycleError, OSError) as cleanup_error:
                    restore_errors.append(f"journal cleanup: {cleanup_error}")
            else:
                try:
                    _journal_mark(journal, phase="restore-failed")
                except (LifecycleError, OSError):
                    pass
            _log(transaction, f"failed uninstall: {error}; restore_ok={restore_ok}")
            if not isinstance(error, Exception):
                if not restore_ok:
                    print(
                        "error: automatic restore failed; journal and targets were preserved: "
                        + "; ".join(restore_errors),
                        file=sys.stderr,
                    )
                raise
            suffix = ""
            if not restore_ok:
                suffix = "; restore errors: " + "; ".join(restore_errors)
            raise LifecycleError(f"uninstall transaction failed: {error}{suffix}")
        _finish_commit(journal, transaction, "uninstalled")
        _prune_backups(new_receipt.get("backups", []), transaction)
        _cleanup_staging(transaction)
        _prune_staging(transaction)
        if args.apply:
            killed = _kill_coreaudiod()
            activation["steps"] = list(activation.get("steps", [])) + list(killed.get("steps", []))
            activation["ok"] = bool(activation.get("ok") and killed.get("ok"))
            stored, error = _read_receipt()
            if stored is None:
                raise LifecycleError(f"cannot reread receipt after uninstall activation: {error}")
            if stored.get("state") != "uninstalled":
                raise LifecycleError("receipt is no longer uninstalled after activation")
            stored["activation"] = activation
            _write_receipt(stored)
            new_receipt = stored
        _log(transaction, "success uninstall")
        return {
            "action": "uninstall",
            "changed": True,
            "transaction": transaction,
            "activation": activation,
            "backup": backup,
            "receipt": new_receipt,
        }


def _execute_rollback(
    receipt: Dict[str, Any],
    args: argparse.Namespace,
) -> Dict[str, Any]:
    if receipt.get("state") != "installed":
        raise LifecycleError("receipt state is not installed")
    backups = receipt.get("backups", [])
    target_index, target_backup = _select_rollback_backup(backups)
    states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
    if any(state["state"] != "owned" for state in states.values()):
        raise LifecycleError(
            "rollback refused: one or more targets are missing, modified, or not owned"
        )
    transaction = secrets.token_hex(8)
    _prepare_write_directories(ensure_targets=False)
    with _StateLock():
        journal, journal_error = _read_journal()
        if journal_error or journal:
            raise LifecycleError(
                f"unfinished transaction journal exists or is unreadable: {journal_error or JOURNAL_FILE}"
            )
        receipt, error = _read_receipt()
        if receipt is None:
            raise LifecycleError(f"cannot reread receipt: {error}")
        backups = receipt.get("backups", [])
        target_index, target_backup = _select_rollback_backup(backups)
        states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
        if any(state["state"] != "owned" for state in states.values()):
            raise LifecycleError("target changed before rollback; refusing to overwrite it")
        backup_dir = _backup_path(target_backup)
        stage_root = STAGING_ROOT / transaction
        _ensure_directory(stage_root, 0o700, enforce_owner=True)
        staged: Dict[str, Path] = {}
        for key in COMPONENT_ORDER:
            recorded = target_backup["components"][key]
            source = backup_dir / key
            destination = stage_root / key
            try:
                _copy_backup_component(source, destination, recorded["kind"])
                _apply_ownership(
                    destination,
                    recorded["kind"],
                    COMPONENT_MODES[key] if recorded["kind"] == "file" else 0,
                )
                _verify_component(destination, recorded["kind"], recorded["sha256"])
            except (LifecycleError, OSError) as error:
                raise LifecycleError(f"backup component {key} is unusable: {error}")
            staged[key] = destination
        pre_rollback = _create_backup(
            COMPONENT_ORDER,
            receipt["current"]["components"],
            "pre-rollback",
            receipt["requirements"],
        )
        latest_states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
        if any(state["state"] != "owned" for state in latest_states.values()):
            raise LifecycleError("target changed before rollback; refusing to overwrite it")
        journal = _blueprint(
            "rollback",
            receipt,
            pre_rollback,
            transaction,
            "installed",
            target_backup["components"],
        )
        _write_journal(journal)
        _log(
            transaction,
            f"begin rollback to {target_backup['id']} pre_rollback={pre_rollback['path']}",
        )
        try:
            for key in COMPONENT_ORDER:
                component = target_backup["components"][key]
                target, kind = COMPONENT_SPECS[key]
                _install_replace(
                    staged[key],
                    target,
                    kind,
                    expected_old=latest_states[key]["sha256"],
                    expected_new=component["sha256"],
                    label=f"rollback {key}",
                )
                _apply_ownership(target, kind, COMPONENT_MODES[key] if kind == "file" else 0)
                _verify_component(target, kind, component["sha256"])
                _journal_mark(journal, key=key, component_phase="applied")
                _log(transaction, f"rolled back {key}")
            history = list(receipt.get("history", []))
            history.append(
                _history_entry(
                    "rollback",
                    {
                        "txn": transaction,
                        "backup": target_backup["path"],
                        "pre_rollback": pre_rollback["path"],
                    },
                )
            )
            new_receipt = {
                "schema": 1,
                "tool": TOOL_ID,
                "tool_schema": TOOL_SCHEMA,
                "state": "installed",
                "updated_at": _now(),
                "last_txn": transaction,
                "requirements": target_backup.get("requirements") or receipt["requirements"],
                "current": {
                    "label": target_backup.get("reason", "rollback"),
                    "installed_at": _now(),
                    "components": target_backup["components"],
                },
                "backups": backups[:target_index] + backups[target_index + 1:],
                "history": history[-MAX_HISTORY:],
            }
            _write_receipt(new_receipt)
        except BaseException as error:
            try:
                restore_ok, restore_errors = _restore_transaction(
                    pre_rollback,
                    COMPONENT_ORDER,
                    transaction,
                    journal=journal,
                )
            except (LifecycleError, OSError) as restore_error:
                restore_ok = False
                restore_errors = [f"restore setup failed: {restore_error}"]
            if restore_ok:
                receipt_error = _restore_previous_receipt(journal, transaction)
                if receipt_error:
                    restore_errors.append(f"receipt restore: {receipt_error}")
                try:
                    if not receipt_error:
                        _clear_journal()
                except (LifecycleError, OSError) as cleanup_error:
                    restore_errors.append(f"journal cleanup: {cleanup_error}")
            else:
                try:
                    _journal_mark(journal, phase="restore-failed")
                except (LifecycleError, OSError):
                    pass
            _log(transaction, f"failed rollback: {error}; restore_ok={restore_ok}")
            if not isinstance(error, Exception):
                if not restore_ok:
                    print(
                        "error: automatic restore failed; journal and targets were preserved: "
                        + "; ".join(restore_errors),
                        file=sys.stderr,
                    )
                raise
            suffix = ""
            if not restore_ok:
                suffix = "; restore errors: " + "; ".join(restore_errors)
            raise LifecycleError(f"rollback transaction failed: {error}{suffix}")
        _finish_commit(journal, transaction, "installed")
        _prune_backups(new_receipt.get("backups", []), transaction)
        _cleanup_staging(transaction)
        _prune_staging(transaction)
        activation = _activate(args.apply)
        if args.apply:
            new_receipt = _store_activation(transaction, activation)
        _log(transaction, f"success rollback activation={activation.get('ok')}")
        return {
            "action": "rollback",
            "changed": True,
            "transaction": transaction,
            "activation": activation,
            "pre_rollback": pre_rollback,
            "receipt": new_receipt,
        }


def _receipt_matches_journal(
    receipt: Optional[Dict[str, Any]],
    journal: Dict[str, Any],
) -> bool:
    if receipt is None:
        return False
    if receipt.get("last_txn") != journal.get("txn"):
        return False
    if receipt.get("state") != journal["expected_state"]:
        return False
    if journal["expected_state"] == "uninstalled":
        return all(
            not os.path.lexists(str(target))
            for target, _kind in COMPONENT_SPECS.values()
        )
    current = receipt.get("current", {}).get("components", {})
    for key in COMPONENT_ORDER:
        record = current.get(key)
        expected = journal["components"][key].get("after")
        if not isinstance(record, dict) or not isinstance(expected, dict):
            return False
        if record.get("sha256") != expected.get("sha256"):
            return False
        target, kind = COMPONENT_SPECS[key]
        try:
            if _current_digest(target, kind) != expected.get("sha256"):
                return False
        except (LifecycleError, OSError):
            return False
    return True


def _execute_recover(args: argparse.Namespace) -> Dict[str, Any]:
    _require_confirm_root(args, "recover")
    transaction = ""
    _prepare_write_directories(ensure_targets=False)
    with _StateLock():
        journal, journal_error = _read_journal()
        if journal_error:
            raise LifecycleError(
                f"journal is unreadable ({journal_error}); it was preserved for manual inspection"
            )
        if journal is None:
            return {
                "action": "recover",
                "changed": False,
                "state": "no-journal",
                "activation": {"requested": False, "ok": None, "steps": []},
            }
        transaction = journal["txn"]
        receipt, receipt_error = _read_receipt()
        matches = _receipt_matches_journal(receipt, journal)
        committed = journal.get("phase") == "committed" or (
            receipt is not None
            and receipt.get("last_txn") == transaction
            and matches
        )
        if committed:
            if not matches:
                raise LifecycleError(
                    "journal claims a committed transaction, but the receipt or targets do not "
                    "match it; journal and receipt were preserved"
                )
            _clear_journal_committed(transaction, journal["expected_state"])
            if receipt is not None:
                _prune_backups(receipt.get("backups", []), transaction)
            _cleanup_staging(transaction)
            _prune_staging(transaction)
            activation: Dict[str, Any] = {"requested": False, "ok": None, "steps": []}
            if args.apply and receipt is not None:
                if receipt.get("state") == "installed":
                    activation = _activate(True)
                    receipt = _store_activation(transaction, activation)
                else:
                    activation = _kill_coreaudiod()
                    stored, error = _read_receipt()
                    if stored is None:
                        raise LifecycleError(
                            f"cannot reread receipt after recovery activation: {error}"
                        )
                    stored["activation"] = activation
                    _write_receipt(stored)
                    receipt = stored
            _log(transaction, "recover claimed a committed transaction")
            return {
                "action": "recover",
                "changed": False,
                "state": "committed",
                "transaction": transaction,
                "activation": activation,
                "receipt": receipt,
            }
        if receipt_error and not matches:
            raise LifecycleError(
                f"receipt is unreadable during recovery ({receipt_error}); journal was preserved"
            )
        backup = journal.get("backup")
        if backup is None and any(
            item.get("before") is not None for item in journal["components"].values()
        ):
            raise LifecycleError(
                "journal expects previous components but has no backup; automatic recovery is "
                "not possible and the journal was preserved"
            )
        try:
            _journal_mark(journal, phase="restoring")
        except (LifecycleError, OSError) as error:
            raise LifecycleError(f"cannot update journal before recovery: {error}")
        try:
            restore_ok, restore_errors = _restore_transaction(
                backup,
                COMPONENT_ORDER,
                transaction,
                journal=journal,
            )
        except (LifecycleError, OSError) as error:
            raise LifecycleError(
                f"recovery could not start the restore ({error}); journal and targets were "
                "preserved"
            )
        if not restore_ok:
            try:
                _journal_mark(journal, phase="restore-failed")
            except (LifecycleError, OSError):
                pass
            raise LifecycleError(
                "recovery could not restore every component; journal and targets were preserved: "
                + "; ".join(restore_errors)
            )
        receipt_error = _restore_previous_receipt(journal, transaction)
        if receipt_error:
            raise LifecycleError(
                f"files were restored but the receipt could not be reconciled: {receipt_error}; "
                "journal was preserved"
            )
        try:
            _journal_mark(journal, phase="restored")
        except (LifecycleError, OSError) as error:
            raise LifecycleError(
                f"files and receipt were restored but journal update failed: {error}"
            )
        try:
            _clear_journal()
        except (LifecycleError, OSError) as error:
            raise LifecycleError(
                f"files and receipt were restored but journal cleanup failed: {error}"
            )
        receipt, _error = _read_receipt()
        if receipt is not None:
            _prune_backups(receipt.get("backups", []), transaction)
        _cleanup_staging(transaction)
        _prune_staging(transaction)
        activation = {"requested": False, "ok": None, "steps": []}
        if args.apply and receipt is not None and receipt.get("state") == "installed":
            activation = _activate(True)
            receipt = _store_activation(transaction, activation)
        _log(transaction, "recover rolled the interrupted transaction back")
        return {
            "action": "recover",
            "changed": True,
            "state": "rolled-back",
            "transaction": transaction,
            "activation": activation,
            "receipt": receipt,
        }


def _status() -> Dict[str, Any]:
    receipt, receipt_error = _read_receipt(require_root=False)
    journal, journal_error = _read_journal()
    states = {key: _target_state(key, receipt) for key in COMPONENT_ORDER}
    if journal_error:
        state = "invalid"
    elif journal:
        state = "interrupted"
    elif receipt_error:
        state = "invalid"
    elif receipt is None:
        state = "absent" if all(item["state"] == "missing" for item in states.values()) else "unowned"
    elif receipt["state"] == "uninstalled":
        state = "uninstalled" if all(item["state"] == "missing" for item in states.values()) else "unexpected"
    elif all(item["state"] == "owned" for item in states.values()):
        state = "installed"
    elif any(item["state"] in ("modified", "foreign-owner", "symlink", "wrong-type", "unsafe-path") for item in states.values()):
        state = "modified"
    else:
        state = "partial"
    return {
        "schema": 1,
        "tool": TOOL_ID,
        "state": state,
        "recover_available": bool(journal) or bool(journal_error),
        "receipt_error": receipt_error,
        "journal_error": journal_error,
        "journal": journal,
        "receipt": receipt,
        "components": states,
        "paths": {
            "state_root": str(STATE_ROOT),
            "receipt": str(STATE_FILE),
            "journal": str(JOURNAL_FILE),
            "log": str(LOG_FILE),
        },
    }


def _print_issues(plan: Dict[str, Any]) -> None:
    for item in plan["issues"]:
        print(f"[{item['level']}] {item['code']}: {item['message']}")


def _print_plan(plan: Dict[str, Any]) -> None:
    print(f"action: {plan['action']}")
    print(f"host_arch: {plan['host_arch']}")
    print(f"host_os: {plan.get('host_os') or 'unknown'}")
    print(f"apply_requested: {'yes' if plan['apply_requested'] else 'no'}")
    for key in COMPONENT_ORDER:
        component = plan["components"].get(key)
        state = plan["target_states"][key]
        if component:
            meta = component.get("meta") or {}
            print(
                f"{key}: source={component['source']} target={component['target']} "
                f"kind={component['kind']} sha256={meta.get('sha256', 'unavailable')} "
                f"target_state={state['state']}"
            )
            if component.get("archs"):
                print(f"{key}.archs: {', '.join(component['archs'])}")
            signature = component.get("signature")
            if signature:
                print(
                    f"{key}.signature: team={signature.get('TeamIdentifier', 'missing')} "
                    f"identifier={signature.get('Identifier', 'missing')}"
                )
        else:
            print(f"{key}: source validation failed; target_state={state['state']}")
    print(f"app_requirement: {plan['requirements'].get('app') or '<empty>'}")
    print(f"core_requirement: {plan['requirements'].get('core') or '<empty>'}")
    print(f"staging: {plan['paths']['staging']}")
    print(f"backups: {plan['paths']['backups']}")
    print(f"log: {plan['paths']['log']}")
    print("issues:")
    _print_issues(plan)


def _print_status(status: Dict[str, Any]) -> None:
    print(f"state: {status['state']}")
    if status.get("receipt_error"):
        print(f"receipt_error: {status['receipt_error']}")
    if status.get("journal_error"):
        print(f"journal_error: {status['journal_error']}")
    if status.get("journal"):
        print(f"journal: {status['journal'].get('action')} txn={status['journal'].get('txn')}")
        print(
            "recover: sudo "
            f"{Path(sys.argv[0]).name} recover --confirm"
        )
    for key in COMPONENT_ORDER:
        item = status["components"][key]
        digest = item.get("sha256", "unavailable")
        print(
            f"{key}: {item['state']} path={item['path']} sha256={digest} "
            f"mode={item.get('mode', 'missing')} uid={item.get('uid', 'missing')} "
            f"gid={item.get('gid', 'missing')}"
        )
        if item.get("mode_changed"):
            print(f"{key}.mode_changed: true")
    receipt = status.get("receipt")
    if receipt:
        activation = receipt.get("activation")
        if activation:
            print(f"activation: requested={activation.get('requested')} ok={activation.get('ok')}")
        print(f"app_requirement: {receipt['requirements']['app']}")
        print(f"core_requirement: {receipt['requirements']['core']}")
        print(f"backups: {len(receipt.get('backups', []))}")
        if receipt.get("state") == "installed":
            for key in COMPONENT_ORDER:
                signature = receipt["current"]["components"].get(key, {}).get("signature")
                if signature:
                    print(
                        f"{key}.signature: team={signature.get('TeamIdentifier', 'missing')} "
                        f"identifier={signature.get('Identifier', 'missing')}"
                    )


def _require_confirm_root(args: argparse.Namespace, verb: str) -> None:
    if not getattr(args, "confirm", False):
        raise LifecycleError(
            f"refusing to {verb} without --confirm; run the read-only plan first"
        )
    if os.geteuid() != 0:
        raise LifecycleError(
            f"{verb} must run as root; this tool does not invoke sudo. "
            f"Run: sudo {Path(sys.argv[0]).name} {verb} --confirm"
        )


def cmd_plan(args: argparse.Namespace) -> int:
    plan = _preflight(args)
    if args.json:
        print(json.dumps(plan, indent=2, sort_keys=True))
    else:
        _print_plan(plan)
    return 2 if plan["blockers"] else 0


def cmd_status(args: argparse.Namespace) -> int:
    status = _status()
    if args.json:
        print(json.dumps(status, indent=2, sort_keys=True))
    else:
        _print_status(status)
    return 0 if status["state"] in ("absent", "uninstalled", "installed") else 2


def cmd_install(args: argparse.Namespace) -> int:
    _require_confirm_root(args, "install")
    plan = _preflight(args)
    if plan["blockers"]:
        if args.json:
            print(json.dumps(plan, indent=2, sort_keys=True))
        else:
            _print_plan(plan)
        return 2
    result = _execute_install(plan, args)
    print(json.dumps(result, indent=2, sort_keys=True) if args.json else
          f"install: {result['action']} changed={result['changed']} activation={result['activation'].get('ok')}")
    return 0 if result["activation"].get("ok") is not False else 2


def cmd_uninstall(args: argparse.Namespace) -> int:
    _require_confirm_root(args, "uninstall")
    journal, journal_error = _read_journal()
    if journal_error or journal:
        raise LifecycleError(
            f"unfinished transaction journal exists or is unreadable: {journal_error or JOURNAL_FILE}; "
            "run `recover --confirm` first"
        )
    receipt, error = _read_receipt()
    if receipt is None:
        raise LifecycleError(f"no valid ownership receipt; nothing was removed: {error}")
    result = _execute_uninstall(receipt, args)
    print(json.dumps(result, indent=2, sort_keys=True) if args.json else
          f"uninstall: changed={result['changed']} activation={result['activation'].get('ok')}")
    return 0 if result["activation"].get("ok") is not False else 2


def cmd_rollback(args: argparse.Namespace) -> int:
    _require_confirm_root(args, "rollback")
    journal, journal_error = _read_journal()
    if journal_error or journal:
        raise LifecycleError(
            f"unfinished transaction journal exists or is unreadable: {journal_error or JOURNAL_FILE}; "
            "run `recover --confirm` first"
        )
    receipt, error = _read_receipt()
    if receipt is None:
        raise LifecycleError(f"no valid ownership receipt; nothing was changed: {error}")
    result = _execute_rollback(receipt, args)
    print(json.dumps(result, indent=2, sort_keys=True) if args.json else
          f"rollback: changed={result['changed']} activation={result['activation'].get('ok')}")
    return 0 if result["activation"].get("ok") is not False else 2


def cmd_recover(args: argparse.Namespace) -> int:
    result = _execute_recover(args)
    if args.json:
        print(json.dumps(result, indent=2, sort_keys=True))
    else:
        state = result["state"]
        if state == "no-journal":
            print("recover: no transaction journal; nothing to do")
        elif state == "committed":
            print(f"recover: claimed committed txn={result['transaction']}")
        else:
            print(
                f"recover: rolled back txn={result['transaction']} "
                f"activation={result['activation'].get('ok')}"
            )
    return 0 if result["activation"].get("ok") is not False else 2


def _audio_content_fingerprint(app_requirement: str, core_requirement: str) -> str:
    """Deterministic SHA-256 of audio component sources, plists, and code-signing requirements.

    Excludes build timestamps, codesign timestamps, and random Mach-O LC_UUIDs so
    rebuilding or re-signing DeskFuse without audio component changes does not
    falsely prompt users to upgrade the virtual microphone driver.
    """
    hasher = hashlib.sha256()
    hasher.update(b"deskfuse-v2-audio-content-v1\0")
    hasher.update(f"app_requirement={app_requirement}\0".encode("utf-8"))
    hasher.update(f"core_requirement={core_requirement}\0".encode("utf-8"))
    source_roots = (
        ROOT / "AudioBroker",
        ROOT / "AudioDriver",
        ROOT / "CAudioRing",
    )
    entries: list[tuple[str, Path]] = []
    for directory in source_roots:
        if not directory.is_dir():
            continue
        for file_path in sorted(directory.rglob("*")):
            if not file_path.is_file() or file_path.is_symlink():
                continue
            rel = file_path.relative_to(ROOT).as_posix()
            if any(part.startswith(".") for part in Path(rel).parts):
                continue
            entries.append((rel, file_path))
    entries.sort(key=lambda item: item[0])
    for rel, file_path in entries:
        hasher.update(rel.encode("utf-8"))
        hasher.update(b"\0")
        hasher.update(file_path.read_bytes())
        hasher.update(b"\0")
    return hasher.hexdigest()


def cmd_record_build(args: argparse.Namespace) -> int:
    architecture = args.architecture
    if architecture not in ("arm64", "x86_64", "universal"):
        raise LifecycleError("architecture must be arm64, x86_64, or universal")
    app_requirement = args.app_requirement or ""
    core_requirement = args.core_requirement or DEFAULT_CORE_REQUIREMENT
    if app_requirement:
        _validate_app_requirement(app_requirement)
    _validate_core_requirement(core_requirement)
    binary = _safe_absolute_path(args.binary, "broker binary")
    _assert_file_security(binary, executable=True)
    meta = _component_meta(binary, "file")
    macho = _parse_macho(binary)
    expected_archs = {
        "arm64": {"arm64"},
        "x86_64": {"x86_64"},
        "universal": {"arm64", "x86_64"},
    }[architecture]
    if set(macho["archs"]) != expected_archs:
        raise LifecycleError(
            f"built broker architectures {macho['archs']} do not match requested {architecture}"
        )
    if any(filetype != MH_EXECUTE for filetype in macho["filetypes"]):
        raise LifecycleError("built broker Mach-O slices must all be MH_EXECUTE")
    data_bytes = _read_limited(binary, MAX_COMPONENT_BYTES)
    if app_requirement:
        missing = _requirement_missing_slices(data_bytes, macho, app_requirement)
        if missing:
            raise LifecycleError(
                f"App peer requirement is missing from broker slice(s) {missing}"
            )
    missing_core = _requirement_missing_slices(data_bytes, macho, core_requirement)
    if missing_core:
        raise LifecycleError(
            f"coreaudiod peer requirement is missing from broker slice(s) {missing_core}"
        )
    driver_sha256: Optional[str] = None
    if getattr(args, "driver", None):
        driver_bundle = _safe_absolute_path(args.driver, "driver bundle")
        driver_binary = driver_bundle / "Contents" / "MacOS" / DRIVER_EXECUTABLE
        _assert_file_security(driver_binary, executable=True)
        driver_sha256 = _component_meta(driver_binary, "file")["sha256"]
    output = _safe_absolute_path(args.output, "build metadata output")
    _assert_no_symlink_components(output.parent)
    data = {
        "schema": 1,
        "artifact": "DeskFuseAudioBroker",
        "architecture": architecture,
        "broker_sha256": meta["sha256"],
        "broker_archs": macho["archs"],
        "content_sha256": _audio_content_fingerprint(app_requirement, core_requirement),
        "app_requirement": app_requirement,
        "core_requirement": core_requirement,
        "generated_by": "scripts/build-v2-audio-broker.sh",
        "generated_at": _now(),
    }
    if driver_sha256 is not None:
        data["driver_sha256"] = driver_sha256
    _write_json(output, data, 0o644, owner_root=False)
    print(f"Wrote build metadata: {output}")
    if not app_requirement:
        print(
            "Warning: App requirement is empty; installation will refuse to treat this broker as usable.",
            file=sys.stderr,
        )
    return 0


def _add_source_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--broker-source", default=str(DEFAULT_BROKER_SOURCE))
    parser.add_argument("--driver-source", default=str(DEFAULT_DRIVER_SOURCE))
    parser.add_argument("--broker-plist", default=str(DEFAULT_BROKER_PLIST_SOURCE))
    parser.add_argument("--build-info", default=str(DEFAULT_BUILD_INFO))
    parser.add_argument("--app-requirement", default=None)
    parser.add_argument("--core-requirement", default=None)
    parser.add_argument("--json", action="store_true")


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "DeskFuse v2 audio lifecycle. The default action is a read-only plan; "
            "install/uninstall/rollback/recover require --confirm and root."
        )
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    plan = subparsers.add_parser("plan", help="read-only validation and action plan")
    _add_source_arguments(plan)
    plan.add_argument("--apply", action="store_true", help="show activation side effects without running them")
    plan.set_defaults(func=cmd_plan)

    status = subparsers.add_parser("status", help="read-only installed state and ownership receipt")
    status.add_argument("--json", action="store_true")
    status.set_defaults(func=cmd_status)

    install = subparsers.add_parser("install", help="install or upgrade broker, plist, and HAL driver")
    _add_source_arguments(install)
    install.add_argument("--confirm", action="store_true")
    install.add_argument("--apply", action="store_true", help="bootstrap launchd and restart coreaudiod")
    install.set_defaults(func=cmd_install)

    uninstall = subparsers.add_parser("uninstall", help="remove only receipt-owned v2 components")
    uninstall.add_argument("--confirm", action="store_true")
    uninstall.add_argument("--apply", action="store_true", help="bootout launchd and restart coreaudiod")
    uninstall.add_argument("--json", action="store_true")
    uninstall.set_defaults(func=cmd_uninstall)

    rollback = subparsers.add_parser("rollback", help="restore the most recent retained backup")
    rollback.add_argument("--confirm", action="store_true")
    rollback.add_argument("--apply", action="store_true", help="bootstrap launchd and restart coreaudiod")
    rollback.add_argument("--json", action="store_true")
    rollback.set_defaults(func=cmd_rollback)

    recover = subparsers.add_parser(
        "recover",
        help="reconcile or roll back an interrupted transaction journal",
    )
    recover.add_argument("--confirm", action="store_true")
    recover.add_argument(
        "--apply",
        action="store_true",
        help="reactivate launchd/coreaudiod after reconciliation",
    )
    recover.add_argument("--json", action="store_true")
    recover.set_defaults(func=cmd_recover)

    record = subparsers.add_parser("record-build", help=argparse.SUPPRESS)
    record.add_argument("--output", required=True)
    record.add_argument("--binary", required=True)
    record.add_argument("--driver", default=None)
    record.add_argument("--architecture", required=True)
    record.add_argument("--app-requirement", default="")
    record.add_argument("--core-requirement", default=DEFAULT_CORE_REQUIREMENT)
    record.set_defaults(func=cmd_record_build)
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    arguments = list(sys.argv[1:] if argv is None else argv)
    if not arguments:
        arguments = ["plan"]
    parser = _build_parser()
    args = parser.parse_args(arguments)
    try:
        return int(args.func(args))
    except LifecycleError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"error: filesystem operation failed: {error}", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print("error: interrupted", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
