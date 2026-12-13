#!/usr/bin/env python3
"""Run after swift build on a macOS desktop with cua-driver and Accessibility access.

Check actual SwiftUI disclosure frames from outside the process. The preview uses
temporary preferences and a private pasteboard. Never target the installed app.
"""
import json
from pathlib import Path
import subprocess
import time

APP = Path(__file__).resolve().parents[1] / ".build/debug/DeskFuseNativeApp"


def check(preview):
    session = f"settings-disclosure-{preview.pid}"

    def call(tool, **args):
        response = subprocess.check_output(
            ["cua-driver", tool, json.dumps(dict(session=session, **args))], timeout=10
        )
        return json.loads(response)

    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and preview.poll() is None:
            windows = call("list_windows", pid=preview.pid)["windows"]
            window = next((w for w in windows if w["title"] == "DeskFuse" and w["is_on_screen"]), None)
            if window:
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("Preview window did not open")
        target = dict(pid=preview.pid, window_id=window["window_id"])

        def find(title, role):
            state = call("get_window_state", **target, query=title, include_screenshot=False, tree_format="elements")
            matches = [e for e in state["elements"] if e["role"] == role and e.get("label", "").startswith(title)]
            if len(matches) != 1:
                raise AssertionError(f"Expected one {role} for {title}, got {len(matches)}")
            return matches[0]

        def press(element):
            step = dict(tool="click", args=dict(element_token=element["element_token"]))
            result = call("run_steps", **target, steps=[step], observe=dict(include_screenshot=False))
            if not result["ok"]:
                raise AssertionError(result["steps"])
            # Include the interval after the first animation, when a delayed scroll could kick in.
            time.sleep(0.65)

        time.sleep(0.6)
        for title in ("剪贴板历史", "功能管理", "故障排查与维护"):
            if title == "故障排查与维护":
                press(find("关于", "AXButton"))
            row = find(title, "AXDisclosureTriangle")
            original = row["frame"]
            if row["value"] != "0" or original["h"] < 28:
                raise AssertionError(f"Invalid initial disclosure state for {title}")
            for expected in ("1", "0"):
                press(row)
                row = find(title, "AXDisclosureTriangle")
                if row["value"] != expected or row["frame"] != original:
                    raise AssertionError(f"{title}: expected state {expected} at {original}, got {row}")
            print(f"{title}: collapsed -> expanded -> collapsed, stable at {original}")
    finally:
        call("end_session")


if __name__ == "__main__":
    with subprocess.Popen([APP, "--ui-preview", "-df.native.lastPage", "settings"]) as process:
        try:
            check(process)
        finally:
            process.terminate()
