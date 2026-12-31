#!/usr/bin/env python3
"""Render a build command as a live stage list with progress bars.

    build-tui.py --title "DeskFuse · macOS 开发版" -- <command> [args...]

The command announces stages with "==> 计划: A · B · C" and "==> A" lines.
Full output goes to artifacts/build.log; on failure its error lines are shown.
Without a capable terminal (pipe, CI, NO_COLOR, TERM=dumb) the command runs untouched.
"""
from __future__ import annotations

import os
import queue
import re
import shutil
import subprocess
import sys
import threading
import time
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOG_PATH = ROOT / "artifacts/build.log"

PLAN_PREFIX = "==> 计划: "
STAGE_PREFIX = "==> "
# swift build / ninja: "[12 / 40] Target"; ctest: " 12/40 Test #12: name".
STEP_RE = re.compile(r"^\s*\[\s*(\d+)\s*/\s*(\d+)\s*\]\s*(.*)$|^\s*(\d+)/(\d+) Test\s+#\d+:\s*(\S+)")
ERROR_RE = re.compile(r"\berror(?: [A-Z]+\d+)?:")  # swift/clang "error:", MSBuild "error CS1002:"
WARNING_RE = re.compile(r"\bwarning:")
RESULTS = (
    ("Built app", "应用"),
    ("Release:", "版本"),
    ("Distributable zip:", "安装包"),
    ("SHA-256:", "SHA-256"),
    ("Installed app:", "已安装"),
    ("Installed locally:", "已安装"),
    ("Launched app:", "已启动"),
    ("Launched:", "已启动"),
)


@dataclass
class Stage:
    name: str
    started: float | None = None
    finished: float | None = None
    done: int = 0
    total: int = 0
    detail: str = ""

    @property
    def fraction(self) -> float | None:
        return min(self.done / self.total, 1.0) if self.total else None


@dataclass
class BuildState:
    stages: list[Stage] = field(default_factory=list)
    current: int = -1
    warnings: int = 0
    errors: list[str] = field(default_factory=list)
    results: list[tuple[str, str]] = field(default_factory=list)
    tail: list[str] = field(default_factory=list)

    def feed(self, line: str, now: float) -> Stage | None:
        """Consume one output line. Returns the stage it just finished, if any."""
        self.tail = (self.tail + [line])[-40:]
        if line.startswith(PLAN_PREFIX):
            self.stages = [Stage(name.strip()) for name in line[len(PLAN_PREFIX):].split("·") if name.strip()]
            return None
        if line.startswith(STAGE_PREFIX):
            name = line[len(STAGE_PREFIX):].strip()
            finished = self.finish(now)
            index = next((i for i, s in enumerate(self.stages) if s.name == name and s.started is None), None)
            if index is None:  # an unplanned stage still shows up, after the planned ones it interrupts
                self.stages.insert(self.current + 1, Stage(name))
                index = self.current + 1
            self.current = index
            self.stages[index].started = now
            return finished
        stage = self.stages[self.current] if 0 <= self.current < len(self.stages) else None
        match = STEP_RE.match(line)
        if match and stage:
            done, total, detail = (match.group(1, 2, 3) if match.group(1) else match.group(4, 5, 6))
            # SwiftPM grows the denominator while planning; never let the bar run backwards.
            if stage.fraction is None or int(done) / int(total) >= stage.fraction or stage.done >= stage.total:
                stage.done, stage.total = int(done), int(total)
            if detail:
                stage.detail = detail.strip()
            return None
        if WARNING_RE.search(line):
            self.warnings += 1
        elif ERROR_RE.search(line):
            self.errors.append(line.strip())
        for prefix, label in RESULTS:
            if line.startswith(prefix):
                value = line.split(": ", 1)[-1] if prefix == "Built app" else line[len(prefix):].strip()
                value = re.sub(r"\b([0-9a-f]{8})[0-9a-f]{32}\b", r"\1", re.sub(r", id [\w-]+", "", value))
                self.results.append((label, value))
        return None

    def finish(self, now: float) -> Stage | None:
        if 0 <= self.current < len(self.stages) and self.stages[self.current].finished is None:
            self.stages[self.current].finished = now
            return self.stages[self.current]
        return None

    def overall(self) -> float:
        if not self.stages:
            return 0.0
        done = sum(1 for s in self.stages if s.finished is not None)
        stage = self.stages[self.current] if 0 <= self.current < len(self.stages) else None
        partial = (stage.fraction or 0.0) if stage and stage.finished is None else 0.0
        return min((done + partial) / len(self.stages), 1.0)


# ── terminal drawing ────────────────────────────────────────────────────────
GREEN, RED, YELLOW, CYAN, DIM, BOLD, RESET = "\x1b[32m", "\x1b[31m", "\x1b[33m", "\x1b[36m", "\x1b[2m", "\x1b[1m", "\x1b[0m"
SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def width(text: str) -> int:
    plain = ANSI_RE.sub("", text)
    return sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in plain)


def fit(text: str, limit: int) -> str:
    """Truncate visible text to `limit` columns so a line never wraps and breaks the redraw."""
    out, used, i = [], 0, 0
    while i < len(text):
        ansi = ANSI_RE.match(text, i)
        if ansi:
            out.append(ansi.group()); i = ansi.end(); continue
        cols = 2 if unicodedata.east_asian_width(text[i]) in "WF" else 1
        if used + cols > limit:
            out.append("…" if used < limit else ""); break
        out.append(text[i]); used += cols; i += 1
    return "".join(out) + RESET


def pad(text: str, cols: int) -> str:
    return text + " " * max(cols - width(text), 0)


def bar(fraction: float | None, cols: int, tick: int) -> str:
    if fraction is None:  # indeterminate: a sliding segment
        seg, span = 6, cols + 6
        pos = tick % span - 6
        return "".join(f"{CYAN}━{RESET}" if pos <= i < pos + seg else f"{DIM}━{RESET}" for i in range(cols))
    filled = int(fraction * cols)
    head = "╸" if filled < cols and fraction * cols - filled >= 0.5 else ""
    rest = cols - filled - len(head)
    return f"{CYAN}{'━' * filled}{head}{RESET}{DIM}{'━' * rest}{RESET}"


def clock(seconds: float) -> str:
    return f"{seconds:.1f}s" if seconds < 60 else f"{int(seconds // 60)}m{int(seconds % 60):02d}s"


class Screen:
    def __init__(self, title: str) -> None:
        self.title = title
        self.lines = 0
        self.name_cols = 0
        self.out = sys.stdout

    def write(self, text: str) -> None:
        self.out.write(text); self.out.flush()

    def clear(self, replacement: str = "") -> None:
        prefix = (f"\r\x1b[{self.lines - 1}A\x1b[J" if self.lines > 1 else "\r\x1b[J" if self.lines else "")
        self.write(prefix + replacement)
        self.lines = 0

    def draw(self, state: BuildState, started: float, tick: int) -> None:
        cols = shutil.get_terminal_size((100, 24)).columns
        now = time.monotonic()
        name_cols = self.name_cols = max((width(s.name) for s in state.stages), default=8) + 2
        rows = []
        for index, stage in enumerate(state.stages):
            if stage.finished is not None:
                continue  # finished stages are printed above, permanently
            if index == state.current:
                fraction = stage.fraction
                pct = f"{int(fraction * 100):3d}%" if fraction is not None else "    "
                bar_cols = max(min(cols - name_cols - 22, 32), 10)
                rows.append(f"  {CYAN}{SPINNER[tick % len(SPINNER)]}{RESET} {BOLD}{pad(stage.name, name_cols)}{RESET}"
                            f"{bar(fraction, bar_cols, tick)} {pct}  {DIM}{clock(now - (stage.started or now))}{RESET}")
                if stage.detail:
                    count = f"{stage.done}/{stage.total} · " if stage.total else ""
                    rows.append(f"    {DIM}└ {count}{stage.detail}{RESET}")
            else:
                rows.append(f"  {DIM}○ {stage.name}{RESET}")
        overall = state.overall()
        done = sum(1 for s in state.stages if s.finished is not None)
        total = len(state.stages) or "?"
        rows.append("")
        rows.append(f"  {DIM}总进度{RESET} {bar(overall, max(min(cols - 34, 40), 10), tick)} "
                    f"{int(overall * 100):3d}%  {DIM}{done}/{total} 步 · {clock(now - started)}{RESET}")
        self.clear("\n".join(fit(row, cols - 1) for row in rows))
        self.lines = len(rows)

    def stage_done(self, stage: Stage) -> None:
        cols = shutil.get_terminal_size((100, 24)).columns
        elapsed = (stage.finished or 0) - (stage.started or 0)
        self.clear(fit(f"  {GREEN}✓{RESET} {pad(stage.name, self.name_cols)}{DIM}{clock(elapsed)}{RESET}", cols - 1) + "\n")


def run(title: str, command: list[str]) -> int:
    LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, PYTHONUNBUFFERED="1", PYTHONIOENCODING="utf-8")
    state, screen = BuildState(), Screen(title)
    started = time.monotonic()
    lines: queue.Queue[str | None] = queue.Queue()
    screen.write(f"\x1b[?25l\n  {BOLD}{title}{RESET}\n\n")
    with LOG_PATH.open("w", encoding="utf-8") as log:
        child = subprocess.Popen(command, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

        def pump() -> None:
            assert child.stdout is not None
            for raw in child.stdout:
                lines.put(raw.decode("utf-8", errors="replace").rstrip("\r\n"))
            lines.put(None)

        threading.Thread(target=pump, daemon=True).start()
        tick, eof = 0, False
        try:
            while not eof:
                deadline = time.monotonic() + 0.08
                while time.monotonic() < deadline:
                    try:
                        line = lines.get(timeout=max(deadline - time.monotonic(), 0.001))
                    except queue.Empty:
                        break
                    if line is None:
                        eof = True; break
                    log.write(line + "\n")
                    finished = state.feed(line, time.monotonic())
                    if finished:
                        screen.stage_done(finished)
                screen.draw(state, started, tick); tick += 1
            code = child.wait()
        except KeyboardInterrupt:
            child.wait()
            screen.clear()
            screen.write(f"  {YELLOW}■ 已取消{RESET}  {DIM}日志 {LOG_PATH.relative_to(ROOT)}{RESET}\n\x1b[?25h")
            return 130
        log.flush()

    elapsed = clock(time.monotonic() - started)
    last = state.finish(time.monotonic()) if code == 0 else None
    if last:
        screen.stage_done(last)
    screen.clear()
    cols = shutil.get_terminal_size((100, 24)).columns
    report = []
    if code == 0:
        report.append(f"\n  {GREEN}{BOLD}✔ 构建完成{RESET}  {DIM}用时 {elapsed}{RESET}")
        for label, value in state.results:
            report.append(f"    {DIM}{pad(label, 8)}{RESET}{value}")
        if state.warnings:
            report.append(f"    {YELLOW}{pad('警告', 8)}{state.warnings} 条{RESET}")
    else:
        stage = state.stages[state.current].name if 0 <= state.current < len(state.stages) else "构建"
        report.append(f"  {RED}✗ {stage} 失败{RESET}  {DIM}退出码 {code} · 用时 {elapsed}{RESET}\n")
        shown = list(dict.fromkeys(state.errors))[:20] or state.tail[-25:]
        report.extend(f"    {RED if state.errors else DIM}{line}{RESET}" for line in shown)
    report.append(f"    {DIM}{pad('日志', 8)}{LOG_PATH.relative_to(ROOT)}{RESET}\n")
    screen.write("\n".join(fit(row, cols - 1) if code == 0 else row + RESET for row in report) + "\n\x1b[?25h")
    return code


def capable_terminal() -> bool:
    if not sys.stdout.isatty() or os.environ.get("NO_COLOR") or os.environ.get("CI") or os.environ.get("TERM") == "dumb":
        return False
    if os.name == "nt":
        os.system("")  # turns on VT escape processing in the Windows console
    return True


def main(argv: list[str]) -> int:
    title = "DeskFuse 构建"
    if argv[:1] == ["--title"]:
        title, argv = argv[1], argv[2:]
    if argv[:1] == ["--"]:
        argv = argv[1:]
    if not argv:
        print(__doc__, file=sys.stderr); return 2
    if not capable_terminal():
        return subprocess.call(argv, cwd=ROOT)
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    return run(title, argv)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
