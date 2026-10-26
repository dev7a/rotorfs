"""Exercise the release receipt without Xcode, Apple or a real disk image.

script/package_dmg.sh calls script/release/receipt.sh for the two files that
travel with a release DMG. Everything it decides — the tag must name the
version, the image's name must carry the build, both notarizations must have
been accepted, the sum is over the shipped bytes — is checked here against
fixtures, so the logic is covered by the ordinary test gate and not only by a
real signed build.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / 'receipt.sh'
IMAGE_BYTES = b'not really a disk image'


class ReceiptTests(unittest.TestCase):
    def run_receipt(self, *, version='0.4.2', tag='v0.4.2', build='7', dmg_name=None,
                    app_status='Accepted', image_status='Accepted', write_image=True,
                    sha='a' * 40, tag_object='b' * 40):
        directory = tempfile.mkdtemp()
        self.addCleanup(lambda: subprocess.run(['rm', '-rf', directory], check=True))
        root = Path(directory)
        assets = root / 'release-assets'
        assets.mkdir()
        name = dmg_name or f'RotorFS-{version}-7.dmg'
        if write_image:
            (assets / name).write_bytes(IMAGE_BYTES)
        (root / 'notary-app.json').write_text(json.dumps(
            {'id': 'app-submission', 'status': app_status, 'message': 'Processing complete'}))
        (root / 'notary-image.json').write_text(json.dumps(
            {'id': 'image-submission', 'status': image_status, 'message': 'Processing complete'}))
        env = dict(os.environ, RELEASE_TAG=tag, RELEASE_SHA=sha, RELEASE_TAG_OBJECT=tag_object,
                   VERSION=version, BUILD_NUMBER=build, TEAM_ID='ABCDE12345',
                   BUNDLE_IDENTIFIER='com.dev7a.RotorFS', MINIMUM_MACOS='27.0',
                   NOTARY_APP_JSON=str(root / 'notary-app.json'),
                   NOTARY_IMAGE_JSON=str(root / 'notary-image.json'),
                   XCODE_VERSION='Xcode 27.0\nBuild version 27A266a')
        result = subprocess.run(['bash', str(SCRIPT), str(assets), name],
                                env=env, capture_output=True, text=True)
        return result, assets, name

    def test_writes_the_sum_and_the_receipt(self):
        result, assets, name = self.run_receipt()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            (assets / 'SHA256SUMS').read_text(),
            hashlib.sha256(IMAGE_BYTES).hexdigest() + '  ' + name + '\n')
        receipt = json.loads((assets / 'release.json').read_text())
        self.assertEqual(receipt['tag'], 'v0.4.2')
        self.assertEqual(receipt['commit'], 'a' * 40)
        self.assertEqual(receipt['tag_object'], 'b' * 40)
        self.assertEqual(receipt['version'], '0.4.2')
        self.assertEqual(receipt['build'], '7')
        self.assertEqual(receipt['asset'], name)
        self.assertEqual(receipt['architecture'], 'arm64')
        self.assertEqual(receipt['minimum_macos'], '27.0')
        self.assertEqual(receipt['team_id'], 'ABCDE12345')
        self.assertEqual(receipt['bundle_identifier'], 'com.dev7a.RotorFS')
        self.assertEqual(set(receipt['notarization']), {'app', 'image'})
        self.assertEqual(receipt['notarization']['app']['id'], 'app-submission')
        self.assertEqual(receipt['notarization']['image']['id'], 'image-submission')
        self.assertIn('27A266a', receipt['xcode'])

    def test_a_beta_names_its_image_and_keeps_the_version(self):
        result, assets, name = self.run_receipt(tag='v0.4.2-beta.3',
                                                dmg_name='RotorFS-0.4.2-beta.3-7.dmg')
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = json.loads((assets / 'release.json').read_text())
        self.assertEqual((receipt['tag'], receipt['version'], receipt['asset']),
                         ('v0.4.2-beta.3', '0.4.2', 'RotorFS-0.4.2-beta.3-7.dmg'))

    def test_refusals_write_nothing(self):
        cases = {
            'tag names another version': dict(tag='v0.4.3'),
            'tag is not a release tag': dict(tag='v0.4.2-rc1', version='0.4.2-rc1'),
            'beta tag is malformed': dict(tag='v0.4.2-beta.0', dmg_name='RotorFS-0.4.2-beta.0-7.dmg'),
            'beta of another version': dict(tag='v0.4.3-beta.1', dmg_name='RotorFS-0.4.3-beta.1-7.dmg'),
            'beta number with a suffix': dict(tag='v0.4.2-beta.1x', dmg_name='RotorFS-0.4.2-beta.1x-7.dmg'),
            'beta image without its label': dict(tag='v0.4.2-beta.1'),
            'release image with a beta label': dict(dmg_name='RotorFS-0.4.2-beta.1-7.dmg'),
            'commit is not a hash': dict(sha='HEAD'),
            'tag object is not a hash': dict(tag_object='refs/tags/v0.4.2'),
            'image is named something else': dict(dmg_name='RotorFS.dmg'),
            'image names another build': dict(build='8'),
            'build is not a number': dict(build='7a', dmg_name='RotorFS-0.4.2-7a.dmg'),
            'image is missing': dict(write_image=False),
            'the app was not notarized': dict(app_status='Invalid'),
            'the image was not notarized': dict(image_status='Rejected'),
        }
        for name, arguments in cases.items():
            with self.subTest(case=name):
                result, assets, _ = self.run_receipt(**arguments)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertFalse((assets / 'SHA256SUMS').exists())
                self.assertFalse((assets / 'release.json').exists())


if __name__ == '__main__':
    unittest.main()
