"""scripts/build_vs.sh — the command-line build of the app: Debug by default, --release for Release.

A stand-in `xcodebuild` first on PATH records each call's arguments (one per line, calls separated
by a line of ---) and exits with FAKE_XCODEBUILD_EXIT, so nothing here builds anything.
"""
import os
import pathlib
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts' / 'build_vs.sh'
PROJECT = str(REPO / 'VideoScan' / 'VideoScan.xcodeproj')

FAKE_XCODEBUILD = r'''#!/bin/bash
{ printf '%s\n' "$@"; echo ---; } >> "$FAKE_XCODEBUILD_LOG"
for a in "$@"; do
    if [ "$a" = -showBuildSettings ]; then
        echo "    BUILT_PRODUCTS_DIR = /dd/Build/Products/Debug"
        echo "    FULL_PRODUCT_NAME = VideoScan.app"
        exit 0
    fi
done
exit "${FAKE_XCODEBUILD_EXIT:-0}"
'''


class BuildVsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = pathlib.Path(self.tmp.name)
        self.bin = root / 'bin'
        self.bin.mkdir()
        fake = self.bin / 'xcodebuild'
        fake.write_text(FAKE_XCODEBUILD)
        fake.chmod(0o755)
        self.log = root / 'calls.log'

    def run_script(self, *args, exit_code=0):
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                   FAKE_XCODEBUILD_LOG=str(self.log), FAKE_XCODEBUILD_EXIT=str(exit_code))
        return subprocess.run(['bash', str(SCRIPT), *args], env=env, cwd=self.tmp.name,
                              capture_output=True, text=True, timeout=30)

    def calls(self):
        if not self.log.exists():
            return []
        return [c.split('\n') for c in self.log.read_text().strip('\n').split('\n---') if c.strip()]

    def build_call(self):
        calls = [[a for a in c if a] for c in self.calls()]
        self.assertGreaterEqual(len(calls), 1)
        return calls[0]

    def test_default_is_debug(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.build_call(), ['-project', PROJECT, '-scheme', 'VideoScan',
                                             '-configuration', 'Debug', '-quiet', 'build'])
        self.assertIn('START debug', r.stdout)

    def test_debug_flag_is_the_default_said_out_loud(self):
        self.run_script('--debug')
        self.assertEqual(self.build_call(), ['-project', PROJECT, '-scheme', 'VideoScan',
                                             '-configuration', 'Debug', '-quiet', 'build'])

    def test_release_uses_the_release_scheme_and_configuration(self):
        r = self.run_script('--release')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.build_call(), ['-project', PROJECT, '-scheme', 'VideoScan-Release',
                                             '-configuration', 'Release', '-quiet', 'build'])

    def test_ok_line_names_the_built_app(self):
        r = self.run_script()
        self.assertIn('OK debug', r.stdout)
        self.assertIn('/dd/Build/Products/Debug/VideoScan.app', r.stdout)

    def test_clean_verbose_and_derived_data(self):
        self.run_script('--release', '--clean', '--verbose', '--derived-data', '/x/my dd')
        self.assertEqual(self.build_call(), ['-project', PROJECT, '-scheme', 'VideoScan-Release',
                                             '-configuration', 'Release', '-derivedDataPath', '/x/my dd',
                                             'clean', 'build'])

    def test_a_failed_build_exits_with_xcodebuilds_status_and_says_so(self):
        r = self.run_script(exit_code=65)
        self.assertEqual(r.returncode, 65)
        self.assertIn('FAILED debug', r.stderr)
        self.assertNotIn('OK', r.stdout)
        self.assertEqual(len(self.calls()), 1)   # no build-settings query after a failure

    def test_dry_run_prints_the_command_and_runs_nothing(self):
        r = self.run_script('--release', '--dry-run')
        self.assertEqual(r.returncode, 0)
        self.assertIn('-scheme VideoScan-Release -configuration Release', r.stdout)
        self.assertEqual(self.calls(), [])

    def test_usage_errors_exit_2_and_run_nothing(self):
        for args in (['--debug', '--release'], ['--fast'], ['--derived-data'], ['release']):
            r = self.run_script(*args)
            self.assertEqual(r.returncode, 2, args)
            self.assertIn('usage:', r.stderr)
        self.assertEqual(self.calls(), [])

    def test_help(self):
        r = self.run_script('--help')
        self.assertEqual(r.returncode, 0)
        self.assertIn('--release', r.stdout)
        self.assertNotIn('#', r.stdout.splitlines()[0])
        self.assertEqual(self.calls(), [])


if __name__ == '__main__':
    unittest.main()
