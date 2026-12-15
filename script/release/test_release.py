"""Exercise publication failure boundaries without GitHub or signing credentials.

publish.sh runs against a fake `gh` that records every call and fails where a
case says to. A published release, a draft for other source or of the other
kind, a moved or replaced tag, a failed listing, a rejected notarization, a
wrong hash, build or version, missing notes, a failed upload, an extra asset,
or a pre-release flag that is missing, malformed or says a beta is not one,
must never make a release visible. The asset name carries the build, and the
receipt records the app's and the image's notarizations.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / 'publish.sh'
CHANGELOG_SCRIPT = Path(__file__).resolve().parent / 'changelog.py'
# The trademark notice of the website's footer, which the notes end with.
FOOTER_NOTICE = re.search(
    r'<p>([^<]*are trademarks of Apple Inc\.[^<]*)</p>',
    (SCRIPT.parents[2] / 'site/src/_partials/footer.html').read_text()).group(1)
CHANGELOG = """# Changelog

## Unreleased

- Not released yet.

## 0.1.3 — 2026-01-02 (build 3)

- The fixture's note.

## 0.1.2 — 2026-01-01 (build 2)

- An older note.
"""
FAKE_GH = '''#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
with open('calls.jsonl', 'a') as f: f.write(json.dumps(args) + '\\n')
case = os.environ['CASE']
if args[0] == 'api':
    if '--paginate' in args:
        if case == 'api_error': sys.exit(1)
        if case in ('published', 'draft', 'wrong_draft', 'beta_draft', 'beta_draft_not_prerelease', 'draft_prerelease',
                    'prerelease_draft', 'draft_not_prerelease'):
            prerelease = 'true' if case in ('beta_draft', 'draft_prerelease', 'prerelease_draft') else 'false'
            print('1\\t' + ('false' if case == 'published' else 'true') + '\\t' + ('b' * 40 if case == 'wrong_draft' else 'a' * 40) + '\\t' + prerelease)
    elif '/git/ref/tags/' in args[1]: print('d' * 40 if case == 'replaced_tag_object' else 'c' * 40)
    else: print('b' * 40 if case == 'moved_tag' else 'a' * 40)
elif args[:2] == ['release', 'upload'] and case == 'upload_error': sys.exit(1)
elif args[:2] == ['release', 'view']:
    assets = [{'name': p.name, 'size': p.stat().st_size} for p in pathlib.Path('release-assets').iterdir()]
    if case == 'extra_asset': assets.append({'name': 'unexpected', 'size': 0})
    print(json.dumps({'assets': assets}))
'''


class _Unset:
    def __repr__(self): return 'unset'


UNSET = _Unset()


class ReleaseTests(unittest.TestCase):
    def run_case(self, case, success, tag='v0.1.3', prerelease=None):
        # release.yml passes true for a beta, and for every tag where the
        # repository publishes each one as a pre-release.
        if prerelease is None:
            prerelease = 'true' if '-beta.' in tag else 'false'
        asset = f'RotorFS-{tag[1:]}-3.dmg'
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'gh').write_text(FAKE_GH)
            (root / 'gh').chmod(0o755)
            assets = root / 'release-assets'
            assets.mkdir()
            (assets / asset).write_bytes(b'fixture')
            (assets / 'SHA256SUMS').write_text(hashlib.sha256(b'fixture').hexdigest() + '  ' + asset + '\n')
            (assets / 'release.json').write_text(json.dumps({
                'tag': tag, 'commit': 'a' * 40, 'tag_object': 'c' * 40,
                'version': '0.1.4' if case == 'wrong_version' else '0.1.3', 'asset': asset,
                'build': '4' if case == 'wrong_build' else '3',
                'notarization': {
                    'app': {'status': 'Invalid' if case == 'app_rejected' else 'Accepted'},
                    'image': {'status': 'Invalid' if case == 'image_rejected' else 'Accepted'},
                },
            }))
            if case == 'bad_hash': (assets / asset).write_bytes(b'changed')
            changelog = CHANGELOG.replace('## 0.1.3', '## 0.1.30') if case == 'no_notes' else CHANGELOG
            if case == 'beta_no_notes': changelog = changelog.replace('- Not released yet.\n', '')
            (root / 'CHANGELOG.md').write_text(changelog)
            env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'],
                       GH_TOKEN='test', GH_REPO='test/test', RELEASE_TAG=tag,
                       RELEASE_SHA='a' * 40, RELEASE_TAG_OBJECT='c' * 40, RUNNER_TEMP=directory, CASE=case)
            env.pop('RELEASE_PRERELEASE', None)
            if prerelease is not UNSET: env['RELEASE_PRERELEASE'] = prerelease
            result = subprocess.run(['bash', str(SCRIPT)], cwd=root, env=env, capture_output=True, text=True)
            calls = [json.loads(line) for line in (root / 'calls.jsonl').read_text().splitlines()] if (root / 'calls.jsonl').exists() else []
            published = any(c[:2] == ['release', 'edit'] for c in calls)
            self.assertEqual(result.returncode == 0, success, result.stderr + str(calls))
            self.assertEqual(published, success)
            if case in ('published', 'wrong_draft', 'moved_tag', 'replaced_tag_object', 'api_error',
                        'app_rejected', 'image_rejected', 'wrong_version', 'wrong_build', 'bad_hash',
                        'no_notes', 'beta_draft_not_prerelease', 'draft_prerelease', 'draft_not_prerelease',
                        'malformed', 'bad_prerelease'):
                self.assertFalse(any(c[:2] == ['release', 'upload'] for c in calls))
            if case in ('no_notes', 'beta_no_notes', 'wrong_build', 'app_rejected', 'image_rejected',
                        'bad_hash', 'malformed', 'bad_prerelease'):
                # Refused before GitHub is asked anything.
                self.assertEqual(calls, [])
            creates = [c for c in calls if c[:2] == ['release', 'create']]
            if case == 'new':
                self.assertEqual(len(creates), 1)
                notes = Path(creates[0][creates[0].index('--notes-file') + 1]).read_text()
                self.assertTrue(notes.startswith('- The fixture\'s note.\n'), notes)
                self.assertIn('signed and notarized', notes)
                # The notes say how a person installs and updates it: the
                # disk image and Applications, on Macs that can run it.
                self.assertIn('drag RotorFS onto Applications', notes)
                self.assertIn('Thunderbolt 5', notes)
                # They end with the website footer's trademark notice.
                self.assertTrue(notes.endswith(f'\n\n{FOOTER_NOTICE}\n'), notes)
                self.assertNotIn('install_release.sh', notes)
                self.assertNotIn('Not released yet', notes)
                self.assertNotIn('An older note', notes)
                self.assertEqual(creates[0][creates[0].index('--title') + 1], 'RotorFS 0.1.3')
                self.assertNotIn('--prerelease', creates[0])
            if case == 'beta_new':
                # A beta is labeled as one and its notes are the Unreleased section.
                self.assertEqual(len(creates), 1)
                self.assertEqual(creates[0][creates[0].index('--title') + 1], 'RotorFS 0.1.3 beta 2')
                self.assertIn('--prerelease', creates[0])
                notes = Path(creates[0][creates[0].index('--notes-file') + 1]).read_text()
                self.assertTrue(notes.startswith('Beta 2 of RotorFS 0.1.3, for testing before 0.1.3 is released.\n\n- Not released yet.\n'), notes)
                self.assertNotIn("The fixture's note", notes)
            if case == 'prerelease_new':
                # A release published as a pre-release keeps its title and its
                # version's notes, under a line saying what it is.
                self.assertEqual(len(creates), 1)
                self.assertEqual(creates[0][creates[0].index('--title') + 1], 'RotorFS 0.1.3')
                self.assertIn('--prerelease', creates[0])
                notes = Path(creates[0][creates[0].index('--notes-file') + 1]).read_text()
                self.assertTrue(notes.startswith('A pre-release of RotorFS 0.1.3, for testing before 0.1.3 is released.\n\n- The fixture\'s note.\n'), notes)
                self.assertNotIn('Not released yet', notes)

    def test_new_release(self): self.run_case('new', True)
    def test_new_beta(self): self.run_case('beta_new', True, tag='v0.1.3-beta.2')
    def test_new_release_as_a_prerelease(self): self.run_case('prerelease_new', True, prerelease='true')
    def test_resume_prerelease_draft(self): self.run_case('prerelease_draft', True, prerelease='true')
    def test_a_release_draft_is_never_resumed_as_a_prerelease(self):
        self.run_case('draft_not_prerelease', False, prerelease='true')
    def test_a_missing_or_contradictory_prerelease_flag_is_refused(self):
        # Refused before GitHub is asked anything: release.yml always says
        # true or false, and a beta is always a pre-release.
        for tag, prerelease in (('v0.1.3', UNSET), ('v0.1.3', ''), ('v0.1.3', 'yes'), ('v0.1.3', 'True'),
                                ('v0.1.3', '1'), ('v0.1.3', 'true\n'), ('v0.1.3-beta.2', UNSET),
                                ('v0.1.3-beta.2', 'false'), ('v0.1.3-beta.2', 'TRUE')):
            with self.subTest(tag=tag, prerelease=prerelease):
                self.run_case('bad_prerelease', False, tag=tag, prerelease=prerelease)
    def test_beta_failures_never_publish(self):
        for case, tag in (('beta_no_notes', 'v0.1.3-beta.2'), ('wrong_version', 'v0.1.3-beta.2'),
                          ('malformed', 'v0.1.3-beta.0'), ('malformed', 'v0.1.3-rc.1'),
                          ('malformed', 'v0.1.3-beta.1x'), ('malformed', 'v0.1.3-beta.1\n')):
            with self.subTest(case=case, tag=tag): self.run_case(case, False, tag=tag)
    def test_resume_draft(self): self.run_case('draft', True)
    def test_resume_beta_draft(self): self.run_case('beta_draft', True, tag='v0.1.3-beta.2')
    def test_drafts_of_the_other_kind_are_refused(self):
        self.run_case('beta_draft_not_prerelease', False, tag='v0.1.3-beta.2')
        self.run_case('draft_prerelease', False)
    def test_failures_never_publish(self):
        for case in ('published', 'wrong_draft', 'moved_tag', 'replaced_tag_object', 'api_error',
                     'app_rejected', 'image_rejected', 'wrong_version', 'wrong_build', 'bad_hash',
                     'upload_error', 'extra_asset', 'no_notes'):
            with self.subTest(case=case): self.run_case(case, False)


def load_changelog():
    spec = importlib.util.spec_from_file_location('changelog', CHANGELOG_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ChangelogTests(unittest.TestCase):
    """The release notes are one version's section of CHANGELOG.md, exactly."""

    def test_the_section_under_the_version_heading(self):
        section = load_changelog().section
        self.assertEqual(section(CHANGELOG, '0.1.3'), "- The fixture's note.")
        self.assertEqual(section(CHANGELOG, '0.1.2'), '- An older note.')

    def test_a_version_is_matched_whole(self):
        section = load_changelog().section
        self.assertEqual(section(CHANGELOG.replace('## 0.1.3', '## 0.1.30'), '0.1.3'), '')
        self.assertEqual(section('## 0.1.3\n\n- Bare heading.\n', '0.1.3'), '- Bare heading.')

    def test_unreleased_has_its_notes_and_empty_sections_have_none(self):
        section = load_changelog().section
        self.assertEqual(section(CHANGELOG, 'Unreleased'), '- Not released yet.')
        self.assertEqual(section('## 0.1.3 — 2026-01-02\n\n## 0.1.2\n\n- Older.\n', '0.1.3'), '')

    def run_script(self, version, text):
        return subprocess.run(['python3', str(CHANGELOG_SCRIPT), version], input=text,
                              capture_output=True, text=True)

    def test_the_script_fails_closed(self):
        found = self.run_script('0.1.3', CHANGELOG)
        self.assertEqual((found.returncode, found.stdout), (0, "- The fixture's note.\n"))
        unreleased = self.run_script('Unreleased', CHANGELOG)
        self.assertEqual((unreleased.returncode, unreleased.stdout), (0, '- Not released yet.\n'))
        for version, text in (('0.1.4', CHANGELOG), ('0.1.3', ''), ('v0.1.3', CHANGELOG),
                              ('Unreleased', CHANGELOG.replace('- Not released yet.\n', ''))):
            with self.subTest(version=version):
                missing = self.run_script(version, text)
                self.assertEqual((missing.returncode, missing.stdout), (1, ''))


if __name__ == '__main__':
    unittest.main()
