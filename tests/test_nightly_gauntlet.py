"""scripts/nightly_gauntlet.sh — the M4's 14:00 full testbed (Rick, 2026-11-05).

Rick: "It is important at 1400 when it completes, whenever that is, to have it
show up on the m4 and/or the metrics page ... 'm4 full testbed done, see
results here ...'". These tests pin that contract:

- the suite runs, then the gauntlet runs PUBLISHED (never --queue-only, or the
  page would never see it), with the rota's machine label;
- one done line lands in testbed_latest.txt and goes to Rick's Mac as a
  notification, carrying both verdicts, the counts and the page URL;
- RED is never hidden: a RED gauntlet or a red suite makes the exit non-zero;
- the testbed lock is shared with scripts/m4_run.sh: a live on-demand run
  makes the gauntlet skip (said in the line), and the lock is released after;
  two contenders can never both own it (Codex 2026-11-05 P1: an acquisition
  race, reproduced with a deterministic pause between staging and publishing);
- a failed notification never changes the outcome;
- nightly_rota.py `gauntlet` says yes only for listed, on-rota Macs;
- --gauntlet-only (the guard's same-day retry) runs the gauntlet without the
  suite and still writes the done line;
- the guard (nightly_guarded.sh): on a gauntlet Mac a green suite row alone is
  NOT "done today" — a published passed/amber gauntlet row is needed too, else
  the retry runs the gauntlet only (Codex 2026-11-05 P1);
- the guard skips by COMMIT, not by date: a green row counts only when it is
  for the commit origin/main is at now (2026-11-10: a 01:40 manual run made
  the 14:00 run skip and a day of merges went untested on the M4).

Everything runs for real in a fake HOME with a fake suite, a fake
run_gauntlet.sh and a fake ssh on PATH; the real m4_run_summary.py and
nightly_rota.py decide. No xcodebuild, no network, no notification.
"""
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = REPO / "scripts/nightly_gauntlet.sh"
sys.path.insert(0, str(REPO / "scripts"))
import nightly_rota  # noqa: E402

FAKE_SUITE = r'''#!/bin/sh
# Stand-in for nightly_local_tests.sh: writes the log line the real one writes.
d="$HOME/Library/Logs/VideoScan"; mkdir -p "$d"
echo "[x] Results: $(cat "$FAKE/suite_passed")p / $(cat "$FAKE/suite_failed")f / 1s ($(cat "$FAKE/suite_total") total; 0 passed with known issues)" > "$d/nightly_test_20991231_140000.log"
exit "$(cat "$FAKE/suite_rc")"
'''

FAKE_GAUNTLET = r'''#!/bin/sh
# Stand-in for run_gauntlet.sh: records its arguments, prints the runner's line.
echo "$@" > "$FAKE/gauntlet_args"
status=$(cat "$FAKE/g_status")
printf 'GAUNTLET %s sha=abc12345 total=9s results=%s publish=published\n' "$status" "$FAKE/result.json"
exit "$(cat "$FAKE/g_rc")"
'''

# The same, leaving scratch behind when $FAKE/leak names a folder (the DISK LEAK check).
FAKE_GAUNTLET_LEAK = FAKE_GAUNTLET.replace('echo "$@" > "$FAKE/gauntlet_args"\n',
    'echo "$@" > "$FAKE/gauntlet_args"\n'
    'if [ -s "$FAKE/leak" ]; then d="$(cat "$FAKE/leak")"; mkdir -p "$d"; head -c 600000 /dev/zero > "$d/blob"; fi\n')

FAKE_SSH = r'''#!/bin/sh
# Stand-in for ssh: records the call; fails when told to.
printf '%s\n' "$@" > "$FAKE/ssh_args"
exit "$(cat "$FAKE/ssh_rc" 2>/dev/null || echo 0)"
'''

# A gauntlet that announces itself and then holds the testbed until released:
# the live owner in the lock-race test.
FAKE_GAUNTLET_HOLD = r'''#!/bin/sh
echo "$$" >> "$FAKE/gauntlet_starts"
while [ -e "$FAKE/hold" ]; do sleep 0.05; done
status=$(cat "$FAKE/g_status")
printf 'GAUNTLET %s sha=abc12345 total=9s results=%s publish=published\n' "$status" "$FAKE/result.json"
exit "$(cat "$FAKE/g_rc")"
'''


def wait_for(predicate, timeout=20.0, what='condition'):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.05)
    raise AssertionError(f'timed out waiting for {what}')


def result_json(status, regression="passed", known=0):
    stages = [
        {"name": "unit", "status": "passed", "known_issues": 0, "blocked_details": []},
        {"name": "regression", "status": regression, "known_issues": known, "blocked_details": [],
         "reason": "test failures" if regression == "failed" else None},
        {"name": "ui", "status": "not_run", "reason": "phase 2", "blocked_details": []},
    ]
    return {"status": status, "commit": "abc12345", "stages": stages, "inventory_errors": []}


class NightlyGauntletTests(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = pathlib.Path(self.tmp.name)
        self.home = t / "home"
        self.repo = t / "repo"
        self.fake = t / "fake"
        self.bin = t / "bin"
        for d in (self.home, self.repo / "scripts", self.fake, self.bin):
            d.mkdir(parents=True)
        for name in ("nightly_gauntlet.sh", "nightly_rota.py", "nightly_rota.json", "m4_run_summary.py",
                     "testbed_lock.py"):
            shutil.copy(REPO / "scripts" / name, self.repo / "scripts" / name)
        self.holders = []
        for path, body in ((self.repo / "scripts/nightly_local_tests.sh", FAKE_SUITE),
                           (self.repo / "scripts/run_gauntlet.sh", FAKE_GAUNTLET),
                           (self.bin / "ssh", FAKE_SSH)):
            path.write_text(body)
            path.chmod(0o755)
        git_env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t",
                       GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")
        subprocess.run(["git", "-C", str(self.repo), "init", "-q"], check=True, env=git_env)
        subprocess.run(["git", "-C", str(self.repo), "add", "-A"], check=True, env=git_env)
        subprocess.run(["git", "-C", str(self.repo), "commit", "-q", "-m", "x"], check=True, env=git_env)
        self.sha = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "--short", "HEAD"],
                                  check=True, capture_output=True, text=True).stdout.strip()
        self.lock = self.home / "m4run" / "lock"
        self.env = dict(os.environ, HOME=str(self.home), FAKE=str(self.fake),
                        PATH=f"{self.bin}:{os.environ['PATH']}", VIDEOSCAN_HOST="RicksM4",
                        VIDEOSCAN_NOTIFY_HOST="rickmac.test")
        self.plant()

    def tearDown(self):
        for fd in self.holders:
            try:
                os.close(fd)
            except OSError:
                pass
        self.tmp.cleanup()

    # The lock's kernel truth, through the same helper the scripts use.
    def hold(self, info):
        """A live owner of the testbed lock: this process opens the flock file and the
        helper flocks that fd (scripts/testbed_lock.py hold <fd>); the lock lives on the
        returned fd until it is closed — exactly the shell's `exec 9>>` protocol."""
        self.lock.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(self.lock / "flock"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
        self.holders.append(fd)
        out = subprocess.run([sys.executable, str(REPO / "scripts/testbed_lock.py"), "hold", str(fd), str(self.lock), info],
                             capture_output=True, text=True, pass_fds=(fd,), timeout=20).stdout.strip()
        self.assertEqual(out, "HELD")
        return fd

    def probe(self):
        return subprocess.run([sys.executable, str(REPO / "scripts/testbed_lock.py"), "probe", str(self.lock)],
                              capture_output=True, text=True, timeout=20).stdout.strip()

    def plant(self, suite_rc=0, passed=12, failed=0, total=12, g_status="AMBER", g_rc=0,
              result=None, ssh_rc=0):
        for name, value in (("suite_rc", suite_rc), ("suite_passed", passed), ("suite_failed", failed),
                            ("suite_total", total), ("g_status", g_status), ("g_rc", g_rc),
                            ("ssh_rc", ssh_rc)):
            (self.fake / name).write_text(str(value))
        result = result or result_json("amber", known=7)
        (self.fake / "result.json").write_text(json.dumps(result))

    def run_it(self, *args):
        r = subprocess.run(["bash", str(self.repo / "scripts/nightly_gauntlet.sh"), *args], env=self.env,
                           capture_output=True, text=True, timeout=60)
        latest = self.home / "Library/Logs/VideoScan/testbed_latest.txt"
        line = latest.read_text().strip() if latest.exists() else ""
        return r.returncode, line

    def test_gauntlet_only_mode_runs_no_suite_and_still_writes_the_done_line(self):
        rc, line = self.run_it("--gauntlet-only")
        self.assertEqual(rc, 0)
        self.assertFalse(list((self.home / "Library/Logs/VideoScan").glob("nightly_test_*.log")),
                         "the suite must not run in --gauntlet-only mode")
        self.assertIn("nightly suite GREEN (earlier today, not re-run)", line)
        self.assertIn("gauntlet AMBER", line)
        self.assertIn("7 known issues", line)
        self.assertIn("M4 full testbed done", (self.fake / "ssh_args").read_text())
        self.assertEqual(self.probe(), "FREE")
        self.plant(g_status="FAILED", g_rc=1, result=result_json("failed", regression="failed"))
        rc, line = self.run_it("--gauntlet-only")
        self.assertEqual(rc, 1)
        self.assertIn("gauntlet RED", line)

    def test_a_testbed_that_leaves_scratch_behind_says_disk_leak_in_the_done_line_amber_only(self):
        # Rick 2026-11-24: free space marked before the testbed and checked after it; lower by more than the
        # threshold is a DISK LEAK row, AMBER: quoted in testbed_latest.txt, never the exit code.
        shutil.copy(REPO / "scripts/testbed_host.py", self.repo / "scripts/testbed_host.py")
        gauntlet = self.repo / "scripts/run_gauntlet.sh"
        gauntlet.write_text(FAKE_GAUNTLET_LEAK)
        scratch = self.home / "scratch"
        scratch.mkdir()
        self.env.update(VIDEOSCAN_DISK_LEAK_ROOTS=str(scratch), VIDEOSCAN_TESTBED_FAKE_DISK=f"{10 ** 9}:0",
                        VIDEOSCAN_DISK_LEAK_THRESHOLD="300000")
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertNotIn("DISK LEAK", line, "nothing was left behind")
        (self.fake / "leak").write_text(str(scratch / "left-behind"))
        rc, line = self.run_it()
        self.assertEqual(rc, 0, "a DISK LEAK is AMBER: it never changes the exit code")
        self.assertIn("· DISK LEAK (AMBER): free fell", line)
        self.assertIn("grew: ~/scratch/left-behind +0.6 MB", line)
        self.assertTrue(line.endswith("· results https://musicalengineer.github.io/VideoScan/"), line)

    def race(self, pause_env, stale=False):
        """Owner A is paused at `pause_env`; contender B runs to a live hold (its
        gauntlet blocks); A resumes. Returns (a, b, gauntlet start count, history lines)."""
        gauntlet = self.repo / "scripts/run_gauntlet.sh"
        gauntlet.write_text(FAKE_GAUNTLET_HOLD)
        gauntlet.chmod(0o755)
        pause, hold, starts = self.fake / "pause", self.fake / "hold", self.fake / "gauntlet_starts"
        pause.touch(); hold.touch()
        if stale:
            # Leftovers of a dead holder and of the retired mkdir/rename protocol: never the truth.
            self.lock.mkdir(parents=True, exist_ok=True)
            (self.lock / "pid").write_text("999999")
            (self.lock / "info").write_text("999999 deep (dead long ago)")
        a = subprocess.Popen(["bash", str(self.repo / "scripts/nightly_gauntlet.sh")],
                             env=dict(self.env, **{pause_env: str(pause)}),
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        b = None
        try:
            wait_for(lambda: (self.fake / "pause.paused").exists(), what="A at the race point")
            b = subprocess.Popen(["bash", str(self.repo / "scripts/nightly_gauntlet.sh")], env=self.env,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            # B either becomes the live owner (its gauntlet starts) or is refused and finishes.
            started = lambda: len(starts.read_text().split()) if starts.exists() else 0  # noqa: E731
            wait_for(lambda: started() >= 1 or b.poll() is not None, what="B to decide")
            before = started()
            pause.unlink()                                       # A resumes
            # A either leaves (refused) or starts its gauntlet (one more start).
            wait_for(lambda: a.poll() is not None or started() > before, what="A to decide")
        finally:
            hold.unlink(missing_ok=True)
            for p in (a, b):
                if p is not None:
                    try:
                        p.wait(timeout=30)
                    except subprocess.TimeoutExpired:
                        p.kill(); p.wait()
        count = len(starts.read_text().split()) if starts.exists() else 0
        history = (self.home / "Library/Logs/VideoScan/testbed_history.log").read_text().splitlines()
        return a, b, count, history

    def assert_one_owner(self, a, b, count, history):
        self.assertEqual(count, 1, "two live owners started two gauntlets")
        self.assertEqual(len(history), 2)
        self.assertEqual(sum("gauntlet skipped (testbed busy: nightly testbed" in h for h in history), 1, history)
        self.assertEqual(sum("gauntlet AMBER" in h for h in history), 1, history)
        self.assertEqual((a.returncode, b.returncode), (0, 0))
        self.assertEqual(self.probe(), "FREE", "the lock must be released by its owner")
        self.assertFalse(list(self.lock.parent.glob("lock.answer.*")), "no answer FIFOs left behind")

    def test_two_contenders_never_both_own_the_testbed(self):
        # Codex 2026-11-05 (P1): owner A paused between deciding and claiming;
        # contender B becomes a live owner (its gauntlet holds); A resumes and
        # must be refused. Exactly one gauntlet may start.
        self.assert_one_owner(*self.race("VIDEOSCAN_TESTBED_LOCK_PAUSE"))

    def test_a_contender_paused_before_claiming_never_reclaims_a_live_owner_over_a_stale_lock(self):
        # Codex 2026-11-05 re-review (P1): A inspects a stale lock (dead pid),
        # pauses; B reclaims and holds; A resumes and renamed B's live lock
        # aside. With a kernel lock there is nothing to reclaim: A is refused.
        self.assert_one_owner(*self.race("VIDEOSCAN_TESTBED_LOCK_PAUSE", stale=True))

    def test_an_owner_paused_after_claiming_refuses_the_contender(self):
        # The other interleaving: A holds but has not yet answered its shell;
        # B must already see busy, and A then runs its gauntlet alone.
        a, b, count, history = self.race("VIDEOSCAN_TESTBED_LOCK_PAUSE_HELD")
        self.assertEqual(count, 1, history)
        self.assertEqual((a.returncode, b.returncode), (0, 0))
        self.assertEqual(sum("gauntlet skipped (testbed busy: nightly testbed" in h for h in history), 1, history)
        self.assertEqual(sum("gauntlet AMBER" in h for h in history), 1, history)
        self.assertEqual(self.probe(), "FREE")

    def test_a_killed_shells_live_work_keeps_the_lock_and_frees_it_when_done(self):
        # Codex 2026-11-05 re-review 2 (P1): the shell dies (SIGKILL: no trap
        # runs) while its gauntlet — in its own session — is still running. The
        # lock lives on the open file description the work inherited, so B is
        # busy until that work ends; then the kernel frees it with no cleanup
        # and C acquires without reclaiming anything.
        gauntlet = self.repo / "scripts/run_gauntlet.sh"
        gauntlet.write_text(FAKE_GAUNTLET_HOLD)
        gauntlet.chmod(0o755)
        hold, starts = self.fake / "hold", self.fake / "gauntlet_starts"
        hold.touch()
        a = subprocess.Popen(["bash", str(self.repo / "scripts/nightly_gauntlet.sh")], env=self.env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            wait_for(lambda: starts.exists(), what="A's gauntlet to start")
            self.assertTrue(self.probe().startswith("BUSY nightly testbed"), self.probe())
            a.kill(); a.wait()
            time.sleep(0.5)                                       # the old lease would have let go by now
            self.assertTrue(self.probe().startswith("BUSY nightly testbed"),
                            f"the lock must outlive the shell while its work runs: {self.probe()}")
            rc, line = self.run_it()                              # B, while A's gauntlet is still alive
            self.assertEqual(rc, 0)
            self.assertIn("gauntlet skipped (testbed busy: nightly testbed", line)
            self.assertEqual(len(starts.read_text().split()), 1, "B must not start a second gauntlet")
        finally:
            hold.unlink(missing_ok=True)
        wait_for(lambda: self.probe() == "FREE", what="the kernel to drop the lock when the work ends")
        gauntlet.write_text(FAKE_GAUNTLET)
        rc, line = self.run_it()                                  # C
        self.assertEqual(rc, 0)
        self.assertIn("gauntlet AMBER", line)
        self.assertNotIn("reclaim", (self.home / "Library/Logs/VideoScan/nightly_gauntlet.log").read_text())

    def test_green_suite_amber_gauntlet_writes_the_done_line_and_notifies(self):
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertTrue(line.startswith("M4 full testbed done "), line)
        self.assertIn(f"(main {self.sha})", line)
        self.assertIn("nightly suite GREEN 12/12 passed, 0 failed", line)
        self.assertIn("gauntlet AMBER", line)
        self.assertIn("7 known issues", line)
        self.assertIn("results https://musicalengineer.github.io/VideoScan/", line)
        history = (self.home / "Library/Logs/VideoScan/testbed_history.log").read_text()
        self.assertIn(line, history)
        ssh = (self.fake / "ssh_args").read_text()
        self.assertIn("rickmac.test", ssh)
        self.assertIn("display notification", ssh)
        self.assertIn("M4 full testbed done", ssh)

    def test_gauntlet_is_published_never_queue_only_with_the_rota_machine(self):
        self.run_it()
        args = (self.fake / "gauntlet_args").read_text().split()
        self.assertIn("--away", args)
        self.assertNotIn("--queue-only", args)
        self.assertEqual(args[args.index("--machine") + 1], "m4")

    def test_a_published_run_whose_dir_is_gone_reads_its_history_row_after_the_tidy_lines(self):
        # The real runner (Rick 2026-11-08) prints its verdict line, then
        # SUMMARY and TIDY lines that also start "GAUNTLET ", and deletes the
        # published run dir: only <results-root>/history.jsonl holds the row.
        run = self.fake / "gauntlet" / "2026-11-08T14-00-00Z-R0000001"
        (self.fake / "gauntlet").mkdir()
        row = dict(result_json("amber", known=7), run_id=run.name)
        (self.fake / "gauntlet" / "history.jsonl").write_text(json.dumps(row) + "\n")
        (self.repo / "scripts/run_gauntlet.sh").write_text(
            "#!/bin/sh\n"
            f"printf 'GAUNTLET RETENTION removed %s (run older than 3 days)\\n' '{self.fake}/gauntlet/old'\n"
            f"printf 'GAUNTLET SUMMARY passed=9 failed=0 skipped=0 unknown=0 new_failures= fixed=0 history=x\\n'\n"
            f"printf 'GAUNTLET AMBER sha=abc12345 total=9s results=%s publish=published\\n' '{run}/result.json'\n"
            f"printf 'GAUNTLET TIDY removed run %s (5.10 GB); summary in history.jsonl\\n' '{run}'\n")
        rc, line = self.run_it()
        self.assertEqual(rc, 0, line)
        self.assertIn("gauntlet AMBER", line)
        self.assertIn("7 known issues", line)

    def test_red_gauntlet_is_red_in_the_line_and_the_exit(self):
        self.plant(g_status="FAILED", g_rc=1,
                   result=result_json("failed", regression="failed"))
        rc, line = self.run_it()
        self.assertEqual(rc, 1)
        self.assertIn("gauntlet RED", line)

    def test_red_suite_still_runs_the_gauntlet_and_exits_red(self):
        self.plant(suite_rc=1, passed=10, failed=2, total=12)
        rc, line = self.run_it()
        self.assertEqual(rc, 1)
        self.assertIn("nightly suite RED 10/12 passed, 2 failed", line)
        self.assertIn("gauntlet AMBER", line)
        self.assertTrue((self.fake / "gauntlet_args").exists())

    def test_gauntlet_that_prints_nothing_is_red(self):
        (self.repo / "scripts/run_gauntlet.sh").write_text("#!/bin/sh\nexit 1\n")
        rc, line = self.run_it()
        self.assertEqual(rc, 1)
        self.assertIn("gauntlet RED", line)

    def test_a_crashed_summary_is_red(self):
        (self.repo / "scripts/m4_run_summary.py").write_text("raise SystemExit(2)\n")
        rc, line = self.run_it()
        self.assertEqual(rc, 1)
        self.assertIn("gauntlet RED", line)

    def test_a_live_on_demand_run_skips_the_gauntlet_and_keeps_its_lock(self):
        self.hold("deep 2673211ef (m4_run)")
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertIn("gauntlet skipped (testbed busy: deep 2673211ef (m4_run))", line)
        self.assertFalse((self.fake / "gauntlet_args").exists())
        self.assertEqual(self.probe(), "BUSY deep 2673211ef (m4_run)", "the holder is untouched")

    def test_the_lock_is_taken_during_the_run_and_released_after(self):
        (self.repo / "scripts/run_gauntlet.sh").write_text(
            FAKE_GAUNTLET.replace('echo "$@"', 'cat "$HOME/m4run/lock/info" > "$FAKE/lock_seen"; echo "$@"'))
        self.run_it()
        self.assertIn("nightly testbed", (self.fake / "lock_seen").read_text())
        self.assertEqual(self.probe(), "FREE")

    def test_a_dead_holders_lock_needs_no_reclaim(self):
        # A holder that died (SIGKILL) left its info behind; the kernel freed the
        # lock with it. Leftovers of the retired protocol (a pid file, an empty
        # directory) are ignored the same way.
        dead = self.hold("deep (about to die)")
        os.close(dead)                                            # the holder is gone: its fd closed with it
        (self.lock / "pid").write_text("999999")
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertIn("gauntlet AMBER", line)
        self.assertEqual(self.probe(), "FREE")
        self.assertNotIn("reclaim", (self.home / "Library/Logs/VideoScan/nightly_gauntlet.log").read_text())

    def test_a_failed_notification_changes_nothing(self):
        self.plant(ssh_rc=255)
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertIn("gauntlet AMBER", line)
        log = (self.home / "Library/Logs/VideoScan/nightly_gauntlet.log").read_text()
        self.assertIn("notify: could not reach rickmac.test", log)

    def test_quotes_never_reach_the_applescript(self):
        self.plant(result=result_json("amber", known=7))
        (self.repo / "scripts/m4_run_summary.py").write_text(
            "print('deep: AMBER a \"quoted\" $reason `x` \\\\ it\\'s (sha=abc, 5s, results=r)')\nraise SystemExit(3)\n")
        self.run_it()
        ssh = (self.fake / "ssh_args").read_text()
        message = ssh.split("display notification", 1)[1].split("with title", 1)[0]
        self.assertEqual(message.count('"'), 2, message)  # only the AppleScript string's own quotes
        for ch in ("$", "`", "\\", "'"):
            self.assertNotIn(ch, message.strip()[1:-1])

    # Regression 2026-11-06 ("the metrics page says stale"): the page's "Last night's tests"
    # reads summary_latest.json, which tools/publish_metrics.py rebuilt only at 04:00 and
    # 05:30 (the coverage and adversarial-confirm jobs) — right after the old 02:00 nightly.
    # Since the M4 moved to 14:00 (11/05) its result sat on testdriver.jsonl for ~14 h while
    # the page showed the night without it, and the done line pointed Rick at that page.
    def plant_publisher(self, rc=0):
        tools = self.repo / "tools"
        tools.mkdir(exist_ok=True)
        (tools / "publish_metrics.py").write_text(
            "import os, pathlib, sys\n"
            "fake = pathlib.Path(os.environ['FAKE'])\n"
            "seen = [n for n in ('gauntlet_args',) if (fake / n).exists()]\n"
            "logs = list((pathlib.Path(os.environ['HOME']) / 'Library/Logs/VideoScan').glob('testbed_latest.txt'))\n"
            "(fake / 'publish_calls').open('a').write(' '.join(sys.argv[1:] + seen + (['done-line-already'] if logs else [])) + '\\n')\n"
            f"print('OUTCOME ok: pushed metrics/summary_latest.json')\nraise SystemExit({rc})\n")

    def test_the_page_summary_is_rebuilt_after_the_testbed_and_before_the_done_line(self):
        self.plant_publisher()
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        calls = (self.fake / "publish_calls").read_text().splitlines()
        self.assertEqual(len(calls), 1, calls)
        self.assertIn("gauntlet_args", calls[0], "the publisher must run after the gauntlet published")
        self.assertNotIn("done-line-already", calls[0], "the page is rebuilt before Rick is told to look")
        self.assertIn("--no-events", calls[0])
        log = (self.home / "Library/Logs/VideoScan/nightly_gauntlet.log").read_text()
        self.assertIn("publish: OUTCOME ok: pushed metrics/summary_latest.json", log)
        self.plant_publisher()
        self.run_it("--gauntlet-only")
        self.assertEqual(len((self.fake / "publish_calls").read_text().splitlines()), 2)

    def test_a_failed_or_missing_publisher_changes_nothing(self):
        self.plant_publisher(rc=1)
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertIn("gauntlet AMBER", line)
        log = (self.home / "Library/Logs/VideoScan/nightly_gauntlet.log").read_text()
        self.assertIn("publish: exit 1", log)
        (self.repo / "tools" / "publish_metrics.py").unlink()
        rc, line = self.run_it()
        self.assertEqual(rc, 0)
        self.assertIn("gauntlet AMBER", line)


class WatchdogLockHandoffTests(unittest.TestCase):
    """Codex 2026-11-05 re-review 3 (P1): the nightly suite's real supervisor
    (scripts/lib/process_group_watchdog.sh) launched its worker with Popen and
    no pass_fds, so fd 9 — the testbed lock — was dropped before the actual
    work: with the supervisors gone and the worker alive, a second owner was
    admitted. The real handoff, with a real kernel lock: shell takes the lock
    on fd 9, the watchdog starts a worker, shell + watchdog are SIGKILLed, the
    worker lives on → BUSY until the worker exits → FREE."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.t = pathlib.Path(self.tmp.name)
        self.lock = self.t / "lock"

    def tearDown(self):
        (self.t / "hold").unlink(missing_ok=True)
        self.tmp.cleanup()

    def probe(self):
        return subprocess.run([sys.executable, str(REPO / "scripts/testbed_lock.py"), "probe", str(self.lock)],
                              capture_output=True, text=True, timeout=20).stdout.strip()

    def test_the_watchdogs_worker_keeps_the_lock_after_its_supervisors_die(self):
        hold, pidfile, log = self.t / "hold", self.t / "worker.pid", self.t / "out.log"
        hold.touch()
        script = (
            'mkdir -p "$LOCK" && exec 9>>"$LOCK/flock" && '
            'answer="$(python3 "$HELPER" hold 9 "$LOCK" "nightly suite (watchdog)")" && [ "$answer" = HELD ] || exit 9; '
            'source "$LIB"; '
            'run_with_process_group_watchdog 120 1 "$LOG" sh -c \'echo $$ > "$PIDFILE"; while [ -e "$HOLD" ]; do sleep 0.05; done\''
        )
        env = dict(os.environ, LOCK=str(self.lock), HELPER=str(REPO / "scripts/testbed_lock.py"),
                   LIB=str(REPO / "scripts/lib/process_group_watchdog.sh"), LOG=str(log),
                   PIDFILE=str(pidfile), HOLD=str(hold))
        shell = subprocess.Popen(["/bin/bash", "-c", script], env=env, start_new_session=True,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            wait_for(lambda: pidfile.exists() and pidfile.read_text().strip(), what="the worker to start")
            worker = int(pidfile.read_text().strip())
            self.assertTrue(self.probe().startswith("BUSY nightly suite (watchdog)"), self.probe())
            # Kill the supervisors: the shell and its python watchdog, not the worker.
            supervisors = subprocess.run(["pgrep", "-P", str(shell.pid)], capture_output=True, text=True).stdout.split()
            for pid in supervisors:
                os.kill(int(pid), 9)
            shell.kill(); shell.wait()
            time.sleep(0.5)
            self.assertEqual(subprocess.run(["kill", "-0", str(worker)]).returncode, 0, "fixture: the worker must still be alive")
            self.assertTrue(self.probe().startswith("BUSY nightly suite (watchdog)"),
                            f"the lock must live on with the worker: {self.probe()}")
        finally:
            hold.unlink(missing_ok=True)
        wait_for(lambda: self.probe() == "FREE", what="the kernel to drop the lock when the worker exits")


class RotaGauntletTests(unittest.TestCase):

    def rota(self, body):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p = pathlib.Path(d.name, "nightly_rota.json")
        p.write_text(body)
        return p

    def test_the_real_rota_runs_the_m4_testbed_at_14_and_the_ultra_nightly_at_02(self):
        self.assertEqual(nightly_rota.gauntlet("RicksM4"), "yes")
        self.assertEqual(nightly_rota.gauntlet("RicksUltra"), "no")
        self.assertEqual(nightly_rota.slot("RicksM4"), "on 14 0")
        self.assertEqual(nightly_rota.slot("RicksUltra"), "on 2 0")

    def test_off_unknown_and_broken_say_no(self):
        p = self.rota(json.dumps({"on": {"M4": "14:00"}, "gauntlet": ["M4", "M1"], "off": {"M1": "laptop"}}))
        self.assertEqual(nightly_rota.gauntlet("RicksM4", p), "yes")
        self.assertEqual(nightly_rota.gauntlet("RicksM1", p), "no")
        self.assertEqual(nightly_rota.gauntlet("Elsewhere", p), "no")
        self.assertEqual(nightly_rota.gauntlet("RicksM4", self.rota("{broken")), "no")
        self.assertEqual(nightly_rota.gauntlet("RicksM4", self.rota('{"gauntlet": "M4"}')), "no")

    def test_only_the_02_00_host_pins_strict_timing(self):
        # GH #536, DECISIONS 2026-11-28: the Ultra's 02:00 nightly; not the M4's 14:00 testbed, a laptop, a stranger.
        # "no" is an answer about a Mac the rota PLACES (on, or off); a host it cannot place is the next test.
        self.assertEqual(nightly_rota.strict("RicksUltra"), "yes")
        for host in ("RicksM4", "RicksM1", "RicksM5"):
            self.assertEqual(nightly_rota.strict(host), "no", host)

    # A Mac the rota has no entry for (not "on", not "off"): what macOS renames the Ultra to after a Bonjour
    # name collision, what `hostname -s` can answer when scutil fails, a typo in the rota, a stranger, nothing.
    UNPLACED = ("RicksUltra-2", "ricksultra", "Ricks-Ultra", "RicksUltra.local", "Ultra2", "Elsewhere", "SomeoneElse", "")

    def test_a_host_the_rota_cannot_place_is_unknown_not_no(self):
        # Review of cb9109dd4 (#536): `slot` answers "unknown" for these and nightly_guarded.sh then RUNS the
        # nightly ("never silently drop a Mac"); `strict` answered "no", so that same run dropped the one strict
        # gate with one log line and a green row. "no" is evidence only for a Mac the rota places.
        for host in self.UNPLACED:
            self.assertEqual(nightly_rota.slot(host), "unknown", host)
            self.assertEqual(nightly_rota.strict(host), "unknown", host)

    def test_a_placed_mac_that_is_not_listed_is_still_no(self):
        self.assertEqual(nightly_rota.strict("RicksM4"), "no")
        self.assertEqual(nightly_rota.strict("RicksUltra"), "yes")
        on = self.rota('{"on": {"M4": "14:00"}, "strict_timing": []}')
        self.assertEqual(nightly_rota.strict("RicksM4", on), "no")
        self.assertEqual(nightly_rota.strict("RicksUltra", on), "unknown")            # this rota does not place it
        self.assertEqual(nightly_rota.strict("RicksM4", self.rota('{"on": [], "off": 3, "strict_timing": []}')), "unknown")

    def pin(self, host, *args):
        """What a CHILD of the real top of nightly_local_tests.sh (arguments to nightly_pin_timing, cut before
        REPO=) sees, beside a copy of the rota, with a fake scutil naming the host: (why, "<plain>|<TEST_RUNNER_>")."""
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        tmp = pathlib.Path(d.name)
        src = (REPO / "scripts/nightly_local_tests.sh").read_text().splitlines()
        (tmp / "scripts").mkdir()
        top = tmp / "scripts/nightly_top.sh"
        top.write_text("\n".join(src[src.index("NIGHTLY_ON_DEMAND=0"):src.index('REPO="$HOME/dev/VideoScan"')]) + "\n")
        for name in ("nightly_rota.py", "nightly_rota.json"):
            shutil.copy(REPO / "scripts" / name, tmp / "scripts" / name)
        (tmp / "bin").mkdir()
        (tmp / "bin/scutil").write_text('#!/bin/sh\necho "$FAKE_HOST"\n')
        (tmp / "bin/scutil").chmod(0o755)
        env = {k: v for k, v in os.environ.items() if "TIMING_STRICT" not in k}
        env.update(FAKE_HOST=host, PATH=f"{tmp / 'bin'}:{env['PATH']}")
        script = ('source "$0" "$@"; echo "$NIGHTLY_TIMING_WHY"; '
                  "bash -c 'echo \"${VIDEOSCAN_TIMING_STRICT:-unset}|${TEST_RUNNER_VIDEOSCAN_TIMING_STRICT:-unset}\"'")
        out = subprocess.run(["/bin/bash", "-c", script, str(top), *args], env=env, capture_output=True, text=True,
                             timeout=60).stdout.strip().splitlines()
        self.assertEqual(len(out), 2, out)
        return out[0], out[1]

    def test_the_scheduled_run_of_a_renamed_ultra_keeps_the_strict_pin_and_says_why(self):
        # Before cb9109dd4 this run was strict; after it, a rename silently took the gate away.
        why, seen = self.pin("RicksUltra-2")
        self.assertEqual(seen, "1|1", why)
        self.assertIn("WARNING", why)
        self.assertIn("RicksUltra-2", why)

    def test_the_scheduled_ultra_is_strict_and_the_scheduled_m4_is_not(self):
        self.assertEqual(self.pin("RicksUltra")[1], "1|1")
        why, seen = self.pin("RicksM4")
        self.assertEqual(seen, "unset|unset", why)
        self.assertNotIn("WARNING", why)

    def rows(self, strict):
        """Both row builders of nightly_local_tests.sh, sourced alone under set -u as the self-tests do, with
        NIGHTLY_TIMING_STRICT as nightly_pin_timing left it (None = not set at all)."""
        src = (REPO / "scripts/nightly_local_tests.sh").read_text()

        def body(fn):
            start = src.index("\n" + fn + "() {") + 1
            return src[start:src.index("\n}\n", start) + 3]
        lib = "\n".join([body("make_status_row"), body("make_current_test_result_row")])
        setup = ('set -u; HOST=TestHost; NIGHTLY_SCRIPT_VERSION=test; BRANCH=main; COMMIT=abcd123; COMMIT_DATE=2026-12-07; '
                 'DIRTY=false; PASSED=3; FAILED=0; SKIPPED=0; TOTAL=3; ELAPSED=1; STATUS=ok; REASON=""; '
                 "FAILED_NAMES_JSON='[]'; COV_LOGIC=null; "
                 + ("" if strict is None else f"NIGHTLY_TIMING_STRICT={strict}; "))
        out = subprocess.run(["/bin/bash", "-c", setup + lib + "\nmake_status_row failed build-rc:65; echo; make_current_test_result_row"],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        rows = [json.loads(line) for line in out.stdout.splitlines() if line.strip()]
        self.assertEqual(len(rows), 2, out.stdout)
        return rows

    def test_every_nightly_row_says_whether_its_run_pinned_strict_timing(self):
        # A row that was judged against the band must not read like one that passed the strict gate (#536 review).
        for strict, want in (("yes", True), ("no", False)):
            for row in self.rows(strict):
                self.assertIs(row.get("timing_strict"), want, row)
                self.assertEqual(row["configuration"], "unknown")                      # the neighbouring field is intact

    def test_a_row_built_without_the_pin_decision_carries_no_timing_strict_field(self):
        # Never a default: a harness that sources a builder alone, or a value that is neither yes nor no, says nothing.
        for strict in (None, "maybe", "''"):
            for row in self.rows(strict):
                self.assertNotIn("timing_strict", row, (strict, row))

    def test_strict_is_unknown_when_the_rota_cannot_say_and_off_wins(self):
        for body in ("{broken", "[]", '{"on": {"Ultra": "02:00"}}', '{"strict_timing": "Ultra"}', '{"strict_timing": null}'):
            self.assertEqual(nightly_rota.strict("RicksUltra", self.rota(body)), "unknown", body)
        p = self.rota(json.dumps({"strict_timing": ["Ultra", "M1"], "off": {"M1": "laptop"}}))
        self.assertEqual(nightly_rota.strict("RicksUltra", p), "yes")
        self.assertEqual(nightly_rota.strict("RicksM1", p), "no")
        self.assertEqual(nightly_rota.strict("RicksM4", self.rota('{"on": {"M4": "14:00"}, "strict_timing": []}')), "no")
        self.assertEqual(nightly_rota.strict("RicksM4", self.rota('{"strict_timing": []}')), "unknown")   # not placed
        out = subprocess.run([sys.executable, str(REPO / "scripts/nightly_rota.py"), "strict", "RicksUltra"],
                             capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(out, "yes")

    def test_cli(self):
        out = subprocess.run([sys.executable, str(REPO / "scripts/nightly_rota.py"), "gauntlet", "RicksM4"],
                             capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(out, "yes")

    def test_machine_is_the_runners_label_and_empty_when_unknown(self):
        self.assertEqual(nightly_rota.machine("RicksM4"), "m4")
        self.assertEqual(nightly_rota.machine("RicksUltra"), "m5")
        self.assertEqual(nightly_rota.machine("RicksM1"), "m1")
        self.assertEqual(nightly_rota.machine("Elsewhere"), "")
        out = subprocess.run([sys.executable, str(REPO / "scripts/nightly_rota.py"), "machine", "RicksM4"],
                             capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(out, "m4")


FAKE_GIT = r'''#!/bin/sh
# Stand-in for git: `fetch` is a no-op (`fetch origin main` fails when
# $FAKE/fetch_main_fails exists), `rev-parse` prints the commit origin/main is
# at ($FAKE/main_sha: what the LAST good fetch left, so it answers even when
# the fetch fails), `show origin/metrics:…` prints the planted rows.
case "$1" in
    fetch)
        if [ "$3" = main ] && [ -e "$FAKE/fetch_main_fails" ]; then exit 1; fi
        exit 0 ;;
    rev-parse) [ -e "$FAKE/main_sha" ] || exit 1; cat "$FAKE/main_sha"; exit 0 ;;
    show) cat "$FAKE/rows.jsonl"; exit 0 ;;
esac
exit 1
'''
FAKE_SCUTIL = r'''#!/bin/sh
cat "$FAKE/host"
'''
FAKE_CAFFEINATE = r'''#!/bin/sh
# Stand-in for caffeinate: records what the guard would have run, runs nothing.
printf '%s\n' "$@" > "$FAKE/caffeinate_args"
exit 0
'''
FAKE_PYTHON3 = r'''#!/bin/sh
# Stand-in for python3, installed only by the test that needs it: the guard's
# inline verdict program (`python3 - …`) prints $FAKE/verdict_stdout (when
# planted) and FAILS; every other call (nightly_rota.py) is the real python3.
if [ "$1" = "-" ]; then
    [ ! -e "$FAKE/verdict_stdout" ] || cat "$FAKE/verdict_stdout"
    echo "fake python3: the verdict step fails" >&2
    exit 7
fi
exec "@REAL_PYTHON3@" "$@"
'''


class GuardRetryTests(unittest.TestCase):
    """scripts/nightly_guarded.sh, run for real with a fake git / scutil / caffeinate.

    Codex 2026-11-05 (P1): on the M4 (a "gauntlet" Mac) the suite publishes GREEN,
    then the gauntlet fails, is skipped (testbed busy) or never publishes; a
    same-day retry saw the suite row and exited 0. "Done today" on a gauntlet Mac
    needs BOTH rows; suite green without the gauntlet row → gauntlet only.

    2026-11-10: "done" is per COMMIT. A row counts only when it carries the
    commit origin/main is at after the guard's own fetch (the suite row a short
    hash, the gauntlet row the full one). Another commit, no hash, or a failed
    fetch → not done → it runs. The date filter stays: one run a day at least.
    """

    MAIN = "4dc4eb2a6c5ef9c4baf812d8b6b068abeb853fce"       # origin/main now
    OLDER = "25bcbab2e3f8ecfe7b3701bcefdc5c29ce2b35c5"      # main at the 01:40 manual run

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = pathlib.Path(self.tmp.name)
        self.home, self.repo, self.fake, self.bin = t / "home", t / "repo", t / "fake", t / "bin"
        for d in (self.home, self.repo / "scripts", self.fake, self.bin):
            d.mkdir(parents=True)
        for name in ("nightly_guarded.sh", "nightly_rota.py", "nightly_rota.json"):
            shutil.copy(REPO / "scripts" / name, self.repo / "scripts" / name)
        for name, body in (("git", FAKE_GIT), ("scutil", FAKE_SCUTIL), ("caffeinate", FAKE_CAFFEINATE)):
            (self.bin / name).write_text(body)
            (self.bin / name).chmod(0o755)
        self.env = dict(os.environ, HOME=str(self.home), FAKE=str(self.fake),
                        PATH=f"{self.bin}:{os.environ['PATH']}", TOOLCHAIN_UPDATE_LOCK=str(t / "no-lock"))
        self.today = time.strftime("%Y-%m-%d", time.gmtime())
        self.host("RicksM4")
        self.main(self.MAIN)

    def tearDown(self):
        self.tmp.cleanup()

    def host(self, name):
        (self.fake / "host").write_text(name)

    def main(self, sha):
        (self.fake / "main_sha").write_text(sha + "\n")

    # commit: the full hash the run tested (default: where main is now); None = a row without one.
    # The suite publishes `git rev-parse --short HEAD` (9 here), the gauntlet the full hash.
    def suite_row(self, host="RicksM4", status="ok", day=None, total=13000, commit=MAIN):
        row = {"ts": f"{day or self.today}T18:10:00Z", "source": "nightly-local", "host": host,
               "status": status, "total": total, "passed": total, "failed": 0}
        if commit is not None:
            row["commit"] = commit[:9]
        return row

    def gauntlet_row(self, status="passed", machine="m4", day=None, schema=1, commit=MAIN):
        row = {"ts": f"{day or self.today}T18:40:00Z", "source": "gauntlet", "schemaVersion": schema,
               "machine": machine, "status": status, "run_id": "x"}
        if commit is not None:
            row["commit"] = commit
        return row

    # launchd runs the guard with /bin/bash (macOS 3.2; scripts/install_nightly.sh). The tests of
    # 2026-12-26 name it, so a Homebrew bash first on PATH cannot stand in for it; the older tests
    # keep the `bash` they were written with.
    LAUNCHD_SHELL = "/bin/bash"

    def run_guard(self, *rows, shell="bash"):
        (self.fake / "rows.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
        return self.run_guard_on_planted_rows(shell)

    def run_guard_on_planted_rows(self, shell):
        """Run the guard on $FAKE/rows.jsonl as it is (run_guard plants rows; a test may plant bytes)."""
        r = subprocess.run([shell, str(self.repo / "scripts/nightly_guarded.sh")], env=self.env,
                           capture_output=True, text=True, timeout=60)
        self.stderr = r.stderr                                           # what launchd's log would get
        args = self.fake / "caffeinate_args"
        ran = args.read_text().split("\n") if args.exists() else None
        guard_log = self.home / "Library/Logs/VideoScan/nightly_guard.log"
        log = guard_log.read_text() if guard_log.exists() else ""        # a guard that died before its first line
        return r.returncode, ran, log

    def fresh(self):
        """Between two guard runs in one test: forget what the last one ran and logged."""
        (self.fake / "caffeinate_args").unlink(missing_ok=True)
        (self.home / "Library/Logs/VideoScan/nightly_guard.log").unlink(missing_ok=True)

    FULL = ["scripts/nightly_gauntlet.sh", ""]
    GAUNTLET_ONLY = ["scripts/nightly_gauntlet.sh", "--gauntlet-only"]

    def assert_ran(self, ran, what, log):
        self.assertIsNotNone(ran, f"the guard skipped: {log}")
        self.assertEqual(ran[2:4], [str(self.repo / what[0]), what[1]], log)   # ran ends with "" after the last newline

    # ── 2026-12-26: the rows never ride in the environment; a failed verdict runs ──

    def history_past_arg_max(self):
        """Valid older rows, more bytes of them than one exec may carry in argv + environment.

        2026-12-14 … 12-26: metrics/testdriver.jsonl reached 1,049,760 bytes, macOS ARG_MAX is
        1,048,576, the guard handed the file to its verdict program in an environment variable,
        and every night ended at `python3: Argument list too long` with no nightly started."""
        need = int(1.5 * max(os.sysconf("SC_ARG_MAX"), 1 << 20))
        rows, size, n = [], 0, 0
        while size < need:
            host = ("RicksM4", "RicksUltra")[n % 2]
            row = dict(self.suite_row(host=host, day="2026-06-%02d" % (1 + n % 28)), failed_names=["x" * 60] * 30)
            rows.append(row)
            size += len(json.dumps(row)) + 1
            n += 1
        self.assertGreater(size, os.sysconf("SC_ARG_MAX"))
        return rows

    def test_rows_past_arg_max_are_still_judged_and_the_last_row_decides(self):
        history = self.history_past_arg_max()
        self.host("RicksUltra")
        # Today's green row for main's commit is the LAST line: the whole file must arrive.
        rc, ran, log = self.run_guard(*history, self.suite_row(host="RicksUltra"), shell=self.LAUNCHD_SHELL)
        self.assertNotIn("Argument list too long", self.stderr)
        self.assertEqual(rc, 0, self.stderr)
        self.assertIsNone(ran, log)
        self.assertIn("skipping (no-op)", log)
        self.assertIn(f"suite row {self.today}T18:10:00Z", log)
        # The same file with today's green row for an OLDER commit last: it runs, and says why.
        self.fresh()
        rc, ran, log = self.run_guard(*history, self.suite_row(host="RicksUltra", commit=self.OLDER),
                                      shell=self.LAUNCHD_SHELL)
        self.assertNotIn("Argument list too long", self.stderr)
        self.assertEqual(rc, 0, self.stderr)
        self.assert_ran(ran, ["scripts/nightly_local_tests.sh", ""], log)
        self.assertIn(self.OLDER[:9], log)
        # A gauntlet Mac: both of today's rows after the history → done; history alone → the full testbed.
        self.host("RicksM4")
        self.fresh()
        rc, ran, log = self.run_guard(*history, self.suite_row(), self.gauntlet_row("passed"), shell=self.LAUNCHD_SHELL)
        self.assertEqual(rc, 0, self.stderr)
        self.assertIsNone(ran, log)
        self.fresh()
        rc, ran, log = self.run_guard(*history, shell=self.LAUNCHD_SHELL)
        self.assertEqual(rc, 0, self.stderr)
        self.assert_ran(ran, self.FULL, log)
        self.assertIn("no suite row from this Mac today", log)

    def test_a_failed_verdict_step_is_logged_and_the_nightly_still_runs(self):
        # Whatever stops the verdict program (12/14: the exec itself), the guard says so in ITS log
        # and runs: unknown never skips. Until 2026-12-26 `set -e` ended the guard there, silently.
        real = shutil.which("python3")
        (self.bin / "python3").write_text(FAKE_PYTHON3.replace("@REAL_PYTHON3@", real))
        (self.bin / "python3").chmod(0o755)
        for host, expected in (("RicksM4", self.FULL), ("RicksUltra", ["scripts/nightly_local_tests.sh", ""])):
            # Half a verdict from a program that then failed is no verdict: "done" words it printed never skip.
            for printed in (None, "gauntlet suite\nsuite row x\ngauntlet row y\n"):
                with self.subTest(host=host, printed=printed):
                    self.fresh()
                    (self.fake / "verdict_stdout").unlink(missing_ok=True)
                    if printed is not None:
                        (self.fake / "verdict_stdout").write_text(printed)
                    self.host(host)
                    rc, ran, log = self.run_guard(self.suite_row(host=host), self.gauntlet_row("passed"),
                                                  shell=self.LAUNCHD_SHELL)
                    self.assertEqual(rc, 0, self.stderr)
                    self.assert_ran(ran, expected, log)
                    self.assertEqual(log.count("the verdict step failed (exit 7)"), 1, log)
                    self.assertIn("no verdict on the rows of today", log)
                    self.assertNotIn("skipping", log)

    def test_a_nul_byte_in_the_rows_never_hides_a_later_red_row(self):
        # Review of 47de751e4: bash dropped NUL bytes from the variable the rows used to ride in, so
        # a row carrying one was still read. Read from the stream as-is, json refuses that line: a
        # later RED row disappears and the earlier green one SKIPS the night. The NUL is dropped again.
        self.host("RicksUltra")
        green = json.dumps(self.suite_row(host="RicksUltra")).encode() + b"\n"
        red = json.dumps(dict(self.suite_row(host="RicksUltra", status="failed"), ts=f"{self.today}T20:00:00Z")).encode() + b"\n"
        self.assertEqual(red.count(b'"status": "failed"'), 1)
        for where, rows in (("before the red row", green + b"\x00" + red),
                            ("inside a string of the red row", green + red.replace(b'"status": "failed"', b'"status": "fai\x00led"'))):
            with self.subTest(nul=where):
                self.fresh()
                self.assertEqual(rows.count(b"\x00"), 1)
                (self.fake / "rows.jsonl").write_bytes(rows)
                rc, ran, log = self.run_guard_on_planted_rows(self.LAUNCHD_SHELL)
                self.assertEqual(rc, 0, self.stderr)
                self.assert_ran(ran, ["scripts/nightly_local_tests.sh", ""], log)
                self.assertIn("is failed, not green", log)
                self.assertNotIn("skipping", log)

    # ── 2026-11-10: skip by commit, not by date ──────────────────────────

    def test_a_green_run_today_for_an_older_commit_does_not_skip(self):
        # The bug: 01:40 manual run green on OLDER; seven merges; the 14:00 run skipped.
        rc, ran, log = self.run_guard(self.suite_row(commit=self.OLDER), self.gauntlet_row("amber", commit=self.OLDER))
        self.assertEqual(rc, 0)
        self.assert_ran(ran, self.FULL, log)
        self.assertIn("running the full testbed", log)
        # The run line says why: which commit the green row was for, and where main is now.
        self.assertIn(self.OLDER[:9], log)
        self.assertIn(self.MAIN[:9], log)
        self.assertNotIn("skipping", log)

    def test_a_green_run_for_the_commit_on_main_skips_and_names_it(self):
        rc, ran, log = self.run_guard(self.suite_row(), self.gauntlet_row("amber"))
        self.assertEqual(rc, 0)
        self.assertIsNone(ran, log)
        self.assertIn("skipping (no-op)", log)
        self.assertIn(f"main {self.MAIN[:9]}", log)                    # the commit
        self.assertIn(f"suite row {self.today}T18:10:00Z", log)        # the earlier runs it matched
        self.assertIn(f"gauntlet row {self.today}T18:40:00Z amber", log)

    def test_a_non_green_run_for_the_commit_on_main_follows_the_old_rule(self):
        # Unchanged: a red suite → the full testbed again; a green suite with a
        # failed gauntlet → the gauntlet only. Same commit does not excuse a red.
        rc, ran, log = self.run_guard(self.suite_row(status="failed"), self.gauntlet_row("passed"))
        self.assert_ran(ran, self.FULL, log)
        self.assertIn("failed", log)
        self.fresh()
        rc, ran, log = self.run_guard(self.suite_row(), self.gauntlet_row("failed"))
        self.assert_ran(ran, self.GAUNTLET_ONLY, log)

    def test_a_green_row_without_a_commit_hash_does_not_skip(self):
        for commit in (None, "unknown", "", "4dc4"):                  # absent, the script's fallback, empty, too short to be a hash
            with self.subTest(commit=commit):
                self.fresh()
                row = self.suite_row(commit=None)
                if commit is not None:
                    row["commit"] = commit
                rc, ran, log = self.run_guard(row, self.gauntlet_row("passed"))
                self.assertEqual(rc, 0)
                self.assert_ran(ran, self.FULL, log)
                self.assertIn("no commit hash", log)

    def test_a_failed_fetch_of_main_never_skips(self):
        # origin/main still resolves (to what the last good fetch left) and the
        # rows are green for exactly that commit: without a fresh fetch that
        # proves nothing about main now, so it runs and says why.
        (self.fake / "fetch_main_fails").write_text("")
        rc, ran, log = self.run_guard(self.suite_row(), self.gauntlet_row("passed"))
        self.assertEqual(rc, 0)
        self.assert_ran(ran, self.FULL, log)
        self.assertIn("could not fetch origin/main", log)
        self.assertNotIn("skipping", log)

    def test_an_unresolvable_main_never_skips(self):
        (self.fake / "main_sha").unlink()
        rc, ran, log = self.run_guard(self.suite_row(), self.gauntlet_row("passed"))
        self.assert_ran(ran, self.FULL, log)
        self.assertNotIn("skipping", log)

    def test_a_green_suite_for_main_and_a_gauntlet_for_an_older_commit_retries_the_gauntlet_only(self):
        for stale in (self.gauntlet_row("passed", commit=self.OLDER), self.gauntlet_row("passed", commit=None)):
            with self.subTest(commit=stale.get("commit")):
                self.fresh()
                rc, ran, log = self.run_guard(self.suite_row(), stale)
                self.assert_ran(ran, self.GAUNTLET_ONLY, log)
                self.assertIn("running the gauntlet only", log)

    def test_a_plain_nightly_mac_skips_by_commit_too(self):
        self.host("RicksUltra")
        rc, ran, log = self.run_guard(self.suite_row(host="RicksUltra", commit=self.OLDER))
        self.assert_ran(ran, ["scripts/nightly_local_tests.sh", ""], log)
        self.assertIn(self.OLDER[:9], log)
        self.fresh()
        rc, ran, log = self.run_guard(self.suite_row(host="RicksUltra"))
        self.assertIsNone(ran, log)
        self.assertIn(f"main {self.MAIN[:9]}", log)

    def test_a_hash_matches_only_as_a_prefix_of_main(self):
        # Short (suite) and full (gauntlet) forms of the same commit match; a
        # hash that merely shares its first characters with main does not.
        near = self.MAIN[:8] + "0" + self.MAIN[9:]
        rc, ran, log = self.run_guard(self.suite_row(commit=near), self.gauntlet_row("passed"))
        self.assert_ran(ran, self.FULL, log)
        self.fresh()
        row = dict(self.suite_row(), commit=self.MAIN[:9].upper())
        rc, ran, log = self.run_guard(row, self.gauntlet_row("passed"))
        self.assertIsNone(ran, log)

    def test_green_suite_and_red_gauntlet_retries_the_gauntlet_only(self):
        rc, ran, log = self.run_guard(self.suite_row(), self.gauntlet_row("failed"))
        self.assertEqual(rc, 0)
        self.assertIsNotNone(ran, log)
        self.assertTrue(ran[2].endswith("scripts/nightly_gauntlet.sh"), ran)
        self.assertEqual(ran[3], "--gauntlet-only", ran)
        self.assertIn("running the gauntlet only", log)

    def test_green_suite_and_no_gauntlet_row_retries_the_gauntlet_only(self):
        lookalikes = [self.gauntlet_row("passed", machine="m5"),                 # the Ultra's
                      self.gauntlet_row("passed", day="2026-01-01"),               # another day
                      self.gauntlet_row("passed", schema=2),                        # not the schema the page reads
                      self.gauntlet_row("incomplete")]                             # never finished
        for rows in ([self.suite_row()], [self.suite_row()] + lookalikes):
            with self.subTest(rows=len(rows)):
                (self.fake / "caffeinate_args").unlink(missing_ok=True)
                rc, ran, log = self.run_guard(*rows)
                self.assertEqual(rc, 0)
                self.assertIsNotNone(ran, log)
                self.assertEqual(ran[2:4], [str(self.repo / "scripts/nightly_gauntlet.sh"), "--gauntlet-only"])

    def test_the_latest_row_per_kind_decides_not_any_row(self):
        # Codex 2026-11-05 re-review (P1): an earlier passed gauntlet row kept
        # "gauntlet done" after a later failed one. Ordered history, per kind.
        passed_then_failed = [self.suite_row(), self.gauntlet_row("passed"),
                              dict(self.gauntlet_row("failed"), ts=f"{self.today}T19:30:00Z")]
        rc, ran, log = self.run_guard(*passed_then_failed)
        self.assertEqual(ran[2:4], [str(self.repo / "scripts/nightly_gauntlet.sh"), "--gauntlet-only"], log)
        (self.fake / "caffeinate_args").unlink()
        failed_then_passed = [self.suite_row(), self.gauntlet_row("failed"),
                              dict(self.gauntlet_row("passed"), ts=f"{self.today}T19:30:00Z")]
        rc, ran, log = self.run_guard(*failed_then_passed)
        self.assertIsNone(ran, log)
        # The same rule for the suite: a green row followed by a later red one is not "done".
        green_then_red = [self.suite_row(), dict(self.suite_row(status="failed"), ts=f"{self.today}T20:00:00Z"),
                          self.gauntlet_row("passed")]
        rc, ran, log = self.run_guard(*green_then_red)
        self.assertEqual(ran[2:], [str(self.repo / "scripts/nightly_gauntlet.sh"), ""], log)

    def test_green_suite_and_published_gauntlet_is_a_no_op(self):
        for status in ("passed", "amber"):
            with self.subTest(status=status):
                rc, ran, log = self.run_guard(self.suite_row(), self.gauntlet_row(status))
                self.assertEqual(rc, 0)
                self.assertIsNone(ran, "nothing may run")
                self.assertIn("skipping (no-op)", log)

    def test_red_or_missing_suite_runs_the_full_testbed(self):
        for rows in ([], [self.suite_row(status="failed"), self.gauntlet_row("passed")],
                     [self.suite_row(host="RicksUltra")]):                        # another host's green
            with self.subTest(rows=rows):
                (self.fake / "caffeinate_args").unlink(missing_ok=True)
                rc, ran, log = self.run_guard(*rows)
                self.assertEqual(rc, 0)
                self.assertEqual(ran[2:], [str(self.repo / "scripts/nightly_gauntlet.sh"), ""], ran)
                self.assertIn("running the full testbed", log)

    def test_a_plain_nightly_mac_needs_only_its_green_suite(self):
        self.host("RicksUltra")
        rc, ran, log = self.run_guard(self.suite_row(host="RicksUltra"))
        self.assertEqual(rc, 0)
        self.assertIsNone(ran, log)
        (self.fake / "caffeinate_args").unlink(missing_ok=True)
        rc, ran, log = self.run_guard(self.suite_row(host="RicksUltra", status="failed"))
        self.assertEqual(ran[2:], [str(self.repo / "scripts/nightly_local_tests.sh"), ""], ran)


if __name__ == "__main__":
    unittest.main()
