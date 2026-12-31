#!/usr/bin/env python3
"""End-to-end protocol check for the Windows client core.

Runs the portable C++ engine against the real Swift DeskFuseCore peer on this
Mac. It does not exercise Win32 clipboard/input or Windows TLS; those are
covered by the native Windows build. All scenarios use isolated data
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

    def mark(self):
        with self.lock:
            return len(self.lines)

    def wait(self, pattern, timeout=TIMEOUT, *, after=0):
        deadline = time.time() + timeout
        expression = re.compile(pattern)
        while time.time() < deadline:
            with self.lock:
                for line in self.lines[after:]:
                    if expression.search(line):
                        return line
            if self.proc.poll() is not None:
                break
            time.sleep(0.05)
        with self.lock:
            tail = "\n".join(self.lines[-30:])
        raise AssertionError(f"{self.name}: timed out waiting for /{pattern}/\n{tail}")

    def has(self, pattern, *, after=0):
        expression = re.compile(pattern)
        with self.lock:
            return any(expression.search(line) for line in self.lines[after:])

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
    print("[1/9] Mac controls Windows target + clipboard both ways")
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


def run_mesh_input_scenario(root):
    print("[9/9] 两台 Mac 同时连接，切换选中设备后仍可跨屏并接收剪贴板广播")
    win_dir = root / "win-mesh"
    win_dir.mkdir()
    first = Running([HARNESS, root / "first", "FirstMac", "", "--input-environment"], "first", stdin=True)
    second = Running([HARNESS, root / "second", "SecondMac", "", "--input-environment"], "second", stdin=True)
    try:
        ports = [re.search(r"port=(\d+)", mac.wait(r"PAIR listening port=")).group(1)
                 for mac in (first, second)]
        clipboard = win_dir / "clipboard.txt"
        win = Running([DEVHOST, "--dir", win_dir, "--clipboard", clipboard, "--pair", f"127.0.0.1:{ports[0]}",
                       "--allow-input", "--seconds", "45"], "windows", stdin=True)
        try:
            first.wait("INPUT targets generation=")
            win.send(f"pair {ports[1]}")
            second.wait("INPUT targets generation=")
            win.send("allow-input")
            first.wait("INPUT targets generation=2")
            second.wait("INPUT targets generation=2")
            first.send("claim 100")
            first.wait("INPUT claimed 100")
            first.send("request")
            response = first.wait("INPUT (grant|denied)")
            assert "grant" in response, response
            second.send("request")
            second.wait("INPUT denied .*busy")
            for command in ("enter", "press 5", "release 5", "leave"):
                first.send(command)
            first.wait("INPUT revoked .*leave")
            log = (win_dir / "input.log").read_text()
            assert "kind=keyDown" in log and "usage=5" in log and "releaseAll" in log, log
            second.send("claim 200")
            second.wait("INPUT claimed 200")
            second_mark = second.mark()
            second.send("request")
            second.wait("INPUT grant", after=second_mark)

            # Switching the selected device retires the old primary's lease
            # while both authenticated links stay online.
            release_log = (win_dir / "input.log").read_text().count("releaseAll\n")
            win_mark = win.mark()
            first_mark = first.mark()
            win.send("select-peer FirstMac")
            second.wait(r"INPUT revoked .*disconnected", after=second_mark)
            first.wait(r"INPUT targets generation=3 ", after=first_mark)
            win.wait(r"STATE .*connected=1 .*online=2 status=已连接 FirstMac$", after=win_mark)
            assert (win_dir / "input.log").read_text().count("releaseAll\n") == release_log + 1

            win_mark = win.mark()
            second_mark = second.mark()
            win.send("select-peer SecondMac")
            second.wait(r"INPUT targets generation=3 ", after=second_mark)
            win.wait(r"STATE .*connected=1 .*online=2 status=已连接 SecondMac$", after=win_mark)

            # The first device is a mesh peer again and can still acquire and use a lease.
            first_mark = first.mark()
            first.send("claim 300")
            first.wait("INPUT claimed 300", after=first_mark)
            first.send("request")
            first.wait("INPUT grant", after=first_mark)
            for command in ("enter", "press 6", "release 6", "leave"):
                first.send(command)
            first.wait("INPUT revoked .*leave", after=first_mark)
            log = (win_dir / "input.log").read_text()
            assert re.search(r"kind=keyDown [^\n]+ usage=6\n", log), log
            assert re.search(r"kind=keyUp [^\n]+ usage=6\n", log), log

            # A single local copy must reach both the selected and the other peer.
            clipboard.write_text("one copy for both Macs")
            for mac in (first, second):
                mac.wait(r"CLIPBOARD inline text=one copy for both Macs$")
        finally:
            win.stop()
    finally:
        first.stop()
        second.stop()


def run_controller_scenario(root):
    print("[2/9] Windows controls Mac target")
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
    print("[3/9] Mac <-> Windows favorites & custom lists sync (with large chunked blob)")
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


def transfer_source(root, name, size, folder):
    source = root / name
    if not folder:
        return source, random_file(source, size)
    (source / "nested" / "empty-dir").mkdir(parents=True)
    (source / "empty.txt").touch()
    random_file(source / "second.bin", 2 * 1024 * 1024 + 13)
    return source, random_file(source / "nested" / "payload.bin", size)


def verify_received(source, saved, digest, folder):
    deadline = time.time() + TIMEOUT
    while time.time() < deadline and not saved.exists():
        time.sleep(0.1)
    if folder:
        assert (saved / "nested" / "empty-dir").is_dir()
        assert (saved / "empty.txt").read_bytes() == b""
        assert sha256_of(saved / "second.bin") == sha256_of(source / "second.bin")
        saved = saved / "nested" / "payload.bin"
    assert sha256_of(saved) == digest, "received file hash mismatch"


def run_transfer_mac_to_windows(root, folder=False):
    print(f"[{7 if folder else 4}/9] Mac sends a {'folder' if folder else 'file'} to Windows over transferLink")
    mac_dir = root / "mac-xfer-send"
    win_dir = root / "win-xfer-recv"
    receive_dir = win_dir / "received"
    receive_dir.mkdir(parents=True)
    source, digest = transfer_source(root, "mac-to-win.bin", 5 * 1024 * 1024 + 317, folder)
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
            verify_received(source, saved, digest, folder)
            harness.wait(r"TRANSFER outgoing .*receipt\(.*complete")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def run_transfer_windows_to_mac(root, folder=False):
    print(f"[{8 if folder else 5}/9] Windows sends a {'folder' if folder else 'file'} to Mac over transferLink")
    mac_dir = root / "mac-xfer-recv"
    win_dir = root / "win-xfer-send"
    win_dir.mkdir(parents=True)
    source, digest = transfer_source(root, "win-to-mac.bin", 4 * 1024 * 1024 + 4099, folder)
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
            verify_received(source, saved, digest, folder)
            devhost.wait(r"传输连接已建立")
            devhost.wait(r"TRANSFER phase=\d+ outgoing=1 bytes=\d+ total=\d+ saved= error=$|TRANSFER phase=\d+ outgoing=0")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def run_shared_shelf(root):
    print("[6/9] Shared shelf: reveal, private copy and consumption both ways; direct send outside layout")
    mac_dir, win_dir = root / "mac-shelf", root / "win-shelf"
    mac_downloads, win_downloads = mac_dir / "xfer" / "downloads", win_dir / "Downloads"
    win_downloads.mkdir(parents=True)
    mac = Running([HARNESS, mac_dir, "ShelfMac", "", "--transfer", mac_dir / "xfer", "--shelf"], "mac", stdin=True)
    try:
        port = re.search(r"port=(\d+)", mac.wait(r"PAIR listening port=")).group(1)
        win = Running([DEVHOST, "--dir", win_dir, "--clipboard", win_dir / "clipboard.txt",
                       "--pair", f"127.0.0.1:{port}", "--allow-input", "--shelf",
                       "--seconds", "120"], "windows", stdin=True)
        try:
            def shelf(pattern, after=0):
                line = win.wait("SHELF_JSON .*" + pattern, after=after)
                return json.loads(line.split("SHELF_JSON ", 1)[1])

            def take_copy(staging, name, digest):
                assert staging.is_file() and sha256_of(staging) == digest, staging
                destination = root / "drop-target" / name
                destination.parent.mkdir(exist_ok=True)
                shutil.copyfile(staging, destination)
                assert sha256_of(destination) == digest, destination

            mac.wait(r"TRANSFER ready link=true largeChunks=true")
            win.wait("SHELF_ENABLED 0")
            win.send("shelfenabled on")
            win.send("shelfcontroller")
            win.send("shelflayout on")
            mac.wait("SHELF local=true")
            mac.wait("SHELF peer=true")
            win.send("shelfshow 0.25 0.75")
            mac.wait(r"SHELF revealed x=0\.25 y=0\.75")
            mac.send("shelfshow 0.30 0.60")
            snap = shelf(r'"revealSerial":1')
            assert snap.get("hasAnchor") is True and abs(snap.get("anchorX", -1) - 0.30) < 1e-3 and abs(snap.get("anchorY", -1) - 0.60) < 1e-3, snap
            before_hide = win.mark()
            mac.send("shelfhide")
            shelf(r'"hideSerial":1', before_hide)
            mac_hide_mark = mac.mark()
            win.send("shelfhide")
            mac.wait("SHELF hidden", after=mac_hide_mark)

            mac_source = root / "from mac.bin"
            mac_digest = random_file(mac_source, 2 * 1024 * 1024 + 31)
            mac.send(f"shelfadd {mac_source}")
            mac_id = mac.wait("SHELF shared=").split("shared=")[1]
            entry, = shelf(re.escape(mac_source.name))["entries"]
            assert entry["id"].lower() == mac_id.lower(), entry
            staging = Path(entry["path"])
            assert staging.resolve().is_relative_to((win_dir / "Shelf").resolve()), staging
            take_copy(staging, mac_source.name, mac_digest)
            before = win.mark()
            win.send(f"shelfremove {mac_id}")
            mac.wait(f"SHELF consumed={mac_id}")
            shelf(r'"entries":\[\]', before)
            assert not staging.exists() and sha256_of(mac_source) == mac_digest

            win_source = root / "from windows.bin"
            win_digest = random_file(win_source, 2 * 1024 * 1024 + 47)
            win.send(f"shelfadd {win_source}")
            entry, = shelf(re.escape(win_source.name))["entries"]
            win_id = entry["id"].upper()
            staging = Path(mac.wait(f"SHELF ready={win_id} path=").split(" path=", 1)[1])
            assert staging.resolve() != win_source.resolve() and not staging.resolve().is_relative_to(mac_downloads.resolve()), staging
            assert staging.parent.stat().st_mode & 0o077 == 0, staging.parent
            take_copy(staging, win_source.name, win_digest)
            before = win.mark()
            mac.send(f"shelfconsume {win_id}")
            mac.wait(f"SHELF removed={win_id}")
            shelf(r'"entries":\[\]', before)
            assert not staging.exists() and sha256_of(win_source) == win_digest
            assert not any(mac_downloads.iterdir()) and not any(win_downloads.iterdir())
            assert not mac.has(r"TRANSFER item ") and not win.has(r"TRANSFER phase=4 ")

            before = win.mark()
            win.send(f"shelfadd {win_source}")
            retained_entry, = shelf(re.escape(win_source.name), before)["entries"]
            win.wait("SHELF_ENABLED 1")
            mac_barrier = mac.mark()
            win_barrier = win.mark()
            win.send("shelfenabled off")
            win.wait("SHELF_ENABLED 0", after=win_barrier)
            mac.wait("SHELF peer=false", after=mac_barrier)
            win.send("shelfshow")
            win.send(f"shelfremove {retained_entry['id']}")
            win.send(f"shelfsend {retained_entry['id']}")
            mac.send("shelfshow")
            mac.send(f"shelfadd {mac_source}")
            mac.wait("SHELF shelfshow failed", after=mac_barrier)
            mac.wait("SHELF shelfadd failed", after=mac_barrier)
            win.send("shelfstatus")
            disabled = json.loads(win.wait("SHELF_STATUS ", after=win_barrier).split("SHELF_STATUS ", 1)[1])
            assert [item["id"] for item in disabled["entries"]] == [retained_entry["id"]]
            assert not mac.has(r"SHELF revealed|TRANSFER item .*phase=verified", after=mac_barrier)
            assert not win.has("SHELF_JSON .*" + re.escape(mac_source.name), after=win_barrier)
            regular = root / "regular-while-disabled.bin"
            regular_digest = random_file(regular, 61011)
            mac.send(f"sendfile {regular}")
            win.wait(r"TRANSFER phase=4 outgoing=0 bytes=0 ", after=win_barrier)
            assert not any(win_downloads.iterdir())
            win.send("accept-downloads")
            mac.wait(r"TRANSFER outgoing .*receipt\(.*complete", after=mac_barrier)
            win.wait(r"TRANSFER phase=7 outgoing=0 ", after=win_barrier)
            assert sha256_of(win_downloads / regular.name) == regular_digest
            (win_downloads / regular.name).unlink()
            win_barrier = win.mark()
            win.send("shelfenabled on")
            win.wait("SHELF_ENABLED 1", after=win_barrier)
            mac.wait("SHELF peer=true", after=mac_barrier)
            before = win.mark()
            win.send(f"shelfremove {retained_entry['id']}")
            shelf(r'"entries":\[\]', before)

            mac_barrier = mac.mark()
            win.send("shelflayout off")
            mac.wait("SHELF peer=false", after=mac_barrier)
            before = win.mark()
            win.send("shelfshow")
            win.send(f"shelfadd {win_source}")
            entry, = shelf(re.escape(win_source.name), before)["entries"]
            win.send(f"shelfsend {entry['id']}")
            mac.wait(r"TRANSFER item .*phase=verified")
            verify_received(win_source, mac_downloads / win_source.name, win_digest, folder=False)
            win_barrier = win.mark()
            extra, extra_digest = transfer_source(root, "second root", 1029, folder=True)
            mac.send(f"shelfstage {mac_source}")
            mac.send(f"shelfstage {extra}")
            mac.send("shelfsend")
            mac.wait("SHELF direct retained=2")
            win.wait(r"TRANSFER phase=4 outgoing=0 bytes=0 ", after=win_barrier)
            assert not any(win_downloads.iterdir()), "regular offer wrote to Downloads before confirmation"
            win.send("accept-downloads")
            mac.wait(r"TRANSFER outgoing .*receipt\(.*complete", after=mac_barrier)
            win.wait(r"TRANSFER phase=7 outgoing=0 ", after=win_barrier)
            assert sha256_of(win_downloads / mac_source.name) == mac_digest
            verify_received(extra, win_downloads / extra.name, extra_digest, folder=True)
            assert {item.name for item in win_downloads.iterdir()} == {mac_source.name, extra.name}
            assert not mac.has(r"SHELF (revealed|offered=|ready=)", after=mac_barrier)
            assert not win.has("SHELF_JSON .*" + re.escape(mac_source.name), after=win_barrier)
            win.send("shelfstatus")
            retained = json.loads(win.wait("SHELF_STATUS ", after=win_barrier).split("SHELF_STATUS ", 1)[1])
            assert [item["id"] for item in retained["entries"]] == [entry["id"]], retained
        finally:
            win.stop()
    finally:
        mac.stop()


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
        run_shared_shelf(root)
        run_transfer_mac_to_windows(root / "trees", folder=True)
        run_transfer_windows_to_mac(root / "trees", folder=True)
        run_mesh_input_scenario(root)
    except AssertionError as error:
        print(f"FAILED: {error}", file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(root, ignore_errors=True)
    print("PASS: Windows core interop (pairing, main, clipboard, input, favorites & lists sync, file transfer over transferLink, shared shelf)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
