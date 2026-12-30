import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import uuid
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = ROOT / "interop/build-windows-native-app.py"


def load_module():
    spec = importlib.util.spec_from_file_location("build_windows_native_app", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    with mock.patch.object(sys, "path", [str(SCRIPT_PATH.parent), *sys.path]):
        spec.loader.exec_module(module)
    return module


def git_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"):
        env.pop(key, None)
    return env


def init_temp_git_repo(repo_dir: Path) -> str:
    env = git_env()
    subprocess.run(
        ["git", "init", "-q", "-b", "main"],
        cwd=repo_dir,
        check=True,
        env=env,
    )
    (repo_dir / "README.md").write_text("deskfuse test\n", encoding="utf-8")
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


class BuildWindowsNativeAppTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = load_module()

    def test_installed_build_number_handles_missing_corrupt_and_bom_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            install_dir = Path(tmp) / "DeskFuse"
            install_dir.mkdir()
            self.assertEqual(self.mod.installed_build_number(install_dir), 0)

            release_path = install_dir / "release.json"
            for content in ("not-json", "[]", json.dumps({"build_number": True}), json.dumps({"build_number": -3})):
                release_path.write_text(content, encoding="utf-8")
                self.assertEqual(self.mod.installed_build_number(install_dir), 0)

            release_path.write_text(
                json.dumps({"version": "0.11.0", "build_number": 569, "release_id": str(uuid.uuid4())}),
                encoding="utf-8-sig",
            )
            self.assertEqual(self.mod.installed_build_number(install_dir), 569)

    def test_prepare_lan_release_descriptor_respects_default_installed_release_floor(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_root = tmp_path / "repo"
            fake_root.mkdir()
            (fake_root / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )
            (fake_root / "dist/0.11.0-build558").mkdir(parents=True)

            local_app_data = tmp_path / "LocalAppData"
            ledger_dir = local_app_data / "DeskFuse-release"
            ledger_dir.mkdir(parents=True)
            (ledger_dir / "native-lan-build-number").write_text("557\n", encoding="utf-8")
            (ledger_dir / "build-ledger").write_text("556\n558\n", encoding="utf-8")

            installed_dir = local_app_data / "Programs/DeskFuse"
            installed_dir.mkdir(parents=True)
            (installed_dir / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 569, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )

            with mock.patch.object(self.mod, "ROOT", fake_root), \
                 mock.patch.object(self.mod, "NATIVE_VERSION", "0.11.0"), \
                 mock.patch.dict(os.environ, {"LOCALAPPDATA": str(local_app_data)}, clear=False), \
                 mock.patch.object(self.mod.build_metadata, "resolve_source_commit", return_value="a" * 40):
                first = self.mod.prepare_lan_release_descriptor()
                second = self.mod.prepare_lan_release_descriptor()

            self.assertEqual(first["version"], "0.11.0")
            self.assertEqual(first["build_number"], 570)
            self.assertGreater(int(first["build_number"]), 569)
            self.assertTrue(uuid.UUID(str(first["release_id"])).int)
            self.assertEqual(first["commit"], "a" * 40)

            self.assertEqual(second["build_number"], 571)
            self.assertNotEqual(first["release_id"], second["release_id"])
            self.assertEqual((ledger_dir / "native-lan-build-number").read_text(encoding="utf-8").strip(), "571")
            self.assertEqual(
                (ledger_dir / "build-ledger").read_text(encoding="utf-8").splitlines()[-2:],
                ["570", "571"],
            )

    def test_prepare_lan_release_descriptor_respects_custom_install_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_root = tmp_path / "repo"
            fake_root.mkdir()
            (fake_root / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )

            local_app_data = tmp_path / "LocalAppData"
            default_installed = local_app_data / "Programs/DeskFuse"
            default_installed.mkdir(parents=True)
            (default_installed / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 569, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )

            custom_installed = tmp_path / "CustomInstall"
            custom_installed.mkdir()
            (custom_installed / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 580, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )

            with mock.patch.object(self.mod, "ROOT", fake_root), \
                 mock.patch.object(self.mod, "NATIVE_VERSION", "0.11.0"), \
                 mock.patch.dict(os.environ, {"LOCALAPPDATA": str(local_app_data)}, clear=False), \
                 mock.patch.object(self.mod.build_metadata, "resolve_source_commit", return_value="b" * 40):
                desc = self.mod.prepare_lan_release_descriptor(install_dir=custom_installed)

            self.assertEqual(desc["build_number"], 581)

    def test_source_commit_clean_and_dirty_in_isolated_git_repo_and_written_to_release_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = tmp_path / "git-repo"
            repo.mkdir()
            sha = init_temp_git_repo(repo)
            self.assertRegex(sha, r"^[0-9a-f]{40}$")

            (repo / "release.json").write_text(
                json.dumps({"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}),
                encoding="utf-8",
            )
            env = git_env()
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

            local_app_data = tmp_path / "LocalAppData"
            clean_stage = tmp_path / "stage-clean"
            clean_stage.mkdir()
            dirty_stage = tmp_path / "stage-dirty"
            dirty_stage.mkdir()

            with mock.patch.object(self.mod, "ROOT", repo), \
                 mock.patch.object(self.mod, "NATIVE_VERSION", "0.11.0"), \
                 mock.patch.dict(os.environ, {"LOCALAPPDATA": str(local_app_data)}, clear=False):
                # Clean repository returns plain <sha>
                self.assertEqual(self.mod.build_metadata.resolve_source_commit(repo), sha)
                dev_desc = self.mod.workspace_release_descriptor()
                self.assertEqual(dev_desc["commit"], sha)
                lan_desc = self.mod.prepare_lan_release_descriptor()
                self.assertEqual(lan_desc["commit"], sha)

                self.mod.build_metadata.write_release_metadata(clean_stage, lan_desc, "lan", repo_root=repo)
                written_clean = json.loads((clean_stage / "release.json").read_text(encoding="utf-8"))
                self.assertEqual(written_clean["commit"], sha)
                self.assertEqual(written_clean["build_number"], 557)
                self.assertEqual((clean_stage / "update-channel").read_text(encoding="utf-8"), "lan\n")

                # Dirty repository appends -dirty
                (repo / "README.md").write_text("modified\n", encoding="utf-8")
                self.assertEqual(self.mod.build_metadata.resolve_source_commit(repo), f"{sha}-dirty")
                dirty_dev_desc = self.mod.workspace_release_descriptor()
                self.assertEqual(dirty_dev_desc["commit"], f"{sha}-dirty")

                # Also verify write_release_metadata injects commit if caller passes a bare descriptor
                bare_descriptor = {
                    "version": "0.11.0",
                    "build_number": 556,
                    "release_id": str(uuid.uuid4()),
                }
                self.mod.build_metadata.write_release_metadata(dirty_stage, bare_descriptor, "development", repo_root=repo)
                written_dirty = json.loads((dirty_stage / "release.json").read_text(encoding="utf-8"))
                self.assertEqual(written_dirty["commit"], f"{sha}-dirty")
                self.assertEqual((dirty_stage / "update-channel").read_text(encoding="utf-8"), "development\n")

    def test_source_commit_fallback_outside_git_repo_or_git_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            non_git = Path(tmp) / "plain"
            non_git.mkdir()
            stage = Path(tmp) / "stage"
            stage.mkdir()

            with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": str(Path(tmp).resolve())}, clear=False):
                self.assertIsNone(self.mod.build_metadata.resolve_source_commit(non_git))
                bare = {"version": "0.11.0", "build_number": 556, "release_id": str(uuid.uuid4())}
                written_desc = self.mod.build_metadata.write_release_metadata(stage, bare, "development", repo_root=non_git)

            self.assertNotIn("commit", written_desc)
            payload = json.loads((stage / "release.json").read_text(encoding="utf-8"))
            self.assertEqual(set(payload.keys()), {"version", "build_number", "release_id"})

            with mock.patch.object(subprocess, "check_output", side_effect=FileNotFoundError("git missing")):
                self.assertIsNone(self.mod.build_metadata.resolve_source_commit(non_git))

    def test_dotnet_publish_ships_root_licenses_for_nsis_and_local_builds(self):
        project = ROOT / "native/windows/ui/DeskFuse.Windows.csproj"
        items = ET.parse(project).findall(".//None[@CopyToPublishDirectory]")
        published = {item.get("Link"): item for item in items}
        for legacy in ("LICENSE-APACHE", "LICENSE-MIT"):
            self.assertNotIn(legacy, published)
        for target, source in ((r"licenses\Lucide.txt", "resources/icons/LICENSE"),
                               (r"licenses\Apache-2.0.txt", "resources/licenses/Apache-2.0.txt")):
            include = published[target].attrib["Include"].replace("\\", "/")
            self.assertTrue((project.parent / include).samefile(ROOT / source))
        for name in ("LICENSE", "PRIVACY.md", "THIRD_PARTY_NOTICES.md"):
            with self.subTest(name=name):
                item = published[name]
                self.assertIn(item.get("CopyToPublishDirectory"), ("PreserveNewest", "Always"))
                source = project.parent / item.attrib["Include"].replace("\\", "/")
                self.assertTrue(source.samefile(ROOT / name))

    def test_legacy_win32_shell_chain_removed_and_guardrails_present(self):
        windows_root = ROOT / "native/windows"
        self.assertFalse((windows_root / "src/app/win32_main.cpp").exists())
        self.assertFalse((windows_root / "scripts/build-windows.sh").exists())

        core_script = windows_root / "scripts/build-native-core.sh"
        self.assertTrue(core_script.is_file())
        self.assertTrue(os.access(core_script, os.X_OK))
        self.assertTrue((windows_root / "AGENTS.md").is_file())

        cmake_text = (windows_root / "CMakeLists.txt").read_text(encoding="utf-8")
        self.assertNotIn("add_executable(DeskFuseWin", cmake_text)
        self.assertNotIn("win32_main.cpp", cmake_text)

        csproj_text = (windows_root / "ui/DeskFuse.Windows.csproj").read_text(encoding="utf-8")
        self.assertNotIn("windows-native-build", csproj_text)

        release_workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("native/windows/scripts/build-native-core.sh", release_workflow)
        self.assertNotIn("native/windows/scripts/build-windows.sh", release_workflow)


if __name__ == "__main__":
    unittest.main()
