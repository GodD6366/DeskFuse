import importlib.util
from pathlib import Path
import signal
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = ROOT / "interop/build-native-dev-app.py"


def load_module():
    spec = importlib.util.spec_from_file_location("build_native_dev_app", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class BuildNativeDevAppAutoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = load_module()

    def test_bundle_running_processes_matches_main_and_helpers_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "DeskFuse.app"
            (bundle / "Contents/MacOS").mkdir(parents=True)
            other = Path(tmp) / "OtherDeskFuse.app"
            resolved = bundle.resolve()
            ps_output = "\n".join([
                f" 101 {resolved}/Contents/MacOS/deskfuse-app --flag",
                f" 102 {resolved}/Contents/Helpers/DeskFuseOCRWorker",
                f" 103 {other}/Contents/MacOS/deskfuse-app",
                " 104 /usr/bin/python3 interop/build-native-dev-app.py --lan --auto",
            ])
            with mock.patch.object(subprocess, "check_output", return_value=ps_output):
                matches = self.mod.bundle_running_processes(bundle)
            self.assertEqual(
                matches,
                [
                    (101, f"{resolved}/Contents/MacOS/deskfuse-app --flag"),
                    (102, f"{resolved}/Contents/Helpers/DeskFuseOCRWorker"),
                ],
            )

    def test_stop_running_bundle_sends_sigterm_and_waits_for_exit(self):
        bundle = Path("/Applications/DeskFuse.app")
        polls = [
            [(201, "/Applications/DeskFuse.app/Contents/MacOS/deskfuse-app")],
            [(201, "/Applications/DeskFuse.app/Contents/MacOS/deskfuse-app")],
            [],
        ]
        with mock.patch.object(self.mod, "bundle_running_processes", side_effect=polls), \
             mock.patch("os.kill") as kill_mock, \
             mock.patch("time.sleep") as sleep_mock:
            stopped = self.mod.stop_running_bundle(bundle, timeout_sec=5.0, poll_interval_sec=0.01)
        self.assertTrue(stopped)
        kill_mock.assert_called_once_with(201, signal.SIGTERM)
        sleep_mock.assert_called_once_with(0.01)

    def test_stop_running_bundle_returns_false_when_not_running(self):
        bundle = Path("/Applications/DeskFuse.app")
        with mock.patch.object(self.mod, "bundle_running_processes", return_value=[]), \
             mock.patch("os.kill") as kill_mock:
            stopped = self.mod.stop_running_bundle(bundle)
        self.assertFalse(stopped)
        kill_mock.assert_not_called()

    def test_stop_running_bundle_raises_when_process_does_not_exit(self):
        bundle = Path("/Applications/DeskFuse.app")
        stuck = [(301, "/Applications/DeskFuse.app/Contents/MacOS/deskfuse-app")]
        with mock.patch.object(self.mod, "bundle_running_processes", return_value=stuck), \
             mock.patch("os.kill"), \
             mock.patch("time.sleep"), \
             mock.patch("time.monotonic", side_effect=[0.0, 1.0, 2.0]):
            with self.assertRaises(SystemExit) as ctx:
                self.mod.stop_running_bundle(bundle, timeout_sec=1.0, poll_interval_sec=0.01)
        self.assertIn("keeping /Applications/DeskFuse.app unchanged", str(ctx.exception))

    def test_launch_app_bundle_retries_on_proc_not_found(self):
        bundle = Path("/Applications/DeskFuse.app")
        responses = [
            subprocess.CompletedProcess(
                ["open", "-n", str(bundle)],
                1,
                stdout="",
                stderr="_LSOpenURLsWithCompletionHandler() failed with error -600.",
            ),
            subprocess.CompletedProcess(["open", str(bundle)], 0, stdout="", stderr=""),
        ]
        with mock.patch.object(subprocess, "run", side_effect=responses) as run_mock, \
             mock.patch("time.sleep") as sleep_mock:
            self.mod.launch_app_bundle(bundle)
        self.assertEqual(
            [call.args[0] for call in run_mock.call_args_list],
            [["open", "-n", str(bundle)], ["open", str(bundle)]],
        )
        sleep_mock.assert_called_once_with(1)

    def test_launch_app_bundle_does_not_retry_other_errors(self):
        bundle = Path("/Applications/DeskFuse.app")
        failure = subprocess.CompletedProcess(
            ["open", "-n", str(bundle)],
            7,
            stdout="",
            stderr="launch failed: error -10810",
        )
        with mock.patch.object(subprocess, "run", return_value=failure) as run_mock, \
             mock.patch("time.sleep") as sleep_mock:
            with self.assertRaises(SystemExit) as ctx:
                self.mod.launch_app_bundle(bundle)
        self.assertEqual(run_mock.call_count, 1)
        sleep_mock.assert_not_called()
        self.assertIn("-10810", str(ctx.exception))

    def test_dev_bundle_versions_align_with_workspace_version_and_release_descriptor(self):
        with mock.patch.object(self.mod, "NATIVE_VERSION", "0.9.2"), \
             mock.patch.object(self.mod, "workspace_release_descriptor", return_value={"version": "0.9.2", "build_number": 484, "release_id": "id"}):
            self.assertEqual(self.mod.resolve_dev_bundle_versions(), ("0.9.2", "484"))
            self.assertEqual(self.mod.resolve_dev_bundle_versions("1.2.3", "999"), ("1.2.3", "999"))

    def test_default_zip_name_and_path_include_build_number(self):
        self.assertEqual(
            self.mod.default_zip_name("0.9.2", "485", "arm64"),
            "DeskFuse-0.9.2-build485-arm64.zip",
        )
        self.assertEqual(
            self.mod.default_zip_path("0.9.2", "485", "arm64", root=Path("/tmp/df")),
            Path("/tmp/df/dist/0.9.2-build485/DeskFuse-0.9.2-build485-arm64.zip"),
        )

    def test_no_install_prevents_overwriting_applications_even_with_production_auto(self):
        self.assertTrue(
            self.mod.should_install_to_applications(
                install=False, no_install=False, auto_replace=True, is_production=True
            )
        )
        self.assertFalse(
            self.mod.should_install_to_applications(
                install=False, no_install=True, auto_replace=True, is_production=True
            )
        )

    def test_help_advertises_auto_flag(self):
        result = subprocess.run(
            ["python3", str(SCRIPT_PATH), "--help"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("--auto", result.stdout)
        self.assertIn("--no-install", result.stdout)


if __name__ == "__main__":
    unittest.main()
