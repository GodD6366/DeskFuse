import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
LABEL = "com.deskfuse.v2.audio.broker"
DRIVER_ID = "com.deskfuse.v2.audio.driver"
READER_SERVICE = f"{LABEL}.coreaudio"
LEGACY_DRIVER_ID = "com.deskfuse.microphone.driver"


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Core Audio SDK")
class DriverPropertiesTests(unittest.TestCase):
    def test_broker_creates_and_seals_a_descriptor_for_the_hal(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = pathlib.Path(directory)
            probe = workspace / "broker-ring"
            subprocess.run(["xcrun", "clang", "-std=c11", "-fblocks", "-Wall", "-Wextra", "-Werror",
                            "-framework", "CoreFoundation", "-framework", "SystemConfiguration", "-framework", "CoreAudio",
                            ROOT / "Tests/AudioBrokerRing/main.c", "-o", probe], check=True, timeout=30)
            subprocess.run([probe, workspace], check=True, timeout=8)
            self.assertEqual(list(workspace.glob("ring.*")), [])

    def test_hal_property_sizes_and_formats_match_core_audio_abi(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = pathlib.Path(directory)
            subprocess.run([ROOT / "scripts/build-v2-audio-driver.sh", "--out", workspace],
                           check=True, capture_output=True, timeout=30)
            probe = workspace / "driver-properties"
            subprocess.run(["xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-framework", "CoreFoundation",
                            "-I", ROOT / "AudioDriver", ROOT / "Tests/AudioDriverProperties/main.c",
                            "-o", probe], check=True, timeout=30)
            subprocess.run([probe, workspace / "DeskFuseV2AudioDriver.driver/Contents/MacOS/DeskFuseV2AudioDriver"],
                           check=True, timeout=8)


@unittest.skipUnless(sys.platform == "darwin", "requires macOS PlistBuddy and ditto")
class AppAudioManagementTests(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = pathlib.Path(workspace.name)
        self.broker = self.root / "helpers" / LABEL
        self.plist = self.root / "daemons" / f"{LABEL}.plist"
        self.driver = self.root / "hal" / "DeskFuseV2AudioDriver.driver"
        self.legacy = self.driver.with_name("DeskFuseMicrophone.driver")
        self.service = self.root / "loaded"
        self.calls = self.root / "calls"
        self.sources = [self.root / "new-broker", self.root / "new.plist", self.root / "new.driver"]
        self.components(*self.sources, "new")
        launchctl = self.root / "launchctl"
        launchctl.write_text(f'''#!/bin/bash
echo "$1" >> "{self.calls}"
case "$1" in
  print) [[ -f "{self.service}" ]]; exit $? ;;
  bootout) [[ ! -f "{self.root}/refuse-bootout" ]] || exit 5; rm -f "{self.service}" ;;
  enable) touch "{self.root}/enabled" ;;
  bootstrap)
    [[ -f "{self.root}/enabled" && ! -f "{self.service}" ]] || exit 5
    if [[ -f "{self.root}/fail-new" && "$(cat "{self.broker}")" == new ]]; then exit 5; fi
    touch "{self.service}" ;;
esac
''')
        launchctl.chmod(0o755)
        audio_service = self.root / "audio-service"
        audio_service.write_text(f'''#!/bin/bash
case "$1" in
  pid) wc -l < "{self.root}/restarts" ;;
  restart)
    [[ ! -f "{self.root}/fail-restart" ]] || exit 1
    printf 'restart\\n' >> "{self.root}/restarts" ;;
  probe)
    printf 'probe\\n' >> "{self.root}/probes"
    [[ ! -f "{self.root}/fail-register" ]] ;;
  codesign)
    shift
    if [[ "$1" == -dv ]]; then echo 'TeamIdentifier=EXAMPLE123' >&2; exit 0; fi
    if [[ "$*" == *'com.deskfuse.microphone.driver'* ]]; then
      [[ "$*" == *'certificate leaf[subject.OU] = "EXAMPLE123"'* ]] || exit 1
      [[ ! -f "{self.root}/foreign-signature" ]] || exit 1
    fi ;;
esac
''')
        audio_service.chmod(0o755)
        (self.root / "restarts").touch()
        script = (ROOT / "resources/microphone/manage-v2-audio.sh").read_text()
        for source, destination in {
            '/Library/PrivilegedHelperTools': str(self.broker.parent),
            '/Library/LaunchDaemons': str(self.plist.parent),
            '/Library/Audio/Plug-Ins/HAL': str(self.driver.parent),
            '/Library/Application Support/DeskFuseV2Audio': str(self.root / "state"),
            '/bin/launchctl': f'"{launchctl}"',
            '/usr/bin/codesign': f'"{audio_service}" codesign',
            '/usr/sbin/chown': 'true',
            '/usr/bin/killall coreaudiod': f'"{audio_service}" restart',
            '/usr/bin/pgrep -x coreaudiod': f'"{audio_service}" pid',
            '"$BROKER_DEST" --check-registered-input': f'"{audio_service}" probe',
            'SECONDS + 12': 'SECONDS + 1',
            '[[ "$EUID" == 0 ]]': 'true',
        }.items():
            script = script.replace(source, destination)
        self.script = self.root / "manage.sh"
        self.script.write_text(script)

    def components(self, broker, plist, driver, version, reader_services=(READER_SERVICE,)):
        broker.parent.mkdir(parents=True, exist_ok=True)
        plist.parent.mkdir(parents=True, exist_ok=True)
        (driver / "Contents").mkdir(parents=True)
        broker.write_text(version)
        plist.write_bytes(plistlib.dumps({"Label": LABEL, "ProgramArguments": [str(self.broker)], "Version": version}))
        (driver / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": DRIVER_ID, "Version": version,
            "AudioServerPlugIn_MachServices": list(reader_services),
        }))

    def install(self, restart="restart-audio"):
        return subprocess.run(["/bin/bash", self.script, "install", *self.sources, restart],
                              capture_output=True, text=True, timeout=8)

    def legacy_driver(self, bundle_id=LEGACY_DRIVER_ID, path=None):
        info = (path or self.legacy) / "Contents/Info.plist"
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id}))
        return info

    def assert_version(self, version):
        self.assertEqual(self.broker.read_text(), version)
        self.assertEqual(plistlib.loads(self.plist.read_bytes())["Version"], version)
        self.assertEqual(plistlib.loads((self.driver / "Contents/Info.plist").read_bytes())["Version"], version)

    def test_reinstall_unloads_before_replacing_and_enables_before_bootstrap(self):
        self.components(self.broker, self.plist, self.driver, "old", reader_services=())
        self.service.touch()
        self.legacy_driver()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_version("new")
        installed_info = plistlib.loads((self.driver / "Contents/Info.plist").read_bytes())
        self.assertEqual(installed_info["AudioServerPlugIn_MachServices"], [READER_SERVICE])
        self.assertFalse(self.legacy.exists())
        self.assertIn("已移除旧版 DeskFuse 麦克风驱动", result.stdout)
        self.assertEqual([call for call in self.calls.read_text().splitlines() if call != "print"],
                         ["bootout", "enable", "bootstrap"])

    def test_invalid_bundled_reader_service_is_rejected_before_touching_live_components(self):
        self.components(self.broker, self.plist, self.driver, "old")
        self.service.touch()
        info = self.sources[2] / "Contents/Info.plist"
        contents = plistlib.loads(info.read_bytes())
        for services in ([], [f"{LABEL}.app"], [READER_SERVICE, f"{LABEL}.app"]):
            with self.subTest(services=services):
                contents["AudioServerPlugIn_MachServices"] = services
                info.write_bytes(plistlib.dumps(contents))
                result = self.install()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("未正确声明读取音频所需的服务", result.stderr)
                self.assert_version("old")
                self.assertTrue(self.service.exists())
                self.assertFalse(self.calls.exists())

    def test_bootout_failure_does_not_replace_live_component_files(self):
        self.components(self.broker, self.plist, self.driver, "old")
        self.service.touch()
        (self.root / "refuse-bootout").touch()
        self.assertNotEqual(self.install().returncode, 0)
        self.assert_version("old")
        self.assertTrue(self.service.exists())
        self.assertNotIn("bootstrap", self.calls.read_text())

    def test_failed_bootstrap_restores_preexisting_components_and_service(self):
        self.components(self.broker, self.plist, self.driver, "old")
        self.service.touch()
        legacy_info = self.legacy_driver()
        previous = legacy_info.read_bytes()
        (self.root / "fail-new").touch()
        self.assertNotEqual(self.install().returncode, 0)
        self.assert_version("old")
        self.assertTrue(self.service.exists())
        self.assertEqual(legacy_info.read_bytes(), previous)

    def test_failed_first_install_does_not_leave_a_false_install(self):
        (self.root / "fail-new").touch()
        self.assertNotEqual(self.install().returncode, 0)
        for path in (self.broker, self.plist, self.driver, self.service):
            self.assertFalse(path.exists(), path)

    def test_first_install_succeeds_without_either_driver(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_version("new")
        self.assertFalse(self.legacy.exists())

    def test_legacy_is_restored_when_audio_service_fails_to_restart(self):
        legacy_info = self.legacy_driver()
        previous = legacy_info.read_bytes()
        (self.root / "fail-restart").touch()
        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(legacy_info.read_bytes(), previous)
        for path in (self.broker, self.plist, self.driver, self.service):
            self.assertFalse(path.exists(), path)

    def test_legacy_is_restored_when_new_hal_never_registers(self):
        legacy_info = self.legacy_driver()
        previous = legacy_info.read_bytes()
        (self.root / "fail-register").touch()
        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("未注册 DeskFuse Mic", result.stderr)
        self.assertEqual(legacy_info.read_bytes(), previous)
        self.assertEqual((self.root / "restarts").read_text().splitlines(), ["restart", "restart"])
        for path in (self.broker, self.plist, self.driver, self.service):
            self.assertFalse(path.exists(), path)

    def test_foreign_bundle_at_legacy_path_is_not_removed(self):
        legacy_info = self.legacy_driver("com.example.other-driver")
        previous = legacy_info.read_bytes()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("身份或签名不符，已保留", result.stderr)
        self.assertEqual(legacy_info.read_bytes(), previous)

    def test_symlink_at_legacy_path_is_not_followed(self):
        foreign_path = self.root / "foreign.driver"
        legacy_info = self.legacy_driver(path=foreign_path)
        previous = legacy_info.read_bytes()
        self.legacy.parent.mkdir()
        self.legacy.symlink_to(foreign_path)
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.legacy.is_symlink())
        self.assertEqual(legacy_info.read_bytes(), previous)

    def test_bundle_with_legacy_id_but_foreign_signature_is_not_removed(self):
        legacy_info = self.legacy_driver()
        previous = legacy_info.read_bytes()
        (self.root / "foreign-signature").touch()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("身份或签名不符，已保留", result.stderr)
        self.assertEqual(legacy_info.read_bytes(), previous)

    def test_no_restart_does_not_remove_legacy_before_v2_registration(self):
        legacy_info = self.legacy_driver()
        previous = legacy_info.read_bytes()
        result = self.install(restart="no-restart")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(legacy_info.read_bytes(), previous)
        self.assertFalse((self.root / "probes").exists())
