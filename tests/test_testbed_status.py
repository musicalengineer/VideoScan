"""scripts/testbed_status.py + scripts/testbed_status_install.sh — what is running on
each test Mac, since when, and about how long it has left (#580).

The page shows facts, so these tests pin where each one comes from:

  * LOGIC   launchd's list → lanes (exact, prefix, ignored, unnamed, not ours, the
            kind of an m4_run.sh run from its arguments); the typical length (median
            of the last runs here, the config's figure, none); the words (minutes,
            time left, "longer than usual", no estimate); the ONE function that says
            running / idle / cannot tell / not reachable, and the tab title built on it.
  * TRUTH   a real process listed by a stand-in launchctl is shown with its real pid,
            start and kind; when it is gone it is gone from the page; a pid launchd
            lists that no longer exists is not shown; when launchctl or ps cannot be
            asked the page says "cannot tell", never "idle"; a reading that did not
            complete is never shown as fresh; another Mac's answer is aged, dropped
            when stale, and taken only from the Mac it claims to be.
  * ISOLATION  poisoned and absurd history, a state folder that cannot be written,
            another Mac that answers junk, too much, or markup; configs that do not
            say what a lane is; silent and vanishing clients.
  * SCALE   a history of 200,000 runs is read from its end only.
  * END TO END  the program as launchd runs it (/usr/bin/python3), over HTTP: the
            three paths, nothing else, another Mac's lanes on this Mac's page, the
            restart when the program or config changes on disk and the refusal to
            restart into something that does not load; and the installer in a fake
            HOME with a stand-in launchctl that really starts what the plist names.

Review rounds 1 and 2 (reviewer agent, 2026-12-30) are folded in: their probes are the
tests marked (review) and (review 2). Two things about this file itself came out of
round 2: a test must pass in a process with 256 open files (what launchd gives the
nightly), and must not wait a fixed time for another thread or process to get somewhere.
"""
import http.server
import json
import os
import pathlib
import plistlib
import re
import resource
import select
import shutil
import signal
import socket
import struct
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
AGENT = 'com.videoscan.testbed-status'
NOW = 1798583339                              # Tue 29 Dec 2026 17:28:59 in New York

# A launchctl that answers `list` from a file beside it plus the jobs it started,
# really starts what a plist names on `bootstrap`, and stops it on `bootout`. What it
# starts finds THIS launchctl first on its PATH, so nothing here asks the real launchd.
# Files beside it change its behaviour: launchctl.fail (list exits 1), bootout.refuse,
# bootout.late (returns at once; the agent goes two seconds later, as launchd's can),
# bootstrap.fail-once, bootstrap.fail.
STANDIN_LAUNCHCTL = r'''#!/usr/bin/python3
import os, plistlib, signal, subprocess, sys, time
here = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
with open(os.path.join(here, "launchctl.calls"), "a") as f:
    f.write(" ".join(args) + "\n")
pids_path = os.path.join(here, "launchctl.pids")

def there(name):
    return os.path.exists(os.path.join(here, name))

def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True

def started():
    try:
        rows = [line.split(None, 1) for line in open(pids_path).read().splitlines() if line.strip()]
    except OSError:
        return []
    return [(int(pid), label) for pid, label in rows]

if args[:1] == ["list"]:
    if there("launchctl.fail"):
        sys.exit(1)
    try:
        sys.stdout.write(open(os.path.join(here, "launchctl.list")).read())
    except OSError:
        pass
    for pid, label in started():
        if alive(pid):
            sys.stdout.write("%d\t0\t%s\n" % (pid, label))
elif args[:1] == ["bootstrap"]:
    if there("bootstrap.fail") or (there("bootstrap.fail-once") and not there("bootstrap.failed")):
        open(os.path.join(here, "bootstrap.failed"), "w").close()
        sys.stderr.write("Bootstrap failed: 5: Input/output error\n")
        sys.exit(5)
    with open(args[2], "rb") as f:
        job = plistlib.load(f)
    env = dict(os.environ, **job.get("EnvironmentVariables", {}))
    env["PATH"] = here + ":" + env.get("PATH", "")
    out = open(job.get("StandardOutPath", os.devnull), "ab")
    proc = subprocess.Popen(job["ProgramArguments"], stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                            start_new_session=True, env=env)
    with open(pids_path, "a") as f:
        f.write("%d %s\n" % (proc.pid, job["Label"]))
elif args[:1] == ["bootout"]:
    if there("bootout.refuse"):
        sys.stderr.write("Boot-out failed: 5: Input/output error\n")
        sys.exit(5)
    label = args[1].rsplit("/", 1)[-1]
    mine = [(pid, l) for pid, l in started() if l == label and alive(pid)]
    if not mine:
        sys.exit(3)
    if there("bootout.late"):
        subprocess.Popen([sys.executable, "-c", "import os, signal, sys, time\ntime.sleep(2)\n"
                          "for p in sys.argv[1:]:\n    os.kill(int(p), signal.SIGTERM)\n"] + [str(pid) for pid, _ in mine],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        sys.exit(0)
    for pid, _ in mine:
        os.kill(pid, signal.SIGTERM)
        for _ in range(100):
            if not alive(pid):
                break
            time.sleep(0.05)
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
            {"label": "com.videoscan.m4run.", "prefix": True, "name": "M4 run (m4_run.sh)", "variant_after": "__host",
             "variants": {"suite": {"name": "Suite for a push", "typical_min": 25}, "corpus": {"name": "Corpus lane (m4_run.sh)"}}},
            {"label": "com.videoscan.nightly-coverage", "name": "Coverage"},
        ]}],
}
SUITE = '/bin/bash /Users/x/m4run/bin/20261230_170043_8973/m4_run.sh __host suite 6953f7109 20261230_170043_8973 --host m4local'


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def group_gone(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:                   # macOS: only processes already dead and not yet reaped are left
        return True
    return False


def stop_group(pgid, budget_s=10.0):
    """End every process of a group a test started and wait until none is left. A
    server asks launchctl every fraction of a second; that child outlives a server
    stopped mid-question and, a moment later, writes into the scratch folder (the
    stand-in keeps a file there) while the folder is being removed (review 2: 2 red
    in 18 runs; the same shape as test_m4_host on 12/28)."""
    try:
        os.killpg(pgid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    eventually(lambda: group_gone(pgid), budget_s=budget_s, step_s=0.02)


def stop(proc, budget_s=10.0, whole_group=False):
    """End a child this test started and reap it; SIGKILL if it will not go."""
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=budget_s)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    if whole_group:
        stop_group(proc.pid)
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


def title_of(page):
    return re.search(r'<title>(.*?)</title>', page, re.S).group(1)


def snapshot_of(running=(), recent=(), error=None, note='', host='RicksM4'):
    return {'schema': 1, 'host': host, 'now': NOW, 'error': error, 'note': note, 'running': list(running),
            'recent': list(recent)}


def host_entry(name, snapshot, why='', me=False, age_s=0):
    return {'name': name, 'hostname': name, 'me': me, 'snapshot': snapshot, 'why': why, 'age_s': age_s}


def view_of(*hosts):
    return {'schema': 1, 'now': NOW, 'hosts': list(hosts)}


UNREACHABLE = 'not reachable: off, asleep, or the status page is not installed there'
TESTBED_ROW = {'project': 'VideoScan', 'lane': 'Nightly testbed', 'label': 'com.videoscan.nightly-tests', 'pid': 5,
               'started': NOW - 37 * 60, 'elapsed_s': 37 * 60, 'typical_s': 68 * 60,
               'typical_from': 'median of the last 7 runs here'}


class FakeProbe:
    """launchd and ps as dicts. `listed` None = launchd cannot be read; a pid in
    `unknown` = ps could not say; `broken` = an exception nobody expected."""

    def __init__(self):
        self.listed, self.born, self.commands, self.unknown, self.broken = {}, {}, {}, set(), None
        self.asked = []

    def jobs(self):
        if self.broken is not None:
            raise self.broken
        if self.listed is None:
            raise ts.ProbeError('`launchctl list` could not be read on this Mac (exit 1)')
        return dict(self.listed)

    def process(self, pid):
        self.asked.append(pid)
        if pid in self.unknown:
            raise ts.ProbeError('`ps` could not say when pid %d started on this Mac (exit 1)' % pid)
        return (self.born[pid], self.commands.get(pid, '')) if pid in self.born else None


class NewYork(unittest.TestCase):
    """Expected clock times are New York's; the process's zone is put back afterwards."""

    def setUp(self):
        super().setUp()
        before = os.environ.get('TZ')

        def restore():
            if before is None:
                os.environ.pop('TZ', None)
            else:
                os.environ['TZ'] = before
            time.tzset()

        self.addCleanup(restore)
        os.environ['TZ'] = 'America/New_York'
        time.tzset()


class Scene(unittest.TestCase):
    """A scratch folder, a stand-in launchctl in it, and every child stopped before
    the folder is removed (the order test_m4_host learned the hard way, 12/28)."""

    def setUp(self):
        super().setUp()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name).resolve()
        self.children = []
        self.groups = []                                                    # children that lead a process group of their own
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(self.stop_children)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.launchctl = self.bin / 'launchctl'
        self.launchctl.write_text(STANDIN_LAUNCHCTL)
        self.launchctl.chmod(0o755)
        self.state = self.root / 'state'

    def started_by_launchctl(self):
        try:
            return [int(line.split()[0]) for line in (self.bin / 'launchctl.pids').read_text().splitlines() if line.strip()]
        except OSError:
            return []

    def stop_children(self):
        for proc in self.children:
            stop(proc, whole_group=proc in self.groups)
        for pid in self.started_by_launchctl():                             # each is the leader of its own group
            stop_group(pid)

    def sleeper(self, seconds=120, argv=None):
        proc = subprocess.Popen(argv or ['/bin/sleep', str(seconds)])
        self.children.append(proc)
        return proc

    def listing(self, rows):
        (self.bin / 'launchctl.list').write_text(''.join('%s\t0\t%s\n' % (pid, label) for label, pid in rows))

    def script(self, name, text):
        path = self.bin / name
        path.write_text(text)
        path.chmod(0o755)
        return path

    def config_file(self, cfg=None, name='testbed_status.json'):
        path = self.root / name
        path.write_text(json.dumps(cfg or CONFIG))
        return path

    def tracker(self, probe, hostname='RicksM4', clock=time.time, min_record_s=ts.MIN_RECORD_S, cfg=None):
        return ts.Tracker(cfg or CONFIG, probe, self.state, hostname, clock=clock, min_record_s=min_record_s)

    def serve(self, config, hostname, extra=(), program=PROGRAM, launchctl=None, limit_files=None, wait_s=30.0):
        proc = subprocess.Popen(
            [SYSTEM_PYTHON, str(program), 'serve', '--config', str(config), '--state-dir', str(self.state),
             '--port', '0', '--bind', '127.0.0.1', '--hostname', hostname, '--sample-s', '0.2',
             '--launchctl', str(launchctl or self.launchctl), *extra],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
            preexec_fn=(lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (limit_files, limit_files))) if limit_files else None)
        self.children.append(proc)
        self.groups.append(proc)
        ready, _, _ = select.select([proc.stdout], [], [], wait_s)
        line = proc.stdout.readline() if ready else ''
        found = re.search(r'listening on port (\d+)', line)
        if not found:
            proc.kill()
            self.fail('the server did not start within %.0f s: %r %r' % (wait_s, line, proc.stderr.read()[-400:]))
        return proc, 'http://127.0.0.1:%s' % found.group(1)


# ── LOGIC ─────────────────────────────────────────────────────────────────────

class LaunchdWordsTests(unittest.TestCase):
    def test_only_a_job_with_a_pid_is_running(self):
        text = ('PID\tStatus\tLabel\n-\t0\tcom.videoscan.sanitizer-thread\n79216\t0\tcom.videoscan.sanitizer-address\n'
                '-\t1\tcom.videoscan.m4run.20261228_175336_2047\n915\t0\tRick-Breen.VideoScan.Background\n'
                'not a row at all\n1\t0\tcom.apple.launchd\n\t0\tcom.videoscan.nopid\n')
        self.assertEqual(ts.parse_launchctl_list(text),
                         {'com.videoscan.sanitizer-address': 79216, 'Rick-Breen.VideoScan.Background': 915})

    def test_a_label_is_a_lane_by_exact_name(self):
        lane = ts.lane_for('com.videoscan.nightly-tests', CONFIG)
        self.assertEqual((lane['project'], lane['lane'], lane['key']), ('VideoScan', 'Nightly testbed', 'com.videoscan.nightly-tests'))

    def test_an_exact_lane_does_not_swallow_a_longer_label(self):
        self.assertEqual(ts.lane_for('com.videoscan.nightly-tests-two', CONFIG)['lane'], 'nightly-tests-two')

    def test_ignored_jobs_and_other_peoples_jobs_are_not_lanes(self):
        for label in ('com.videoscan.m4watch', 'com.videoscan.testbed-status', 'Rick-Breen.VideoScan.Background',
                      'com.apple.Finder', 'com.videoscanx.thing', ''):
            self.assertIsNone(ts.lane_for(label, CONFIG), label)

    def test_a_lane_the_config_does_not_name_is_still_shown_by_its_own_name(self):
        lane = ts.lane_for('com.videoscan.brand-new-lane', CONFIG)
        self.assertEqual((lane['project'], lane['lane'], lane['typical_min']), ('VideoScan', 'brand-new-lane', None))

    def test_the_kind_of_an_m4_run_is_read_from_its_arguments_and_each_kind_is_its_own_lane(self):
        suite_a = ts.lane_for('com.videoscan.m4run.20261228_175336_2047', CONFIG, SUITE)
        suite_b = ts.lane_for('com.videoscan.m4run.20261230_170043_8973', CONFIG, SUITE)
        corpus = ts.lane_for('com.videoscan.m4run.20261230_170043_8973', CONFIG, SUITE.replace('__host suite', '__host corpus'))
        self.assertEqual((suite_a['lane'], suite_a['typical_min']), ('Suite for a push', 25))
        self.assertEqual(suite_a['key'], suite_b['key'], 'every push suite is one lane, whatever its stamp')
        self.assertEqual((corpus['lane'], corpus['typical_min']), ('Corpus lane (m4_run.sh)', None))
        self.assertNotEqual(corpus['key'], suite_a['key'], 'a corpus run must not feed the suite estimate')

    def test_a_kind_the_config_does_not_name_is_shown_by_its_word_and_a_kind_not_read_says_so(self):
        odd = ts.lane_for('com.videoscan.m4run.1', CONFIG, SUITE.replace('__host suite', '__host soak'))
        self.assertEqual((odd['lane'], odd['typical_min']), ('M4 run (m4_run.sh): soak', None))
        for command in ('', '/bin/bash m4_run.sh suite', '/bin/bash m4_run.sh __host'):
            blind = ts.lane_for('com.videoscan.m4run.1', CONFIG, command)
            self.assertEqual((blind['lane'], blind['typical_min']), ('M4 run (m4_run.sh) (kind not read)', None), command)

    def test_a_smoke_run_is_its_own_lane_and_does_not_feed_the_full_runs_estimate(self):       # (review 2)
        cfg = ts.load_config(SCRIPTS / 'testbed_status.json')
        full = SUITE.replace('__host suite', '__host testbed')
        whole = ts.lane_for('com.videoscan.m4run.1', cfg, full)
        smoke = ts.lane_for('com.videoscan.m4run.2', cfg, full + ' --smoke')
        self.assertEqual((whole['lane'], smoke['lane']), ('Testbed lane (m4_run.sh)', 'Testbed lane (m4_run.sh) (smoke)'))
        self.assertNotEqual(whole['key'], smoke['key'])
        push = ts.lane_for('com.videoscan.m4run.3', cfg, SUITE + ' --smoke')
        self.assertEqual((push['lane'], push['typical_min']), ('Suite for a push (smoke)', None), 'nor the 25 min of a full suite')
        self.assertEqual(ts.lane_for('com.videoscan.ultrarun.4', cfg, full + ' --smoke')['lane'],
                         'Testbed lane on the Ultra (m4_run.sh) (smoke)')

    def test_elapsed_times_from_ps_parse_and_junk_does_not(self):
        self.assertEqual([ts.parse_etime(t) for t in ('01:23', '   00:05\n', '01:02:03', '2-03:04:05', '120-00:00:00')],
                         [83.0, 5.0, 3723.0, 183845.0, 10368000.0])
        for junk in ('', 'ps: no such process', '1:2:3:4', '12', 'aa:bb', 'x-01:02:03', '01:0x'):
            self.assertIsNone(ts.parse_etime(junk), junk)


class TypicalLengthTests(unittest.TestCase):
    def rows(self, key, spans):
        return [{'key': key, 'elapsed_s': s, 'ended': 1000 + i} for i, s in enumerate(spans)]

    def test_it_is_the_median_of_the_last_seven_runs_of_that_lane_only(self):
        # mean of the seven is 1857; with lane b mixed in, or with the first two kept, the median moves.
        history = self.rows('a', [9999, 9999, 100, 200, 300, 400, 1000, 2000, 9000]) + self.rows('b', [5, 5, 5, 5])
        self.assertEqual(ts.typical_for(history, 'a', 25, 'RicksM4'), (400, 'median of the last 7 runs here'))
        self.assertEqual(ts.typical_for(history, 'b', 25, 'RicksM4'), (5, 'median of the last 4 runs here'))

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


class WordsTests(NewYork):
    def test_lengths_are_to_the_minute(self):
        self.assertEqual([ts.minutes(s) for s in (0, 29, 30, 89, 90, 3540, 3599, 3600, 7440, 86400)],
                         ['under a minute', 'under a minute', '1 min', '1 min', '2 min', '59 min', '1 h 00 min',
                          '1 h 00 min', '2 h 04 min', '24 h 00 min'])

    def test_time_left_and_the_expected_clock_time(self):
        guess = ts.estimate(TESTBED_ROW, NOW)
        self.assertEqual(guess['words'], 'about 31 min left, expected about 17:59')
        self.assertEqual(guess['basis'], 'typical 1 h 08 min (median of the last 7 runs here)')
        self.assertFalse(guess['over'])

    def test_past_the_typical_length_it_says_longer_than_usual_and_names_no_time(self):
        guess = ts.estimate({'elapsed_s': 80 * 60, 'typical_s': 68 * 60, 'typical_from': 'the last run here'}, NOW)
        self.assertEqual(guess['words'], 'longer than usual by 12 min')
        self.assertTrue(guess['over'])
        self.assertIsNone(guess['finish'])

    def test_finishing_about_now_is_the_last_half_minute_only(self):
        words = [ts.estimate({'elapsed_s': 4080 - left, 'typical_s': 4080, 'typical_from': 'x'}, NOW)['words']
                 for left in (0, 29, 30, 31)]
        self.assertEqual(words[:2], ['finishing about now', 'finishing about now'])
        self.assertTrue(words[2].startswith('about 1 min left'), words[2])
        self.assertTrue(words[3].startswith('about 1 min left'), words[3])

    def test_without_a_figure_it_says_there_is_no_estimate(self):
        for typical in (None, 0):
            guess = ts.estimate({'elapsed_s': 600, 'typical_s': typical}, NOW)
            self.assertIn('no estimate yet', guess['words'])
            self.assertIsNone(guess['finish'])

    def test_the_started_time_carries_its_day(self):
        self.assertEqual(ts.day_time(NOW), 'Tue 29 Dec 17:28')


class OnePlaceDecidesWhatAMacIsDoingTests(NewYork):
    """host_state: the page, its title and the text all read it (review: BLOCKER 1)."""

    def setUp(self):
        super().setUp()
        self.running = host_entry('M4', snapshot_of([TESTBED_ROW]))
        self.idle = host_entry('M5 Ultra', snapshot_of())
        self.off = host_entry('M4', None, UNREACHABLE)
        self.blind = host_entry('M4', snapshot_of([TESTBED_ROW], error='`launchctl list` could not be read on this Mac'))

    def test_the_four_states(self):
        self.assertEqual([ts.host_state(h)[0] for h in (self.running, self.idle, self.off, self.blind)],
                         ['running', 'idle', 'not reachable', 'cannot tell'])
        self.assertEqual(ts.host_state(self.off)[1], UNREACHABLE)
        self.assertEqual(ts.host_state(self.blind)[1], '`launchctl list` could not be read on this Mac')

    def test_the_title_says_idle_only_when_every_mac_was_read_and_is_idle(self):
        self.assertEqual(ts.page_title(view_of(self.idle, host_entry('M4', snapshot_of()))), 'Testbeds: idle')
        for unknown in (self.off, self.blind):
            title = title_of(ts.render_html(view_of(unknown)))
            self.assertNotIn('idle', title, title)                                          # (review)
        self.assertEqual(ts.page_title(view_of(self.idle, self.off)), 'Testbeds: M4 not reachable; M5 Ultra idle')
        self.assertEqual(ts.page_title(view_of(self.idle, self.blind)), 'Testbeds: M4 cannot tell; M5 Ultra idle')

    def test_a_running_lane_leads_the_title_and_an_unread_mac_is_still_named(self):
        self.assertEqual(ts.page_title(view_of(self.running, self.idle)),
                         '▶ M4: Nightly testbed, about 31 min left, expected about 17:59')
        self.assertEqual(ts.page_title(view_of(host_entry('M5 Ultra', None, UNREACHABLE), self.running)),
                         '▶ M4: Nightly testbed, about 31 min left, expected about 17:59; M5 Ultra not reachable')

    def test_a_mac_that_cannot_tell_shows_no_rows_no_idle_and_no_last_run_anywhere(self):
        blind = host_entry('M4', snapshot_of([TESTBED_ROW], error='`ps` could not be run on this Mac (TimeoutExpired)',
                                             recent=[{'project': 'P', 'lane': 'Coverage', 'ended': NOW - 60, 'elapsed_s': 600}]))
        page = ts.render_html(view_of(blind))
        body = page.split('</style>')[1]
        for absent in ('Nothing is running', 'idle', 'Nightly testbed', 'Last finished', 'Leave this Mac running'):
            self.assertNotIn(absent, body)
        self.assertIn('cannot tell', body)
        self.assertEqual(ts.text_lines(view_of(blind)), ['M4: CANNOT TELL — `ps` could not be run on this Mac (TimeoutExpired)'])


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
        self.assertEqual(snapshot['server_pid'], os.getpid())
        stop(child)
        self.listing([('com.videoscan.nightly-tests', '-')])
        tracker.sample()
        self.assertEqual(tracker.snapshot()['running'], [])
        self.assertFalse(tracker.history_path.exists(), 'a run of a few seconds is not history')

    def test_the_kind_of_a_real_m4_run_is_read_from_the_real_process(self):
        child = self.sleeper(argv=[SYSTEM_PYTHON, '-c', 'import time; time.sleep(120)', '__host', 'corpus', 'abc123'])
        self.listing([('com.videoscan.m4run.20261230_170043_8973', child.pid)])
        tracker = self.tracker(ts.Probe(str(self.launchctl)), cfg=ts.load_config(SCRIPTS / 'testbed_status.json'))
        tracker.sample()
        self.assertEqual([r['lane'] for r in tracker.snapshot()['running']], ['Corpus lane (m4_run.sh)'])

    def test_a_pid_launchd_lists_that_no_longer_exists_is_not_shown(self):
        child = self.sleeper()
        pid = child.pid
        stop(child)
        self.listing([('com.videoscan.nightly-tests', pid)])
        tracker = self.tracker(ts.Probe(str(self.launchctl)))
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertEqual((snapshot['running'], snapshot['error']), ([], None))

    def test_when_launchd_cannot_be_read_it_says_cannot_tell_and_never_idle(self):
        (self.bin / 'launchctl.fail').write_text('')
        tracker = self.tracker(ts.Probe(str(self.launchctl)))
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertIn('could not be read', snapshot['error'])
        view = view_of(host_entry('M4', snapshot, me=True))
        page = ts.render_html(view)
        self.assertIn('cannot tell', page)
        self.assertNotIn('Nothing is running', page)
        self.assertNotIn('idle', title_of(page))
        self.assertNotIn('idle', page.split('</style>')[1])
        self.assertEqual(ts.text_lines(view), ['M4: CANNOT TELL — `launchctl list` could not be read on this Mac (exit 1)'])

    def test_a_launchctl_that_is_not_there_is_also_cannot_tell(self):
        tracker = self.tracker(ts.Probe(str(self.root / 'no-such-launchctl')))
        tracker.sample()
        self.assertIn('`no-such-launchctl` could not be run', tracker.snapshot()['error'])

    def test_a_job_launchd_lists_is_not_idle_because_ps_could_not_run(self):                 # (review: MAJOR 1)
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-tests', child.pid)])
        tracker = self.tracker(ts.Probe(str(self.launchctl), ps=str(self.root / 'no-such-ps')))
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertIn('could not be run', snapshot['error'] or '')
        self.assertNotIn('Nothing is running', ts.render_html(view_of(host_entry('M4', snapshot))))

    def test_a_ps_that_answers_nonsense_is_cannot_tell_too(self):
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-tests', child.pid)])
        tracker = self.tracker(ts.Probe(str(self.launchctl), ps=str(self.script('ps', '#!/bin/sh\necho "?? ??"\n'))))
        tracker.sample()
        self.assertIn('could not say when pid %d started' % child.pid, tracker.snapshot()['error'] or '')

    def test_the_start_is_now_less_the_elapsed_time_ps_gives_and_the_command_is_whole(self):
        ps = self.script('ps', '#!/bin/sh\necho "   01:02:03 /bin/bash m4_run.sh __host corpus abc --smoke"\n')
        probe = ts.Probe(str(self.launchctl), ps=str(ps), clock=lambda: 1000000.0)
        self.assertEqual(probe.process(os.getpid()), (1000000.0 - 3723, '/bin/bash m4_run.sh __host corpus abc --smoke'))

    def test_only_exit_1_with_nothing_said_for_a_pid_that_is_gone_means_ended(self):          # (review 2)
        gone = self.sleeper()
        stop(gone)
        quiet_1 = self.script('ps-1', '#!/bin/sh\necho "ps: sysctl: Cannot allocate memory" >&2\nexit 1\n')
        self.assertIsNone(ts.Probe(str(self.launchctl), ps=str(quiet_1)).process(gone.pid))
        for name, body in (('ps-1', None), ('ps-2', 'exit 2'), ('ps-0', 'exit 0'), ('ps-1-text', 'echo "?? ??"; exit 1')):
            ps = quiet_1 if body is None else self.script(name, '#!/bin/sh\n%s\n' % body)
            with self.assertRaises(ts.ProbeError, msg=name):
                ts.Probe(str(self.launchctl), ps=str(ps)).process(os.getpid())     # this pid is alive: ps did not say
        with self.assertRaises(ts.ProbeError):
            ts.Probe(str(self.launchctl), ps=str(self.script('ps-2', '#!/bin/sh\nexit 2\n'))).process(gone.pid)

    def test_a_live_job_is_not_idle_because_ps_failed_quietly(self):                          # (review 2)
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-tests', child.pid)])
        ps = self.script('ps', '#!/bin/sh\necho "ps: sysctl: Cannot allocate memory" >&2\nexit 1\n')
        tracker = self.tracker(ts.Probe(str(self.launchctl), ps=str(ps)))
        tracker.sample()
        self.assertIn('could not say when pid %d started' % child.pid, tracker.snapshot()['error'] or '')

    def test_a_launchctl_that_hangs_is_cannot_tell_within_the_probes_timeout(self):
        slow = self.script('launchctl-hangs', '#!/bin/sh\nexec /bin/sleep 30\n')
        tracker = self.tracker(ts.Probe(str(slow), timeout=0.5))
        began = time.monotonic()
        tracker.sample()
        self.assertLess(time.monotonic() - began, 10)
        self.assertIn('TimeoutExpired', tracker.snapshot()['error'] or '')

    def test_bytes_that_are_not_utf8_in_launchds_list_are_not_an_exception(self):            # (review: minor 3)
        odd = self.script('launchctl-bytes', "#!/bin/sh\nprintf '77\\t0\\tcom.example.caf\\351\\n'\n")
        tracker = self.tracker(ts.Probe(str(odd)))
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertEqual((snapshot['error'], snapshot['running']), (None, []), 'launchd was read; that job is not ours')


class RunsSeenToEndBecomeHistoryTests(Scene):
    def setUp(self):
        super().setUp()
        self.now = float(NOW)
        self.probe = FakeProbe()

    def clock(self):
        return self.now

    def run_lane(self, tracker, label, seconds, pid=500, command=''):
        self.probe.listed, self.probe.born, self.probe.commands = {label: pid}, {pid: self.now}, {pid: command}
        tracker.sample()
        self.now += seconds
        self.probe.listed = {}
        tracker.sample()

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

    def test_a_run_of_59_s_is_never_history_and_one_of_60_s_is(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.run_lane(tracker, 'com.videoscan.nightly-coverage', 59)
        self.assertFalse(tracker.history_path.exists())
        self.run_lane(tracker, 'com.videoscan.nightly-coverage', 60, pid=501)
        self.assertEqual([r['elapsed_s'] for r in ts.read_history(tracker.history_path)], [60])

    def test_a_suite_and_a_corpus_run_under_one_label_keep_separate_histories(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.run_lane(tracker, 'com.videoscan.m4run.1', 1400, pid=11, command=SUITE)
        self.run_lane(tracker, 'com.videoscan.m4run.2', 9000, pid=12, command=SUITE.replace('__host suite', '__host corpus'))
        self.probe.listed, self.probe.born, self.probe.commands = {'com.videoscan.m4run.3': 13}, {13: self.now}, {13: SUITE}
        tracker.sample()
        row = tracker.snapshot()['running'][0]
        self.assertEqual((row['lane'], row['typical_s'], row['typical_from']), ('Suite for a push', 1400, 'the last run here'))

    def test_the_last_finished_runs_are_newest_first_and_five_at_most(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        for i in range(7):
            self.run_lane(tracker, 'com.videoscan.nightly-coverage', 100 + i, pid=600 + i)
        recent = tracker.snapshot()['recent']
        self.assertEqual([r['elapsed_s'] for r in recent], [106, 105, 104, 103, 102])
        page = ts.render_html(view_of(host_entry('M4', tracker.snapshot())))
        self.assertIn('Last finished: VideoScan · Coverage, %s, took 2 min.' % ts.day_time(recent[0]['ended']), page)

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

    def test_a_ps_that_cannot_say_for_a_new_job_ends_no_other_run_either(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed, self.probe.born = {'com.videoscan.nightly-tests': 500}, {500: self.now}
        tracker.sample()
        self.now += 300
        self.probe.listed = {'com.videoscan.nightly-coverage': 9}            # the testbed ended; ps fails for the new job
        self.probe.unknown = {9}
        tracker.sample()
        self.assertIn('could not say', tracker.snapshot()['error'])
        self.assertFalse(tracker.history_path.exists(), 'a reading that did not complete changes nothing')
        self.probe.unknown, self.probe.born = set(), {9: self.now}
        self.now += 10
        tracker.sample()
        snapshot = tracker.snapshot()
        self.assertEqual(([r['lane'] for r in snapshot['running']], [r['elapsed_s'] for r in snapshot['recent']]),
                         (['Coverage'], [310]))

    def test_a_reader_that_has_stopped_is_said_so_not_shown_as_the_present(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        tracker.sample()
        self.assertIsNone(tracker.snapshot()['error'])
        self.now += ts.STALE_S + 1
        self.assertIn('s old', tracker.snapshot()['error'])

    def test_a_reader_that_raises_every_time_is_never_a_fresh_idle(self):                    # (review: minor 1)
        tracker = self.tracker(self.probe, clock=self.clock)
        tracker.sample()                                                    # truly idle
        self.probe.broken = RuntimeError('nobody expected this')
        raised = 0
        for _ in range(12):                                                 # two minutes of readings
            self.now += 10
            try:
                tracker.sample()
            except RuntimeError:
                raised += 1
        self.assertEqual(raised, 12)
        self.assertIn('s old', tracker.snapshot()['error'] or '', 'a reading is stamped only when it completed')

    def test_the_loop_reports_such_a_failure_at_once_and_is_not_ended_by_it(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        tracker.sample()
        self.probe.broken = RuntimeError('nobody expected this')
        with open(os.devnull, 'w') as quiet:
            stderr, sys.stderr = sys.stderr, quiet
            try:
                ts.guarded(tracker.sample, tracker.failed)                  # must not raise
            finally:
                sys.stderr = stderr
        self.assertIn('the reader failed on this Mac', tracker.snapshot()['error'])
        self.probe.broken = None
        ts.guarded(tracker.sample, tracker.failed)
        self.assertIsNone(tracker.snapshot()['error'], 'and the next good reading clears it')

    def test_ps_is_asked_about_test_lanes_only_and_once_per_run(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.apple.Finder': 300, 'com.videoscan.m4watch': 301, 'Rick-Breen.VideoScan.Background': 302,
                             'com.videoscan.nightly-tests': 500}
        self.probe.born = {300: 1.0, 301: 1.0, 302: 1.0, 500: self.now}
        tracker.sample()
        tracker.sample()
        self.assertEqual(self.probe.asked, [500], 'a Mac has some 400 launchd jobs; one of them is a lane')

    def test_two_lanes_at_once_are_both_shown_oldest_first(self):
        tracker = self.tracker(self.probe, clock=self.clock)
        self.probe.listed = {'com.videoscan.m4run.20261230_170043_8973': 2, 'com.videoscan.nightly-tests': 3}
        self.probe.born = {2: self.now - 60, 3: self.now - 600}
        self.probe.commands = {2: SUITE}
        tracker.sample()
        self.assertEqual([r['lane'] for r in tracker.snapshot()['running']], ['Nightly testbed', 'Suite for a push'])

    def test_the_page_is_not_held_up_by_a_reading_in_progress(self):                        # (review: minor 6)
        class SlowProbe(FakeProbe):
            def process(self, pid):
                time.sleep(2.0)
                return time.time() - 5, ''
        probe = SlowProbe()
        probe.listed = {'com.videoscan.nightly-tests': 500}
        tracker = self.tracker(probe)
        reader = threading.Thread(target=tracker.sample)
        reader.start()
        self.addCleanup(reader.join)
        time.sleep(0.3)
        began = time.monotonic()
        tracker.snapshot()
        self.assertLess(time.monotonic() - began, 1.0, 'snapshot() waited for ps')


# ── ISOLATION ─────────────────────────────────────────────────────────────────

class PoisonedStateTests(Scene):
    def test_history_lines_that_are_not_runs_are_skipped(self):
        self.state.mkdir()
        good = {'key': 'k', 'project': 'P', 'lane': 'L', 'started': 1, 'ended': 100, 'elapsed_s': 99}
        (self.state / 'history.jsonl').write_bytes(
            b'\xff\xfe\x00 not json\n[]\n{"key": 5, "elapsed_s": 1, "ended": 2}\n{"key": "k", "elapsed_s": "long", "ended": 2}\n'
            b'{"key": "k", "elapsed_s": -4, "ended": 2}\n{"key": "k", "elapsed_s": 7}\n'
            b'{"key": "k", "elapsed_s": 1e300, "ended": 5}\n{"key": "k", "elapsed_s": 5, "ended": 1e300}\n'
            + json.dumps(good).encode() + b'\n{"key": "k", "ela')
        self.assertEqual(ts.read_history(self.state / 'history.jsonl'), [good])

    def test_absurd_history_cannot_take_the_page_down(self):                                # (review: minor 2)
        self.state.mkdir()
        (self.state / 'history.jsonl').write_text(
            '{"key": "com.videoscan.nightly-tests", "elapsed_s": 1e300, "ended": 1e300}\n'
            '{"key": "com.videoscan.nightly-tests", "elapsed_s": 1e300, "ended": 5}\n'
            '{"key": "com.videoscan.nightly-tests", "lane": 7, "project": [], "elapsed_s": 90, "ended": 5}\n')
        probe = FakeProbe()
        probe.listed, probe.born = {'com.videoscan.nightly-tests': 500}, {500: time.time() - 60}
        tracker = self.tracker(probe)
        tracker.sample()
        view = ts.Fleet(CONFIG, tracker, fetch=lambda url: None).view()
        self.assertIn('Nightly testbed', ts.render_html(view))
        self.assertEqual(view['hosts'][1]['snapshot']['running'][0]['typical_s'], 90)
        self.assertEqual(len(ts.text_lines(view)), 2)

    def test_a_history_that_is_a_folder_or_missing_is_no_history(self):
        self.assertEqual(ts.read_history(self.state / 'history.jsonl'), [])
        (self.state / 'history.jsonl').mkdir(parents=True)
        self.assertEqual(ts.read_history(self.state / 'history.jsonl'), [])

    def test_a_state_folder_that_cannot_be_written_is_noted_on_the_page_and_nothing_stops(self):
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
        self.assertIn('history not written', ts.render_html(view_of(host_entry('M4', snapshot))))

    def test_a_config_that_cannot_say_what_a_lane_is_is_refused_at_the_door(self):
        def with_lane(lane):
            cfg = json.loads(json.dumps(CONFIG))
            cfg['projects'][0]['lanes'] = [lane]
            return cfg

        def with_host(**fields):
            cfg = json.loads(json.dumps(CONFIG))
            cfg['hosts'][0].update(fields)
            return cfg

        bad = ['', 'not json', '[]', '{"projects": []}', '{"projects": [{"name": "x"}], "hosts": []}',
               '{"projects": [], "hosts": [{"name": "M4"}]}']
        bad += [json.dumps(c) for c in (
            with_lane('com.videoscan.nightly-tests'),                       # (review) names where objects go
            with_lane({'name': 'no label'}), with_lane({'label': 'x', 'typical_min': 'soon'}),
            with_lane({'label': 'x', 'typical_min': {'RicksM4': 'soon'}}), with_lane({'label': 'x', 'name': 7}),
            with_lane({'label': 'x', 'variants': {'suite': 'Suite'}}), with_lane({'label': 'x', 'variant_after': 3}),
            with_host(urls='http://10.78.0.2:8791'), with_host(urls=['ftp://10.78.0.2']), with_host(urls=[7]),
            dict(CONFIG, port=70000), dict(CONFIG, port='8791'), dict(CONFIG, port=0), dict(CONFIG, port=True),
            dict(CONFIG, projects=[dict(CONFIG['projects'][0], ignore='com.videoscan.m4watch')]),
            dict(CONFIG, projects=[dict(CONFIG['projects'][0], lanes={})]))]
        for text in bad:
            path = self.config_file()
            path.write_text(text)
            with self.assertRaises(ts.ConfigError, msg=text[:90]):
                ts.load_config(path)
        with self.assertRaises(ts.ConfigError):
            ts.load_config(self.root / 'missing.json')
        self.assertEqual(ts.load_config(self.config_file())['port'], 8791)

    def test_the_shipped_config_loads_and_names_what_the_repo_starts(self):
        cfg = ts.load_config(SCRIPTS / 'testbed_status.json')
        self.assertEqual([h['hostname'] for h in cfg['hosts']], ['RicksUltra', 'RicksM4'])
        self.assertEqual(ts.lane_for('com.videoscan.m4run.20261230_170043_8973', cfg, SUITE)['lane'], 'Suite for a push')
        self.assertIsNone(ts.lane_for(AGENT, cfg), 'the page does not list itself')
        self.assertIsNone(ts.lane_for('com.videoscan.m4watch', cfg), 'the 5-minute poll is not a run')
        a = ts.lane_for('com.videoscan.ultrarun.20261228_175336_2047', cfg, SUITE)           # (review: minor 5)
        b = ts.lane_for('com.videoscan.ultrarun.20261230_170043_8973', cfg, SUITE)
        self.assertEqual(a['key'], b['key'])
        self.assertEqual(ts.lane_for('com.videoscan.runtests.52011.1798583339', cfg)['lane'],
                         'App-hosted tests of a run (run_tests.py)')
        self.assertEqual(ts.lane_for('com.videoscan.runtests.52011.1798583339', cfg)['key'],
                         ts.lane_for('com.videoscan.runtests.7.1', cfg)['key'])


class AnotherMacsAnswerIsNotTrustedTests(NewYork):
    def test_what_is_not_a_snapshot_is_none(self):
        for junk in (None, [], 'idle', 7, {}, {'running': 'no'}, {'running': None}):
            self.assertIsNone(ts.clean_snapshot(junk), junk)

    def test_rows_are_bounded_typed_and_cut_to_length(self):
        row = {'project': 'P' * 500, 'lane': 'L' * 500, 'label': 7, 'pid': 'x', 'started': 100, 'elapsed_s': 60.9,
               'typical_s': float('inf'), 'typical_from': None, 'extra': {'deep': [1] * 1000}}
        bad = [{'lane': '', 'started': 1, 'elapsed_s': 1}, {'lane': 'x', 'started': 'now', 'elapsed_s': 1},
               {'lane': 'x', 'started': 1, 'elapsed_s': -1}, {'lane': 'x', 'started': True, 'elapsed_s': 1},
               {'lane': 'x', 'started': 1e300, 'elapsed_s': 1}, {'lane': 'x', 'started': 1, 'elapsed_s': 1e300}, 'row', None]
        cleaned = ts.clean_snapshot({'host': 'H' * 500, 'now': 5, 'error': 9, 'running': bad + [row] * 100,
                                     'recent': [{'lane': 'x', 'ended': 1e300, 'elapsed_s': 2}]
                                     + [{'lane': 'x', 'ended': 1, 'elapsed_s': 2}] * 100 + ['junk']})
        self.assertEqual(len(cleaned['running']), ts.MAX_ROWS - len(bad))
        self.assertEqual(cleaned['running'][0], {'project': 'P' * ts.MAX_TEXT, 'lane': 'L' * ts.MAX_TEXT, 'label': '',
                                                 'pid': None, 'started': 100, 'elapsed_s': 60, 'typical_s': None,
                                                 'typical_from': ''})
        self.assertEqual(len(cleaned['recent']), ts.RECENT - 1, 'the absurd one was dropped, not shown')
        self.assertEqual(len(cleaned['host']), ts.MAX_TEXT)
        self.assertIsNone(cleaned['error'])

    def test_an_absurd_typical_length_from_another_mac_is_no_figure_and_the_page_renders(self):
        cleaned = ts.clean_snapshot({'host': 'RicksM4', 'running': [
            {'lane': 'x', 'started': NOW - 60, 'elapsed_s': 60, 'typical_s': 1e300}]})
        self.assertIsNone(cleaned['running'][0]['typical_s'])
        self.assertIn('no estimate yet', ts.render_html(view_of(host_entry('M4', cleaned))))

    def test_another_macs_cannot_tell_stays_cannot_tell_here_and_its_note_is_shown(self):
        blind = ts.clean_snapshot({'host': 'RicksM4', 'error': '`launchctl list` could not be read on this Mac',
                                   'running': [], 'recent': []})
        self.assertEqual(ts.host_state(host_entry('M4', blind))[0], 'cannot tell')
        self.assertNotIn('Nothing is running', ts.render_html(view_of(host_entry('M4', blind))))
        noted = ts.clean_snapshot({'host': 'RicksM4', 'note': 'history not written (NotADirectoryError)', 'running': []})
        self.assertIn('history not written (NotADirectoryError)', ts.render_html(view_of(host_entry('M4', noted))))

    def test_markup_in_another_macs_words_is_shown_as_text(self):
        evil = '<script>alert(1)</script><img src=x onerror=alert(2)>'
        snapshot = ts.clean_snapshot({'host': evil, 'now': 1000, 'error': None, 'note': evil,
                                      'running': [{'project': evil, 'lane': evil, 'label': evil, 'pid': 1, 'started': 900,
                                                   'elapsed_s': 100, 'typical_s': 50, 'typical_from': evil}],
                                      'recent': [{'project': evil, 'lane': evil, 'ended': 800, 'elapsed_s': 60}]})
        page = ts.render_html(view_of(host_entry(evil, snapshot), host_entry('Off', None, evil),
                                      host_entry('Err', dict(snapshot, error=evil))))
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
        self.assertEqual(ts.fetch_snapshot(self.canned(json.dumps(dict(good, server_pid=7)).encode())), good)

    def test_junk_too_much_and_silence_are_all_no_answer(self):
        self.assertIsNone(ts.fetch_snapshot(self.canned(b'<html>router login</html>')))
        self.assertIsNone(ts.fetch_snapshot(self.canned(b'[1, 2, 3]')))
        huge = json.dumps({'running': [], 'pad': 'x' * (ts.MAX_BODY + 10)}).encode()
        self.assertIsNone(ts.fetch_snapshot(self.canned(huge)))
        self.assertIsNone(ts.fetch_snapshot('http://127.0.0.1:%d' % free_port(), timeout=1.0))


class TheFleetViewTests(Scene):
    def fleet(self, fetch, now):
        probe = FakeProbe()
        cfg = dict(CONFIG, hosts=[{'name': 'M5 Ultra', 'hostname': 'RicksUltra', 'urls': []},
                                  {'name': 'M4', 'hostname': 'RicksM4', 'urls': ['http://first', 'http://second']}])
        tracker = self.tracker(probe, hostname='ricksultra', clock=lambda: now[0], cfg=cfg)
        tracker.sample()
        self.fleet_tracker = tracker
        return ts.Fleet(cfg, tracker, fetch=fetch, clock=lambda: now[0])

    def m4_answer(self):
        return ts.clean_snapshot({'host': 'ricksm4', 'now': 1000, 'recent': [], 'running': [
            {'project': 'VideoScan', 'lane': 'Suite for a push', 'started': 400, 'elapsed_s': 600, 'typical_s': 1500}]})

    def test_a_mac_that_has_not_answered_is_not_reachable_and_this_mac_is_read_directly(self):
        asked = []
        fleet = self.fleet(lambda url: asked.append(url), [1000.0])
        fleet.poll_peers()
        view = fleet.view()
        self.assertEqual(asked, ['http://first', 'http://second'], 'every address of the other Mac is tried, in order')
        self.assertEqual([(h['name'], h['me'], h['snapshot'] is None) for h in view['hosts']],
                         [('M5 Ultra', True, False), ('M4', False, True)])
        self.assertEqual(ts.text_lines(view), ['M5 Ultra: idle', 'M4: ' + UNREACHABLE])

    def test_an_answer_ticks_on_between_asks_says_its_age_and_is_dropped_when_stale(self):   # (review: minor 4)
        now = [1000.0]
        answers = [self.m4_answer()]
        asked = []

        def fetch(url):
            asked.append(url)
            return answers[0] if answers and url == 'http://first' else None

        fleet = self.fleet(fetch, now)
        fleet.poll_peers()
        self.assertEqual(asked, ['http://first'], 'the first address that answers is enough')
        answers.clear()                                                     # the M4 is shut down
        m4 = fleet.view()['hosts'][1]
        self.assertEqual((m4['age_s'], m4['snapshot']['running'][0]['elapsed_s']), (0, 600))
        self.assertNotIn('heard from', ts.render_html(fleet.view()))
        now[0] += 20
        fleet.poll_peers()
        self.fleet_tracker.sample()
        m4 = fleet.view()['hosts'][1]
        self.assertEqual((m4['age_s'], m4['snapshot']['running'][0]['elapsed_s']), (20, 620))
        self.assertIn('heard from 20 s ago', ts.render_html(fleet.view()))
        self.assertTrue(ts.text_lines(fleet.view())[1].endswith('(heard from 20 s ago)'))
        now[0] += ts.PEER_STALE_S - 19
        self.fleet_tracker.sample()
        m4 = fleet.view()['hosts'][1]
        self.assertIsNone(m4['snapshot'], 'past PEER_STALE_S a lane is not shown as the present')
        self.assertEqual(ts.host_state(m4)[0], 'not reachable')

    def test_an_answer_from_the_wrong_mac_is_not_shown_under_this_macs_name(self):          # (review: minor 4)
        mine = ts.clean_snapshot({'host': 'RicksUltra', 'now': 1000, 'recent': [], 'running': [
            {'project': 'VideoScan', 'lane': 'Nightly testbed', 'started': 400, 'elapsed_s': 600}]})
        asked = []

        def fetch(url):
            asked.append(url)
            return mine if url == 'http://first' else self.m4_answer()

        fleet = self.fleet(fetch, [1000.0])
        fleet.poll_peers()
        m4 = fleet.view()['hosts'][1]
        self.assertEqual(asked, ['http://first', 'http://second'], 'the wrong Mac at one address is not the end of asking')
        self.assertEqual([r['lane'] for r in m4['snapshot']['running']], ['Suite for a push'])

    def test_a_mac_that_answers_under_another_name_is_said_so_not_said_to_be_off(self):       # (review 2)
        # macOS renames a Mac that meets its own Bonjour name on a second link: RicksM4 -> RicksM4-2.
        renamed = ts.clean_snapshot({'host': 'RicksM4-2', 'now': 1000, 'recent': [], 'running': [
            {'project': 'VideoScan', 'lane': 'Nightly testbed', 'started': 400, 'elapsed_s': 600}]})
        now = [1000.0]
        answers = [renamed]
        fleet = self.fleet(lambda url: answers[0], now)
        fleet.poll_peers()
        m4 = fleet.view()['hosts'][1]
        self.assertEqual(ts.host_state(m4), ('not reachable', 'not shown: its address is answered by RicksM4-2, not by RicksM4 '
                                                              '(a renamed Mac, or the config)'))
        self.assertIsNone(m4['snapshot'], 'and its lanes are still not shown under the M4\'s name')
        answers[0] = ts.clean_snapshot({'running': []})                     # an answer that gives no name at all
        fleet.poll_peers()
        self.assertIn('answered by a Mac that gives no name', fleet.view()['hosts'][1]['why'])
        answers[0] = None                                                   # and when nobody answers, the plain reason is back
        fleet.poll_peers()
        self.assertEqual(fleet.view()['hosts'][1]['why'], UNREACHABLE)
        answers[0] = renamed
        fleet.poll_peers()
        now[0] += ts.PEER_STALE_S + 1
        self.fleet_tracker.sample()
        self.assertEqual(fleet.view()['hosts'][1]['why'], UNREACHABLE, 'a stranger heard long ago is not a present fact either')

    def test_a_mac_the_config_does_not_name_still_shows_itself(self):
        tracker = self.tracker(FakeProbe(), hostname='SomeLaptop')
        tracker.sample()
        view = ts.Fleet(CONFIG, tracker, fetch=lambda url: None).view()
        self.assertEqual([(h['name'], h['me']) for h in view['hosts']],
                         [('SomeLaptop', True), ('M5 Ultra', False), ('M4', False)])


class ThePageTests(NewYork):
    def test_a_running_testbed_reads_the_way_rick_asked(self):
        recent = [{'project': 'VideoScan', 'lane': 'Coverage', 'ended': NOW - 7200, 'elapsed_s': 4620}]
        view = view_of(host_entry('M4', snapshot_of([TESTBED_ROW], recent), me=True))
        page = ts.render_html(view)
        for words in ('VideoScan · Nightly testbed', 'Tue 29 Dec 16:51', '37 min', 'about 31 min left, expected about 17:59',
                      'typical 1 h 08 min (median of the last 7 runs here)', 'Leave this Mac running',
                      '<progress max="4080" value="2220">', '<meta http-equiv="refresh" content="20">',
                      '<title>▶ M4: Nightly testbed, about 31 min left, expected about 17:59</title>',
                      'Last finished: VideoScan · Coverage, Tue 29 Dec 15:28, took 1 h 17 min.'):
            self.assertIn(words, page)
        self.assertEqual(ts.text_lines(view), [
            'M4: RUNNING VideoScan · Nightly testbed — started Tue 29 Dec 16:51, running for 37 min, '
            'about 31 min left, expected about 17:59 [typical 1 h 08 min (median of the last 7 runs here)]'])

    def test_an_idle_mac_says_so_and_names_the_newest_finished_run(self):
        recent = [{'project': 'VideoScan', 'lane': 'Thread sanitizer', 'ended': NOW - 3600, 'elapsed_s': 8526},
                  {'project': 'VideoScan', 'lane': 'Address sanitizer', 'ended': NOW - 12000, 'elapsed_s': 7415}]
        view = view_of(host_entry('M4', snapshot_of([], recent), me=True))
        page = ts.render_html(view)
        for words in ('Nothing is running.', 'Last finished: VideoScan · Thread sanitizer, Tue 29 Dec 16:28, took 2 h 22 min.',
                      '<title>Testbeds: idle</title>'):
            self.assertIn(words, page)
        for absent in ('Leave this Mac running', '<progress', 'Address sanitizer'):
            self.assertNotIn(absent, page)
        self.assertEqual(ts.text_lines(view),
                         ['M4: idle (last finished: VideoScan · Thread sanitizer, Tue 29 Dec 16:28, took 2 h 22 min)'])

    def test_a_run_past_its_typical_length_shows_a_full_bar_and_no_clock_time(self):
        row = {'project': 'VideoScan', 'lane': 'Coverage', 'label': 'x', 'pid': 5, 'started': 1, 'elapsed_s': 5000,
               'typical_s': 4000, 'typical_from': 'the last run here'}
        page = ts.render_html(view_of(host_entry('M4', snapshot_of([row]))))
        self.assertIn('longer than usual by 17 min', page)
        self.assertIn('<progress max="4000" value="4000">', page)
        self.assertNotIn('expected about', page)

    def test_a_lane_with_no_figure_shows_no_bar_and_says_why(self):
        row = {'project': 'VideoScan', 'lane': 'Coverage', 'label': 'com.videoscan.nightly-coverage', 'pid': 5,
               'started': 1, 'elapsed_s': 600, 'typical_s': None, 'typical_from': ''}
        page = ts.render_html(view_of(host_entry('M4', snapshot_of([row]))))
        self.assertIn('no estimate yet', page)
        self.assertIn('launchd job com.videoscan.nightly-coverage', page)
        self.assertNotIn('<progress', page)


class TheRestartRuleTests(Scene):
    def test_it_is_due_only_when_the_files_changed_and_have_settled(self):
        born = [1.0, 2.0]
        self.assertFalse(ts.restart_due(born, born, born), 'nothing changed')
        self.assertFalse(ts.restart_due(born, born, [1.0, 3.0]), 'changed this very reading: a pull may be halfway')
        self.assertFalse(ts.restart_due(born, [1.0, 3.0], [1.0, 4.0]), 'still changing')
        self.assertTrue(ts.restart_due(born, [1.0, 3.0], [1.0, 3.0]))
        self.assertTrue(ts.restart_due(born, [None, 2.0], [None, 2.0]), 'a file that went away is a change')

    def test_what_is_on_disk_must_load_before_it_replaces_the_running_one(self):             # (review: MAJOR 2)
        good = self.config_file()
        self.assertEqual(ts.not_loadable(PROGRAM, good), '')
        broken = self.config_file(name='broken.json')
        broken.write_text('{"hosts": [], "projects": [  <- half an edit')
        why = ts.not_loadable(PROGRAM, broken)
        self.assertTrue(why.startswith('what is on disk does not start (exit 2: testbed status: broken.json: '), why)
        self.assertNotIn(str(self.root), why, 'the reason, not a long path, is what fits on the page')
        self.assertIn('what is on disk does not start (exit 2: ', ts.not_loadable(self.root / 'gone.py', good))
        half = self.root / 'half.py'
        half.write_text('def serve(:\n')
        self.assertIn('SyntaxError', ts.not_loadable(half, good))
        cannot = self.root / 'cannot.py'                                    # it compiles; it cannot start (review 2)
        cannot.write_text('import a_helper_that_was_not_pulled\n')
        self.assertIn("(exit 1: ModuleNotFoundError: No module named 'a_helper_that_was_not_pulled')", ts.not_loadable(cannot, good))
        hangs = self.root / 'hangs.py'
        hangs.write_text('import time\ntime.sleep(60)\n')
        self.assertEqual(ts.not_loadable(hangs, good, timeout=0.5), 'the program on disk could not be asked (TimeoutExpired)')

    def test_check_is_exit_0_for_a_config_that_loads_and_2_for_one_that_does_not(self):
        good = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'check', '--config', str(self.config_file())],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual((good.returncode, good.stdout, good.stderr), (0, '', ''))
        bad = self.config_file(name='bad.json')
        bad.write_text('{}')
        done = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'check', '--config', str(bad)], capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 2, done.stderr)

    def test_the_defaults_launchd_relies_on(self):
        args = ts.parser().parse_args(['serve'])
        self.assertEqual((args.bind, args.port, args.sample_s, args.client_timeout_s), ('0.0.0.0', None, 10.0, 10))
        self.assertEqual(args.state_dir, pathlib.Path.home() / 'Library' / 'Application Support' / 'TestbedStatus')
        self.assertEqual(args.config, SCRIPTS / 'testbed_status.json')
        self.assertTrue(ts.Server.daemon_threads, 'a stuck client thread must not keep a restart from exiting')
        self.assertEqual(ts.make_handler(None).timeout, 10)                                  # (review: MAJOR 3)
        self.assertLess(ts.MAX_CLIENTS, 128, "well under launchd's 256 open files")


class TheServerItselfTests(Scene):
    def server(self):
        tracker = self.tracker(FakeProbe())
        tracker.sample()
        server = ts.Server(('127.0.0.1', 0), ts.make_handler(ts.Fleet(CONFIG, tracker, fetch=lambda url: None), 2))
        thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server, 'http://127.0.0.1:%d' % server.server_address[1]

    def test_past_the_cap_a_connection_is_closed_at_the_door_and_served_again_when_one_frees(self):
        server, base = self.server()
        self.assertEqual(get(base + '/status.json')[0], 200)
        for _ in range(ts.MAX_CLIENTS):                                     # every slot is taken (the first request's thread
            self.assertTrue(server.slots.acquire(timeout=5))                # may still be on its way out: wait for its slot)
        with socket.create_connection(('127.0.0.1', server.server_address[1]), timeout=5) as client:
            try:
                client.sendall(b'GET /status.json HTTP/1.0\r\n\r\n')
                answer = client.recv(100)
            except ConnectionError:                                         # a reset is a close too
                answer = b''
            self.assertEqual(answer, b'', 'closed without an answer: no thread, no file kept')
        server.slots.release()
        self.assertEqual(get(base + '/status.json')[0], 200)
        self.assertEqual(get(base + '/status.json')[0], 200, 'and the slot a request used came back')

    def test_a_thread_that_could_not_be_started_gives_its_slot_back(self):                    # (review 2)
        tracker = self.tracker(FakeProbe())
        tracker.sample()
        server = ts.Server(('127.0.0.1', 0), ts.make_handler(ts.Fleet(CONFIG, tracker, fetch=lambda url: None), 2))
        self.addCleanup(server.server_close)
        real_start = threading.Thread.start

        def no_threads(thread):
            raise RuntimeError("can't start new thread")

        with open(os.devnull, 'w') as quiet:
            stderr, sys.stderr = sys.stderr, quiet
            threading.Thread.start = no_threads
            try:
                for _ in range(ts.MAX_CLIENTS):
                    with socket.create_connection(('127.0.0.1', server.server_address[1]), timeout=2):
                        server.handle_request()                             # what serve_forever does: handle_error, close, go on
            finally:
                threading.Thread.start = real_start
                sys.stderr = stderr
        free = sum(1 for _ in range(ts.MAX_CLIENTS) if server.slots.acquire(blocking=False))
        self.assertEqual((free, server.open), (ts.MAX_CLIENTS, {}))

    def test_a_connection_is_closed_at_its_deadline_whatever_it_is_doing(self):               # (review 2)
        server, base = self.server()
        server.request_deadline_s = 1.0
        with socket.create_connection(('127.0.0.1', server.server_address[1]), timeout=10) as slow:
            began = time.monotonic()
            closed = False
            while time.monotonic() - began < 8 and not closed:              # a byte now and then: never silent for 2 s
                try:
                    slow.sendall(b'X')
                    time.sleep(0.2)
                except OSError:
                    closed = True
            self.assertTrue(closed, 'a trickling client kept its connection, and its slot, for 8 s')
            self.assertLess(time.monotonic() - began, 4.0)
        self.assertTrue(eventually(lambda: not server.open, budget_s=5.0), 'and the server has let go of it')
        self.assertEqual(get(base + '/status.json')[0], 200)

    def test_a_vanished_client_is_not_logged_and_any_other_failure_is_one_line(self):        # (review: minor 7)
        server, _ = self.server()
        said = self.root / 'stderr.txt'
        with open(said, 'w') as capture:
            stderr, sys.stderr = sys.stderr, capture
            try:
                for gone in (ConnectionResetError(54, 'reset'), BrokenPipeError(32, 'pipe'), socket.timeout('timed out')):
                    try:
                        raise gone
                    except OSError:
                        server.handle_error(None, ('192.168.0.9', 5))
                try:
                    raise ValueError('something else')
                except ValueError:
                    server.handle_error(None, ('192.168.0.9', 5))
            finally:
                sys.stderr = stderr
        self.assertEqual(said.read_text(), "testbed status: request from 192.168.0.9 failed: ValueError('something else')\n")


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
        proc, base = self.serve(self.config_file(), 'RicksM4')
        status, headers, body = get(base + '/status.json')
        self.assertEqual(status, 200)
        snapshot = json.loads(body)
        self.assertEqual([(r['lane'], r['pid']) for r in snapshot['running']], [('sanitizer-thread', child.pid)])
        self.assertEqual(snapshot['server_pid'], proc.pid, 'the page says which process it is (the installer checks it)')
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
        for method in ('POST', 'PUT', 'DELETE', 'HEAD', 'OPTIONS'):
            self.assertEqual(get(base + '/', method=method)[0], 501, method)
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

    def test_a_launchd_that_stops_answering_turns_the_live_page_to_cannot_tell(self):
        self.listing([])
        _, base = self.serve(self.config_file(), 'RicksM4')
        self.assertIn('Nothing is running.', get(base + '/')[2])
        (self.bin / 'launchctl.fail').write_text('')
        self.assertTrue(eventually(lambda: json.loads(get(base + '/status.json')[2])['error']))
        page = get(base + '/')[2]
        self.assertNotIn('Nothing is running.', page)
        self.assertEqual(title_of(page), 'Testbeds: M5 Ultra not reachable; M4 cannot tell')

    def test_this_macs_page_shows_the_other_macs_lane(self):
        child = self.sleeper()
        self.listing([('com.videoscan.nightly-coverage', child.pid)])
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
        self.assertEqual((rows[0]['lane'], rows[0]['pid']), ('Coverage', child.pid))
        page = get(ultra + '/')[2]
        self.assertIn('VideoScan · Coverage', page)
        self.assertIn('Nothing is running.', page, 'the Ultra itself is idle')
        # `show` asks the other Macs too.
        done = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'show', '--config', str(other.config_file(cfg)),
                               '--hostname', 'RicksUltra', '--state-dir', str(other.state), '--launchctl', str(other.launchctl)],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(lines[0], 'M5 Ultra: idle')
        self.assertTrue(lines[1].startswith('M4: RUNNING VideoScan · Coverage — started '), lines[1])

    def copy_of_the_program(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        shutil.copy(PROGRAM, scripts / 'testbed_status.py')
        return scripts / 'testbed_status.py'

    def test_it_restarts_itself_when_the_config_changes_on_disk_and_not_before(self):
        config = self.config_file(name='scripts-config.json')
        self.listing([])
        proc, base = self.serve(config, 'RicksM4', program=self.copy_of_the_program())
        self.assertEqual(get(base + '/status.json')[0], 200)
        time.sleep(0.6)
        self.assertIsNone(proc.poll(), 'it must not restart when nothing changed')
        later = time.time() + 5
        os.utime(config, (later, later))
        self.assertEqual(proc.wait(timeout=15), 0, 'exit 0: KeepAlive brings it back with the new files')
        self.assertIn('restarting', proc.stdout.read())

    def test_it_restarts_itself_when_the_program_changes_on_disk(self):
        program = self.copy_of_the_program()
        self.listing([])
        proc, base = self.serve(self.config_file(), 'RicksM4', program=program)
        self.assertEqual(get(base + '/status.json')[0], 200)
        with open(program, 'a') as f:
            f.write('\n# a pull changed this file\n')
        later = time.time() + 5
        os.utime(program, (later, later))
        self.assertEqual(proc.wait(timeout=15), 0)

    def test_a_config_that_no_longer_loads_is_noted_and_the_page_stays_up(self):             # (review: MAJOR 2)
        config = self.config_file(name='edited.json')
        self.listing([])
        proc, base = self.serve(config, 'RicksM4')
        good = config.read_text()
        config.write_text('{"hosts": [], "projects": [  <- half an edit')
        note = eventually(lambda: json.loads(get(base + '/status.json')[2])['note'])
        self.assertIn('a change on disk was not taken: what is on disk does not start (exit 2: testbed status: edited.json: ', note)
        self.assertIsNone(proc.poll(), 'it exited; launchd would restart it into exit 2 every 10 s')
        self.assertIn('a change on disk was not taken', get(base + '/')[2])
        config.write_text(good)                                             # the edit is finished: now it is taken
        self.assertEqual(proc.wait(timeout=15), 0)

    def test_a_checkout_without_the_program_does_not_take_the_page_down(self):               # (review: MAJOR 2)
        program = self.copy_of_the_program()
        self.listing([])
        proc, base = self.serve(self.config_file(), 'RicksM4', program=program)
        program.unlink()                                                    # `git switch` to a branch from before #580
        note = eventually(lambda: json.loads(get(base + '/status.json')[2])['note'])
        self.assertIn('what is on disk does not start (exit 2: ', note)
        self.assertIsNone(proc.poll())

    def test_a_pull_that_changes_the_program_and_the_shape_of_its_config_together_is_taken(self):   # (review 2)
        program = self.copy_of_the_program()
        config = self.config_file(name='cfg.json')
        self.listing([])
        proc, base = self.serve(config, 'RicksM4', program=program)
        # The pull: the new program accepts "typical_min": "auto"; the new config uses it. The
        # RUNNING program would refuse that config; only the one on disk can say it starts.
        text = program.read_text()
        old = '    return _number(value) is not None\n'
        self.assertEqual(text.count(old), 1)
        program.write_text(text.replace(old, '    return value == "auto" or _number(value) is not None\n'))
        cfg = json.loads(json.dumps(CONFIG))
        cfg['projects'][0]['lanes'][2]['typical_min'] = 'auto'
        config.write_text(json.dumps(cfg))
        with self.assertRaises(ts.ConfigError):
            ts.load_config(config)                                          # the premise
        self.assertEqual(proc.wait(timeout=20), 0, 'the new pair starts, so it is taken')

    def test_a_program_that_compiles_but_cannot_start_is_not_restarted_into(self):            # (review 2)
        program = self.copy_of_the_program()
        self.listing([])
        proc, base = self.serve(self.config_file(), 'RicksM4', program=program)
        text = program.read_text()
        self.assertEqual(text.count('\nimport argparse\n'), 1)
        program.write_text(text.replace('\nimport argparse\n', '\nimport a_helper_that_was_not_pulled\nimport argparse\n'))
        note = eventually(lambda: json.loads(get(base + '/status.json')[2])['note'])
        self.assertIn("ModuleNotFoundError: No module named 'a_helper_that_was_not_pulled'", note)
        self.assertIsNone(proc.poll(), 'it exited into a program that exits 1; launchd would relaunch that every 10 s')

    def test_a_config_change_that_lands_during_startup_is_not_missed(self):                  # (review: nit)
        slow = self.script('launchctl-slow', '#!/bin/sh\ntouch "$(dirname "$0")/asked"\nsleep 2\nexit 0\n')
        config = self.config_file(name='racing.json')
        proc = subprocess.Popen(
            [SYSTEM_PYTHON, str(PROGRAM), 'serve', '--config', str(config), '--state-dir', str(self.state), '--port', '0',
             '--bind', '127.0.0.1', '--hostname', 'RicksM4', '--sample-s', '0.2', '--launchctl', str(slow)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        self.children.append(proc)
        self.groups.append(proc)
        self.assertTrue(eventually(lambda: (self.bin / 'asked').exists(), budget_s=60.0, step_s=0.02),
                        'the program never asked launchd')                  # loaded; the first `launchctl list` still runs
        cfg = json.loads(json.dumps(CONFIG))
        cfg['hosts'][0]['name'] = 'Renamed'
        config.write_text(json.dumps(cfg))
        later = time.time() + 5
        os.utime(config, (later, later))
        self.assertEqual(proc.wait(timeout=20), 0, 'the change landed before the first reading and was still seen')

    def test_a_missing_config_is_exit_2_a_taken_port_is_exit_1_and_an_impossible_port_is_exit_2(self):
        done = subprocess.run([SYSTEM_PYTHON, str(PROGRAM), 'serve', '--config', str(self.root / 'none.json')],
                              capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 2, done.stderr)
        self.assertIn('none.json', done.stderr)
        self.listing([])
        _, base = self.serve(self.config_file(), 'RicksM4')
        common = [SYSTEM_PYTHON, str(PROGRAM), 'serve', '--config', str(self.config_file()), '--bind', '127.0.0.1',
                  '--state-dir', str(self.state), '--launchctl', str(self.launchctl), '--port']
        done = subprocess.run(common + [base.rsplit(':', 1)[1]], capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, 1, done.stderr)
        done = subprocess.run(common + ['70000'], capture_output=True, text=True, timeout=30)
        self.assertEqual((done.returncode, 'Traceback' in done.stderr), (2, False), done.stderr)

    def test_silent_clients_cannot_take_the_page_away_or_blind_the_reader(self):             # (review: MAJOR 3)
        # launchd starts an agent with 256 open files; many more clients than it has slots connect
        # and say nothing. 150, not 300: this process may itself have only 256 files (the nightly).
        self.listing([])
        _, base = self.serve(self.config_file(), 'RicksM4', extra=('--client-timeout-s', '1'), limit_files=256)
        port = int(base.rsplit(':', 1)[1])
        silent = []
        self.addCleanup(lambda: [s.close() for s in silent])
        for _ in range(150):
            try:
                silent.append(socket.create_connection(('127.0.0.1', port), timeout=2))
            except OSError:
                break
        self.assertGreater(len(silent), 100)

        def answers():
            try:
                status, _, body = get(base + '/status.json', timeout=3.0)
            except OSError:
                return False
            return status == 200 and json.loads(body)['error'] is None

        self.assertTrue(eventually(answers, budget_s=6.0),                  # --client-timeout-s 1; production's is 10
                        'with %d silent connections held open the page never came back' % len(silent))

    def test_trickling_clients_cannot_hold_every_slot(self):                                # (review 2)
        self.listing([])
        _, base = self.serve(self.config_file(), 'RicksM4', extra=('--client-timeout-s', '1'))
        port = int(base.rsplit(':', 1)[1])
        slow = [socket.create_connection(('127.0.0.1', port), timeout=2) for _ in range(ts.MAX_CLIENTS)]
        self.addCleanup(lambda: [s.close() for s in slow])
        done = threading.Event()

        def trickle():                                                      # a byte now and then: never silent for a second
            while not done.is_set():
                for s in slow:
                    try:
                        s.sendall(b'X')
                    except OSError:
                        pass
                done.wait(0.3)

        feeder = threading.Thread(target=trickle, daemon=True)
        feeder.start()
        self.addCleanup(feeder.join, 5)
        self.addCleanup(done.set)

        def answers():
            try:
                return get(base + '/status.json', timeout=2.0)[0] == 200
            except OSError:
                return False

        self.assertTrue(eventually(answers, budget_s=6.0), '%d trickling connections still hold every slot' % len(slow))

    def test_a_client_that_hangs_up_is_not_a_traceback_in_the_log(self):                     # (review: minor 7)
        self.listing([])
        proc, base = self.serve(self.config_file(), 'RicksM4')
        port = int(base.rsplit(':', 1)[1])
        for _ in range(40):
            s = socket.create_connection(('127.0.0.1', port), timeout=2)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
            s.sendall(b'GET / HTTP/1.1\r\n\r\n')
            s.close()                                                       # a tab closed mid-refresh: a reset
        time.sleep(0.5)
        self.assertEqual(get(base + '/status.json')[0], 200)
        proc.terminate()
        proc.wait(timeout=10)
        self.assertEqual(proc.stderr.read().count('Traceback'), 0)


class TheInstallerTests(Scene):
    def setUp(self):
        super().setUp()
        self.home = self.root / 'home'
        self.home.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), PATH='%s:/usr/bin:/bin:/usr/sbin:/sbin' % self.bin)
        self.plist = self.home / 'Library' / 'LaunchAgents' / (AGENT + '.plist')
        self.port = free_port()
        self.installer = INSTALLER

    def run_installer(self, *args):
        return subprocess.run(['/bin/bash', str(self.installer), *args], env=self.env, capture_output=True, text=True, timeout=180)

    def install(self, *more):
        return self.run_installer('install', '--port', str(self.port), '--bind', '127.0.0.1', *more)

    def repo_at(self, folder):
        scripts = self.root / folder / 'scripts'
        scripts.mkdir(parents=True)
        for name in ('testbed_status.py', 'testbed_status.json', 'testbed_status_install.sh'):
            shutil.copy(SCRIPTS / name, scripts / name)
        self.installer = scripts / 'testbed_status_install.sh'
        return scripts

    def calls(self, *verbs):
        try:
            lines = (self.bin / 'launchctl.calls').read_text().splitlines()
        except OSError:
            return []
        return [line for line in lines if line.split()[0] in (verbs or ('bootstrap', 'bootout'))]

    def answered_by(self):
        try:
            status, _, body = get('http://127.0.0.1:%d/status.json' % self.port, timeout=2.0)
        except OSError:
            return None
        return json.loads(body)['server_pid'] if status == 200 else None

    def job(self):
        with open(self.plist, 'rb') as f:
            return plistlib.load(f)

    def test_plan_says_what_it_would_do_and_changes_nothing(self):
        done = self.run_installer('plan', '--port', str(self.port), '--bind', '127.0.0.1')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(str(self.plist), done.stdout)
        self.assertIn('serve --port %d --bind 127.0.0.1' % self.port, done.stdout)
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), [])
        self.assertEqual(self.calls('bootstrap', 'bootout', 'list'), [])

    def test_plan_reads_the_port_from_the_config_and_listens_on_every_interface_by_default(self):
        done = self.run_installer('plan')
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn('serve --port 8791 --bind 0.0.0.0', done.stdout)

    def test_bad_usage_is_refused_and_changes_nothing(self):
        for args in ((), ('bogus',), ('install', '--port'), ('install', '--port', 'eighty'), ('install', 'extra'),
                     ('install', '--wait', 'soon'), ('install', '--wait'), ('install', '--port', '70000'),
                     ('install', '--port', '0'), ('install', '--port', '99999999999999999999'),
                     ('install', '--bind', '1.2.3.4; rm -rf x'), ('uninstall', '--port', '8791'), ('plan', 'now')):
            done = self.run_installer(*args)
            self.assertEqual(done.returncode, 2, args)
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), [])
        self.assertEqual(self.calls('bootstrap', 'bootout', 'list'), [])

    def test_install_reinstall_and_uninstall(self):
        done = self.install()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        first = self.started_by_launchctl()[-1]
        self.assertIn('pid %d is answering on port %d' % (first, self.port), done.stdout)
        job = self.job()
        self.assertEqual(job['Label'], AGENT)
        self.assertEqual(job['ProgramArguments'],
                         ['/usr/bin/python3', str(PROGRAM), 'serve', '--port', str(self.port), '--bind', '127.0.0.1'])
        self.assertIs(job['KeepAlive'], True)
        self.assertIs(job['RunAtLoad'], True)
        self.assertEqual(job['EnvironmentVariables'], {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(self.home)})
        log = str(self.home / 'Library' / 'Logs' / 'VideoScan' / 'testbed_status.log')
        self.assertEqual((job['StandardOutPath'], job['StandardErrorPath']), (log, log))
        self.assertEqual(self.answered_by(), first, 'the page on the port is the agent launchd started')

        done = self.install()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        second = self.started_by_launchctl()[-1]
        self.assertNotEqual(first, second, 'a reinstall replaces the running agent')
        self.assertFalse(alive(first))
        self.assertEqual(self.answered_by(), second)
        uid = os.getuid()
        self.assertEqual(self.calls(), ['bootout gui/%d/%s' % (uid, AGENT), 'bootstrap gui/%d %s' % (uid, self.plist)] * 2)

        done = self.run_installer('uninstall')
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(self.plist.exists())
        self.assertFalse(alive(second))
        self.assertIsNone(self.answered_by())
        self.assertTrue((self.home / 'Library' / 'Logs' / 'VideoScan' / 'testbed_status.log').exists())

    def test_uninstall_with_nothing_installed_is_fine(self):
        done = self.run_installer('uninstall')
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_an_agent_that_never_answers_is_a_failure_and_nothing_is_left_installed(self):
        self.script('launchctl', '#!/bin/sh\necho "$*" >> "$(dirname "$0")/launchctl.calls"\nexit 0\n')   # "starts" nothing
        done = self.install('--wait', '2')
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('nothing answers on port %d' % self.port, done.stderr)
        self.assertIn('nothing is left installed', done.stderr)
        self.assertFalse(self.plist.exists())
        self.assertEqual([c.split()[0] for c in self.calls()], ['bootout', 'bootstrap', 'bootout'])

    def test_a_port_answered_by_somebody_else_is_not_proof_of_the_agent(self):               # (review: MAJOR 4)
        self.listing([])
        leftover, base = self.serve(self.config_file(), 'ALeftoverByHand')
        self.port = int(base.rsplit(':', 1)[1])
        done = self.install('--wait', '4')
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('port %d is answered by another process (pid %d), not by the agent' % (self.port, leftover.pid), done.stderr)
        self.assertFalse(self.plist.exists())
        self.assertEqual(self.answered_by(), leftover.pid, 'the process that was there is untouched')

    def test_a_bootstrap_that_fails_once_is_tried_again(self):                              # (review: MAJOR 4)
        (self.bin / 'bootstrap.fail-once').write_text('')
        done = self.install()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual([c.split()[0] for c in self.calls()], ['bootout', 'bootstrap', 'bootstrap'])
        self.assertEqual(self.answered_by(), self.started_by_launchctl()[-1])

    def test_a_bootstrap_that_never_works_is_explained_and_nothing_is_left_installed(self):
        (self.bin / 'bootstrap.fail').write_text('')
        done = self.install()
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('launchd would not load the agent after 5 tries (Bootstrap failed: 5: Input/output error)', done.stderr)
        self.assertFalse(self.plist.exists())

    def test_uninstall_does_not_say_removed_while_launchd_still_runs_the_agent(self):        # (review: MAJOR 4)
        self.assertEqual(self.install().returncode, 0)
        agent = self.started_by_launchctl()[-1]
        (self.bin / 'bootout.refuse').write_text('')
        done = self.run_installer('uninstall')
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('the agent would not stop (launchd still lists pid %d); its plist was left in place' % agent, done.stderr)
        self.assertNotIn('removed', done.stdout)
        self.assertTrue(self.plist.exists())
        self.assertEqual(self.answered_by(), agent)
        before = self.plist.read_bytes()
        done = self.install()                                               # nor is a reinstall half done over it
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('nothing was changed', done.stderr)
        self.assertEqual(self.plist.read_bytes(), before)

    def test_a_reinstall_waits_for_an_old_agent_that_takes_its_time_to_go(self):
        self.assertEqual(self.install().returncode, 0)
        first = self.started_by_launchctl()[-1]
        (self.bin / 'bootout.late').write_text('')                          # bootout returns; the agent goes 2 s later
        done = self.install()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        second = self.started_by_launchctl()[-1]
        self.assertNotEqual(first, second)
        self.assertFalse(alive(first))
        self.assertEqual(self.answered_by(), second)

    def test_uninstall_does_not_say_removed_when_it_could_not_ask_launchd(self):              # (review 2)
        self.assertEqual(self.install().returncode, 0)
        agent = self.started_by_launchctl()[-1]
        (self.bin / 'bootout.refuse').write_text('')
        (self.bin / 'launchctl.fail').write_text('')                        # `launchctl list` exits 1
        done = self.run_installer('uninstall')
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('the agent would not stop (`launchctl list` could not be read, so it may still be running); '
                      'its plist was left in place', done.stderr)
        self.assertNotIn('removed', done.stdout)
        self.assertTrue(self.plist.exists())
        self.assertEqual(self.answered_by(), agent)
        before = self.plist.read_bytes()
        done = self.install()
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn('nothing was changed', done.stderr)
        self.assertEqual(self.plist.read_bytes(), before)

    def test_uninstall_needs_no_config(self):                                               # (review: minor 8)
        scripts = self.repo_at('repo')
        self.plist.parent.mkdir(parents=True)
        self.plist.write_text('<plist/>')
        (scripts / 'testbed_status.json').write_text('{ half an edit')
        done = self.run_installer('uninstall')
        self.assertEqual((done.returncode, self.plist.exists()), (0, False), done.stderr)
        done = self.run_installer('plan')
        self.assertEqual(done.returncode, 1)
        self.assertIn('does not give one', done.stderr)

    def test_paths_with_spaces_and_an_ampersand_install_and_uninstall(self):                # (review: minor 8)
        self.home = self.root / 'my home & dir'
        self.home.mkdir()
        self.env['HOME'] = str(self.home)
        self.plist = self.home / 'Library' / 'LaunchAgents' / (AGENT + '.plist')
        scripts = self.repo_at('R&D repo <1>')
        done = self.install()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        job = self.job()
        self.assertEqual(job['ProgramArguments'][1], str(scripts / 'testbed_status.py'))
        self.assertEqual(job['EnvironmentVariables']['HOME'], str(self.home))
        self.assertEqual(self.answered_by(), self.started_by_launchctl()[-1])
        self.assertEqual(self.run_installer('uninstall').returncode, 0)
        self.assertFalse(self.plist.exists())


if __name__ == '__main__':
    unittest.main()
