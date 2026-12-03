#!/usr/bin/env python3
"""End-to-end protocol check for the Windows client core.

Runs the portable C++ engine against the real Swift DeskFuseCore peer on this
Mac. It does not exercise Win32 clipboard/input or Windows TLS; those are
covered by the native Windows build. Both scenarios use isolated data
directories and loopback only.
"""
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
    print("[1/2] Mac controls Windows target + clipboard both ways")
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
            devhost.wait(r"已应用到本机剪贴板: public\.utf8-plain-text\(14\)")
            remote = (win_dir / "remote-clipboard.txt").read_text()
            assert remote == "hello from mac", remote
            harness.wait(r"INPUT grant")
            harness.wait(r"INPUT sent leave")
            (win_dir / "clipboard.txt").write_text("clipboard from windows")
            harness.wait(r"CLIPBOARD offer from peer formats=public\.utf8-plain-text:22")
            harness.wait(r"CLIPBOARD inline text=clipboard from windows")
            log = (win_dir / "input.log").read_text()
            assert "kind=keyDown" in log and "usage=4" in log, log
            assert "kind=keyUp" in log and "usage=4" in log, log
            assert "releaseAll" in log, log
            devhost.wait(r"已发送剪贴板: public\.utf8-plain-text\(22\)")
        finally:
            devhost.stop()
    finally:
        harness.stop()


def run_controller_scenario(root):
    print("[2/2] Windows controls Mac target")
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
            devhost.wait(r"已开始控制 Mac")
            harness.wait(r"INPUT enter")
            devhost.write_stdin(["move 100 50", "key 4 down", "key 4 up", "scroll 0 1", "emergency"])
            harness.wait(r"INPUT motion .*dx=100\.0 dy=50\.0")
            harness.wait(r"INPUT transition .*usage: 4")
            harness.wait(r"INPUT transition .*discreteScroll")
            harness.wait(r"INPUT leave")
            devhost.wait(r"已停止控制 Mac")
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
    except AssertionError as error:
        print(f"FAILED: {error}", file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(root, ignore_errors=True)
    print("PASS: Windows core interop (pairing, main, clipboard, input target/controller)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
