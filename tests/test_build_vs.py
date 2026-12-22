"""scripts/build_vs.sh — the command-line build of the app: Debug by default, --release for Release.

A stand-in `xcodebuild` first on PATH records each call's arguments (one per line, calls separated
by a line of ---) and exits with FAKE_XCODEBUILD_EXIT, so nothing here builds anything. It names
FAKE_PRODUCTS_DIR as the place the app was built; the tests put a small stand-in VideoScan.app there.
Every run passes --target (a temp folder) so no test writes into the checkout's own build/.
"""
import os
import pathlib
import subprocess
import tempfile
import time
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts' / 'build_vs.sh'
PROJECT = str(REPO / 'VideoScan' / 'VideoScan.xcodeproj')

FAKE_XCODEBUILD = r'''#!/bin/bash
{ printf '%s\n' "$@"; echo ---; } >> "$FAKE_XCODEBUILD_LOG"
for a in "$@"; do
    if [ "$a" = -showBuildSettings ]; then
        echo "    BUILT_PRODUCTS_DIR = $FAKE_PRODUCTS_DIR"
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
        # The stand-in built app: a binary, a symlink (frameworks have them), and an old date.
        self.products = root / 'dd' / 'Build' / 'Products' / 'Debug'
        self.product = self.products / 'VideoScan.app'
        macos = self.product / 'Contents' / 'MacOS'
        macos.mkdir(parents=True)
        (macos / 'VideoScan').write_text('binary v1')
        (self.product / 'Contents' / 'Current').symlink_to('MacOS')
        self.long_ago = time.time() - 86400
        os.utime(self.product, (self.long_ago, self.long_ago))
        self.target = root / 'placed'
        self.placed = self.target / 'VideoScan.app'

    def run_script(self, *args, exit_code=0, target=True):
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                   FAKE_XCODEBUILD_LOG=str(self.log), FAKE_XCODEBUILD_EXIT=str(exit_code),
                   FAKE_PRODUCTS_DIR=str(self.products))
        to = ['--target', str(self.target)] if target else []
        return subprocess.run(['bash', str(SCRIPT), *to, *args], env=env, cwd=self.tmp.name,
                              capture_output=True, text=True, timeout=30)

    def run_raw(self, *args, cwd=None, **extra):
        """Run with the arguments exactly as given (no --target added) and extra environment."""
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                   FAKE_XCODEBUILD_LOG=str(self.log), FAKE_XCODEBUILD_EXIT='0',
                   FAKE_PRODUCTS_DIR=str(self.products), **extra)
        return subprocess.run(['bash', str(SCRIPT), *args], env=env, cwd=cwd or self.tmp.name,
                              capture_output=True, text=True, timeout=30)

    @staticmethod
    def names(folder):
        return sorted(p.name for p in folder.iterdir())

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

    def test_ok_line_names_the_placed_app(self):
        r = self.run_script()
        self.assertIn('OK debug', r.stdout)
        ok = [line for line in r.stdout.splitlines() if 'OK debug' in line][0]
        self.assertIn(str(self.placed.resolve()), ok)

    # --- placing the app in a standard place ---

    def test_the_built_app_is_placed_in_the_target_whole(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.placed / 'Contents' / 'MacOS' / 'VideoScan').read_text(), 'binary v1')
        link = self.placed / 'Contents' / 'Current'
        self.assertTrue(link.is_symlink())                      # a symlink stays a symlink
        self.assertEqual(os.readlink(link), 'MacOS')
        self.assertTrue(self.product.is_dir())                  # copied, not moved

    def test_the_placed_app_carries_the_time_of_this_build(self):
        before = time.time() - 2
        self.run_script()
        self.assertGreaterEqual(self.placed.stat().st_mtime, before)
        self.assertLess(self.product.stat().st_mtime, before)   # the product's own date is untouched

    def test_a_second_build_replaces_the_placed_app_wholesale(self):
        self.run_script()
        (self.placed / 'Contents' / 'stale-from-last-build').write_text('x')
        (self.product / 'Contents' / 'MacOS' / 'VideoScan').write_text('binary v2')
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.placed / 'Contents' / 'MacOS' / 'VideoScan').read_text(), 'binary v2')
        self.assertFalse((self.placed / 'Contents' / 'stale-from-last-build').exists())
        self.assertEqual(sorted(p.name for p in self.target.iterdir()), ['VideoScan.app'])   # no staging left

    def test_leftovers_of_an_interrupted_run_are_cleared(self):
        for name in ('.VideoScan.app.new', '.VideoScan.app.old'):
            (self.target / name / 'Contents').mkdir(parents=True)
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(p.name for p in self.target.iterdir()), ['VideoScan.app'])

    def test_the_default_place_is_build_config_in_the_checkout(self):
        for flag, config in (('--debug', 'Debug'), ('--release', 'Release')):
            r = self.run_script(flag, '--dry-run', target=False)
            self.assertEqual(r.returncode, 0)
            self.assertIn(f"would place the app in {REPO / 'build' / config}", r.stdout)
        self.assertEqual(self.calls(), [])

    def test_dry_run_names_the_target_and_places_nothing(self):
        r = self.run_script('--dry-run')
        self.assertIn(f'would place the app in {self.target}', r.stdout)
        self.assertFalse(self.target.exists())

    def test_a_failed_build_places_nothing_and_leaves_the_last_good_app(self):
        self.run_script()
        (self.product / 'Contents' / 'MacOS' / 'VideoScan').write_text('half built')
        r = self.run_script(exit_code=65)
        self.assertEqual(r.returncode, 65)
        self.assertEqual((self.placed / 'Contents' / 'MacOS' / 'VideoScan').read_text(), 'binary v1')

    def test_a_build_that_left_no_app_on_disk_fails_and_says_so(self):
        self.run_script()
        os.rename(self.product, self.products / 'gone.app')
        r = self.run_script()
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAILED debug', r.stderr)
        self.assertNotIn('OK', r.stdout)
        self.assertEqual((self.placed / 'Contents' / 'MacOS' / 'VideoScan').read_text(), 'binary v1')

    def test_a_target_that_cannot_be_made_fails_and_says_so(self):
        blocker = pathlib.Path(self.tmp.name) / 'a-file'
        blocker.write_text('x')
        self.target = blocker / 'sub'
        r = self.run_script()
        self.assertEqual(r.returncode, 1)
        self.assertIn('FAILED debug', r.stderr)
        self.assertNotIn('OK', r.stdout)

    def test_a_target_that_is_the_build_folder_itself_is_left_alone(self):
        self.target = self.products
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(p.name for p in self.products.iterdir()), ['VideoScan.app'])
        self.assertAlmostEqual(self.product.stat().st_mtime, self.long_ago, delta=1)
        self.assertIn(str(self.product.resolve()), r.stdout)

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

    # --- from the review of the placement step ---

    def test_a_target_spelled_in_another_case_is_still_the_build_folder(self):
        if not (self.products.parent / 'DEBUG').exists():
            self.skipTest('case-sensitive volume')
        inode = self.product.stat().st_ino
        self.target = self.products.parent / 'DEBUG'
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.product.stat().st_ino, inode, 'the build product itself was swapped out')
        self.assertAlmostEqual(self.product.stat().st_mtime, self.long_ago, delta=1)

    def test_a_relative_target_is_relative_to_the_current_directory_even_with_cdpath(self):
        root = pathlib.Path(self.tmp.name)
        elsewhere = root / 'elsewhere'
        (elsewhere / 'out').mkdir(parents=True)
        r = self.run_raw('--target', 'out', CDPATH=str(elsewhere))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.names(root / 'out'), ['VideoScan.app'])
        self.assertEqual(self.names(elsewhere / 'out'), [])

    def test_a_target_named_dash_is_a_folder_not_the_previous_directory(self):
        root = pathlib.Path(self.tmp.name)
        r = self.run_raw('--target', '-', OLDPWD=str(self.products))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.names(root / '-'), ['VideoScan.app'])

    def test_odd_targets_place_the_app_and_delete_nothing_else(self):
        root = pathlib.Path(self.tmp.name)
        real = root / 'real place'
        real.mkdir()
        (real / 'keep.txt').write_text('mine')
        (real / '.VideoScan.app.newer').mkdir()
        (root / 'link').symlink_to(real)
        for spelled in (str(real) + '/', str(root / 'link'), str(root / 'link') + '//'):
            r = self.run_raw('--target', spelled)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.names(real), ['.VideoScan.app.newer', 'VideoScan.app', 'keep.txt'])
            self.assertTrue((root / 'link').is_symlink())

    def test_a_swap_that_fails_puts_the_last_good_app_back(self):
        self.run_script()
        (self.product / 'Contents' / 'MacOS' / 'VideoScan').write_text('binary v2')
        mv = self.bin / 'mv'
        mv.write_text('#!/bin/bash\ncase "$1" in *.new) exit 1 ;; esac\nexec /bin/mv "$@"\n')
        mv.chmod(0o755)
        r = self.run_script()
        self.assertEqual(r.returncode, 1)
        self.assertNotIn('OK', r.stdout)
        self.assertEqual((self.placed / 'Contents' / 'MacOS' / 'VideoScan').read_text(), 'binary v1')
        self.assertEqual(self.names(self.target), ['VideoScan.app'])

    def test_a_copy_set_aside_by_a_killed_run_survives_a_copy_that_then_fails(self):
        # Killed between the two moves: the only good copy is the one set aside.
        self.run_script()
        os.rename(self.placed, self.target / '.VideoScan.app.old')
        cp = self.bin / 'cp'
        cp.write_text('#!/bin/bash\nexit 1\n')
        cp.chmod(0o755)
        r = self.run_script()
        self.assertEqual(r.returncode, 1)
        self.assertEqual((self.placed / 'Contents' / 'MacOS' / 'VideoScan').read_text(), 'binary v1')
        self.assertEqual(self.names(self.target), ['VideoScan.app'])

    def test_usage_errors_exit_2_and_run_nothing(self):
        for args in (['--debug', '--release'], ['--fast'], ['--derived-data'], ['release'], ['--target']):
            r = self.run_script(*args)
            self.assertEqual(r.returncode, 2, args)
            self.assertIn('usage:', r.stderr)
        self.assertEqual(self.calls(), [])
        self.assertFalse(self.target.exists())

    def test_help(self):
        r = self.run_script('--help')
        self.assertEqual(r.returncode, 0)
        self.assertIn('--release', r.stdout)
        self.assertNotIn('#', r.stdout.splitlines()[0])
        self.assertEqual(self.calls(), [])


if __name__ == '__main__':
    unittest.main()
