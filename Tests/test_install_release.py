"""Run the installer against temporary bundles and fake macOS services."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time
import unittest


# The installer calls its tools hundreds of times per test. Starting the fake
# with this interpreter and -S skips the /usr/bin/python3 shim and site setup,
# about half of each call's cost; a path with a space can't be a shebang.
FAKE_PYTHON = sys.executable if " " not in sys.executable else "/usr/bin/python3"

# sleep runs in the installer's wait loops and does nothing else, so its fake
# records the call as the Python fake would, without starting an interpreter.
FAKE_SLEEP = """#!/bin/sh
args=
for arg in "$@"; do args="${args:+$args, }\\"$arg\\""; done
printf '{"tool": "sleep", "args": [%s]}\\n' "$args" >> "$FIXTURE_ROOT/calls.jsonl"
"""

# With sleep faked, a run takes as long as its fake tools take to start, which
# a busy machine stretches. The guard only ends a run that hangs, and it stays
# short enough that a hang in every run still fails within the CI job's time.
RUN_GUARD_SECONDS = 60


AGENT_EXTENSION_ID = "com.dev7a.RotorFS.agent.filesystem"


class InstallReleaseTests(unittest.TestCase):
    # The slowest run and its test. Printed when the tests end, it shows a
    # slowdown that the guard lets pass.
    slowest_run = (0.0, "")

    @classmethod
    def tearDownClass(cls):
        seconds, test = cls.slowest_run
        if test:
            print(f"\nSlowest installer run: {seconds:.1f}s in {test}", file=sys.stderr)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.app = self.root / "Applications/RotorFS.app"
        self.app.parent.mkdir()
        self.image_app = self.root / "image/RotorFS.app"
        self.image = self.root / "RotorFS.dmg"
        self.image.touch()
        self.calls_path = self.root / "calls.jsonl"
        self.records_path = self.root / "records.json"
        self.env = dict(
            os.environ,
            FIXTURE_ROOT=str(self.root),
            FIXTURE_APP=str(self.app),
            FIXTURE_IMAGE_APP=str(self.image_app),
            ROTORFS_DISTRIBUTION_TEAM="ABCDEFGHIJ",
        )
        self.fake = "#!" + FAKE_PYTHON + " -S\n" + '''import json, os, pathlib, re, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path(os.environ['FIXTURE_ROOT'])
app = pathlib.Path(os.environ['FIXTURE_APP'])
records_path = root / 'records.json'
agent_extension = 'Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex'

def write_records(records):
    # Every change to the records notes how many carry the Agent's module
    # identifier, which FSKit drops the moment none does.
    records_path.write_text(json.dumps(records))
    with (root / 'identifier-counts').open('a') as file:
        file.write('%d\\n' % sum(r['id'] == 'com.dev7a.RotorFS.agent.filesystem' for r in records))

def register(records, path):
    refused = os.environ.get('FIXTURE_REFUSE_ADD')
    if not pathlib.Path(path).is_dir() or (refused and refused in path):
        return False
    if not any(r['path'] == path for r in records):
        write_records(records + [{'id': 'com.dev7a.RotorFS.agent.filesystem', 'path': path}])
    return True
call = {'tool': name, 'args': args}
if name == 'RotorFS':
    call['build'] = (pathlib.Path(sys.argv[0]).parents[2] / 'fixture-build').read_text()
if name == 'pluginkit' and args[0] == '-r':
    call['exists'] = pathlib.Path(args[1]).is_dir()
with (root / 'calls.jsonl').open('a') as file:
    file.write(json.dumps(call) + '\\n')
if name == 'id':
    print('501')
elif name == 'defaults':
    print('com.dev7a.RotorFS')
elif name == 'codesign' and '-dv' in args:
    # Code at a path ending in FIXTURE_FOREIGN_SIGNED is another team's.
    foreign = os.environ.get('FIXTURE_FOREIGN_SIGNED')
    team = 'ZYXWVUTSRQ' if foreign and args[-1].endswith(foreign) else 'ABCDEFGHIJ'
    print('TeamIdentifier=' + team, file=sys.stderr)
elif name == 'codesign' and '-R' in args:
    requirement = args[args.index('-R') + 1]
    # codesign proves no requirement of a path that holds no code.
    if not pathlib.Path(args[-1]).exists():
        sys.exit(1)
    if '"ABCDEFGHIJ"' not in requirement:
        sys.exit(9)
    foreign = os.environ.get('FIXTURE_FOREIGN_SIGNED')
    if foreign and args[-1].endswith(foreign):
        sys.exit(9)
    if args[-1].startswith(os.environ['FIXTURE_IMAGE_APP']):
        if os.environ.get('FAIL_SOURCE_SIGNATURE'):
            sys.exit(9)
    if (os.environ.get('FIXTURE_DEVELOPMENT_SIGNATURE') and
            'field.1.2.840.113635.100.6.1.13' in requirement):
        sys.exit(9)
elif name == 'diskutil' and args[:2] == ['image', 'attach']:
    mount = pathlib.Path(args[args.index('--mountPoint') + 1])
    shutil.copytree(os.environ['FIXTURE_IMAGE_APP'], mount / 'RotorFS.app')
elif name == 'plutil':
    print('disk123')
elif name == 'PlistBuddy':
    print((pathlib.Path(args[-1]).parent.parent / 'fixture-build').read_text())
elif name == 'ditto':
    shutil.copytree(*args)
elif name == 'pgrep':
    app_cmdline = root / 'app-cmdline'
    if app_cmdline.exists() and re.search(args[-1], app_cmdline.read_text().strip()):
        print('6200')
    elif (root / 'agent-running').exists() and 'RotorFSAgent' in args[-1]:
        print('6100')
    else:
        sys.exit(1)
elif name == 'launchctl':
    # Queued statuses answer first, one per call; then 0 for a job that is
    # there and 113, launchd's answer for a job it does not have.
    queue = root / 'launchctl-statuses'
    if queue.exists() and queue.read_text().split():
        status, *rest = queue.read_text().split()
        queue.write_text(' '.join(rest))
        if status != '0':
            print('Could not find domain for user gui', file=sys.stderr)
        sys.exit(int(status))
    sys.exit(0 if (root / 'agent-running').exists() else 113)
elif name == 'ps':
    print(os.environ.get('FIXTURE_AGENT_UID', '501'))
elif name == 'netstat':
    print(os.environ.get('FIXTURE_CONNECTIONS', ''), end='')
elif name == 'mount':
    print(os.environ.get('FIXTURE_MOUNTS', ''), end='')
elif name == 'pluginkit':
    records = json.loads(records_path.read_text())
    if args[0] == '-r':
        path = args[1]
        installed = path.startswith(str(app) + '/')
        if installed:
            (root / 'installed-cleanup').touch()
        if pathlib.Path(path).is_dir() and not (
            installed and os.environ.get('KEEP_INSTALLED_RECORD')
        ):
            write_records([r for r in records if r['path'] != path])
    elif args[0] == '-a':
        sys.exit(0 if register(records, args[1]) else 1)
    elif '-m' in args:
        if os.environ.get('FAIL_INSTALLED_INVENTORY') and (root / 'installed-cleanup').exists():
            sys.exit(9)
        identifier = args[args.index('-i') + 1]
        for record in records:
            if record['id'] == identifier:
                print('+    ' + identifier + '(1)\\tUUID\\tDATE\\t' + record['path'])
elif name == 'lsregister' and args[:1] == ['-f']:
    # A rescan registers the module of the app it is given, unless the
    # fixture says Launch Services left it out.
    if not os.environ.get('FIXTURE_LS_SKIPS_MODULE'):
        register(json.loads(records_path.read_text()), args[-1] + '/' + agent_extension)
elif name == 'RotorFS':
    if args == ['--service-unregister']:
        if os.environ.get('FIXTURE_UNREGISTER_STATE', 'not-registered') == 'not-registered':
            (root / 'agent-running').unlink(missing_ok=True)
        print(os.environ.get('FIXTURE_UNREGISTER_STATE', 'not-registered'))
        sys.exit(int(os.environ.get('FIXTURE_UNREGISTER_EXIT', '0')))
    elif args == ['--service-register']:
        if os.environ.get('FIXTURE_SERVICE_STATE', 'enabled') == 'enabled':
            (root / 'agent-running').touch()
        print(os.environ.get('FIXTURE_SERVICE_STATE', 'enabled'))
        sys.exit(int(os.environ.get('FIXTURE_SERVICE_EXIT', '0')))
    elif args == ['--service-extension-status']:
        print(os.environ.get('FIXTURE_FSKIT_STATUS', 'enabled'))
        sys.exit(int(os.environ.get('FIXTURE_FSKIT_EXIT', '0')))
    else:
        sys.exit(99)
elif name == 'mv':
    if (root / 'agent-running').exists():
        sys.exit(98)
    # The second of the two renames, the staged copy into place.
    if (os.environ.get('FIXTURE_FAIL_SWAP') and
            pathlib.Path(args[0]).name == 'RotorFS.app' and 'rotorfs-install.' in args[0]):
        sys.exit(97)
    for path in args:
        pathlib.Path(path).relative_to(root)
    shutil.move(*args)
elif name == 'rm':
    target = pathlib.Path(args[-1])
    target.relative_to(root)
    shutil.rmtree(target)
elif name == 'spctl':
    print('accepted')
elif name == 'osascript':
    app_cmdline = root / 'app-cmdline'
    if app_cmdline.exists() and 'quit' in ' '.join(args):
        app_cmdline.unlink()
    else:
        sys.exit(99)
elif name == 'pkill':
    sys.exit(99)
elif name not in ('codesign', 'diskutil', 'lsregister', 'install_hygiene',
                  'open', 'netstat', 'lsof', 'sleep'):
    sys.exit(99)
'''
        self.make_app(self.image_app, "new")
        self.make_app(self.app, "old")
        self.set_record()
        source = (Path(__file__).resolve().parents[1] / "script/install_release.sh").read_text()
        source = source.replace("/Applications/RotorFS.app", str(self.app))
        source = source.replace("/private/tmp/rotorfs-install.", str(self.root / "rotorfs-install."))
        commands = {
            "/usr/bin/id": "id",
            "/usr/bin/defaults": "defaults",
            "/usr/bin/codesign": "codesign",
            "/usr/bin/pluginkit": "pluginkit",
            "/usr/bin/plutil": "plutil",
            "/usr/libexec/PlistBuddy": "PlistBuddy",
            "/usr/bin/ditto": "ditto",
            "/usr/bin/pgrep": "pgrep",
            "/usr/bin/pkill": "pkill",
            "/usr/bin/osascript": "osascript",
            "/usr/bin/open": "open",
            "/usr/sbin/diskutil": "diskutil",
            "/usr/sbin/netstat": "netstat",
            "/usr/sbin/lsof": "lsof",
            "/usr/sbin/spctl": "spctl",
            "/bin/launchctl": "launchctl",
            "/bin/ps": "ps",
            "/bin/sleep": "sleep",
            "/bin/mv": "mv",
            "/bin/rm": "rm",
            "/sbin/mount": "mount",
            "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister": "lsregister",
            "$ROOT_DIR/script/install_hygiene.sh": "install_hygiene",
        }
        tools = self.root / "tools"
        tools.mkdir()
        for original, name in commands.items():
            tool = tools / name
            tool.write_text(FAKE_SLEEP if name == "sleep" else self.fake)
            tool.chmod(0o700)
            source = source.replace(original, str(tool))
        self.commands = commands
        self.script = self.root / "script/install_release.sh"
        self.script.parent.mkdir()
        self.script.write_text(source)
        self.script.chmod(0o700)

    def make_app(self, app, build):
        executable = app / "Contents/MacOS/RotorFS"
        executable.parent.mkdir(parents=True)
        executable.write_text(self.fake)
        executable.chmod(0o700)
        (app / "fixture-build").write_text(build)
        self.extension(app).mkdir(parents=True)
        self.command_tool(app).write_text(build)

    def extension(self, app):
        return app / "Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex"

    def command_tool(self, app):
        return app / "Contents/Helpers/rotorfs"

    def set_record(self):
        self.records_path.write_text(json.dumps(self.installed_record()))
        (self.root / "identifier-counts").unlink(missing_ok=True)

    def installed_record(self):
        return [{"id": AGENT_EXTENSION_ID, "path": str(self.extension(self.app))}]

    def identifier_counts(self):
        return [int(line) for line in (self.root / "identifier-counts").read_text().split()]

    def run_script(self, script, *arguments, env):
        start = time.monotonic()
        try:
            result = subprocess.run(
                ["/bin/bash", str(script), *arguments],
                env=env, text=True, capture_output=True, timeout=RUN_GUARD_SECONDS,
            )
        except subprocess.TimeoutExpired as hang:
            output = (hang.stdout or b"") + (hang.stderr or b"")
            self.fail(f"{script.name} hung: it did not end within {RUN_GUARD_SECONDS}s\n"
                      + output.decode(errors="replace"))
        seconds = time.monotonic() - start
        if seconds > InstallReleaseTests.slowest_run[0]:
            InstallReleaseTests.slowest_run = (seconds, self._testMethodName)
        return result

    def run_install(self, *options):
        return self.run_script(self.script, *options, str(self.image), env=self.env)

    def calls(self, tool):
        return [json.loads(line) for line in self.calls_path.read_text().splitlines()
                if json.loads(line)["tool"] == tool]

    def run_development(self):
        # Execute the real build script's install function after its build and
        # signing checks, using the same temporary bundles and fake OS tools.
        source = (Path(__file__).resolve().parents[1] / "script/build_and_run.sh").read_text()
        function = source.split("open_app() {", 1)[1].split("\n}\n", 1)[0]
        function = "open_app() {" + function + "\n}\n"
        function = function.replace("/Applications/RotorFS.app", str(self.app))
        for original, name in self.commands.items():
            function = function.replace(original, str(self.root / "tools" / name))
        variables = {
            "CONFIGURATION": "Debug", "EXPECTED_BUNDLE_ID": "com.dev7a.RotorFS",
            "INSTALLED_APP": str(self.app), "APP_BUNDLE": str(self.image_app),
            "ROOT_DIR": str(self.root), "TEAM_ID": "ABCDEFGHIJ",
            "LSREGISTER": str(self.root / "tools/lsregister"),
        }
        driver = self.root / "run-development.sh"
        driver.write_text("set -euo pipefail\n" + "".join(
            name + "=" + shlex.quote(value) + "\n" for name, value in variables.items()
        ) + function + "open_app\n")
        return self.run_script(driver, env=dict(
            self.env, FIXTURE_DEVELOPMENT_SIGNATURE="1",
        ))

    def test_development_replacement_unregisters_before_swap_and_verifies_before_open(self):
        (self.root / "agent-running").touch()
        self.env["ROTORFS_DISTRIBUTION_TEAM"] = "ZYXWVUTSRQ"
        result = self.run_development()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = [json.loads(line) for line in self.calls_path.read_text().splitlines()]
        self.assertEqual([c["args"] for c in self.calls("RotorFS")],
                         [["--service-unregister"], ["--service-register"],
                          ["--service-extension-status"]])
        unregister = next(i for i, c in enumerate(calls)
                          if c["tool"] == "RotorFS" and c["args"] == ["--service-unregister"])
        swap = next(i for i, c in enumerate(calls) if c["tool"] == "mv")
        register = next(i for i, c in enumerate(calls)
                        if c["tool"] == "RotorFS" and c["args"] == ["--service-register"])
        repair = next(i for i, c in enumerate(calls) if c["tool"] == "install_hygiene")
        opened = next(i for i, c in enumerate(calls) if c["tool"] == "open")
        self.assertLess(unregister, swap)
        self.assertLess(swap, register)
        self.assertLess(register, repair)
        self.assertLess(repair, opened)
        self.assertEqual(calls[unregister]["build"], "old")
        self.assertEqual(calls[register]["build"], "new")
        self.assertEqual(self.calls("diskutil"), [])
        self.assertEqual((self.image_app / "fixture-build").read_text(), "new")
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())
        self.assertIn("Development installation", result.stdout)

    def test_development_replacement_refuses_mounts_peers_and_other_users(self):
        (self.root / "agent-running").touch()
        for key, value in (
            ("FIXTURE_MOUNTS", "rotorfs on /Volumes/share (rotorfs)\n"),
            ("FIXTURE_CONNECTIONS", "tcp4 0 0 192.0.2.1.19820 192.0.2.2.55000 ESTABLISHED\n"),
            ("FIXTURE_AGENT_UID", "502"),
        ):
            with self.subTest(key=key):
                self.env[key] = value
                self.calls_path.unlink(missing_ok=True)
                result = self.run_development()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "old")
                self.assertTrue((self.root / "agent-running").exists())
                self.assertEqual(self.calls("RotorFS"), [])
                self.assertEqual(self.calls("mv"), [])
                self.assertEqual(self.calls("open"), [])
                del self.env[key]

    def test_development_replacement_accepts_pending_approval(self):
        self.env.update(FIXTURE_SERVICE_STATE="requires-approval", FIXTURE_SERVICE_EXIT="3")
        result = self.run_development()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertEqual(len(self.calls("open")), 1)
        self.assertIn("requires approval", result.stdout)
        self.assertNotIn("verified and ready", result.stdout)

    def test_development_signature_failure_keeps_old_installation(self):
        self.env["FAIL_SOURCE_SIGNATURE"] = "1"
        result = self.run_development()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "old")
        self.assertEqual(self.calls("RotorFS"), [])
        self.assertEqual(self.calls("mv"), [])
        self.assertEqual(self.calls("open"), [])

    def test_release_still_rejects_development_signature(self):
        self.env["FIXTURE_DEVELOPMENT_SIGNATURE"] = "1"
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Developer ID Application", result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "old")
        self.assertEqual(self.calls("RotorFS"), [])
        self.assertEqual(self.calls("mv"), [])
        self.assertEqual(self.calls("open"), [])

    def team_checks_of_the_command_tool(self):
        return [c["args"][-1] for c in self.calls("codesign")
                if "-R" in c["args"] and c["args"][-1].endswith("/Contents/Helpers/rotorfs")]

    def test_the_command_tool_in_the_image_is_checked_like_the_app(self):
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(self.team_checks_of_the_command_tool()), 1)
        self.assertEqual(self.command_tool(self.app).read_text(), "new")

    def test_an_image_without_the_command_tool_installs(self):
        # An older image carries no rotorfs command. The deep verify proves
        # the app's seal over what the image does carry, so the team check
        # names the tool only in an image that holds one.
        self.command_tool(self.image_app).unlink()
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.team_checks_of_the_command_tool(), [])
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertFalse(self.command_tool(self.app).exists())
        self.assertIn("verified and ready", result.stdout)

    def test_a_command_tool_signed_by_another_team_is_refused(self):
        self.env["FIXTURE_FOREIGN_SIGNED"] = "/Contents/Helpers/rotorfs"
        for development, expected in (
            (False, "/Contents/Helpers/rotorfs does not carry a Developer ID Application "
                    "signature from team ABCDEFGHIJ; the signature it presents names "
                    "team ZYXWVUTSRQ."),
            (True, "/Contents/Helpers/rotorfs does not carry an Apple-issued signature "
                   "from development team ABCDEFGHIJ."),
        ):
            with self.subTest(development=development):
                self.calls_path.unlink(missing_ok=True)
                result = self.run_development() if development else self.run_install()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(expected, result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "old")
                self.assertEqual(self.command_tool(self.app).read_text(), "old")
                self.assertEqual(self.calls("RotorFS"), [])
                self.assertEqual(self.calls("mv"), [])
                self.assertEqual(self.calls("open"), [])

    def test_old_extension_record_is_removed_while_bundle_exists(self):
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        removals = [c for c in self.calls("pluginkit") if c["args"] == [
            "-r", str(self.extension(self.app))]]
        self.assertEqual(len(removals), 1)
        self.assertTrue(removals[0]["exists"])
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertIn("verified and ready", result.stdout)

    def all_calls(self):
        return [json.loads(line) for line in self.calls_path.read_text().splitlines()]

    def test_module_identifier_stays_registered_through_the_update(self):
        # FSKit turns RotorFS off the moment no registration carries its
        # module's identifier, so one does at every step: the image's copy
        # is registered before the installed records go and released only
        # once the new app's copy is listed, before the image is ejected.
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(0, self.identifier_counts())
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())
        calls = self.all_calls()
        installed = str(self.extension(self.app))
        bridge_add = next(i for i, c in enumerate(calls) if c["tool"] == "pluginkit"
                          and c["args"][0] == "-a" and "/mount/RotorFS.app/" in c["args"][1])
        bridge = calls[bridge_add]["args"][1]
        installed_release = next(i for i, c in enumerate(calls) if c["tool"] == "pluginkit"
                                 and c["args"] == ["-r", installed])
        swap = next(i for i, c in enumerate(calls) if c["tool"] == "mv")
        rescan = next(i for i, c in enumerate(calls) if c["tool"] == "lsregister"
                      and c["args"] == ["-f", "-R", "-trusted", str(self.app)])
        bridge_release = next(i for i, c in enumerate(calls) if c["tool"] == "pluginkit"
                              and c["args"] == ["-r", bridge])
        eject = next(i for i, c in enumerate(calls) if c["tool"] == "diskutil"
                     and c["args"][0] == "eject")
        repair = next(i for i, c in enumerate(calls) if c["tool"] == "install_hygiene")
        self.assertLess(bridge_add, installed_release)
        self.assertLess(installed_release, swap)
        self.assertLess(swap, rescan)
        self.assertLess(rescan, bridge_release)
        self.assertLess(bridge_release, eject)
        self.assertLess(eject, repair)
        self.assertNotIn("FSKit may turn RotorFS off", result.stderr)
        self.assertNotIn("File System Extensions", result.stdout)

    def test_development_update_keeps_the_identifier_on_the_build(self):
        result = self.run_development()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(0, self.identifier_counts())
        self.assertIn(["-a", str(self.extension(self.image_app))],
                      [c["args"] for c in self.calls("pluginkit")])
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())

    def test_a_run_that_stops_after_the_swap_hands_the_identifier_back(self):
        # The new app is in place when its Agent cannot be verified; cleanup
        # registers its module before the bridge goes, so FSKit keeps the
        # identifier, and no record of the image or the build survives.
        self.env.update(FIXTURE_SERVICE_STATE="enabled", FIXTURE_SERVICE_EXIT="1")
        for development in (False, True):
            with self.subTest(development=development):
                self.set_record()
                (self.app / "fixture-build").write_text("old")
                self.calls_path.unlink(missing_ok=True)
                result = self.run_development() if development else self.run_install()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "new")
                self.assertNotIn(0, self.identifier_counts())
                self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())
                self.assertEqual(self.calls("install_hygiene"), [])
                self.assertEqual(self.calls("open"), [])

    def test_a_bridge_that_does_not_take_is_reported_and_the_install_goes_on(self):
        self.env["FIXTURE_REFUSE_ADD"] = "/mount/RotorFS.app/"
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("could not be registered to carry RotorFS through the replacement",
                      result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())

    def test_the_bridge_stays_until_the_installed_module_is_listed(self):
        # A rescan that leaves the module out is followed by registering it
        # directly, before the image's copy goes.
        self.env["FIXTURE_LS_SKIPS_MODULE"] = "1"
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(0, self.identifier_counts())
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())
        self.assertIn(["-a", str(self.extension(self.app))],
                      [c["args"] for c in self.calls("pluginkit")])

    def test_an_installed_module_never_listed_stops_the_run_and_releases_the_bridge(self):
        # Nothing can carry the identifier on, so FSKit drops it; the run
        # stops before the repair and leaves no copy of the image registered.
        self.env.update(FIXTURE_LS_SKIPS_MODULE="1", FIXTURE_REFUSE_ADD=str(self.app) + "/")
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("pluginkit lists no registration of the installed extension", result.stderr)
        self.assertEqual(self.calls("install_hygiene"), [])
        self.assertEqual(self.calls("open"), [])
        self.assertEqual(json.loads(self.records_path.read_text()), [])
        self.assertTrue(any(c["args"][0] == "eject" for c in self.calls("diskutil")))

    def test_a_swap_that_fails_puts_the_old_app_back_with_the_identifier(self):
        self.env["FIXTURE_FAIL_SWAP"] = "1"
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("The previous app is back", result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "old")
        self.assertNotIn(0, self.identifier_counts())
        self.assertEqual(json.loads(self.records_path.read_text()), self.installed_record())
        self.assertTrue(any(c["args"][0] == "eject" for c in self.calls("diskutil")))
        self.assertFalse(list(self.root.glob("rotorfs-install.*")))

    def test_the_last_lines_say_when_fskit_has_rotorfs_off(self):
        turn_on = ("Turn RotorFS on in System Settings > General > "
                   "Login Items & Extensions > File System Extensions")
        for status, code, expected in (
            ("disabled", "0", turn_on),
            ("other-copy", "0", "FSKit lists a RotorFS outside " + str(self.app)),
            ("", "1", "FSKit did not report whether RotorFS is on (no answer)"),
        ):
            with self.subTest(status=status):
                self.env.update(FIXTURE_FSKIT_STATUS=status, FIXTURE_FSKIT_EXIT=code)
                result = self.run_install("--no-open")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stdout.count(expected), 1, result.stdout)

    def test_unremoved_record_or_failed_inventory_keeps_old_bundle(self):
        for failure in ("KEEP_INSTALLED_RECORD", "FAIL_INSTALLED_INVENTORY"):
            with self.subTest(failure=failure):
                self.env[failure] = "1"
                self.calls_path.unlink(missing_ok=True)
                (self.root / "installed-cleanup").unlink(missing_ok=True)
                result = self.run_install()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "old")
                self.assertEqual(self.calls("mv"), [])
                self.assertEqual(self.calls("open"), [])
                del self.env[failure]

    def test_approval_required_completes_repair_and_opens_ui(self):
        self.env.update(FIXTURE_SERVICE_STATE="requires-approval", FIXTURE_SERVICE_EXIT="3")
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(self.calls("install_hygiene")), 1)
        self.assertEqual(len(self.calls("open")), 1)
        self.assertEqual(len([c for c in self.calls("RotorFS")
                              if c["args"] == ["--service-register"]]), 1)
        self.assertIn("requires approval", result.stdout)
        self.assertNotIn("verified", result.stdout)
        self.assertFalse(list(self.root.glob("rotorfs-install.*")))

    def test_approval_required_with_no_open_reports_next_step(self):
        self.env.update(FIXTURE_SERVICE_STATE="requires-approval", FIXTURE_SERVICE_EXIT="3")
        result = self.run_install("--no-open")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(self.calls("install_hygiene")), 1)
        self.assertEqual(self.calls("open"), [])
        self.assertIn("requires approval in System Settings > General > Login Items & Extensions.",
                      result.stdout)
        self.assertIn("in Finder to launch the app", result.stdout)
        self.assertNotIn("ready", result.stdout)

    def test_fresh_install_can_require_approval(self):
        self.app.rename(self.root / "unused.app")
        self.records_path.write_text("[]")
        self.env.update(FIXTURE_SERVICE_STATE="requires-approval", FIXTURE_SERVICE_EXIT="3")
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertEqual(len(self.calls("open")), 1)
        self.assertFalse(any(c["args"] == ["--service-unregister"] for c in self.calls("RotorFS")))

    def test_missing_old_service_does_not_block_upgrade(self):
        self.env.update(FIXTURE_UNREGISTER_STATE="not-found", FIXTURE_UNREGISTER_EXIT="4")
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertEqual(len(self.calls("install_hygiene")), 1)
        self.assertEqual(len(self.calls("open")), 1)

    def test_unexpected_unregister_result_keeps_old_bundle(self):
        for state, code in (("not-registered", "1"), ("not-found", "0"),
                            ("enabled", "0"), ("requires-approval", "3")):
            with self.subTest(state=state, code=code):
                self.env.update(FIXTURE_UNREGISTER_STATE=state, FIXTURE_UNREGISTER_EXIT=code)
                self.calls_path.unlink(missing_ok=True)
                result = self.run_install()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "old")
                self.assertEqual(self.calls("mv"), [])
                self.assertEqual(self.calls("install_hygiene"), [])
                self.assertEqual(self.calls("open"), [])

    def test_only_launchds_not_found_status_counts_as_the_agent_gone(self):
        # A lookup that failed is not an absence, whether it answers during
        # the wait after unregistering or at the recheck just before the swap.
        for statuses in ("112 " * 20, "113 112"):
            with self.subTest(statuses=statuses):
                (self.root / "launchctl-statuses").write_text(statuses)
                self.calls_path.unlink(missing_ok=True)
                result = self.run_install()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("launchctl print exited 112", result.stderr)
                self.assertIn("Could not find domain", result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "old")
                self.assertEqual(self.calls("mv"), [])
                self.assertEqual(self.calls("open"), [])

    def test_a_lookup_failure_during_the_wait_keeps_waiting(self):
        (self.root / "launchctl-statuses").write_text("112 0 112")
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "new")
        self.assertGreaterEqual(len(self.calls("launchctl")), 5)

    def test_unexpected_service_result_stops_before_repair_or_ui(self):
        for state, code in (("enabled", "1"), ("requires-approval", "0"),
                            ("not-found", "4"), ("not-registered", "0")):
            with self.subTest(state=state, code=code):
                self.env.update(FIXTURE_SERVICE_STATE=state, FIXTURE_SERVICE_EXIT=code)
                self.calls_path.unlink(missing_ok=True)
                result = self.run_install()
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.calls("install_hygiene"), [])
                self.assertEqual(self.calls("open"), [])

    def test_running_app_with_arguments_is_matched_and_quit(self):
        # macOS launches or restores RotorFS with trailing Cocoa/window flags
        # (such as -NSWindow Frame ... -RotorFSWindowPage connections). APP_PROCESS
        # must match both bare and argument-bearing command lines without
        # matching another executable name that merely shares the prefix.
        for cmdline, expected_quit in (
            ("/Applications/RotorFS.app/Contents/MacOS/RotorFS -NSWindow Frame Main -RotorFSWindowPage connections", True),
            ("/Applications/RotorFS.app/Contents/MacOS/RotorFS", True),
            ("/Applications/RotorFS.app/Contents/MacOS/RotorFSExtra -flag", False),
        ):
            with self.subTest(cmdline=cmdline):
                self.set_record()
                (self.app / "fixture-build").write_text("old")
                self.calls_path.unlink(missing_ok=True)
                (self.root / "app-cmdline").write_text(cmdline)
                result = self.run_install()
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((self.app / "fixture-build").read_text(), "new")
                self.assertEqual(len(self.calls("osascript")), int(expected_quit))
                self.assertEqual(self.calls("pkill"), [])
                self.assertEqual((self.root / "app-cmdline").exists(), not expected_quit)
                (self.root / "app-cmdline").unlink(missing_ok=True)

        # Another user running RotorFS with trailing arguments is also refused
        # before any bundle replacement occurs.
        self.set_record()
        (self.app / "fixture-build").write_text("old")
        self.calls_path.unlink(missing_ok=True)
        (self.root / "app-cmdline").write_text(
            "/Applications/RotorFS.app/Contents/MacOS/RotorFS -RotorFSWindowPage connections"
        )
        self.env["FIXTURE_AGENT_UID"] = "502"
        result = self.run_install()
        del self.env["FIXTURE_AGENT_UID"]
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("another user", result.stderr)
        self.assertEqual((self.app / "fixture-build").read_text(), "old")
        self.assertEqual(self.calls("osascript"), [])
        self.assertEqual(self.calls("mv"), [])


def run_installer_shard(names):
    return subprocess.run(
        [sys.executable, __file__, "-v", *names],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )


def run_parallel_installer_tests(workers):
    # Use unittest's usual case discovery. Each case has its own installer
    # fixture, and each shard runs in a separate Python process.
    suites = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    names = [case.id().removeprefix("__main__.") for suite in suites for case in suite]
    if not names:
        sys.exit("No installer tests discovered")
    # Each run starts hundreds of processes, so workers past the CPU count
    # only stretch every run.
    workers = min(workers, len(names), os.cpu_count() or 1)
    shards = [names[index::workers] for index in range(workers)]

    start = time.perf_counter()
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(run_installer_shard, shards))
    elapsed = time.perf_counter() - start
    for result in results:
        print(result.stdout, end="")
    if any(result.returncode != 0 for result in results):
        return 1
    print(f"Ran {len(names)} installer tests in {elapsed:.3f}s with {workers} workers")
    return 0


if __name__ == "__main__":
    # Explicit unittest arguments still select and run tests the usual way.
    if len(sys.argv) == 1:
        try:
            workers = int(os.environ.get("ROTORFS_INSTALLER_TEST_WORKERS", "1"))
        except ValueError:
            sys.exit("ROTORFS_INSTALLER_TEST_WORKERS must be a positive integer")
        if workers < 1:
            sys.exit("ROTORFS_INSTALLER_TEST_WORKERS must be a positive integer")
        if workers > 1:
            sys.exit(run_parallel_installer_tests(workers))
    unittest.main()
