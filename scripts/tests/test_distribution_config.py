import json
from pathlib import Path
import re
import runpy
import tempfile
import unittest

MODULE = runpy.run_path(str(Path(__file__).parents[1] / "distribution-config.py"))


class DistributionConfigTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.directory = self.root / "config"
        self.directory.mkdir()
        self.product = {"schema_version": 1, "active_distribution": "active.json"}
        self.active = {
            "schema_version": 1,
            "source_repository": "owner/DeskFuse",
            "release_repository": "owner/deskfuse-release",
            "release_feed_url": "https://deskfuse.example/api/releases.json",
            "homebrew_tap": "owner/deskfuse",
            "app_bundle": "DeskFuse.app",
            "cask_token": "deskfuse",
            "assets": {"arm64": "DeskFuse-arm64.dmg", "x86_64": "DeskFuse-x86_64.dmg", "windows_x64": "DeskFuse-windows-x64-setup.exe"},
        }

    def load(self):
        (self.directory / "deskfuse.json").write_text(json.dumps(self.product))
        (self.directory / "active.json").write_text(json.dumps(self.active))
        return MODULE["load"](self.root)

    def test_self_hosted_macos_jobs_match_distribution(self):
        root = Path(__file__).resolve().parents[2]
        runner = MODULE["load"](root)["macos_runner"]
        expected = ["self-hosted", "macOS", "ARM64", "deskfuse-macos", "xcode-27"]
        self.assertEqual(runner, expected)
        runs_on = f"[{', '.join(runner)}]"
        actionlint = (root / ".github/actionlint.yaml").read_text()
        for label in expected:
            self.assertIn(f"    - {label}\n", actionlint)
        for workflow, jobs in (("ci", ["macos", "windows-native"]), ("release", ["macos-arm64", "macos-x86_64", "windows-core"])):
            text = (root / ".github/workflows" / f"{workflow}.yml").read_text()
            for job in jobs:
                with self.subTest(workflow=workflow, job=job):
                    block = text.split(f"\n  {job}:\n", 1)[1]
                    block = re.split(r"\n  [^ ]", block, maxsplit=1)[0]
                    self.assertIn(f"    runs-on: {runs_on}\n", block)
                    self.assertIn('test "${{ runner.environment }}" = self-hosted', block)
                    if workflow == "ci":
                        self.assertIn("github.ref == 'refs/heads/main'", block.split("runs-on:", 1)[0])
                        self.assertNotIn("github.event_name == 'pull_request'", block)
                        self.assertTrue(
                            "github.event_name != 'pull_request'" in block
                            or "github.event_name == 'workflow_dispatch'" in block
                        )
                    if job == "windows-core":
                        self.assertLess(block.index("brew install mingw-w64"), block.index("build-openssl-win.sh"))

    def test_only_release_cask_checkout_uses_deploy_key(self):
        root = Path(__file__).resolve().parents[2]
        workflow = (root / ".github/workflows/release.yml").read_text()
        cask = workflow.split("\n  cask:\n", 1)[1].split("\n  pages:\n", 1)[0]
        self.assertEqual(workflow.count("secrets.CASK_DEPLOY_KEY"), 1)
        self.assertIn("    environment: release\n", cask)
        self.assertIn("      contents: read\n", cask)
        self.assertIn("          ssh-key: ${{ secrets.CASK_DEPLOY_KEY }}", cask)
        self.assertIn("          ref: main\n", cask)
        self.assertIn("git push origin HEAD:main", cask)

    def test_reads_active_repository_instead_of_target(self):
        self.product["target"] = {"release_repository": "future/another-repo"}
        self.assertEqual(self.load()["release_repository"], "owner/deskfuse-release")

    def test_rejects_outside_configuration(self):
        self.product["active_distribution"] = "../outside.json"
        with self.assertRaises(ValueError):
            self.load()

    def test_rejects_unknown_schema(self):
        self.active["schema_version"] = 2
        with self.assertRaises(ValueError):
            self.load()

    def test_rejects_repository_url_and_workflow_injection(self):
        for value in ("https://example.com/repo", "owner/repo\noutput=bad", "owner/repo/extra"):
            self.active["release_repository"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.load()

    def test_accepts_optional_legacy_release_repository(self):
        self.assertNotIn("legacy_release_repository", self.load())
        self.active["legacy_release_repository"] = "owner/old-release"
        self.assertEqual(self.load()["legacy_release_repository"], "owner/old-release")

    def test_rejects_invalid_or_same_legacy_release_repository(self):
        for value in ("owner/deskfuse-release", "owner/repo\noutput=bad", "", 1):
            self.active["legacy_release_repository"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.load()

    def test_rejects_release_feed_url_injection(self):
        for value in ("http://deskfuse.example/api/releases.json", "https://example.com\noutput=bad"):
            self.active["release_feed_url"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.load()

    def test_rejects_nested_artifact_paths(self):
        self.active["assets"]["arm64"] = "../DeskFuse.dmg"
        with self.assertRaises(ValueError):
            self.load()

    def test_rejects_duplicate_assets(self):
        self.active["assets"]["x86_64"] = self.active["assets"]["arm64"]
        with self.assertRaises(ValueError):
            self.load()

    def test_rejects_non_dmg_assets(self):
        self.active["assets"]["arm64"] = "DeskFuse-arm64.zip"
        with self.assertRaises(ValueError):
                self.load()

    def test_rejects_non_exe_windows_asset(self):
        self.active["assets"]["windows_x64"] = "DeskFuse-windows-x64.zip"
        with self.assertRaises(ValueError):
            self.load()

    def write_cask(self, version):
        casks = self.root / "Casks"
        casks.mkdir(exist_ok=True)
        (casks / "deskfuse.rb").write_text(f'cask "deskfuse" do\n  version "{version}"\nend\n')

    def test_offline_feed_contains_only_releases_with_supported_installers(self):
        root = Path(__file__).resolve().parents[2]
        config = json.loads((root / "config/distribution.json").read_text())
        installers = set(config["assets"].values())
        feed = json.loads((root / "web/public/api/releases.json").read_text())
        self.assertTrue(feed)
        for release in feed:
            with self.subTest(tag=release["tag_name"]):
                self.assertTrue(any(asset["name"] in installers and asset["state"] == "uploaded"
                                    for asset in release["assets"]))

    def test_website_fallback_tracks_published_cask_during_release_preparation(self):
        self.write_cask("0.4.5")
        (self.root / "release.json").write_text(json.dumps({"version": "1.0.0"}))
        self.assertEqual(MODULE["release_version"](self.root), "1.0.0")

        projection = MODULE["website_projection"](self.active, self.root)

        self.assertEqual(projection["fallback_release_tag"], "v0.4.5")
        self.assertFalse(projection["fallback_app_package"])
        self.write_cask("1.0.0")
        published = MODULE["website_projection"](self.active, self.root)
        self.assertEqual(published["fallback_release_tag"], "v1.0.0")
        self.assertTrue(published["fallback_app_package"])

    def test_versioned_app_package_starts_after_v080(self):
        for version, expected in (("0.8.0", False), ("0.8.1", True), ("0.9.0", True)):
            self.write_cask(version)
            with self.subTest(version=version):
                self.assertEqual(
                    MODULE["website_projection"](self.active, self.root)["fallback_app_package"],
                    expected,
                )

    def test_website_fallback_rejects_invalid_release_version(self):
        for version in (None, "v0.4.5", "0.4", "0.4.5\noutput=bad"):
            (self.root / "release.json").write_text(json.dumps({"version": version}))
            with self.subTest(version=version), self.assertRaises(ValueError):
                MODULE["release_version"](self.root)
            self.write_cask(version)
            with self.subTest(version=version), self.assertRaises(ValueError):
                MODULE["website_projection"](self.active, self.root)


if __name__ == "__main__":
    unittest.main()
