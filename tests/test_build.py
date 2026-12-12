"""Exercise build failure paths without compiling or modifying the working app."""
import os
import pathlib
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
VERSION = plistlib.loads((ROOT / 'Resources/Info.plist').read_bytes())['CFBundleShortVersionString']
DEV = dict(IMELOCKER_DISTRIBUTION='developer-id',
           IMELOCKER_SIGN_IDENTITY='Developer ID Application: Fixture (FAKE)',
           IMELOCKER_NOTARY_PROFILE='fixture')

class BuildTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        for name in ('build.sh', 'scripts', 'Resources', 'src'):
            source = ROOT / name
            if source.is_dir():
                shutil.copytree(source, self.root / name)
            else:
                shutil.copy2(source, self.root / name)
        tools = self.root / 'tools'
        tools.mkdir()
        self.calls = self.root / 'commands.log'
        self.xcode = self.root / 'Xcode Stub.app/Contents/Developer'
        executable = self.xcode / 'usr/bin/xcodebuild'
        executable.parent.mkdir(parents=True)
        executable.touch(mode=0o755)
        stubs = {
            'xcode-select': 'echo "$SELECTED_XCODE"',
            'xcrun': '''case "$1" in
  --sdk) echo /fake-sdk ;;
  notarytool) printf '{"status":"%s"}' "${NOTARY_RESULT:-Accepted}" ;;
  stapler) [[ "${STAPLER_FAIL:-}" != "$2" ]] ;;
  *) exit 1 ;;
esac''',
            'swiftc': '''out=; arch=
echo "developer=${DEVELOPER_DIR:-}" >> "$CALLS"
while (($#)); do
 case "$1" in -o) out="$2"; shift;; -target) arch="${2%%-*}"; shift;; esac
 shift
done
echo "$arch" >> "$BUILD_TEST_LOG"
[[ "$arch" != "${FAIL_ARCH:-}" ]] || exit 1
printf '%s\\n' "$arch" > "$out"
chmod +x "$out"''',
            'lipo': '''if [[ "$1" == "-archs" ]]; then cat "$2"; exit; fi
if [[ "$1" == "-create" ]]; then cat "$4" "$5" | tr '\\n' ' ' > "$3"; chmod +x "$3"; exit; fi
exit 1''',
            'codesign': '''[[ "${FAIL_SIGN:-0}" != 1 ]] || exit 1
if [[ "$1" == "-dv" && "${BAD_IDENTITY:-0}" == 0 ]]; then
  echo "Authority=$IMELOCKER_SIGN_IDENTITY"
  echo 'Timestamp=fixture'
  echo 'flags=0x10000(runtime)'
fi''',
            'hdiutil': '''case "$1" in
  create)
    while [[ "$1" != "-srcfolder" ]]; do shift; done
    cp -R "$2" "$FAKE_DMG"
    echo fixture > "${!#}" ;;
  verify) [[ -s "$2" ]] ;;
  attach)
    [[ "$*" == *-readonly* ]]
    ln -s "$FAKE_DMG/输入法锁定.app" "${!#}/输入法锁定.app"
    ln -s "${LINK_TARGET:-/Applications}" "${!#}/Applications" ;;
  detach)
    rm "$2/Applications" "$2/输入法锁定.app" ;;
  *) exit 1 ;;
esac''',
        }
        for name, body in stubs.items():
            path = tools / name
            path.write_text('#!/bin/bash\nset -eu\necho "${0##*/} $*" >> "$CALLS"\n' + body + '\n')
            path.chmod(0o755)
        self.env = dict(PATH=str(tools) + ':' + os.environ['PATH'], TMPDIR=str(self.root),
                        BUILD_TEST_LOG=str(self.root / 'compiles.log'), CALLS=str(self.calls),
                        FAKE_DMG=str(self.root / 'fake-dmg'), SELECTED_XCODE=str(self.xcode))

    def run_script(self, *args, **env):
        return subprocess.run(['bash', *args], cwd=self.root,
                              env=dict(self.env, **env), capture_output=True, text=True)

    def test_universal_must_fail_when_intel_compilation_fails(self):
        result = self.run_script('build.sh', '--target', 'universal', FAIL_ARCH='x86_64')
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_unknown_target_is_rejected(self):
        result = self.run_script('build.sh', '--target', 'typo')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse((self.root / 'compiles.log').exists())

    def test_signing_failure_is_fatal(self):
        result = self.run_script('build.sh', '--target', 'arm64', FAIL_SIGN='1')
        self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_all_compiles_each_architecture_once(self):
        result = self.run_script('build.sh', '--target', 'all')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertCountEqual((self.root / 'compiles.log').read_text().splitlines(), ['arm64', 'x86_64'])
        for arch, expected in [('arm64', {'arm64'}), ('x86_64', {'x86_64'}),
                               ('universal', {'arm64', 'x86_64'})]:
            binary = self.root / 'build' / arch / '输入法锁定.app/Contents/MacOS/InputSourceLock'
            self.assertTrue(binary.exists(), str(binary))
            self.assertEqual(set(binary.read_text().split()), expected)

    def test_release_version_mismatch_fails_before_compiling(self):
        result = self.run_script('scripts/build_dmg.sh', '999.0.0', 'arm64')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / 'compiles.log').exists(), 'Version mismatch must fail before build')

    def test_swift6_deployment_and_selected_toolchain(self):
        result = self.run_script('build.sh', '--target', 'universal')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls.read_text()
        self.assertIn('developer=' + str(self.xcode), calls)
        for arch in ['arm64', 'x86_64']:
            self.assertIn(f'-target {arch}-apple-macosx12.0', calls)
        self.assertEqual(calls.count('-swift-version 6 -strict-concurrency=complete'), 2)
        self.assertNotIn('-D IMELOCKER_PUBLIC_ONLY', calls)
        self.assertIn('codesign --force --sign - ', calls)
        self.assertNotIn('notarytool', calls)

    def test_public_only_and_explicit_toolchain(self):
        result = self.run_script('build.sh', '--target', 'arm64',
                                 DEVELOPER_DIR='/other Xcode', IMELOCKER_PUBLIC_ONLY='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('developer=/other Xcode', self.calls.read_text())
        self.assertIn('-D IMELOCKER_PUBLIC_ONLY', self.calls.read_text())

    def test_developer_id_requires_signing_configuration(self):
        result = self.run_script('build.sh', '--target', 'arm64', IMELOCKER_DISTRIBUTION='developer-id')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / 'compiles.log').exists())

    def test_notarize_then_staple_then_read_back(self):
        result = self.run_script('scripts/build_dmg.sh', VERSION, 'arm64', **DEV)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls.read_text()
        ordered = ['--options runtime --timestamp', 'codesign --force --timestamp',
                   'notarytool submit', 'stapler staple', 'hdiutil verify',
                   'stapler validate', 'hdiutil attach', '-readonly', 'hdiutil detach']
        locations = [calls.index(s) for s in ordered]
        self.assertEqual(locations, sorted(locations))
        self.assertTrue((self.root / f'build/IMELocker-v{VERSION}-arm64.dmg').is_file())

    def test_notary_rejection_never_staples_or_exports(self):
        result = self.run_script('scripts/build_dmg.sh', VERSION, 'arm64', NOTARY_RESULT='Invalid', **DEV)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('notarytool submit', self.calls.read_text())
        self.assertNotIn('stapler staple', self.calls.read_text())
        self.assertFalse(list((self.root / 'build').glob('*.dmg')))

    def test_reused_adhoc_bundle_cannot_be_notarized(self):
        result = self.run_script('build.sh', '--target', 'all')
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.run_script('scripts/build_dmg.sh', VERSION, 'arm64', '--skip-build',
                                 BAD_IDENTITY='1', **DEV)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('notarytool', self.calls.read_text())

    def test_reused_bundle_must_match_build_flavor(self):
        result = self.run_script('build.sh', '--target', 'all', IMELOCKER_PUBLIC_ONLY='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        flavor = self.root / 'build/universal/输入法锁定.app/Contents/Resources/BuildFlavor.txt'
        self.assertEqual(flavor.read_text(), 'public-only\n')
        result = self.run_script('scripts/build_dmg.sh', VERSION, 'universal', '--skip-build')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('build flavor', result.stderr)
        self.assertNotIn('hdiutil create', self.calls.read_text())

    def test_bad_link_detaches_and_rejects_local_dmg(self):
        result = self.run_script('scripts/build_dmg.sh', VERSION, 'arm64', LINK_TARGET='/wrong')
        self.assertNotEqual(result.returncode, 0)
        calls = self.calls.read_text()
        self.assertIn('hdiutil detach', calls)
        self.assertNotIn('notarytool', calls)
        self.assertFalse(list((self.root / 'build').glob('*.dmg')))

if __name__ == '__main__':
    unittest.main()
