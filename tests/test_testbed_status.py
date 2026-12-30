"""scripts/testbed_status.py + scripts/testbed_status_install.sh — what is running on
each test Mac, since when, and about how long it has left (#580).

The page shows facts, so these tests pin where each one comes from:

  * LOGIC   launchd's list → lanes (exact, prefix, ignored, unnamed, not ours); the
            typical length (median of the last runs here, the config's figure, none);
            the words (minutes, time left, "longer than usual", no estimate).
  * TRUTH   a real process listed by a stand-in launchctl is shown with its real pid
            and its real start time; when it is gone it is gone from the page; a pid
            launchd lists that no longer exists is not shown; when launchd cannot be
            read the page says "cannot tell", never "idle".
  * ISOLATION  poisoned history, a state folder that cannot be written, another Mac
            that answers junk, too much, or markup; a missing config; a taken port.
  * SCALE   a history of 200,000 runs is read from its end only.
  * END TO END  the program as launchd runs it (/usr/bin/python3), over HTTP: the
            three paths, nothing else, another Mac's lanes on this Mac's page, the
            restart when the program changes on disk; and the installer in a fake
            HOME with a stand-in launchctl that really starts what the plist names.
"""
import http.server
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

REPO = pathlib.Path(__file__).resolve().parents[1]
SCRIPTS = REPO / 'scripts'
sys.path.insert(0, str(SCRIPTS))
import testbed_status as ts  # noqa: E402

PROGRAM = SCRIPTS / 'testbed_status.py'
INSTALLER = SCRIPTS / 'testbed_status_install.sh'
SYSTEM_PYTHON = '/usr/bin/python3' if os.path.exists('/usr/bin/python3') else sys.executable

# A launchctl that answers `list` from a file beside it, really starts what a plist
# names on `bootstrap` (recording the pid), and stops it on `bootout`.
STANDIN_LAUNCHCTL = r'''#!/usr/bin/python3
import os, plistlib, signal, subprocess, sys, time
here = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(here, "launchctl.calls"), "a") as f:
    f.write(" ".join(args) + "\n")
pids_path = os.path.join(here, "launchctl.pids")
if args[:1] == ["list"]:
    if os.path.exists(os.path.join(here, "launchctl.fail")):
        sys.exit(1)
    try:
        sys.stdout.write(open(os.path.join(here, "launchctl.list")).read())
    except OSError:
        pass
elif args[:1] == ["bootstrap"]:
    with open(args[2], "rb") as f:
        job = plistlib.load(f)
    out = open(job.get("StandardOutPath", os.devnull), "ab")
    proc = subprocess.Popen(job["ProgramArguments"], stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                            start_new_session=True, env=dict(os.environ, **job.get("EnvironmentVariables", {})))
    with open(pids_path, "a") as f:
        f.write("%d\n" % proc.pid)
elif args[:1] == ["bootout"]:
    try:
        pids = [int(p) for p in open(pids_path).read().split()]
    except OSError:
        pids = []
    if not pids:
        sys.exit(3)
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            continue
        for _ in range(100):
            try:
                os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                pass
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
    open(pids_path, "w").close()
'''

CONFIG = {
    "schema": 1, "port": 8791,
    "hosts": [{"name": "M5 Ultra", "hostname": "RicksUltra", "urls": []},
              {"name": "M4", "hostname": "RicksM4", "urls": []}],
    "projects": [{
        "name": "VideoScan", "prefix": "com.videoscan.",
        "ignore": ["com.videoscan.m4watch", "com.videoscan.testbed-status"],
        "lanes": [
            {"label": "com.videoscan.nightly-tests", "name": "Nightly testbed", "typical_min": {"RicksM4": 68, "RicksUltra": 42}},
            {"label": "com.videoscan.m4run.", "prefix": True, "name": "Suite for a push", "typical_min": 25},
            {"label": "com.videoscan.nightly-coverage", "name": "Coverage"},
        ]}],
}


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def stop(proc, budget_s=10.0):
    """End a child this test started and reap it; SIGKILL if it will not go."""
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=budget_s)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    for pipe in (proc.stdout, proc.stderr):
        if pipe is not None:
            pipe.close()


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def get(url, timeout=5.0, method='GET'):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    request = urllib.request.Request(url, method=method)
    try:
        with opener.open(request, timeout=timeout) as reply:
            return reply.status, dict(reply.headers), reply.read().decode('utf-8', 'replace')
    except urllib.error.HTTPError as why:
        return why.code, dict(why.headers), why.read().decode('utf-8', 'replace')


def eventually(check, budget_s=15.0, step_s=0.1):
    end = time.monotonic() + budget_s
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(step_s)
    return check()


class FakeProbe:
    """launchd and ps as two dicts."""

    def __init__(self):
        self.listed = {}        # label -> pid; None = launchd cannot be read
        self.born = {}          # pid -> epoch

    def jobs(self):
        return None if self.listed is None else dict(self.listed)

    def started(self, pid):
        return self.born.get(pid)


class Scene(unittest.TestCase):
    """A scratch folder, a stand-in launchctl in it, and every child stopped before
    the folder is removed (the order test_m4_host learned the hard way, 12/28)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name).resolve()
        self.children = []
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(self.stop_children)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.launchctl = self.bin / 'launchctl'
        self.launchctl.write_text(STANDIN_LAUNCHCTL)
        self.launchctl.chmod(0o755)
        self.state = self.root / 'state'

    def stop_children(self):
        for proc in self.children:
            stop(proc)
        try:
            pids = [int(p) for p in (self.bin / 'launchctl.pids').read_text().split()]
        except OSError:
            pids = []
        for pid in pids:
            if alive(pid):
                os.kill(pid, signal.SIGKILL)
            eventually(lambda: not alive(pid), budget_s=5.0)

    def sleeper(self, seconds=120):
        proc = subprocess.Popen(['/bin/sleep', str(seconds)])
        self.children.append(proc)
        return proc

    def listing(self, rows):
        (self.bin / 'launchctl.list').write_text(''.join('%s\t0\t%s\n' % (pid, label) for label, pid in rows))

    def config_file(self, cfg=None, name='testbed_status.json'):
        path = self.root / name
        path.write_text(json.dumps(cfg or CONFIG))
        return path

    def tracker(self, probe, hostname='RicksM4', clock=time.time, min_record_s=ts.MIN_RECORD_S, cfg=None):
        return ts.Tracker(cfg or CONFIG, probe, self.state, hostname, clock=clock, min_record_s=min_record_s)

    def serve(self, config, hostname, extra=(), program=PROGRAM):
        proc = subprocess.Popen(
            [SYSTEM_PYTHON, str(program), 'serve', '--config', str(config), '--state-dir', str(self.state),
             '--port', '0', '--bind', '127.0.0.1', '--hostname', hostname, '--sample-s', '0.2',
             '--launchctl', str(self.launchctl), *extra],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.children.append(proc)
        line = proc.stdout.readline()
        found = re.search(r'listening on port (\d+)', line)
        if not found:
            stop(proc)
            self.fail('the server did not start: %r' % line)
        return proc, 'http://127.0.0.1:%s' % found.group(1)


# ── LOGIC ─────────────────────────────────────────────────────────────────────

class LaunchdWordsTests(unittest.TestCase):
    def test_only_a_job_with_a_pid_is_running(self):
        text = ('PID\tStatus\tLabel\n-\t0\tcom.videoscan.sanitizer-thread\n79216\t0\tcom.videoscan.sanitizer-address\n'
                '-\t1\tcom.videoscan.m4run.20261228_175336_2047\n915\t0\tRick-Breen.VideoScan.Background\n'
                'not a row at all\n1\t0\tcom.apple.launchd\n\t0\tcom.videoscan.nopid\n')
        self.assertEqual(ts.parse_launchctl_list(text),
                         {'com.videoscan.sanitizer-address': 79216, 'Rick-Breen.VideoScan.Background': 915})

    def test_a_label_is_a_lane_by_exact_name_or_by_prefix(self):
        lane = ts.lane_for('com.videoscan.nightly-tests', CONFIG)
        self.assertEqual((lane['project'], lane['lane'], lane['key']), ('VideoScan', 'Nightly testbed', 'com.videoscan.nightly-tests'))
        a = ts.lane_for('com.videoscan.m4run.20261228_175336_2047', CONFIG)
        b = ts.lane_for('com.videoscan.m4run.20261230_170043_8973', CONFIG)
        self.assertEqual(a['lane'], 'Suite for a push')
        self.assertEqual(a['key'], b['key'], 'every run of the push suite is one lane, whatever its stamp')

    def test_an_exact_lane_does_not_swallow_a_longer_label(self):
        self.assertEqual(ts.lane_for('com.videoscan.nightly-tests-two', CONFIG)['lane'], 'nightly-tests-two')

    def test_ignored_jobs_and_other_peoples_jobs_are_not_lanes(self):
        for label in ('com.videoscan.m4watch', 'com.videoscan.testbed-status', 'Rick-Breen.VideoScan.Background',
                      'com.apple.Finder', 'com.videoscanx.thing', ''):
            self.assertIsNone(ts.lane_for(label, CONFIG), label)

    def test_a_lane_the_config_does_not_name_is_still_shown_by_its_own_name(self):
        lane = ts.lane_for('com.videoscan.brand-new-lane', CONFIG)
        self.assertEqual((lane['project'], lane['lane'], lane['typical_min']), ('VideoScan', 'brand-new-lane', None))

    def test_ps_start_times_parse_with_one_and_two_digit_days(self):
        os.environ['TZ'] = 'America/New_York'
        time.tzset()
        self.assertEqual(ts.parse_lstart('Tue Dec 29 17:28:59 2026\n'), 1798583339.0)
        self.assertEqual(ts.parse_lstart('Sat Dec  5 07:00:05 2026'), 1796472005.0)
        for junk in ('', 'ps: no such process', 'Dec 29 2026'):
            self.assertIsNone(ts.parse_lstart(junk))


class TypicalLengthTests(unittest.TestCase):
    def rows(self, key, spans):
        return [{'key': key, 'elapsed_s': s, 'ended': 1000 + i} for i, s in enumerate(spans)]

    def test_it_is_the_median_of_the_last_seven_runs_of_that_lane(self):
        history = self.rows('a', [9999, 9999, 100, 200, 300, 400, 500, 600, 700]) + self.rows('b', [5])
        self.assertEqual(ts.typical_for(history, 'a', 25, 'RicksM4'), (400, 'median of the last 7 runs here'))

    def test_one_run_is_said_to_be_one_run(self):
        self.assertEqual(ts.typical_for(self.rows('a', [4080]), 'a', 68, 'RicksM4'), (4080, 'the last run here'))

    def test_with_no_run_here_it_is_the_configs_figure_for_this_mac(self):
        per_mac = {'RicksM4': 68, 'RicksUltra': 42}
        self.assertEqual(ts.typical_for([], 'a', per_mac, 'ricksultra')[0], 42 * 60)
        self.assertEqual(ts.typical_for([], 'a', per_mac, 'RicksM4')[0], 68 * 60)
        self.assertEqual(ts.typical_for([], 'a', 25, 'anything'), (1500, 'a starting figure; no run seen here yet'))

    def test_with_nothing_to_go_on_there_is_no_figure(self):
        for fallback in (None, 0, -3, 'soon', {'RicksM4': 68}, True, float('nan')):
            self.assertEqual(ts.typical_for([], 'a', fallback, 'RicksUltra'), (None, ''), fallback)


class WordsTests(unittest.TestCase):
    def setUp(self):
        os.environ['TZ'] = 'America/New_York'
        time.tzset()

    def test_lengths_are_to_the_minute(self):
        self.assertEqual([ts.minutes(s) for s in (0, 29, 30, 89, 90, 3540, 3599, 3600, 7440, 86400)],
                         ['under a minute', 'under a minute', '1 min', '1 min', '2 min', '59 min', '1 h 00 min',
                          '1 h 00 min', '2 h 04 min', '24 h 00 min'])

    def test_time_left_and_the_expected_clock_time(self):
        now = 1798583339                      # Tue 29 Dec 2026 17:28:59 in New York
        row = {'elapsed_s': 37 * 60, 'typical_s': 68 * 60, 'typical_from': 'median of the last 7 runs here'}
        guess = ts.estimate(row, now)
        self.assertEqual(guess['words'], 'about 31 min left, expected about 17:59')
        self.assertEqual(guess['basis'], 'typical 1 h 08 min (median of the last 7 runs here)')
        self.assertFalse(guess['over'])

    def test_past_the_typical_length_it_says_longer_than_usual_and_names_no_time(self):
        guess = ts.estimate({'elapsed_s': 80 * 60, 'typical_s': 68 * 60, 'typical_from': 'the last run here'}, 1798583339)
        self.assertEqual(guess['words'], 'longer than usual by 12 min')
        self.assertTrue(guess['over'])
        self.assertIsNone(guess['finish'])

    def test_at_the_typical_length_it_is_finishing_about_now(self):
        guess = ts.estimate({'elapsed_s': 4070, 'typical_s': 4080, 'typical_from': 'x'}, 1798583339)
        self.assertEqual(guess['words'], 'finishing about now')

    def test_without_a_figure_it_says_there_is_no_estimate(self):
        for typical in (None, 0):
            guess = ts.estimate({'elapsed_s': 600, 'typical_s': typical}, 1798583339)
            self.assertIn('no estimate yet', guess['words'])
            self.assertIsNone(guess['finish'])

    def test_the_started_time_carries_its_day(self):
        self.assertEqual(ts.day_time(1798583339), 'Tue 29 Dec 17:28')


# ── TRUTH ─────────────────────────────────────────────────────────────────────

class WhatIsRunningIsReadFromTheMachineTests(Scene):
    def test_a_real_process_is_shown_with_its_real_pid_and_start_then_gone_when_it_ends(self):
        before = time.time()
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-tests', child.pid), ('com.videoscan.sanitizer-address', '-'),
                      ('com.apple.Finder', os.getpid())])
        tracker = self.tracker(ts.Probe(str(self.launchctl)))
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertIsNone(snapshot['error'])
        self.assertEqual([(r['lane'], r['pid']) for r in snapshot['running']], [('Nightly testbed', child.pid)])
        row = snapshot['running'][0]
        self.assertLessEqual(abs(row['started'] - before), 3, 'the start is the process start, read from ps')
        self.assertEqual(row['typical_s'], 68 * 60)
        stop(child)
        self.listing([('com.videoscan.nightly-tests', '-')])
        tracker.sample()
        self.assertEqual(tracker.snapshot()['running'], [])
        self.assertFalse(tracker.history_path.exists(), 'a run of a few seconds is not history')

    def test_a_pid_launchd_lists_that_no_longer_exists_is_not_shown(self):
        child = self.sleeper()
        pid = child.pid
        stop(child)
        self.listing([('com.videoscan.nightly-tests', pid)])
        tracker = self.tracker(ts.Probe(str(self.launchctl)))
        tracker.sample()
        self.assertEqual(tracker.snapshot()['running'], [])

    def test_when_launchd_cannot_be_read_it_says_cannot_tell_and_never_idle(self):
        (self.bin / 'launchctl.fail').write_text('')
        tracker = self.tracker(ts.Probe(str(self.launchctl)))
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertIn('could not be read', snapshot['error'])
        view = {'schema': 1, 'now': snapshot['now'],
                'hosts': [{'name': 'M4', 'hostname': 'RicksM4', 'me': True, 'snapshot': snapshot, 'why': ''}]}
        page = ts.render_html(view)
        self.assertIn('cannot tell', page)
        self.assertNotIn('Nothing is running', page)
        self.assertNotIn('idle', page.split('</style>')[1])
        self.assertEqual(ts.text_lines(view), ['M4: CANNOT TELL — `launchctl list` could not be read on this Mac'])

    def test_a_launchctl_that_is_not_there_is_also_cannot_tell(self):
        tracker = self.tracker(ts.Probe(str(self.root / 'no-such-launchctl')))
        tracker.sample()
        self.assertIn('could not be read', tracker.snapshot()['error'])


class RunsSeenToEndBecomeHistoryTests(Scene):
    def setUp(self):
        super().setUp()
        self.now = 1798583339.0
        self.probe = FakeProbe()

    def clock(self):
        return self.now

    def test_a_finished_run_is_recorded_and_becomes_the_next_estimate(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.videoscan.nightly-tests': 500}
        self.probe.born = {500: self.now}
        tracker.sample()
        self.assertEqual(tracker.snapshot()['running'][0]['typical_from'], 'a starting figure; no run seen here yet')
        self.now += 4080
        self.assertEqual(tracker.snapshot()['running'][0]['elapsed_s'], 4080)
        self.probe.listed = {}
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertEqual(snapshot['running'], [])
        self.assertEqual(snapshot['recent'], [{'project': 'VideoScan', 'lane': 'Nightly testbed', 'ended': int(self.now),
                                               'elapsed_s': 4080}])
        self.probe.listed = {'com.videoscan.nightly-tests': 900}
        self.probe.born = {900: self.now}
        tracker.sample()
        row = tracker.snapshot()['running'][0]
        self.assertEqual((row['typical_s'], row['typical_from']), (4080, 'the last run here'))

    def test_a_run_under_a_minute_is_never_history(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.videoscan.sanitizer-address': 500}
        self.probe.born = {500: self.now}
        tracker.sample()
        self.now += 59
        self.probe.listed = {}
        tracker.sample()
        self.assertFalse(tracker.history_path.exists())

    def test_a_new_pid_under_the_same_label_closes_the_old_run_and_opens_a_new_one(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.videoscan.nightly-coverage': 500}
        self.probe.born = {500: self.now}
        tracker.sample()
        self.now += 600
        self.probe.listed = {'com.videoscan.nightly-coverage': 777}
        self.probe.born = {777: self.now - 4}
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertEqual([(r['pid'], r['elapsed_s']) for r in snapshot['running']], [(777, 4)])
        self.assertEqual([r['elapsed_s'] for r in snapshot['recent']], [600])

    def test_an_unreadable_launchd_ends_no_run_and_the_run_is_whole_when_reading_returns(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.videoscan.nightly-tests': 500}
        self.probe.born = {500: self.now}
        tracker.sample()
        self.now += 300
        self.probe.listed = None
        tracker.sample()
        self.assertIsNotNone(tracker.snapshot()['error'])
        self.assertFalse(tracker.history_path.exists(), 'unknown is not ended')
        self.now += 300
        self.probe.listed = {'com.videoscan.nightly-tests': 500}
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertIsNone(snapshot['error'])
        self.assertEqual(snapshot['running'][0]['elapsed_s'], 600)

    def test_a_reader_that_has_stopped_is_said_so_not_shown_as_the_present(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {}
        tracker.sample()
        self.assertIsNone(tracker.snapshot()['error'])
        self.now += ts.STALE_S + 1
        self.assertIn('s old', tracker.snapshot()['error'])

    def test_two_lanes_at_once_are_both_shown_oldest_first(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.videoscan.m4run.20261230_170043_8973': 2, 'com.videoscan.nightly-tests': 3}
        self.probe.born = {2: self.now - 60, 3: self.now - 600}
        tracker.sample()
        self.assertEqual([r['lane'] for r in tracker.snapshot()['running']], ['Nightly testbed', 'Suite for a push'])


# ── ISOLATION ─────────────────────────────────────────────────────────────────

class PoisonedStateTests(Scene):
    def test_history_lines_that_are_not_runs_are_skipped(self):
        self.state.mkdir()
        good = {'key': 'k', 'project': 'P', 'lane': 'L', 'started': 1, 'ended': 100, 'elapsed_s': 99}
        (self.state / 'history.jsonl').write_bytes(
            b'\xff\xfe\x00 not json\n[]\n{"key": 5, "elapsed_s": 1, "ended": 2}\n{"key": "k", "elapsed_s": "long", "ended": 2}\n'
            b'{"key": "k", "elapsed_s": -4, "ended": 2}\n{"key": "k", "elapsed_s": 7}\n' + json.dumps(good).encode() + b'\n{"key": "k", "ela')
        self.assertEqual(ts.read_history(self.state / 'history.jsonl'), [good])

    def test_a_history_that_is_a_folder_or_missing_is_no_history(self):
        self.assertEqual(ts.read_history(self.state / 'history.jsonl'), [])
        (self.state / 'history.jsonl').mkdir(parents=True)
        self.assertEqual(ts.read_history(self.state / 'history.jsonl'), [])

    def test_a_state_folder_that_cannot_be_written_is_noted_and_nothing_stops(self):
        self.state.write_text('a file where the folder should be')
        probe = FakeProbe()
        now = [1000.0]
        tracker = self.tracker(probe, clock=lambda: now[0])
        probe.listed, probe.born = {'com.videoscan.nightly-tests': 5}, {5: 1000.0}
        tracker.sample()
        now[0] += 600
        probe.listed = {}
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertEqual(snapshot['running'], [])
        self.assertIn('history not written', snapshot['note'])

    def test_a_config_that_cannot_say_what_a_lane_is_is_refused(self):
        for text in ('', 'not json', '[]', '{"projects": []}', '{"projects": [{"name": "x"}], "hosts": []}',
                     '{"projects": [], "hosts": [{"name": "M4"}]}'):
            path = self.config_file()
            path.write_text(text)
            with self.assertRaises(ts.ConfigError, msg=text):
                ts.load_config(path)
        with self.assertRaises(ts.ConfigError):
            ts.load_config(self.root / 'missing.json')

    def test_the_shipped_config_loads_and_names_both_studios(self):
        cfg = ts.load_config(SCRIPTS / 'testbed_status.json')
        self.assertEqual([h['hostname'] for h in cfg['hosts']], ['RicksUltra', 'RicksM4'])
        self.assertEqual(ts.lane_for('com.videoscan.m4run.20261230_170043_8973', cfg)['lane'], 'Suite for a push')
        self.assertIsNone(ts.lane_for('com.videoscan.testbed-status', cfg), 'the page does not list itself')
        self.assertIsNone(ts.lane_for('com.videoscan.m4watch', cfg), 'the 5-minute poll is not a run')


class AnotherMacsAnswerIsNotTrustedTests(unittest.TestCase):
    def test_what_is_not_a_snapshot_is_none(self):
        for junk in (None, [], 'idle', 7, {}, {'running': 'no'}, {'running': None}):
            self.assertIsNone(ts.clean_snapshot(junk), junk)

    def test_rows_are_bounded_typed_and_cut_to_length(self):
        row = {'project': 'P' * 500, 'lane': 'L' * 500, 'label': 7, 'pid': 'x', 'started': 100, 'elapsed_s': 60.9,
               'typical_s': float('inf'), 'typical_from': None, 'extra': {'deep': [1] * 1000}}
        bad = [{'lane': '', 'started': 1, 'elapsed_s': 1}, {'lane': 'x', 'started': 'now', 'elapsed_s': 1},
               {'lane': 'x', 'started': 1, 'elapsed_s': -1}, {'lane': 'x', 'started': True, 'elapsed_s': 1}, 'row', None]
        cleaned = ts.clean_snapshot({'host': 'H' * 500, 'now': 5, 'error': 9, 'running': bad + [row] * 100,
                                     'recent': [{'lane': 'x', 'ended': 1, 'elapsed_s': 2}] * 100 + ['junk']})
        self.assertEqual(len(cleaned['running']), ts.MAX_ROWS - len(bad))
        first = cleaned['running'][0]
        self.assertEqual(first, {'project': 'P' * ts.MAX_TEXT, 'lane': 'L' * ts.MAX_TEXT, 'label': '', 'pid': None,
                                 'started': 100, 'elapsed_s': 60, 'typical_s': None, 'typical_from': ''})
        self.assertEqual(len(cleaned['recent']), ts.RECENT)
        self.assertEqual(len(cleaned['host']), ts.MAX_TEXT)
        self.assertIsNone(cleaned['error'])

    def test_markup_in_another_macs_words_is_shown_as_text(self):
        evil = '<script>alert(1)</script><img src=x onerror=alert(2)>'
        snapshot = ts.clean_snapshot({'host': evil, 'now': 1000, 'error': None, 'note': evil,
                                      'running': [{'project': evil, 'lane': evil, 'label': evil, 'pid': 1, 'started': 900,
                                                   'elapsed_s': 100, 'typical_s': 50, 'typical_from': evil}],
                                      'recent': [{'project': evil, 'lane': evil, 'ended': 800, 'elapsed_s': 60}]})
        view = {'schema': 1, 'now': 1000, 'hosts': [
            {'name': evil, 'hostname': 'x', 'me': False, 'snapshot': snapshot, 'why': ''},
            {'name': 'Off', 'hostname': 'y', 'me': False, 'snapshot': None, 'why': evil},
            {'name': 'Err', 'hostname': 'z', 'me': False, 'snapshot': dict(snapshot, error=evil), 'why': ''}]}
        page = ts.render_html(view)
        self.assertNotIn('<script', page)
        self.assertNotIn('<img', page)
        self.assertIn('&lt;script&gt;alert(1)&lt;/script&gt;', page)


class _Canned(http.server.BaseHTTPRequestHandler):
    body = b''

    def do_GET(self):  # noqa: N802
        self.send_response(200)
        self.send_header('Content-Length', str(len(self.body)))
        self.end_headers()
        self.wfile.write(self.body)

    def log_message(self, *args):
        pass


class AskingAnotherMacTests(unittest.TestCase):
    def canned(self, body):
        handler = type('Handler', (_Canned,), {'body': body})
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return 'http://127.0.0.1:%d' % server.server_address[1]

    def test_a_good_answer_is_read(self):
        good = {'schema': 1, 'host': 'RicksM4', 'now': 1000, 'error': None, 'note': '', 'recent': [],
                'running': [{'project': 'VideoScan', 'lane': 'Nightly testbed', 'label': 'com.videoscan.nightly-tests',
                             'pid': 5, 'started': 900, 'elapsed_s': 100, 'typical_s': 4080, 'typical_from': 'the last run here'}]}
        self.assertEqual(ts.fetch_snapshot(self.canned(json.dumps(good).encode())), good)

    def test_junk_too_much_and_silence_are_all_no_answer(self):
        self.assertIsNone(ts.fetch_snapshot(self.canned(b'<html>router login</html>')))
        self.assertIsNone(ts.fetch_snapshot(self.canned(b'[1, 2, 3]')))
        huge = json.dumps({'running': [], 'pad': 'x' * (ts.MAX_BODY + 10)}).encode()
        self.assertIsNone(ts.fetch_snapshot(self.canned(huge)))
        self.assertIsNone(ts.fetch_snapshot('http://127.0.0.1:%d' % free_port(), timeout=1.0))


class TheFleetViewTests(Scene):
    def fleet(self, fetch, now):
        probe = FakeProbe()
        probe.listed = {}
        cfg = dict(CONFIG, hosts=[{'name': 'M5 Ultra', 'hostname': 'RicksUltra', 'urls': []},
                                  {'name': 'M4', 'hostname': 'RicksM4', 'urls': ['http://first', 'http://second']}])
        tracker = self.tracker(probe, hostname='ricksultra', clock=lambda: now[0], cfg=cfg)
        tracker.sample()
        return ts.Fleet(cfg, tracker, fetch=fetch, clock=lambda: now[0])

    def test_a_mac_that_has_not_answered_is_not_reachable_and_this_mac_is_read_directly(self):
        asked = []
        fleet = self.fleet(lambda url: asked.append(url), [1000.0])
        fleet.poll_peers()
        view = fleet.view()
        self.assertEqual(asked, ['http://first', 'http://second'], 'every address of the other Mac is tried, in order')
        self.assertEqual([(h['name'], h['me'], h['snapshot'] is None) for h in view['hosts']],
                         [('M5 Ultra', True, False), ('M4', False, True)])
        self.assertIn('not reachable', view['hosts'][1]['why'])
        self.assertEqual(ts.text_lines(view)[1], 'M4: not reachable: off, asleep, or the status page is not installed there')

    def test_an_answer_ticks_on_between_asks_and_is_dropped_when_it_is_stale(self):
        now = [1000.0]
        answer = ts.clean_snapshot({'host': 'RicksM4', 'now': 1000, 'recent': [], 'running': [
            {'project': 'VideoScan', 'lane': 'Suite for a push', 'started': 400, 'elapsed_s': 600, 'typical_s': 1500}]})
        asked = []

        def fetch(url):
            asked.append(url)
            return answer if url == 'http://first' else None

        fleet = self.fleet(fetch, now)
        fleet.poll_peers()
        self.assertEqual(asked, ['http://first'], 'the first address that answers is enough')
        now[0] += 20
        self.assertEqual(fleet.view()['hosts'][1]['snapshot']['running'][0]['elapsed_s'], 620)
        self.assertEqual(answer['running'][0]['elapsed_s'], 600, 'the kept answer is not changed by showing it')
        now[0] += ts.STALE_S
        self.assertIsNone(fleet.view()['hosts'][1]['snapshot'])

    def test_a_mac_the_config_does_not_name_still_shows_itself(self):
        probe = FakeProbe()
        probe.listed = {}
        tracker = self.tracker(probe, hostname='SomeLaptop')
        tracker.sample()
        view = ts.Fleet(CONFIG, tracker, fetch=lambda url: None).view()
        self.assertEqual([(h['name'], h['me']) for h in view['hosts']],
                         [('SomeLaptop', True), ('M5 Ultra', False), ('M4', False)])


class ThePageTests(unittest.TestCase):
    def setUp(self):
        os.environ['TZ'] = 'America/New_York'
        time.tzset()

    def view(self, running, recent=()):
        snapshot = {'schema': 1, 'host': 'RicksM4', 'now': 1798583339, 'error': None, 'note': '',
                    'running': list(running), 'recent': list(recent)}
        return {'schema': 1, 'now': 1798583339, 'hosts': [
            {'name': 'M4', 'hostname': 'RicksM4', 'me': True, 'snapshot': snapshot, 'why': ''}]}

    def test_a_running_testbed_reads_the_way_rick_asked(self):
        row = {'project': 'VideoScan', 'lane': 'Nightly testbed', 'label': 'com.videoscan.nightly-tests', 'pid': 5,
               'started': 1798583339 - 37 * 60, 'elapsed_s': 37 * 60, 'typical_s': 68 * 60,
               'typical_from': 'median of the last 7 runs here'}
        page = ts.render_html(self.view([row]))
        for words in ('VideoScan · Nightly testbed', 'Tue 29 Dec 16:51', '37 min', 'about 31 min left, expected about 17:59',
                      'typical 1 h 08 min (median of the last 7 runs here)', 'Leave this Mac running',
                      '<progress max="4080" value="2220">', '<meta http-equiv="refresh" content="20">',
                      '<title>▶ M4: Nightly testbed, about 31 min left, expected about 17:59</title>'):
            self.assertIn(words, page)
        self.assertEqual(ts.text_lines(self.view([row])), [
            'M4: RUNNING VideoScan · Nightly testbed — started Tue 29 Dec 16:51, running for 37 min, '
            'about 31 min left, expected about 17:59 [typical 1 h 08 min (median of the last 7 runs here)]'])

    def test_an_idle_mac_says_so_and_names_the_last_run(self):
        recent = [{'project': 'VideoScan', 'lane': 'Thread sanitizer', 'ended': 1798583339 - 3600, 'elapsed_s': 8526}]
        page = ts.render_html(self.view([], recent))
        for words in ('Nothing is running.', 'Last finished: VideoScan · Thread sanitizer, Tue 29 Dec 16:28, took 2 h 22 min.',
                      '<title>Testbeds: idle</title>'):
            self.assertIn(words, page)
        self.assertNotIn('Leave this Mac running', page)
        self.assertNotIn('<progress', page)
        self.assertEqual(ts.text_lines(self.view([], recent)),
                         ['M4: idle (last finished: VideoScan · Thread sanitizer, Tue 29 Dec 16:28, took 2 h 22 min)'])

    def test_a_run_past_its_typical_length_shows_a_full_bar_and_no_clock_time(self):
        row = {'project': 'VideoScan', 'lane': 'Coverage', 'label': 'x', 'pid': 5, 'started': 1, 'elapsed_s': 5000,
               'typical_s': 4000, 'typical_from': 'the last run here'}
        page = ts.render_html(self.view([row]))
        self.assertIn('longer than usual by 17 min', page)
        self.assertIn('<progress max="4000" value="4000">', page)
        self.assertNotIn('expected about', page)

    def test_a_lane_with_no_figure_shows_no_bar_and_says_why(self):
        row = {'project': 'VideoScan', 'lane': 'Coverage', 'label': 'com.videoscan.nightly-coverage', 'pid': 5,
               'started': 1, 'elapsed_s': 600, 'typical_s': None, 'typical_from': ''}
        page = ts.render_html(self.view([row]))
        self.assertIn('no estimate yet', page)
        self.assertNotIn('<progress', page)


# ── SCALE ─────────────────────────────────────────────────────────────────────

class HistoryAtScaleTests(Scene):
    def test_two_hundred_thousand_runs_are_read_from_the_end_only(self):
        self.state.mkdir()
        path = self.state / 'history.jsonl'
        line = '{"key": "old", "project": "VideoScan", "lane": "Nightly testbed", "started": 1, "ended": 2, "elapsed_s": 9999}\n'
        with open(path, 'w') as f:
            for _ in range(200):
                f.write(line * 1000)
            for i in range(7):
                f.write(json.dumps({'key': 'k', 'project': 'P', 'lane': 'L', 'started': 1, 'ended': 10 + i,
                                    'elapsed_s': 100 * (i + 1)}) + '\n')
        self.assertGreater(path.stat().st_size, 20 * 1024 * 1024)
        rows = ts.read_history(path)
        self.assertLessEqual(len(rows), ts.TAIL_BYTES // len(line) + 8, 'only the tail was read')
        self.assertEqual(rows[-1]['elapsed_s'], 700)
        self.assertEqual(ts.typical_for(rows, 'k', None, 'x'), (400, 'median of the last 7 runs here'))

    def test_a_tail_that_starts_inside_a_line_loses_that_line_only(self):
        self.state.mkdir()
        path = self.state / 'history.jsonl'
        rows = [{'key': 'k', 'project': 'P', 'lane': 'L', 'started': 1, 'ended': i, 'elapsed_s': 60 + i} for i in range(50)]
        path.write_text(''.join(json.dumps(r) + '\n' for r in rows))
        size = len(json.dumps(rows[-1])) + 1
        got = ts.read_history(path, tail_bytes=size * 3 + 5)
        self.assertEqual(got, rows[-3:])


# ── END TO END ────────────────────────────────────────────────────────────────

class OverHttpAsLaunchdRunsItTests(Scene):
    def test_the_three_paths_answer_and_nothing_else_does(self):
        child = self.sleeper()
        self.listing([('com.videoscan.sanitizer-thread', child.pid)])
        _, base = self.serve(self.config_file(), 'RicksM4')
        status, headers, body = get(base + '/status.json')
        self.assertEqual(status, 200)
        snapshot = json.loads(body)
        self.assertEqual([(r['lane'], r['pid']) for r in snapshot['running']], [('sanitizer-thread', child.pid)])
        self.assertEqual(headers['Cache-Control'], 'no-store')
        status, headers, page = get(base + '/')
        self.assertEqual(status, 200)
        self.assertIn('VideoScan · sanitizer-thread', page)
        self.assertIn('no estimate yet', page)
        self.assertIn("default-src 'none'", headers['Content-Security-Policy'])
        self.assertEqual(headers['X-Content-Type-Options'], 'nosniff')
        self.assertNotIn('Python', headers.get('Server', ''))
        status, _, body = get(base + '/all.json')
        self.assertEqual([h['name'] for h in json.loads(body)['hosts']], ['M5 Ultra', 'M4'])
        for path in ('/status', '/etc/passwd', '/../testbed_status.json', '/status.json/x', '/index.html'):
            self.assertEqual(get(base + path)[0], 404, path)
        self.assertEqual(get(base + '/', method='POST')[0], 501)
        self.assertEqual(get(base + '/?anything=1')[0], 200)

    def test_the_page_follows_the_machine_a_lane_appears_and_goes(self):
        self.listing([])
        _, base = self.serve(self.config_file(), 'RicksM4')
        self.assertEqual(json.loads(get(base + '/status.json')[2])['running'], [])
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-tests', child.pid)])
        self.assertTrue(eventually(lambda: json.loads(get(base + '/status.json')[2])['running']))
        self.assertIn('Nightly testbed', get(base + '/')[2])
        stop(child)
        self.listing([])
        self.assertTrue(eventually(lambda: not json.loads(get(base + '/status.json')[2])['running']))
        self.assertIn('Nothing is running.', get(base + '/')[2])

    def test_this_macs_page_shows_the_other_macs_lane(self):
        child = self.sleeper()
        self.listing([('com.videoscan.m4run.20261230_170043_8973', child.pid)])
        _, m4 = self.serve(self.config_file(), 'RicksM4')
        other = Scene('setUp')
        other.setUp()
        self.addCleanup(other.doCleanups)
        cfg = dict(CONFIG, hosts=[{'name': 'M5 Ultra', 'hostname': 'RicksUltra', 'urls': []},
                                  {'name': 'M4', 'hostname': 'RicksM4', 'urls': ['http://127.0.0.1:1', m4]}])
        other.listing([])
        _, ultra = other.serve(other.config_file(cfg), 'RicksUltra')

        def m4_shown():
            hosts = json.loads(get(ultra + '/all.json')[2])['hosts']
            return hosts[1]['snapshot'] and hosts[1]['snapshot']['running']

        rows = eventually(m4_shown)
        self.assertTrue(rows, 'the Ultra never showed the M4')
        self.assertEqual((rows[0]['lane'], rows[0]['pid'], rows[0]['typical_s']), ('Suite for a push', child.pid, 1500))
        page = get(ultra + '/')[2]
        self.assertIn('VideoScan · Suite for a push', page)
        self.assertIn('Nothing is running.', page, 'the Ultra itself is idle')

    def test_it_restarts_itself_when_the_program_or_config_changes_on_disk(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        shutil.copy(PROGRAM, scripts / 'testbed_status.py')
        config = self.config_file(name='scripts-config.json')
        self.listing([])
        proc, base = self.serve(config, 'RicksM4', program=scripts / 'testbed_status.py')
        self.assertEqual(get(base + '/status.json')[0], 200)
        time.sleep(0.6)
        self.assertIsNone(proc.poll(), 'it must not restart when nothing changed')
        later = time.time() + 5
        os.utime(config, (later, later))
        self.assertEqual(proc.wait(timeout=15), 0, 'exit 0: KeepAlive brings it back with the new files')
        self.assertIn('restarting', proc.stdout.read())

    def test_a_missing_config_is_exit_2_and_a_taken_port_is_exit_1(self):
        done = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'serve', '--config', str(self.root / 'none.json')],
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 2, done.stderr)
        self.assertIn('none.json', done.stderr)
        self.listing([])
        _, base = self.serve(self.config_file(), 'RicksM4')
        port = base.rsplit(':', 1)[1]
        done = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'serve', '--config', str(self.config_file()), '--bind', '127.0.0.1',
                               '--state-dir', str(self.state), '--port', port, '--launchctl', str(self.launchctl)],
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 1, done.stderr)

    def test_show_prints_one_line_per_mac(self):
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-tests', child.pid)])
        done = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'show', '--config', str(self.config_file()), '--hostname', 'RicksM4',
                               '--state-dir', str(self.state), '--launchctl', str(self.launchctl)],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(len(lines), 2, done.stdout)
        self.assertTrue(lines[0].startswith('M5 Ultra: not reachable'), lines[0])
        self.assertTrue(lines[1].startswith('M4: RUNNING VideoScan · Nightly testbed — started '), lines[1])


class TheInstallerTests(Scene):
    def setUp(self):
        super().setUp()
        self.home = self.root / 'home'
        self.home.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), PATH='%s:/usr/bin:/bin:/usr/sbin:/sbin' % self.bin)
        self.plist = self.home / 'Library' / 'LaunchAgents' / 'com.videoscan.testbed-status.plist'
        self.port = free_port()

    def run_installer(self, *args):
        return subprocess.run(['/bin/bash', str(INSTALLER), *args], env=self.env, capture_output=True, text=True, timeout=120)

    def calls(self):
        try:
            return (self.bin / 'launchctl.calls').read_text().splitlines()
        except OSError:
            return []

    def answering(self):
        try:
            return get('http://127.0.0.1:%d/status.json' % self.port, timeout=2.0)[0] == 200
        except OSError:
            return False

    def test_plan_says_what_it_would_do_and_changes_nothing(self):
        done = self.run_installer('plan', '--port', str(self.port))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(str(self.plist), done.stdout)
        self.assertIn('serve --port %d' % self.port, done.stdout)
        self.assertFalse(self.plist.exists())
        self.assertEqual(self.calls(), [])
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), [])

    def test_plan_reads_the_port_from_the_config_when_none_is_given(self):
        done = self.run_installer('plan')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('serve --port 8791', done.stdout)

    def test_bad_usage_is_refused_and_changes_nothing(self):
        for args in ((), ('bogus',), ('install', '--port'), ('install', '--port', 'eighty'), ('install', 'extra'),
                     ('install', '--wait', 'soon'), ('install', '--wait')):
            done = self.run_installer(*args)
            self.assertEqual(done.returncode, 2, args)
        self.assertFalse(self.plist.exists())
        self.assertEqual(self.calls(), [])

    def test_install_reinstall_and_uninstall(self):
        done = self.run_installer('install', '--port', str(self.port))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn('answering on port %d' % self.port, done.stdout)
        with open(self.plist, 'rb') as f:
            job = plistlib.load(f)
        self.assertEqual(job['Label'], 'com.videoscan.testbed-status')
        self.assertEqual(job['ProgramArguments'], ['/usr/bin/python3', str(PROGRAM), 'serve', '--port', str(self.port)])
        self.assertIs(job['KeepAlive'], True)
        self.assertIs(job['RunAtLoad'], True)
        self.assertEqual(job['EnvironmentVariables']['HOME'], str(self.home))
        self.assertTrue(self.answering())
        first = (self.bin / 'launchctl.pids').read_text().split()

        done = self.run_installer('install', '--port', str(self.port))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        second = (self.bin / 'launchctl.pids').read_text().split()
        self.assertNotEqual(first, second, 'a reinstall replaces the running agent')
        self.assertFalse(alive(int(first[0])))
        self.assertTrue(self.answering())
        uid = os.getuid()
        self.assertEqual([c.split()[0] for c in self.calls()], ['bootout', 'bootstrap', 'bootout', 'bootstrap'])
        self.assertEqual(self.calls()[1], 'bootstrap gui/%d %s' % (uid, self.plist))
        self.assertEqual(self.calls()[2], 'bootout gui/%d/com.videoscan.testbed-status' % uid)

        done = self.run_installer('uninstall')
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(self.plist.exists())
        self.assertFalse(alive(int(second[0])))
        self.assertFalse(self.answering())

    def test_an_agent_that_never_answers_is_reported_as_a_failure(self):
        (self.bin / 'launchctl').write_text('#!/bin/sh\nexit 0\n')        # "starts" nothing
        done = self.run_installer('install', '--port', str(self.port), '--wait', '2')
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('nothing answers on port %d' % self.port, done.stderr)


if __name__ == '__main__':
    unittest.main()
