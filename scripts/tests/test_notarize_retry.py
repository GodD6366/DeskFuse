import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/notarize-macos.sh"

FAKE_XCRUN = """#!/usr/bin/env bash
set -u
state="$STATE_DIR"
if [[ "${1:-}" == "notarytool" && "${2:-}" == "submit" ]]; then
  count=$(cat "$state/submits" 2>/dev/null || echo 0)
  count=$((count + 1))
  printf '%s' "$count" > "$state/submits"
  mode=$(cat "$state/mode")
  case "$mode" in
    flaky)
      if [[ $count -lt 3 ]]; then
        printf 'Conducting pre-submission checks for DeskFuse-arm64.dmg\\n'
        printf 'Error: HTTPClientError.connectTimeout\\n'
        exit 1
      fi
      printf 'Successfully uploaded file\\n'
      exit 0
      ;;
    rejected)
      printf 'Error: The binary is not signed with a valid Developer ID certificate.\\n'
      exit 1
      ;;
    offline)
      printf 'Error: HTTPClientError.connectTimeout\\n'
      exit 1
      ;;
  esac
fi
if [[ "${1:-}" == "notarytool" && "${2:-}" == "history" ]]; then
  printf 'HISTORY %s\\n' "$*"
  exit 0
fi
exit 0
"""


@unittest.skipUnless(sys.platform == "darwin", "notarization only runs on macOS")
class NotarizeRetryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.dmg = self.root / "DeskFuse-arm64.dmg"
        self.dmg.write_bytes(b"dmg")

        xcrun = self.bin / "xcrun"
        xcrun.write_text(FAKE_XCRUN, encoding="utf-8")
        xcrun.chmod(0o755)
        # The real backoff sleeps for tens of seconds; the test only checks control flow.
        sleep = self.bin / "sleep"
        sleep.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        sleep.chmod(0o755)

    def run_script(self, mode):
        (self.state / "mode").write_text(mode, encoding="utf-8")
        env = os.environ.copy()
        env.update(
            {
                "PATH": f"{self.bin}:{env['PATH']}",
                "STATE_DIR": str(self.state),
                "APPLE_ID": "release@example.com",
                "APPLE_APP_SPECIFIC_PASSWORD": "secret",
                "APPLE_TEAM_ID": "TEAM123456",
            }
        )
        return subprocess.run(
            ["bash", str(SCRIPT), str(self.dmg)],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )

    def submits(self):
        return int((self.state / "submits").read_text() or 0)

    def test_transient_failure_is_retried_until_success(self):
        result = self.run_script("flaky")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.submits(), 3)
        self.assertIn("stapled", result.stdout)

    def test_rejected_binary_fails_without_retry(self):
        result = self.run_script("rejected")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.submits(), 1)
        self.assertIn("notarytool submit failed", result.stderr)

    def test_persistent_network_failure_stops_after_three_attempts(self):
        result = self.run_script("offline")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.submits(), 3)
        self.assertIn("notarytool submit failed", result.stderr)

    def test_history_diagnostic_uses_supported_options(self):
        result = self.run_script("rejected")
        self.assertIn("HISTORY ", result.stderr)
        self.assertNotIn("--limit", result.stderr)


if __name__ == "__main__":
    unittest.main()
