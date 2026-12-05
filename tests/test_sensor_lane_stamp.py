"""scripts/sensor_lane_stamp.sh — the GREEN stamp the pre-push hook reads.

Regression (2026-10-25): run_sensors.sh built its scratch index with `mktemp`,
which creates an EMPTY file; git refuses a zero-length index ("index file
smaller than expected"), `git add` failed, the tree hash came back empty and
the stamp was silently skipped — so no push to main passed the hook from the
day it landed (10/23). RED on the extracted-but-unfixed script; GREEN after
the fix. Pins: the stamp lands in the COMMON git dir (a worktree stamps the
main repository's file), covers untracked files, keeps 50 lines, and a
failure is loud and non-zero.
"""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts" / "sensor_lane_stamp.sh"


def git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True).stdout.strip()


def make_repo(d: Path) -> Path:
    r = d / "repo"
    r.mkdir()
    git(r, "init", "-q")
    git(r, "config", "user.email", "t@t"); git(r, "config", "user.name", "t")
    (r / "f.txt").write_text("x\n")
    git(r, "add", "f.txt"); git(r, "commit", "-qm", "init")
    return r


class Stamp(unittest.TestCase):
    def test_a_green_run_stamps_the_working_tree_including_untracked_files(self):
        with tempfile.TemporaryDirectory() as d:
            r = make_repo(Path(d))
            (r / "new.txt").write_text("untracked but not ignored\n")
            out = subprocess.run(["bash", str(SCRIPT), str(r)], capture_output=True, text=True)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertIn("sensor lane stamp: tree ", out.stdout)
            stamp = r / ".git" / "sensor-lane-green"
            self.assertTrue(stamp.exists(), "the stamp file the pre-push hook reads")
            stamped = stamp.read_text().split()[0]
            git(r, "add", "-A"); git(r, "commit", "-qm", "with new")
            self.assertEqual(stamped, git(r, "rev-parse", "HEAD^{tree}"), "the stamp names the tree a commit of this tree would have")
            self.assertEqual(git(r, "status", "--short"), "", "the real index was never touched (clean after the commit)")

    def test_a_worktree_stamps_the_common_git_dir(self):
        with tempfile.TemporaryDirectory() as d:
            r = make_repo(Path(d))
            wt = Path(d) / "wt"
            git(r, "worktree", "add", "-q", "-b", "side", str(wt))
            out = subprocess.run(["bash", str(SCRIPT), str(wt)], capture_output=True, text=True)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertTrue((r / ".git" / "sensor-lane-green").exists(), "the main repo's file, where the hook looks")


    def test_tracked_but_ignored_files_stay_in_the_stamped_tree(self):
        """2026-10-25 (second flaw): the scratch index started EMPTY, so `git add -A` skipped
        tracked files that also match .gitignore, and the stamp never equalled the commit's
        tree — the pre-push hook refused main even after the empty-index fix."""
        with tempfile.TemporaryDirectory() as d:
            r = make_repo(Path(d))
            (r / "kept.log").write_text("tracked\n")
            git(r, "add", "kept.log"); git(r, "commit", "-qm", "track a log")
            (r / ".gitignore").write_text("*.log\n")
            git(r, "add", ".gitignore"); git(r, "commit", "-qm", "then ignore logs")
            subprocess.run(["bash", str(SCRIPT), str(r)], capture_output=True, text=True, check=True)
            stamped = (r / ".git" / "sensor-lane-green").read_text().split()[0]
            self.assertEqual(stamped, git(r, "rev-parse", "HEAD^{tree}"), "the tree a commit of this working tree has")

    def test_fifty_lines_are_kept(self):
        with tempfile.TemporaryDirectory() as d:
            r = make_repo(Path(d))
            stamp = r / ".git" / "sensor-lane-green"
            stamp.write_text("".join(f"{i:040x} 2026-01-01T00:00:00Z\n" for i in range(60)))
            subprocess.run(["bash", str(SCRIPT), str(r)], capture_output=True, text=True, check=True)
            lines = stamp.read_text().splitlines()
            self.assertEqual(len(lines), 50)
            self.assertTrue(lines[-1].startswith(git(r, "rev-parse", "HEAD^{tree}")))

    def test_tree_mode_prints_the_hash_and_records_nothing_and_a_moved_tree_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            r = make_repo(Path(d))
            out = subprocess.run(["bash", str(SCRIPT), "--tree", str(r)], capture_output=True, text=True)
            self.assertEqual(out.stdout.strip(), git(r, "rev-parse", "HEAD^{tree}"))
            self.assertFalse((r / ".git" / "sensor-lane-green").exists())
            before = out.stdout.strip()
            (r / "f.txt").write_text("edited\n")
            out = subprocess.run(["bash", str(SCRIPT), str(r), before], capture_output=True, text=True)
            self.assertEqual(out.returncode, 1)
            self.assertIn("NOT recorded", out.stderr)
            self.assertFalse((r / ".git" / "sensor-lane-green").exists())
            git(r, "checkout", "--", "f.txt")
            out = subprocess.run(["bash", str(SCRIPT), str(r), before], capture_output=True, text=True)
            self.assertEqual(out.returncode, 0, out.stderr)

    def test_not_a_repo_is_loud_and_nonzero(self):
        with tempfile.TemporaryDirectory() as d:
            out = subprocess.run(["bash", str(SCRIPT), d], capture_output=True, text=True)
            self.assertNotEqual(out.returncode, 0)
            self.assertIn("NOT recorded", out.stderr)


# ── run_sensors.sh stamps only a lane that ran and printed its count (#453) ──
# 2026-11-07: `scripts/run_sensors.sh --help` exited 0 (argparse's help) and the
# wrapper stamped tree 68d56967 green with no test run. The fake lane below
# stands in for sensor_lane.py; run_sensors.sh and the stamp script are the real ones.
RUN_SENSORS = REPO / "scripts" / "run_sensors.sh"
FAKE_LANE = """import sys
mode = open(__file__.replace("sensor_lane.py", "mode")).read().strip()
if "--help" in sys.argv or "-h" in sys.argv:
    print("usage: sensor_lane.py run [-h] [--app-only]"); sys.exit(0)
if mode == "green":
    print("sensor lane: 2 app + 1 core sensors (Debug)"); print("sensor lane GREEN (3 tests)"); sys.exit(0)
if mode == "partial":
    print("sensor lane PARTIAL (3 tests; --app-only: the Core half did not run) — not the pre-merge gate, no stamp"); sys.exit(0)
if mode == "edits":
    open(__file__.replace("scripts/sensor_lane.py", "edited_mid_lane.txt"), "w").write("written while the lane ran\\n")
    print("sensor lane GREEN (3 tests)"); sys.exit(0)
if mode == "zero":
    print("sensor lane GREEN (0 tests)"); sys.exit(0)
if mode == "silent":
    sys.exit(0)
print("SENSOR LANE RED", file=sys.stderr); sys.exit(1)
"""


class RunSensorsStamp(unittest.TestCase):
    def lane(self, d: Path, mode: str, *args: str):
        r = make_repo(d)
        scripts = r / "scripts"
        scripts.mkdir()
        (scripts / "run_sensors.sh").write_text(RUN_SENSORS.read_text())
        (scripts / "sensor_lane_stamp.sh").write_text(SCRIPT.read_text())
        (scripts / "sensor_lane.py").write_text(FAKE_LANE)
        (scripts / "mode").write_text(mode)
        out = subprocess.run(["bash", str(scripts / "run_sensors.sh"), *args],
                             capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
        return out, r / ".git" / "sensor-lane-green"

    def test_help_never_stamps(self):
        with tempfile.TemporaryDirectory() as d:
            out, stamp = self.lane(Path(d), "green", "--help")
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertIn("usage:", out.stdout)
            self.assertFalse(stamp.exists(), "help is not a green run")

    def test_a_run_that_prints_no_count_is_red_and_never_stamps(self):
        for mode in ("silent", "zero"):
            with tempfile.TemporaryDirectory() as d:
                out, stamp = self.lane(Path(d), mode)
                self.assertNotEqual(out.returncode, 0, f"{mode}: a run with no number is red (rule 9)")
                self.assertFalse(stamp.exists(), mode)
                self.assertIn("NOT recorded", out.stderr, mode)

    def test_a_red_run_never_stamps(self):
        with tempfile.TemporaryDirectory() as d:
            out, stamp = self.lane(Path(d), "red")
            self.assertEqual(out.returncode, 1)
            self.assertFalse(stamp.exists())

    def test_a_green_run_with_its_count_stamps_and_streams_its_output(self):
        with tempfile.TemporaryDirectory() as d:
            out, stamp = self.lane(Path(d), "green", "--derived-data", str(Path(d) / "dd"))
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertIn("sensor lane GREEN (3 tests)", out.stdout)
            self.assertIn("sensor lane stamp: tree ", out.stdout)
            self.assertTrue(stamp.exists())

    # ── GH #553 item 2 (2026-12-04): `run_sensors.sh --app-only` printed the GREEN count and
    # stamped the WHOLE tree though the Core sensors never ran; the pre-push hook then accepted
    # that tree. A narrowed run is PARTIAL: exit 0, its own line, never a stamp.
    def test_a_partial_run_is_not_green_and_never_stamps(self):
        for flag in ("--app-only", "--core-only"):
            with tempfile.TemporaryDirectory() as d:
                out, stamp = self.lane(Path(d), "partial", flag)
                self.assertEqual(out.returncode, 0, f"{flag}: a partial pass is not an error: {out.stderr}")
                self.assertIn("sensor lane PARTIAL (3 tests", out.stdout, flag)
                self.assertNotIn("sensor lane GREEN", out.stdout + out.stderr, flag)
                self.assertNotIn("sensor lane stamp: tree", out.stdout, flag)
                self.assertFalse(stamp.exists(), f"{flag}: half the sensors never ran — no stamp for the hook")

    def test_a_narrowing_flag_never_stamps_even_if_the_lane_says_green(self):
        """Second lock, in the wrapper itself: whatever the lane prints, a run asked to skip a
        half is not the gate. (The real lane prints PARTIAL; this is the wrapper not trusting it.)"""
        for flag in ("--app-only", "--core-only", "--app", "--core-on"):
            with tempfile.TemporaryDirectory() as d:
                out, stamp = self.lane(Path(d), "green", flag)
                self.assertFalse(stamp.exists(), flag)
                self.assertNotEqual(out.returncode, 0, f"{flag}: GREEN from a narrowed run is a contradiction, so red")
                self.assertIn("NOT recorded", out.stderr, flag)

    def test_a_tree_edited_while_the_lane_ran_is_not_stamped(self):
        """GH #553 review: the hash was taken after the run only, so an edit made mid-lane — judged by
        no sensor and no build — was stamped GREEN. Now the tree at the start must be the tree at the end."""
        with tempfile.TemporaryDirectory() as d:
            out, stamp = self.lane(Path(d), "edits")
            self.assertNotEqual(out.returncode, 0, out.stdout)
            self.assertFalse(stamp.exists())
            self.assertIn("the working tree changed while the lane ran", out.stderr)

    def test_a_partial_line_without_a_narrowing_flag_never_stamps(self):
        with tempfile.TemporaryDirectory() as d:
            out, stamp = self.lane(Path(d), "partial")
            self.assertFalse(stamp.exists())
            self.assertNotIn("sensor lane stamp: tree", out.stdout)


if __name__ == "__main__":
    unittest.main()
