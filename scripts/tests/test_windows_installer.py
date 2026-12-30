from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WINDOWS = ROOT / "native/windows"
INSTALLER = WINDOWS / "installer/DeskFuse.nsi"
render = runpy.run_path(str(WINDOWS / "scripts/installer-files.py"))["render"]


class InstallerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.out = Path(temporary.name)
        self.stage = self.out / "app"
        (self.stage / "Assets").mkdir(parents=True)
        shutil.copy2(WINDOWS / "ui/Assets/DeskFuse.ico", self.stage / "Assets")
        for name in ("DeskFuseWin.exe", "dfw_native.dll", "Assets/设备 图标.png"):
            (self.stage / name).write_bytes(b"test payload")

    def test_removal_list_is_limited_to_the_installer_payload(self):
        (self.out / "private.txt").write_text("keep")
        script = render(self.stage)
        self.assertNotIn("private.txt", script)
        self.assertNotIn("*", script)
        self.assertEqual(script.count('Delete "'), 4)
        self.assertIn('Delete "$INSTDIR\\Assets\\设备 图标.png"', script)
        self.assertLess(script.rindex("Delete "), script.index("RMDir "))
        installer = INSTALLER.read_text()
        self.assertNotRegex(installer, r"(?i)RMDir\s+/r")
        self.assertIn("!insertmacro RemovePayload", installer)
        self.assertIn("!insertmacro VerifyDestination", installer.split('Section "Install"')[1])
        self.assertEqual(installer.count("!insertmacro CheckPayload"), 2)

    def test_rejects_installer_metacharacters(self):
        (self.stage / "$TEMP").touch()
        with self.assertRaises(ValueError):
            render(self.stage)

    @unittest.skipUnless(shutil.which("makensis"), "requires NSIS")
    def test_builds_installer_with_generated_cleanup(self):
        (self.out / "payload.nsh").write_text(render(self.stage), encoding="utf-8-sig")
        subprocess.run(["makensis", "-V2", "-DAPP_VERSION=1.0.0",
                        f"-DSTAGE_DIR={self.stage}", f"-DOUTPUT_DIR={self.out}", str(INSTALLER)], check=True)
        self.assertTrue((self.out / "DeskFuse-windows-x64-setup.exe").is_file())
