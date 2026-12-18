"""Exercise registration repair with fake OS tools and no real registrations."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


# A run only starts a few fake tools. The guard ends a run that hangs, not one
# that a busy machine slows down.
RUN_GUARD_SECONDS = 60


class InstallHygieneTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.app = self.root / "RotorFS.app"
        self.extension = self.app / "Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"
        self.extension.mkdir(parents=True)
        self.calls = self.root / "calls"
        self.stale_agent = self.root / "build/RotorFS.app/Contents/Helpers/RotorFSAgent.app"
        self.stale = self.stale_agent / "Contents/Extensions/RotorFSFileSystem.appex"
        self.env = dict(os.environ, FIXTURE_ROOT=str(self.root),
                        FIXTURE_APP=str(self.app), FIXTURE_CALLS=str(self.calls))
        source = (Path(__file__).resolve().parents[1] / "script/install_hygiene.sh").read_text()
        commands = {
            "/usr/bin/defaults": "defaults",
            "/sbin/mount": "mount",
            "/usr/bin/pgrep": "pgrep",
            "/usr/bin/mdfind": "mdfind",
            "/usr/bin/pluginkit": "pluginkit",
            "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister": "lsregister",
        }
        fake = '''#!/usr/bin/python3
import os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
app = os.environ['FIXTURE_APP']
ext = app + '/Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex'
identifier = 'com.dev7a.RotorFS.agent.filesystem'
root = pathlib.Path(os.environ['FIXTURE_ROOT'])
stale = os.environ.get('FIXTURE_STALE')
record = root / 'stale-registration'
with open(os.environ['FIXTURE_CALLS'], 'a') as f:
    f.write(name + ' ' + ' '.join(args) + '\\n')
failure = os.environ.get('FAIL_COMMAND')
if failure == name or (failure == 'plugin-count' and name == 'pluginkit' and '-i' in args):
    sys.exit(9)
if name == 'defaults':
    if not pathlib.Path(args[1]).parent.parent.is_dir():
        sys.exit(1)
    print(os.environ.get('BUNDLE_ID', 'com.dev7a.RotorFS'))
elif name == 'mount':
    print(os.environ.get('MOUNTS', ''), end='')
elif name == 'pgrep':
    sys.exit(0 if os.environ.get('RUNNING') else 1)
elif name == 'mdfind':
    print(app)
elif name == 'lsregister' and args == ['-dump']:
    print('----------------')
    print('path: ' + app)
    print('identifier: com.dev7a.RotorFS')
elif name == 'pluginkit' and '-m' in args:
    print('+    ' + identifier + '(42)\\tUUID\\tDATE\\t' + ext)
    if stale and record.exists():
        print('+    ' + identifier + '(41)\\tUUID\\tDATE\\t' + stale)
elif name == 'pluginkit' and args[0] == '-r':
    if args[1] == stale and not os.environ.get('KEEP_STALE_REGISTRATION'):
        record.unlink(missing_ok=True)
elif name == 'RotorFS':
    print(os.environ.get('FSKIT_STATUS', 'enabled'))
    sys.exit(int(os.environ.get('FSKIT_EXIT', '0')))
'''
        for original, name in commands.items():
            tool = self.root / name
            tool.write_text(fake)
            tool.chmod(0o700)
            source = source.replace(original, str(tool))
        executable = self.app / "Contents/MacOS/RotorFS"
        executable.parent.mkdir(parents=True)
        executable.write_text(fake)
        executable.chmod(0o700)
        self.script = self.root / "install_hygiene.sh"
        self.script.write_text(source)

    def run_script(self, *arguments):
        try:
            return subprocess.run(
                ["/bin/bash", str(self.script), *arguments],
                env=self.env, text=True, capture_output=True, timeout=RUN_GUARD_SECONDS,
            )
        except subprocess.TimeoutExpired as hang:
            output = (hang.stdout or b"") + (hang.stderr or b"")
            self.fail(f"install_hygiene.sh hung: it did not end within {RUN_GUARD_SECONDS}s\n"
                      + output.decode(errors="replace"))

    def run_repair(self, app=None):
        return self.run_script("--repair", str(app or self.app))

    def run_check(self):
        return self.run_script(str(self.app))

    def assert_no_registration_mutation(self):
        calls = self.calls.read_text().splitlines() if self.calls.exists() else []
        for call in calls:
            self.assertFalse(call.startswith(("lsregister -u", "lsregister -f", "pluginkit -r", "pluginkit -a", "pluginkit -e")), call)

    def add_stale_module(self):
        # Another build of the app on disk, whose module pluginkit still lists.
        self.stale.mkdir(parents=True, exist_ok=True)
        (self.root / "stale-registration").touch()
        self.env["FIXTURE_STALE"] = str(self.stale)

    def test_missing_target_fails_before_inventory_or_mutation(self):
        result = self.run_repair(self.root / "missing.app")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.calls.exists())

    def test_wrong_target_identity_fails_before_inventory_or_mutation(self):
        self.env["BUNDLE_ID"] = "com.example.Other"
        self.assertNotEqual(self.run_repair().returncode, 0)
        self.assert_no_registration_mutation()

    def test_mounted_volume_blocks_repair(self):
        self.env["MOUNTS"] = "rotorfs://connection/test on /Volumes/test (rotorfs, read-only)\n"
        self.assertNotEqual(self.run_repair().returncode, 0)
        self.assert_no_registration_mutation()

    def test_running_extension_blocks_repair(self):
        self.env["RUNNING"] = "1"
        self.assertNotEqual(self.run_repair().returncode, 0)
        self.assert_no_registration_mutation()

    def test_failed_inventory_never_looks_empty(self):
        for name in ("mount", "pgrep", "lsregister", "mdfind", "pluginkit", "plugin-count"):
            with self.subTest(command=name):
                self.calls.unlink(missing_ok=True)
                self.env["FAIL_COMMAND"] = name
                result = self.run_repair()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn("PASS install_hygiene", result.stdout)
                self.assert_no_registration_mutation()

    def test_valid_registration_is_retained(self):
        result = self.run_repair()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls.read_text()
        self.assertNotIn("pluginkit -r", calls)
        self.assertNotIn("lsregister -u", calls)
        self.assertNotIn("lsregister -f", calls)
        # Repair cannot turn FSKit's switch, so it does not read it.
        self.assertNotIn("RotorFS --service-extension-status", calls)
        self.assertIn("PASS install_hygiene", result.stdout)

    def test_check_reports_fskit_switch_rather_than_pluginkit_election(self):
        # The fake pluginkit always lists the module with pkd's "+"; only the
        # installed app's reading from FSKit says whether it is turned on.
        for status, code, passes, message in (
            ("enabled", "0", True, None),
            ("disabled", "0", True, "FSKit does not have RotorFS turned on"),
            ("not-found", "0", True, "FSKit does not have RotorFS turned on"),
            ("other-copy", "0", False, "FSKit lists a RotorFS module outside"),
            ("", "1", True, "FSKit's switch for RotorFS could not be read"),
        ):
            with self.subTest(status=status):
                self.calls.unlink(missing_ok=True)
                self.env.update(FSKIT_STATUS=status, FSKIT_EXIT=code)
                result = self.run_check()
                self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)
                self.assertEqual("PASS install_hygiene" in result.stdout, passes)
                self.assertNotIn("not in use", result.stderr)
                if message:
                    self.assertIn(message, result.stderr)
                else:
                    self.assertNotIn("File System Extensions", result.stderr)
                self.assertIn("RotorFS --service-extension-status", self.calls.read_text())
                self.assert_no_registration_mutation()

    def test_check_reports_a_module_outside_the_installed_app(self):
        self.add_stale_module()
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("unexpected RotorFS FSKit module registration: " + str(self.stale), result.stderr)
        self.assert_no_registration_mutation()

    def test_repair_removes_a_module_outside_the_installed_app(self):
        self.add_stale_module()
        result = self.run_repair()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("unregistered stale RotorFS FSKit module: " + str(self.stale), result.stdout)
        calls = self.calls.read_text().splitlines()
        self.assertIn("pluginkit -r " + str(self.stale), calls)
        self.assertIn("lsregister -u " + str(self.stale_agent), calls)
        self.assertNotIn("pluginkit -r " + str(self.extension), calls)
        self.assertIn("PASS install_hygiene", result.stdout)

    def test_repair_fails_when_a_module_outside_the_installed_app_survives(self):
        self.add_stale_module()
        self.env["KEEP_STALE_REGISTRATION"] = "1"
        result = self.run_repair()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("survived the repair", result.stderr)
        self.assertIn(str(self.stale), result.stderr)
        self.assertNotIn("PASS install_hygiene", result.stdout)


if __name__ == "__main__":
    unittest.main()
