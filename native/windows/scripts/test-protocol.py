#!/usr/bin/env python3
"""End-to-end protocol check for the Windows client core.

Runs the portable C++ engine against the real Swift DeskFuseCore peer on this
Mac. It does not exercise Win32 clipboard/input or Windows TLS; those are
covered by the native Windows build. Both scenarios use isolated data
directories and loopback only.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HARNESS = Path(sys.argv[1]).resolve()
DEVHOST = Path(sys.argv[2]).resolve()
TIMEOUT = 35


class Running:
    def __init__(self, args, name, stdin=None):
        self.name = name
        self.lines = []
        self.lock = threading.Lock()
        self.proc = subprocess.Popen(
            [str(a) for a in args],
            stdin=subprocess.PIPE if stdin else subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        for line in self.proc.stdout:
            with self.lock:
                self.lines.append(line.rstrip())

    def send(self, line):
        if self.proc.stdin:
            self.proc.stdin.write(line + "\n")
            self.proc.stdin.flush()

    def wait(self, pattern, timeout=TIMEOUT):
        deadline = time.time() + timeout
        expression = re.compile(pattern)
        while time.time() < deadline:
            with self.lock:
                for line in self.lines:
                    if expression.search(line):
                        return line
            if self.proc.poll() is not None:
                break
            time.sleep(0.05)
        with self.lock:
            tail = "\n".join(self.lines[-30:])
        raise AssertionError(f"{self.name}: timed out waiting for /{pattern}/\n{tail}")

    def has(self, pattern):
        expression = re.compile(pattern)
        with self.lock:
            return any(expression.search(line) for line in self.lines)

    def write_stdin(self, lines):
        for line in lines:
            self.send(line)
            time.sleep(0.3)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(3)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def run_target_scenario(root):
    print("[1/5] Mac controls Windows target + clipboard both ways")
    mac_dir = root / "mac-target"
    win_dir = root / "win-target"
    win_dir.mkdir(parents=True)
    harness = Running([HARNESS, mac_dir, "MacHarness", "hello from mac", "--auto-input"], "mac")
    try:
        line = harness.wait(r"PAIR listening port=(\d+)")
        port = re.search(r"port=(\d+)", line).group(1)
        devhost = Running(
            [DEVHOST, "--dir", win_dir, "--clipboard", win_dir / "clipboard.txt",
             "--pair", f"127.0.0.1:{port}", "--allow-input", "--seconds", "30"],
            "windows",
        )
        try:
            devhost.wait(r"主会话激活")
            devhost.wait(r"已应用(?:到本机|来自 .* 的)剪贴板: public\.utf8-plain-text\(14\)")
            remote = (win_dir / "remote-clipboard.txt").read_text()
            assert remote == "hello from mac", remote
            harness.wait(r"INPUT grant")
            harness.wait(r"INPUT sent leave")
            time.sleep(1.2)
            (win_dir / "clipboard.txt").write_text("clipboard from windows")
            harness.wait(r"CLIPBOARD offer from peer formats=public\.utf8-plain-text:22")
            harness.wait(r"CLIPBOARD inline text=clipboard from windows")
            log = (win_dir / "input.log").read_text()
            assert "kind=keyDown" in log and "usage=4" in log, log
            assert "kind=keyUp" in log and "usage=4" in log, log
            # Forwarded trackpad swipe up performed the Windows way: Win+Tab.
            assert "usage=227" in log and "usage=43" in log, log
            assert "releaseAll" in log, log
            devhost.wait(r"已发送剪贴板: public\.utf8-plain-text\(22\)")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def run_controller_scenario(root):
    print("[2/5] Windows controls Mac target")
    mac_dir = root / "mac-target-out"
    win_dir = root / "win-controller"
    win_dir.mkdir(parents=True)
    harness = Running([HARNESS, mac_dir, "MacHarness", "", "--target-only"], "mac")
    try:
        line = harness.wait(r"PAIR listening port=(\d+)")
        port = re.search(r"port=(\d+)", line).group(1)
        devhost = Running(
            [DEVHOST, "--dir", win_dir, "--pair", f"127.0.0.1:{port}",
             "--allow-input", "--control", "--seconds", "30"],
            "windows", stdin=True,
        )
        try:
            devhost.wait(r"已(?:开始控制 Mac|进入 Mac 屏幕)")
            harness.wait(r"INPUT enter")
            devhost.write_stdin(["move 100 50", "key 4 down", "key 4 up", "scroll 0 1", "emergency"])
            harness.wait(r"INPUT motion .*dx=100\.0 dy=50\.0")
            harness.wait(r"INPUT transition .*usage: 4")
            harness.wait(r"INPUT transition .*discreteScroll")
            harness.wait(r"INPUT leave")
            devhost.wait(r"已(?:停止控制 Mac|返回本机)")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def run_collection_sync_scenario(root):
    print("[3/5] Mac <-> Windows favorites & custom lists sync (with large chunked blob)")
    mac_dir = root / "mac-collections"
    win_dir = root / "win-collections"
    win_dir.mkdir(parents=True)
    harness = Running([HARNESS, mac_dir, "MacHarness", "", "--sync-collections"], "mac")
    try:
        line = harness.wait(r"PAIR listening port=(\d+)")
        port = re.search(r"port=(\d+)", line).group(1)
        devhost = Running(
            [DEVHOST, "--dir", win_dir, "--clipboard", win_dir / "clipboard.txt",
             "--pair", f"127.0.0.1:{port}", "--seed-collection", "--seconds", "30"],
            "windows",
        )
        try:
            devhost.wait(r"主会话激活")
            mac_sync_line = harness.wait(
                r'COLLECTION_SYNC state=synchronized\("?[0-9a-f]{64}"?\).*lists=Mac列表,Win列表.*missing=0'
            )
            assert "win-fav-text" in mac_sync_line, mac_sync_line
            assert "win-list-item" in mac_sync_line, mac_sync_line
            assert "win-local-only" not in mac_sync_line, mac_sync_line

            # Wait until Windows has received both lists, the titled Mac favorite, and the 130 KiB PNG blob.
            deadline = time.time() + TIMEOUT
            verified_win = False
            last_data = None
            while time.time() < deadline:
                with devhost.lock:
                    hist_lines = [l for l in devhost.lines if l.startswith("HISTORY_JSON ")]
                if hist_lines:
                    last_data = json.loads(hist_lines[-1][len("HISTORY_JSON "):])
                    list_names = sorted(l["name"] for l in last_data.get("lists", []))
                    items = last_data.get("items", [])
                    previews = [i.get("preview", "") for i in items]
                    titles = [i.get("title", "") for i in items]
                    image_items = [i for i in items if i.get("kind") == "image" and i.get("imagePath")]
                    if (
                        list_names == ["Mac列表", "Win列表"]
                        and "Mac收藏笔记" in titles
                        and any("mac-fav-text" in p for p in previews)
                        and all("mac-local-only" not in p for p in previews)
                        and len(image_items) == 1
                        and Path(image_items[0]["imagePath"]).is_file()
                        and Path(image_items[0]["imagePath"]).stat().st_size == 130 * 1024
                    ):
                        verified_win = True
                        break
                time.sleep(0.1)
            assert verified_win, f"windows collection state did not converge: {last_data}"
        finally:
            devhost.stop()
    finally:
        harness.stop()


def random_file(path, size):
    import hashlib
    data = os.urandom(size)
    path.write_bytes(data)
    return hashlib.sha256(data).hexdigest()


def sha256_of(path):
    import hashlib
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run_transfer_mac_to_windows(root):
    print("[4/5] Mac sends a 5.3 MiB file to Windows over transferLink (1 MiB chunks, Windows listens/dials Bulk)")
    mac_dir = root / "mac-xfer-send"
    win_dir = root / "win-xfer-recv"
    receive_dir = win_dir / "received"
    receive_dir.mkdir(parents=True)
    source = root / "mac-to-win.bin"
    digest = random_file(source, 5 * 1024 * 1024 + 317)
    harness = Running([HARNESS, mac_dir, "MacHarness", "", "--transfer", mac_dir / "xfer"], "mac", stdin=True)
    try:
        line = harness.wait(r"PAIR listening port=(\d+)")
        port = re.search(r"port=(\d+)", line).group(1)
        devhost = Running(
            [DEVHOST, "--dir", win_dir, "--pair", f"127.0.0.1:{port}",
             "--receive-dir", receive_dir, "--seconds", "40"],
            "windows",
        )
        try:
            devhost.wait(r"主会话激活")
            harness.wait(r"TRANSFER ready link=true largeChunks=true")
            time.sleep(0.5)
            harness.send(f"sendfile {source}")
            harness.wait(r"TRANSFER shared mac-to-win\.bin")
            devhost.wait(r"TRANSFER phase=\d+ outgoing=0 bytes=\d+ total=\d+ saved=\S*mac-to-win\.bin", 40)
            devhost.wait(r"传输连接已建立")
            saved = receive_dir / "mac-to-win.bin"
            deadline = time.time() + TIMEOUT
            while time.time() < deadline and not saved.is_file():
                time.sleep(0.1)
            assert saved.is_file(), "windows did not save the received file"
            assert sha256_of(saved) == digest, "received file hash mismatch (Mac -> Windows)"
            harness.wait(r"TRANSFER outgoing .*receipt\(.*complete")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def run_transfer_windows_to_mac(root):
    print("[5/5] Windows sends a 4.2 MiB file to Mac over transferLink (1 MiB chunks, Mac listens/Windows dials Bulk)")
    mac_dir = root / "mac-xfer-recv"
    win_dir = root / "win-xfer-send"
    win_dir.mkdir(parents=True)
    source = root / "win-to-mac.bin"
    digest = random_file(source, 4 * 1024 * 1024 + 4099)
    harness = Running([HARNESS, mac_dir, "MacHarness", "", "--transfer", mac_dir / "xfer"], "mac", stdin=True)
    try:
        line = harness.wait(r"PAIR listening port=(\d+)")
        port = re.search(r"port=(\d+)", line).group(1)
        devhost = Running(
            [DEVHOST, "--dir", win_dir, "--pair", f"127.0.0.1:{port}",
             "--send-file", source, "--seconds", "40"],
            "windows",
        )
        try:
            devhost.wait(r"主会话激活")
            harness.wait(r"TRANSFER ready link=true largeChunks=true")
            harness.wait(r"TRANSFER item chunk=1048576 .*phase=verified", 40)
            saved = mac_dir / "xfer" / "downloads" / "win-to-mac.bin"
            deadline = time.time() + TIMEOUT
            while time.time() < deadline and not saved.is_file():
                time.sleep(0.1)
            assert saved.is_file(), "mac did not save the received file"
            assert sha256_of(saved) == digest, "received file hash mismatch (Windows -> Mac)"
            devhost.wait(r"传输连接已建立")
            devhost.wait(r"TRANSFER phase=\d+ outgoing=1 bytes=\d+ total=\d+ saved= error=$|TRANSFER phase=\d+ outgoing=0")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def main():
    if not HARNESS.is_file() or not DEVHOST.is_file():
        print(f"missing binaries: {HARNESS} {DEVHOST}", file=sys.stderr)
        return 2
    root = Path(tempfile.mkdtemp(prefix="deskfuse-windows-protocol-"))
    try:
        run_target_scenario(root)
        run_controller_scenario(root)
        run_collection_sync_scenario(root)
        run_transfer_mac_to_windows(root)
        run_transfer_windows_to_mac(root)
    except AssertionError as error:
        print(f"FAILED: {error}", file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(root, ignore_errors=True)
    print("PASS: Windows core interop (pairing, main, clipboard, input, favorites & lists sync, file transfer over transferLink)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
