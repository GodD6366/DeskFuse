from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


HELPER = r"""
set -euo pipefail
codesign() { printf '%s\n' "$*"; }
SIGNING_KIND=ad-hoc
CODESIGN_IDENTITY=-
source "$1"
deskfuse_codesign /tmp/helper
deskfuse_codesign --identifier com.example.helper /tmp/input
SIGNING_KIND=developer-id
CODESIGN_IDENTITY=ABC
deskfuse_codesign /tmp/app
"""


PREFLIGHT_FAILURE = r"""
set -euo pipefail
codesign() { echo "$1: errSecInternalComponent" >&2; return 1; }
ioreg() { printf 'no lock marker here\n'; return 0; }
security() { echo "security: SecKeychainCopySettings: User interaction is not allowed."; return 36; }
SIGNING_KIND=apple-development
CODESIGN_IDENTITY=ABC
source "$1"
if deskfuse_verify_signing_access; then echo unexpected-success; exit 1; fi
echo preflight-failed
"""

PREFLIGHT_SCREEN_LOCKED = r"""
set -euo pipefail
codesign() { echo "$1: errSecInternalComponent" >&2; return 1; }
ioreg() { printf '<key>CGSSessionScreenIsLocked</key>\n\t\t<true/>\n'; return 0; }
security() { echo "security: SecKeychainCopySettings: User interaction is not allowed."; return 36; }
SIGNING_KIND=apple-development
CODESIGN_IDENTITY=ABC
source "$1"
deskfuse_verify_signing_access
echo unexpected-success
"""

PREFLIGHT_SUCCESS = r"""
set -euo pipefail
codesign() { return 0; }
SIGNING_KIND=apple-development
CODESIGN_IDENTITY=ABC
source "$1"
deskfuse_verify_signing_access
echo preflight-ok
"""


class MacosCodesignTests(unittest.TestCase):
    def test_empty_extra_flags_do_not_trip_nounset(self):
        result = subprocess.run(
            ["bash", "-c", HELPER, "macos-codesign-test", str(ROOT / "scripts/macos-codesign.sh")],
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "--force --strict --timestamp=none --sign - /tmp/helper",
                "--force --strict --timestamp=none --identifier com.example.helper --sign - /tmp/input",
                "--force --strict --timestamp --options runtime --sign ABC /tmp/app",
            ],
        )

    def test_signing_preflight_names_keychain_cause(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                ["bash", "-c", PREFLIGHT_FAILURE, "macos-codesign-test", str(ROOT / "scripts/macos-codesign.sh")],
                capture_output=True,
                text=True,
                env={**os.environ, "TMPDIR": tmp},
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["preflight-failed"])
            self.assertIn("errSecInternalComponent", result.stderr)
            self.assertIn("login keychain is locked", result.stderr)
            self.assertEqual([p.name for p in Path(tmp).iterdir()], [])

    def test_signing_preflight_names_screen_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                ["bash", "-c", PREFLIGHT_SCREEN_LOCKED, "macos-codesign-test", str(ROOT / "scripts/macos-codesign.sh")],
                capture_output=True,
                text=True,
                env={**os.environ, "TMPDIR": tmp},
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("screen-locked", result.stderr)
            self.assertEqual([p.name for p in Path(tmp).iterdir()], [])

    def test_signing_preflight_passes_when_codesign_works(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                ["bash", "-c", PREFLIGHT_SUCCESS, "macos-codesign-test", str(ROOT / "scripts/macos-codesign.sh")],
                capture_output=True,
                text=True,
                env={**os.environ, "TMPDIR": tmp},
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["preflight-ok"])
            self.assertEqual([p.name for p in Path(tmp).iterdir()], [])


if __name__ == "__main__":
    unittest.main()
