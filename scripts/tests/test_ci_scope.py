from pathlib import Path
import subprocess
import tempfile
import unittest

SCOPE = Path(__file__).resolve().parents[1] / "ci-scope.sh"


class CIScopeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q")
        self.base = self.commit("README.md")

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=CI", "-c", "user.email=ci@example.org", "-c", "commit.gpgsign=false", *args],
            cwd=self.root, text=True,
        ).strip()

    def commit(self, name):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(name)
        self.git("add", name)
        self.git("commit", "-qm", name)
        return self.git("rev-parse", "HEAD")

    def scope(self, base, *args):
        return subprocess.check_output([SCOPE, base, *args], cwd=self.root, text=True).splitlines()

    def test_pr_checks_only_source_even_for_release_changes(self):
        self.commit("VERSION")
        self.assertEqual(self.scope(self.base, "pull_request"), ["mode=static", f"scan_base={self.base}"])
        self.assertEqual(self.scope(self.base, "push"), ["mode=full"])

    def test_manual_run_uses_selected_scope_and_defaults_to_full(self):
        self.assertEqual(self.scope("", "workflow_dispatch"), ["mode=full"])
        for mode in ("build", "interop", "full"):
            self.assertEqual(self.scope("", "workflow_dispatch", mode), [f"mode={mode}"])

    def test_multiple_commits_use_the_entire_push(self):
        self.commit("DeskFuseApp/Window.swift")
        self.assertEqual(self.scope(self.base), ["mode=build", f"scan_base={self.base}"])
        self.commit("DeskFuseCore/Input.swift")
        self.commit("docs/notes.md")
        self.assertEqual(self.scope(self.base), ["mode=interop", f"scan_base={self.base}"])
        self.commit("release.json")
        self.commit("CHANGELOG.md")
        self.assertEqual(self.scope(self.base), ["mode=full"])

    def test_manual_missing_base_and_test_changes_run_all_checks(self):
        for base in ("", "0" * 40):
            self.assertEqual(self.scope(base), ["mode=full"])
        self.commit("Tests/DeskFuseAppTests/HistoryPreviewTests.swift")
        self.assertEqual(self.scope(self.base), ["mode=full"])
