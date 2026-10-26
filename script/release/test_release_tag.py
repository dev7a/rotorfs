"""Verify release tags against an isolated set of approved public keys.

The GnuPG binary is resolved the way script/release/verify-tag.sh resolves it,
because PATH on a development Mac can lead to an older GnuPG, which cannot
read a modern keybox.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / 'verify-tag.sh'


def gpg_program():
    for candidate in ('/opt/homebrew/bin/gpg', 'gpg'):
        found = shutil.which(candidate)
        if found:
            return found
    return None


class TagTests(unittest.TestCase):
    def test_only_approved_signed_annotated_tags_pass(self):
        gpg = gpg_program()
        if gpg is None:
            self.skipTest('no gpg on this machine, so tag verification cannot be exercised')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / 'gpg'
            home.mkdir(mode=0o700)
            env = dict(os.environ, GNUPGHOME=str(home), GIT_CONFIG_NOSYSTEM='1',
                       GIT_CONFIG_GLOBAL=os.devnull, GIT_AUTHOR_NAME='Test',
                       GIT_AUTHOR_EMAIL='test@example.invalid', GIT_COMMITTER_NAME='Test',
                       GIT_COMMITTER_EMAIL='test@example.invalid', GPG_PROGRAM=gpg)

            def run(*args):
                return subprocess.check_output(args, cwd=root, env=env, stderr=subprocess.DEVNULL)

            run('git', 'init', '-q')
            run('git', '-c', 'commit.gpgsign=false', 'commit', '--allow-empty', '-qm', 'fixture')
            for user in ('Approved <approved@example.invalid>', 'Other <other@example.invalid>'):
                run(gpg, '--batch', '--pinentry-mode', 'loopback', '--passphrase', '',
                    '--quick-generate-key', user, 'ed25519', 'sign', '1d')
            keys = root / 'approved.asc'
            keys.write_bytes(run(gpg, '--armor', '--export', 'approved@example.invalid'))
            signed = [('approved@example.invalid', 'v1.0.0'), ('other@example.invalid', 'v1.0.1'),
                      ('approved@example.invalid', 'v1.1.0-beta.1'), ('other@example.invalid', 'v1.1.0-beta.2')]
            # Signed by the approved key, but not a release or beta tag.
            malformed = ['v1.1.0-beta', 'v1.1.0-beta.0', 'v1.1.0-beta.01', 'v1.1.0-alpha.1', 'v1.1.0-rc.1']
            signed += [('approved@example.invalid', tag) for tag in malformed]
            for signer, tag in signed:
                run('git', '-c', f'gpg.program={gpg}', '-c', f'user.signingkey={signer}',
                    'tag', '-s', tag, '-m', signer)
            # The approved beta signature, pointed at under other names.
            beta_object = run('git', 'rev-parse', 'refs/tags/v1.1.0-beta.1').decode().strip()
            for renamed in ('v1.1.0', 'v1.1.0-beta.7'):
                run('git', 'update-ref', f'refs/tags/{renamed}', beta_object)
            run('git', 'tag', '-a', 'v1.0.2', '-m', 'unsigned')
            run('git', 'tag', 'v1.0.3')
            try:
                cases = [('v1.0.0', True), ('v1.0.1', False), ('v1.0.2', False), ('v1.0.3', False),
                         ('v1.1.0-beta.1', True), ('v1.1.0-beta.2', False)]
                cases += [(tag, False) for tag in malformed + ['v1.1.0', 'v1.1.0-beta.7']]
                for tag, accepted in cases:
                    with self.subTest(tag=tag):
                        result = subprocess.run(['bash', str(SCRIPT), tag, str(keys)], cwd=root,
                                                env=env, capture_output=True, text=True)
                        self.assertEqual(result.returncode == 0, accepted, result.stderr)
            finally:
                # The isolated agent must not outlive its temporary home.
                subprocess.run([str(Path(gpg).with_name('gpgconf')), '--kill', 'gpg-agent'],
                               cwd=root, env=env, check=False,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == '__main__':
    unittest.main()
