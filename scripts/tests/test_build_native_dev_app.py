import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import uuid

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = ROOT / "interop/build-native-dev-app.py"


def load_module():
    spec = importlib.util.spec_from_file_location("build_native_dev_app", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    with mock.patch.object(sys, "path", [str(SCRIPT_PATH.parent), *sys.path]):
        spec.loader.exec_module(module)
    return module


class BuildNativeDevAppAutoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = load_module()

    def test_bundle_contains_project_and_dependency_licenses(self):
        with tempfile.TemporaryDirectory() as tmp:
            resources = Path(tmp)
            self.mod.copy_licenses(resources)
            expected = {
                "LICENSE": "LICENSE",
                "PRIVACY.md": "PRIVACY.md",
                "THIRD_PARTY_NOTICES.md": "THIRD_PARTY_NOTICES.md",
                "LICENSE-LUCIDE": "resources/icons/LICENSE",
                "LICENSE-OPUS": "third-party/opus/COPYING",
            }
            self.assertEqual({f.name for f in resources.iterdir()}, set(expected))
            for name, source in expected.items():
                with self.subTest(name=name):
                    self.assertEqual((resources / name).read_bytes(), (ROOT / source).read_bytes())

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

    def test_dev_bundle_metadata_uses_one_workspace_snapshot(self):
        with mock.patch.object(self.mod, "NATIVE_VERSION", "0.9.2"), \
             mock.patch.object(self.mod, "workspace_release_descriptor") as read_descriptor:
            for version, build, expected in (
                (None, None, ("0.9.2", "484")),
                ("1.2.3", "999", ("1.2.3", "999")),
            ):
                with self.subTest(version=version, build=build):
                    read_descriptor.reset_mock()
                    read_descriptor.return_value = {
                        "version": "0.9.1", "build_number": 484, "release_id": "id", "commit": "a" * 40,
                    }
                    short_version, bundle_version, descriptor = self.mod.development_bundle_metadata(version, build)
                    read_descriptor.assert_called_once_with()
                    self.assertEqual((short_version, bundle_version), expected)
                    self.assertEqual(descriptor["version"], short_version)
                    self.assertEqual(descriptor["build_number"], int(bundle_version))
                    self.assertEqual(descriptor["commit"], "a" * 40)
                    if build is None:
                        self.assertEqual(descriptor["release_id"], "id")
                    else:
                        self.assertIsInstance(uuid.UUID(descriptor["release_id"]), uuid.UUID)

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


def _git_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"):
        env.pop(key, None)
    return env


def _init_temp_git_repo(repo_dir: Path) -> str:
    env = _git_env()
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=repo_dir, check=True, env=env)
    (repo_dir / "README.md").write_text("deskfuse macos test\n", encoding="utf-8")
    subprocess.run(["git", "add", "README.md"], cwd=repo_dir, check=True, env=env)
    subprocess.run(
        [
            "git",
            "-c", "user.name=DeskFuse Test",
            "-c", "user.email=test@deskfuse.local",
            "-c", "commit.gpgsign=false",
            "commit",
            "-q",
            "-m", "initial commit",
        ],
        cwd=repo_dir,
        check=True,
        env=env,
    )
    return subprocess.check_output(
        ["git", "rev-parse", "HEAD"],
        cwd=repo_dir,
        text=True,
        env=env,
    ).strip().lower()


class BuildNativeDevAppReleaseMetadataTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = load_module()

    def test_prepare_lan_release_descriptor_respects_installed_app_floor_in_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_root = tmp_path / "repo"
            fake_root.mkdir()
            (fake_root / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )
            (fake_root / "dist/0.11.0-build558").mkdir(parents=True)

            ledger_dir = tmp_path / "DeskFuse-release"
            ledger_dir.mkdir()
            (ledger_dir / "native-lan-build-number").write_text("557\n", encoding="utf-8")
            (ledger_dir / "build-ledger").write_text("556\n558\n", encoding="utf-8")

            installed_app = tmp_path / "DeskFuse.app"
            (installed_app / "Contents/Resources").mkdir(parents=True)
            (installed_app / "Contents/Resources/release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 569, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )
            meta_tmp = tmp_path / "meta"
            meta_tmp.mkdir()

            with mock.patch.object(self.mod, "ROOT", fake_root), \
                 mock.patch.object(self.mod, "NATIVE_VERSION", "0.11.0"), \
                 mock.patch.object(self.mod, "ledger_root", return_value=ledger_dir), \
                 mock.patch.object(self.mod.build_metadata, "resolve_source_commit", return_value="c" * 40):
                first = self.mod.prepare_lan_release_descriptor(meta_tmp, installed_app=installed_app)
                second = self.mod.prepare_lan_release_descriptor(meta_tmp, installed_app=installed_app)

            self.assertEqual(first["build_number"], 570)
            self.assertEqual(first["commit"], "c" * 40)
            self.assertEqual(second["build_number"], 571)
            self.assertEqual((ledger_dir / "native-lan-build-number").read_text(encoding="utf-8").strip(), "571")

    def test_prepare_lan_release_descriptor_guards_prepare_script_against_installed_app_floor(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_root = tmp_path / "repo"
            (fake_root / "scripts").mkdir(parents=True)
            (fake_root / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )
            prepare_script = fake_root / "scripts/prepare-release.sh"
            prepare_script.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            prepare_script.chmod(0o755)

            ledger_dir = tmp_path / "DeskFuse-release"
            installed_app = tmp_path / "DeskFuse.app"
            (installed_app / "Contents/Resources").mkdir(parents=True)
            (installed_app / "Contents/Resources/release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 569, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )

            def write_script_descriptor(build_num: int):
                def _runner(cmd, **kwargs):
                    out_path = Path(cmd[cmd.index("--descriptor") + 1])
                    out_path.write_text(
                        json.dumps({"version": "0.11.0", "build_number": build_num, "release_id": str(uuid.uuid4())}),
                        encoding="utf-8",
                    )
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
                return _runner

            meta_tmp = tmp_path / "meta"
            meta_tmp.mkdir()
            with mock.patch.object(self.mod, "ROOT", fake_root), \
                 mock.patch.object(self.mod, "NATIVE_VERSION", "0.11.0"), \
                 mock.patch.object(self.mod, "ledger_root", return_value=ledger_dir), \
                 mock.patch.object(self.mod.build_metadata, "resolve_source_commit", return_value="d" * 40):
                # Script lags behind installed 569 -> bumped to 570
                with mock.patch.object(subprocess, "run", side_effect=write_script_descriptor(560)):
                    bumped = self.mod.prepare_lan_release_descriptor(meta_tmp, installed_app=installed_app)
                self.assertEqual(bumped["build_number"], 570)
                self.assertEqual(bumped["commit"], "d" * 40)

                # Script exceeds installed 569 -> preserved and stamped with commit
                with mock.patch.object(subprocess, "run", side_effect=write_script_descriptor(575)):
                    accepted = self.mod.prepare_lan_release_descriptor(meta_tmp, installed_app=installed_app)
                self.assertEqual(accepted["build_number"], 575)
                self.assertEqual(accepted["commit"], "d" * 40)

    def test_source_commit_clean_and_dirty_in_isolated_git_repo_and_written_to_release_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = tmp_path / "git-repo"
            repo.mkdir()
            _init_temp_git_repo(repo)
            (repo / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )
            env = _git_env()
            subprocess.run(["git", "add", "release.json"], cwd=repo, check=True, env=env)
            subprocess.run(
                [
                    "git",
                    "-c", "user.name=DeskFuse Test",
                    "-c", "user.email=test@deskfuse.local",
                    "-c", "commit.gpgsign=false",
                    "commit",
                    "-q",
                    "-m", "add release descriptor",
                ],
                cwd=repo,
                check=True,
                env=env,
            )
            sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True, env=env).strip().lower()

            ledger_dir = tmp_path / "DeskFuse-release"
            installed_app = tmp_path / "NoInstalled.app"
            meta_tmp = tmp_path / "meta"
            meta_tmp.mkdir()
            clean_res = tmp_path / "clean-resources"
            clean_res.mkdir()
            dirty_res = tmp_path / "dirty-resources"
            dirty_res.mkdir()

            with mock.patch.object(self.mod, "ROOT", repo), \
                 mock.patch.object(self.mod, "NATIVE_VERSION", "0.11.0"), \
                 mock.patch.object(self.mod, "ledger_root", return_value=ledger_dir):
                self.assertEqual(self.mod.build_metadata.resolve_source_commit(repo), sha)
                lan_desc = self.mod.prepare_lan_release_descriptor(meta_tmp, installed_app=installed_app)
                self.assertEqual(lan_desc["commit"], sha)

                self.mod.build_metadata.write_release_metadata(clean_res, lan_desc, "lan", repo_root=repo)
                written_clean = json.loads((clean_res / "release.json").read_text(encoding="utf-8"))
                self.assertEqual(written_clean["commit"], sha)
                self.assertEqual(written_clean["build_number"], 557)
                self.assertEqual((clean_res / "update-channel").read_text(encoding="utf-8"), "lan\n")

                # Dirty worktree appends -dirty
                (repo / "untracked.txt").write_text("dirty\n", encoding="utf-8")
                self.assertEqual(self.mod.build_metadata.resolve_source_commit(repo), f"{sha}-dirty")
                dev_desc = self.mod.workspace_release_descriptor()
                self.assertEqual(dev_desc["commit"], f"{sha}-dirty")

                # Bare descriptor (e.g. --release-descriptor) also receives commit when written
                bare = {"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}
                self.mod.build_metadata.write_release_metadata(dirty_res, bare, "development", repo_root=repo)
                written_dirty = json.loads((dirty_res / "release.json").read_text(encoding="utf-8"))
                self.assertEqual(written_dirty["commit"], f"{sha}-dirty")
                self.assertEqual((dirty_res / "update-channel").read_text(encoding="utf-8"), "development\n")

    def test_source_commit_fallback_outside_git_repo_or_git_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            non_git = Path(tmp) / "plain"
            non_git.mkdir()
            res_dir = Path(tmp) / "resources"
            res_dir.mkdir()

            with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": str(Path(tmp).resolve())}, clear=False):
                self.assertIsNone(self.mod.build_metadata.resolve_source_commit(non_git))
                bare = {"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}
                written = self.mod.build_metadata.write_release_metadata(res_dir, bare, "development", repo_root=non_git)

            self.assertNotIn("commit", written)
            payload = json.loads((res_dir / "release.json").read_text(encoding="utf-8"))
            self.assertEqual(set(payload.keys()), {"version", "build_number", "release_id"})

            with mock.patch.object(subprocess, "check_output", side_effect=FileNotFoundError("git missing")):
                self.assertIsNone(self.mod.build_metadata.resolve_source_commit(non_git))

    def test_verify_dmg_allows_optional_commit_field_in_bundled_release_json(self):
        verify_script = (ROOT / "scripts/verify-dmg.sh").read_text(encoding="utf-8")
        self.assertIn('allowed_fields = required_fields | {"commit"}', verify_script)
        self.assertIn('r"[0-9a-f]{40,64}(?:-dirty)?"', verify_script)


if __name__ == "__main__":
    unittest.main()
