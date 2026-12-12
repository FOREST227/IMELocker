"""Pure fixtures: no keychain access, GitHub requests, real signing or disk images."""
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PLIST = ROOT / 'Resources/Info.plist'
TAG = 'v' + plistlib.loads(PLIST.read_bytes())['CFBundleShortVersionString']
DMGS = [f'IMELocker-{TAG}-{arch}.dmg' for arch in ('universal', 'x86_64', 'arm64')]
MANIFEST = 'SHA256SUMS.txt'

GH = r'''#!/bin/bash
set -eu
echo "$*" >> calls.log
state="$(cat state)"
case "$1 $2" in
  "api repos/"*/commits/*)
    if [[ "$SCENARIO" == moved || ( "$SCENARIO" == moved_late && "$state" == draft ) ]]; then
      echo moved
    else
      echo "$GITHUB_SHA"
    fi;;
  "api --paginate")
    case "$3" in
      */releases\?*)
        case "$state" in
          published) printf '72\tfalse\n';;
          draft) printf '72\ttrue\n';;
          missing) ;;
          unknown) echo invalid;;
          inaccessible) exit 1;;
          duplicate) printf '72\ttrue\n73\ttrue\n';;
          *) exit 2;;
        esac;;
      */releases/72/assets\?*) cat remote/assets;;
      *) exit 2;;
    esac;;
  "api -H")
    [[ "$3" == 'Accept: application/octet-stream' ]]
    cat "remote/${4##*/}"
    if [[ "$SCENARIO" == changed ]]; then echo "99 extra" >> remote/assets; fi;;
  "release create")
    [[ "$state" == missing ]]
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == --notes-file ]]; then cp "$2" uploaded-notes; break; fi
      shift
    done
    echo draft > state;;
  "release upload") [[ "$state" == draft && "$SCENARIO" != upload_fail ]];;
  "release edit") [[ "$state" == draft && "$4" == --draft=false ]]; echo published > state;;
  *) exit 2;;
esac
'''


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.calls_file = self.root / 'calls.log'
        self.build = self.root / 'build'
        self.build.mkdir()
        self.remote = self.root / 'remote'
        self.remote.mkdir()
        (self.root / 'Resources').mkdir()
        shutil.copy2(PLIST, self.root / 'Resources/Info.plist')
        (self.root / 'docs/releases').mkdir(parents=True)
        (self.root / f'docs/releases/{TAG}.md').write_text('Fixture release notes\n')
        shutil.copytree(ROOT / 'scripts', self.root / 'scripts')
        # Test the release state machine independently. test_build.py exercises
        # the actual read-back script using stubbed macOS command-line tools.
        (self.root / 'scripts/verify_dmg.sh').write_text(
            'echo "verify $2" >> calls.log\n[[ -s "$1" && "$SCENARIO" != invalid_dmg ]]\n')
        (self.root / 'gh').write_text(GH)
        (self.root / 'gh').chmod(0o755)
        lines = []
        for i, name in enumerate(DMGS, 1):
            data = f'fixture-{i}'.encode()
            (self.build / name).write_bytes(data)
            (self.remote / str(i)).write_bytes(data)
            lines.append(f'{hashlib.sha256(data).hexdigest()}  {name}\n')
        self.content = ''.join(lines).encode()
        self.digest = hashlib.sha256(self.content).hexdigest()
        (self.remote / '4').write_bytes(self.content)
        (self.remote / 'assets').write_text(''.join(
            f'{i}\t{name}\n' for i, name in enumerate(DMGS + [MANIFEST], 1)))
        self.calls_file.touch()

    def run_release(self, state='draft', *args, scenario='', accepted='', distribution='developer-id', **extra):
        (self.root / 'state').write_text(state)
        result = subprocess.run(
            ['bash', 'scripts/publish_release.sh', TAG, *args],
            cwd=self.root, capture_output=True, text=True,
            env=dict(PATH=str(self.root) + ':' + os.environ['PATH'], TMPDIR=str(self.root),
                     IMELOCKER_DISTRIBUTION=distribution, IMELOCKER_ACCEPTED_TAG=accepted,
                     IMELOCKER_SIGN_IDENTITY='Developer ID Application: Fixture (FAKE)',
                     SCENARIO=scenario, **extra))
        self.calls = self.calls_file.read_text()
        return result

    def test_published_release_is_never_overwritten(self):
        result = self.run_release('published')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('upload', self.calls)
        self.assertNotIn('edit', self.calls)
        self.assertNotIn('delete', self.calls)
        self.assertFalse((self.build / MANIFEST).exists())

    def test_failed_upload_stays_draft(self):
        result = self.run_release(scenario='upload_fail')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('release upload', self.calls)
        self.assertNotIn('release edit', self.calls)

    def test_new_release_uploads_only_to_draft(self):
        result = self.run_release('missing')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('--draft --verify-tag', self.calls)
        self.assertIn('build/SHA256SUMS.txt', self.calls)
        self.assertLess(self.calls.index('release create'), self.calls.index('release upload'))
        self.assertNotIn('release edit', self.calls)
        self.assertNotIn('delete', self.calls)
        self.assertEqual((self.build / MANIFEST).read_bytes(), self.content)
        self.assertIn(self.digest, result.stdout)

    def test_query_failures_never_create_or_replace_a_draft(self):
        for state in ['inaccessible', 'unknown', 'duplicate']:
            with self.subTest(state=state):
                result = self.run_release(state)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('release ', self.calls)

    def test_local_build_is_not_a_release(self):
        result = self.run_release(distribution='local')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls, '')

    def test_verified_remote_draft_promotes_without_reupload_or_local_files(self):
        shutil.rmtree(self.build)
        result = self.run_release('draft', '--publish', self.digest, accepted=TAG)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.count('api -H'), 4)
        self.assertEqual(self.calls.count('verify '), 3)
        self.assertNotIn('release upload', self.calls)
        self.assertEqual(self.calls.splitlines()[-1], f'release edit {TAG} --draft=false')

    def test_promotion_requires_matching_approval_and_assets(self):
        for state, approved, digest, scenario in [
            ('missing', TAG, self.digest, ''), ('draft', '', self.digest, ''),
            ('draft', TAG + '-wrong', self.digest, ''), ('draft', TAG, '0' * 64, ''),
            ('draft', TAG, self.digest, 'invalid_dmg'), ('draft', TAG, self.digest, 'changed'),
        ]:
            with self.subTest(state=state, approved=approved, scenario=scenario):
                result = self.run_release(state, '--publish', digest, accepted=approved, scenario=scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('release ', self.calls)

    def test_modified_remote_bytes_block_promotion(self):
        (self.remote / '1').write_bytes(b'not the reviewed image')
        result = self.run_release('draft', '--publish', self.digest, accepted=TAG)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('checksum mismatch', result.stderr)
        self.assertNotIn('release edit', self.calls)

    def tag_push(self, state='missing', scenario='', **overrides):
        (self.build / MANIFEST).write_bytes(self.content)
        env = dict(GITHUB_ACTIONS='true', GITHUB_EVENT_NAME='push', GITHUB_REF_TYPE='tag',
                   GITHUB_REF_NAME=TAG, GITHUB_SHA='a' * 40, IMELOCKER_PUBLIC_ONLY='0')
        env.update(overrides)
        return self.run_release(state, '--from-tag', self.digest, scenario=scenario,
                                distribution='local', **env)

    def test_tag_push_publishes_verified_draft(self):
        result = self.tag_push()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('--clobber', self.calls)
        self.assertLess(self.calls.index('release create'), self.calls.index('release upload'))
        self.assertLess(self.calls.index('release upload'), self.calls.index('api -H'))
        self.assertLess(self.calls.rindex('api -H'), self.calls.index('release edit'))
        self.assertEqual(self.calls.count('api -H'), 4)
        self.assertEqual(self.calls.count('verify '), 6)
        self.assertIn('Fixture release notes', (self.root / 'uploaded-notes').read_text())
        self.assertIn('ad-hoc', (self.root / 'uploaded-notes').read_text())

    def test_tag_push_without_notes_has_download_and_signature_info(self):
        (self.root / f'docs/releases/{TAG}.md').unlink()
        result = self.tag_push()
        self.assertEqual(result.returncode, 0, result.stderr)
        notes = (self.root / 'uploaded-notes').read_text()
        self.assertIn(DMGS[0], notes)
        self.assertIn('ad-hoc', notes)

    def test_tag_push_requires_real_matching_event(self):
        for override in [dict(GITHUB_ACTIONS='false'), dict(GITHUB_EVENT_NAME='workflow_dispatch'),
                         dict(GITHUB_REF_TYPE='branch'), dict(GITHUB_REF_NAME='v9.9.9'),
                         dict(IMELOCKER_PUBLIC_ONLY='1')]:
            with self.subTest(override=override):
                self.assertNotEqual(self.tag_push(**override).returncode, 0)
                self.assertNotIn('release ', self.calls)

    def test_tag_push_never_replaces_an_existing_release_or_draft(self):
        self.assertEqual(self.tag_push('published').returncode, 0)
        self.assertNotEqual(self.tag_push('draft').returncode, 0)
        self.assertNotEqual(self.tag_push('inaccessible').returncode, 0)
        self.assertNotIn('release ', self.calls)

    def test_tag_push_rejects_replaced_artifact_and_moved_ref(self):
        self.assertNotEqual(self.tag_push(scenario='moved').returncode, 0)
        (self.build / DMGS[0]).write_bytes(b'changed in transit')
        self.assertNotEqual(self.tag_push().returncode, 0)
        self.assertNotIn('release ', self.calls)

    def test_tag_push_keeps_draft_if_verification_fails(self):
        for scenario in ['upload_fail', 'changed', 'moved_late']:
            with self.subTest(scenario=scenario):
                self.assertNotEqual(self.tag_push(scenario=scenario).returncode, 0)
                self.assertNotIn('release edit', self.calls)
        (self.remote / '2').write_bytes(b'corrupt')
        self.assertNotEqual(self.tag_push().returncode, 0)
        self.assertNotIn('release edit', self.calls)
