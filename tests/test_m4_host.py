"""scripts/m4_host.sh and its callers — the M4 over Thunderbolt, else 10 GbE, else Wi-Fi (#566).

Every script that talks to the M4 used the hard-coded name ricksm4.local, the M4's Wi-Fi
(0.7-0.9 Gbit/s), while a Thunderbolt bridge (m4-tb, ~65 Gbit/s) and a 10 GbE link (m4-10g,
9.4 Gbit/s) sat unused. One resolver now picks the first that answers; every ssh and the git
push carry -o HostKeyAlias=ricksm4.local (known_hosts is keyed on that name); the run's START
line says link=tb|10g|wifi, so a fall back to Wi-Fi is visible.

A stand-in `ssh` first on PATH plays the network: FAKE_SSH_UP lists the names that answer.
It refuses any call without the HostKeyAlias (as real ssh would, BatchMode, on a host-key
mismatch), logs every call, and runs the remote command locally in $HOME — so the caller,
the git push and the host side run for real in a fake HOME. Nothing here touches a host.
"""
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO = pathlib.Path(__file__).resolve().parents[1]
SCRIPTS = REPO / 'scripts'
RESOLVER = SCRIPTS / 'm4_host.sh'
sys.path.insert(0, str(SCRIPTS))
import run_tests as rt  # noqa: E402

FAKE_SSH = r'''#!/bin/bash
# Stand-in ssh: options, then the host, then the remote command (run locally in $HOME).
printf '%s\n' "$*" >> "$FAKE_SSH_LOG"
alias_ok=0
while [ $# -gt 0 ]; do
    case "$1" in
        -o) [ "$2" = HostKeyAlias=ricksm4.local ] && alias_ok=1; shift 2 ;;
        -o*) [ "$1" = -oHostKeyAlias=ricksm4.local ] && alias_ok=1; shift ;;
        -t|-T) shift ;;
        *) break ;;
    esac
done
host="$1"; shift
[ "$alias_ok" = 1 ] || { echo "Host key verification failed." >&2; exit 255; }
case " $FAKE_SSH_UP " in *" $host "*) ;; *) echo "ssh: connect to host $host port 22: Operation timed out" >&2; exit 255 ;; esac
[ $# -eq 0 ] && exit 0
cd "$HOME" || exit 255
exec bash -c "$*"
'''

ALL = 'm4-tb m4-10g ricksm4.local'


def shim(folder: pathlib.Path) -> pathlib.Path:
    """A folder holding the stand-in ssh; returns it (put it first on PATH)."""
    b = folder / 'fakebin'
    b.mkdir(parents=True, exist_ok=True)
    (b / 'ssh').write_text(FAKE_SSH)
    (b / 'ssh').chmod(0o755)
    return b


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def with_descendants(pids):
    """The given pids and every process below them (by parent pid, from ps), parents first."""
    if not pids:
        return []
    rows = subprocess.run(['ps', '-axo', 'pid=,ppid='], capture_output=True, text=True).stdout.split()
    children = {}
    for pid, ppid in zip(rows[0::2], rows[1::2]):
        children.setdefault(int(ppid), []).append(int(pid))
    out, queue = [], list(pids)
    while queue:
        p = queue.pop(0)
        if p not in out:
            out.append(p)
            queue.extend(children.get(p, []))
    return out


class Net:
    """A fake HOME, the ssh stand-in and the env for a script run."""

    def __init__(self, up: str):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = pathlib.Path(self.tmp.name)
        self.bin = shim(self.home)
        self.log = self.home / 'ssh.log'
        self.log.touch()
        self.env = dict(os.environ, HOME=str(self.home), PATH=f"{self.bin}:{os.environ['PATH']}",
                        FAKE_SSH_UP=up, FAKE_SSH_LOG=str(self.log))

    def calls(self):
        return [l for l in self.log.read_text().splitlines() if l]

    def detached(self):
        """Pids the stand-in launchctl started detached (it records each in HOME/launchctl.pids)."""
        try:
            return [p for p in (int(x) for x in (self.home / 'launchctl.pids').read_text().split()) if p > 1]
        except (OSError, ValueError):
            return []

    def close(self, budget_s: float = 60.0):
        """Wait for every detached host side to end, THEN remove the fake HOME (2026-12-28: removing
        it under a host side still writing there failed with Errno 66 on the M4). One that outlives
        the budget is killed WHOLE and the close fails, saying so: the host side starts its lane in a
        session of its own (m4_run.sh run_bounded), so the recorded pid's process group is not all
        of it; its descendants are read from ps first and each is killed."""
        pids = self.detached()
        deadline = time.monotonic() + budget_s
        while any(alive(p) for p in pids) and time.monotonic() < deadline:
            time.sleep(0.05)
        left = [p for p in pids if alive(p)]
        doomed = with_descendants(left)
        for p in doomed:
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass
        deadline = time.monotonic() + 5
        while any(alive(p) for p in doomed) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.tmp.cleanup()
        if left:
            raise AssertionError(f'the detached host side (pid {left}) was still running after {budget_s:g} s; '
                                 f'killed with its descendants ({len(doomed)} processes)')


def resolve(up, *args):
    net = Net(up)
    try:
        p = subprocess.run(['/bin/bash', str(RESOLVER), *args], capture_output=True, text=True,
                           env=net.env, timeout=60)
        return p, net.calls()
    finally:
        net.close()


class ResolverTests(unittest.TestCase):

    def test_thunderbolt_up_is_chosen_first_and_quietly(self):
        p, calls = resolve(ALL)
        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, 'm4-tb tb\n', ''))
        self.assertEqual(len(calls), 1, 'the first that answers wins; nothing more is probed')
        for opt in ('BatchMode=yes', 'ConnectTimeout=2', 'HostKeyAlias=ricksm4.local'):
            self.assertIn(opt, calls[0])
        self.assertTrue(calls[0].endswith('m4-tb true'), calls[0])

    def test_thunderbolt_down_picks_10gbe_and_says_so(self):
        p, calls = resolve('m4-10g ricksm4.local')
        self.assertEqual((p.returncode, p.stdout), (0, 'm4-10g 10g\n'))
        self.assertIn('m4_host: m4-tb: ssh: connect to host m4-tb port 22: Operation timed out', p.stderr)
        self.assertIn('m4_host: using m4-10g (link=10g)', p.stderr)
        self.assertEqual(len(calls), 2)

    def test_both_fast_links_down_falls_back_to_wifi_and_says_so(self):
        p, _ = resolve('ricksm4.local')
        self.assertEqual((p.returncode, p.stdout), (0, 'ricksm4.local wifi\n'))
        for line in ('m4_host: m4-tb: ssh: connect', 'm4_host: m4-10g: ssh: connect',
                     'm4_host: using ricksm4.local (link=wifi)'):
            self.assertIn(line, p.stderr)

    def test_all_down_cannot_reach(self):
        p, calls = resolve('')
        self.assertEqual((p.returncode, p.stdout), (1, ''))
        self.assertIn('cannot reach the M4', p.stderr)
        self.assertEqual(len(calls), 3)

    def test_name_only_and_usage(self):
        self.assertEqual(resolve('m4-10g', '--name')[0].stdout, 'm4-10g\n')
        self.assertEqual(resolve(ALL, '--bogus')[0].returncode, 2)


class M4RunStatusLinkTests(unittest.TestCase):
    """`m4_run.sh status --host m4` names the link it used; all links down is the old error."""

    def status(self, up):
        net = Net(up)
        self.addCleanup(net.close)
        p = subprocess.run(['/bin/bash', str(SCRIPTS / 'm4_run.sh'), 'status', '--host', 'm4'],
                           capture_output=True, text=True, env=net.env, timeout=60)
        return p, net.calls()

    def test_tb_up(self):
        p, calls = self.status(ALL)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('M4 via m4-tb (link=tb)', p.stdout)
        work = [c for c in calls if not c.endswith(' true')]
        self.assertTrue(work and all(' m4-tb ' in c and 'HostKeyAlias=ricksm4.local' in c for c in work), calls)

    def test_tb_down_uses_10g(self):
        p, calls = self.status('m4-10g ricksm4.local')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('M4 via m4-10g (link=10g)', p.stdout)
        self.assertTrue(any(' m4-10g bash -s' in c for c in calls), calls)

    def test_both_down_uses_wifi_and_the_output_says_so(self):
        p, _ = self.status('ricksm4.local')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('M4 via ricksm4.local (link=wifi)', p.stdout)
        self.assertIn('m4_host: m4-10g: ssh: connect', p.stderr)

    def test_all_down_is_the_existing_cannot_reach_error(self):
        p, _ = self.status('')
        self.assertEqual(p.returncode, 1)
        self.assertIn('m4_run: cannot reach M4', p.stderr)

    def test_json_status_keeps_stdout_pure_json(self):
        net = Net(ALL)
        self.addCleanup(net.close)
        p = subprocess.run(['/bin/bash', str(SCRIPTS / 'm4_run.sh'), 'status', '--host', 'm4', '--json'],
                           capture_output=True, text=True, env=net.env, timeout=60)
        self.assertEqual(p.returncode, 0, p.stderr)
        import json
        json.loads(p.stdout)
        self.assertIn('link=tb', p.stderr)


# The deep run inside the testbed worktree: passes at once.
FAKE_GAUNTLET = r'''#!/bin/sh
printf 'GAUNTLET PASSED sha=%s total=1s unit=PASSED results=%s publish=queued\n' \
    "$(git rev-parse --short=8 HEAD)" "$M4RUN_TEST_RESULT"
exit 0
'''

FAKE_LAUNCHCTL = r'''#!/usr/bin/env python3
# Stand-in launchctl: `bootstrap gui/<uid> <plist>` starts ProgramArguments detached, as launchd would.
import os, plistlib, subprocess, sys
args = sys.argv[1:]
if args[:1] == ["bootstrap"]:
    with open(args[2], "rb") as f:
        plist = plistlib.load(f)
    p = subprocess.Popen(plist["ProgramArguments"], start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Net.close() waits for this pid before it removes the fake HOME.
    with open(os.path.join(os.environ["HOME"], "launchctl.pids"), "a") as f:
        f.write("%d\n" % p.pid)
sys.exit(0)
'''


class M4RunEndToEndLinkTests(unittest.TestCase):
    """A deep run on --host m4 with the Thunderbolt link down: the push, the installs and the
    bootstrap all go over m4-10g with the HostKeyAlias, and the host's START line says link=10g."""

    def setUp(self):
        self.net = Net('m4-10g ricksm4.local')
        self.addCleanup(self.net.close)
        home = self.net.home
        self.repo = home / 'dev' / 'VideoScan'
        (self.repo / 'scripts').mkdir(parents=True)
        for name in ('m4_run.sh', 'm4_host.sh', 'm4_run_summary.py', 'testbed_lock.py', 'testbed_host.py'):
            shutil.copy(SCRIPTS / name, self.repo / 'scripts' / name)
        g = self.repo / 'scripts' / 'run_gauntlet.sh'
        g.write_text(FAKE_GAUNTLET)
        g.chmod(0o755)
        (self.net.bin / 'launchctl').write_text(FAKE_LAUNCHCTL)
        (self.net.bin / 'launchctl').chmod(0o755)
        self.env = dict(self.net.env, GIT_AUTHOR_NAME='t', GIT_AUTHOR_EMAIL='t@t',
                        GIT_COMMITTER_NAME='t', GIT_COMMITTER_EMAIL='t@t')
        git = ['git', '-C', str(self.repo)]
        subprocess.run(git + ['init', '-q'], check=True, env=self.env)
        subprocess.run(git + ['config', 'receive.denyCurrentBranch', 'ignore'], check=True, env=self.env)
        subprocess.run(git + ['add', '-A'], check=True, env=self.env)
        subprocess.run(git + ['commit', '-q', '-m', 'a'], check=True, env=self.env)
        self.sha = subprocess.run(git + ['rev-parse', 'HEAD'], check=True, env=self.env,
                                  capture_output=True, text=True).stdout.strip()
        result = home / 'result.json'
        result.write_text('{"status": "passed", "commit": "%s", "stages": [], "inventory_errors": []}' % self.sha)
        self.env['M4RUN_TEST_RESULT'] = str(result)

    def test_deep_on_m4_over_10g(self):
        p = subprocess.run(['/bin/bash', str(self.repo / 'scripts/m4_run.sh'), 'deep', '--host', 'm4',
                            '--ref', 'HEAD', '--force'], capture_output=True, text=True, env=self.env, timeout=120)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn('via m4-10g (link=10g)', p.stdout)
        calls = self.net.calls()
        work = [c for c in calls if not c.endswith(' true')]
        self.assertTrue(any('git-receive-pack' in c and ' m4-10g ' in c for c in work), calls)
        self.assertTrue(all(' m4-10g ' in c and 'HostKeyAlias=ricksm4.local' in c for c in work), calls)
        ref = subprocess.run(['git', '-C', str(self.repo), 'rev-parse', f'refs/m4run/{self.sha}'],
                             capture_output=True, text=True, env=self.env)
        self.assertEqual(ref.stdout.strip(), self.sha, 'the commit was pushed to refs/m4run/<sha>')
        out = self.net.home / 'm4run' / 'out'
        deadline = time.monotonic() + 60
        logs = []
        while time.monotonic() < deadline:
            logs = [l.read_text() for l in out.glob('*-deep/run.log')] if out.exists() else []
            if logs and 'OUTCOME' in logs[0]:
                break
            time.sleep(0.1)
        self.assertTrue(logs, 'the host side ran')
        start = [l for l in logs[0].splitlines() if l.startswith('START ')]
        self.assertEqual(len(start), 1, logs[0])
        self.assertIn(' link=10g', start[0])


# ── #566 review (reviewer, 2026-12-07): its red tests, now part of the suite ──────────────────────
# The stand-in ssh, except the names that answer are read from a FILE on every call, so a link can
# drop while a run is going.
LIVE_SSH = FAKE_SSH.replace('case " $FAKE_SSH_UP " in', 'case " $(cat "$FAKE_SSH_UP_FILE") " in')
assert LIVE_SSH != FAKE_SSH

# The deep run on the "host": the Thunderbolt link drops while it runs, then it passes.
GAUNTLET_DROPS_TB = r'''#!/bin/sh
echo 'm4-10g ricksm4.local' > "$FAKE_SSH_UP_FILE"
printf 'GAUNTLET PASSED sha=%s total=1s unit=PASSED results=%s publish=queued\n' \
    "$(git rev-parse --short=8 HEAD)" "$M4RUN_TEST_RESULT"
exit 0
'''


class WaitSurvivesALinkThatDropsMidRunTests(M4RunEndToEndLinkTests):
    """Review MAJOR 1: wait_for polled over the link picked at the start. When it dropped mid-run every
    poll failed and --wait sat out WAIT_BUDGET (6.5 h) to exit 1 for a run that went GREEN on a host
    still answering on 10 GbE. A poll that fails at ssh (exit 255) now asks the resolver again."""

    test_deep_on_m4_over_10g = None        # the parent's own test is not re-run here

    def setUp(self):
        super().setUp()
        (self.net.bin / 'ssh').write_text(LIVE_SSH)
        up = self.net.home / 'up'
        up.write_text(ALL + '\n')
        self.env['FAKE_SSH_UP_FILE'] = str(up)
        self.env['VIDEOSCAN_M4RUN_WAIT_POLL'] = '1'
        g = self.repo / 'scripts' / 'run_gauntlet.sh'
        g.write_text(GAUNTLET_DROPS_TB)
        subprocess.run(['git', '-C', str(self.repo), 'commit', '-qam', 'tb drops'], check=True, env=self.env)
        self.sha = subprocess.run(['git', '-C', str(self.repo), 'rev-parse', 'HEAD'], check=True, env=self.env,
                                  capture_output=True, text=True).stdout.strip()
        (self.net.home / 'result.json').write_text(
            '{"status": "passed", "commit": "%s", "stages": [], "inventory_errors": []}' % self.sha)

    def test_the_wait_reports_the_runs_outcome_over_a_link_that_still_answers(self):
        p = subprocess.Popen(['/bin/bash', str(self.repo / 'scripts/m4_run.sh'), 'deep', '--host', 'm4',
                              '--ref', 'HEAD', '--force', '--wait'], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             text=True, env=self.env, start_new_session=True)
        try:
            out, err = p.communicate(timeout=45)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, 9)
            out, err = p.communicate()
            self.fail('m4-10g answers, yet --wait was still polling the dead m4-tb after 45 s:\n' + err[-600:])
        self.assertIn('via m4-tb (link=tb)', out)
        self.assertIn('M4 now via m4-10g (link=10g)', out + err)
        self.assertEqual(p.returncode, 0, out + err)


REFUSING_SSH = r'''#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_SSH_LOG"
echo "$FAKE_SSH_REASON" >&2
exit 255
'''


class TheResolverSaysWhyALinkWasRefusedTests(unittest.TestCase):
    """Review MAJOR 2: the probe's stderr was thrown away, so a refused host key or login read as
    "did not answer" and then "is the M4 awake?". Each skipped link now carries ssh's own last line."""

    def refuse(self, reason, *script):
        net = Net('')
        self.addCleanup(net.close)
        (net.bin / 'ssh').write_text(REFUSING_SSH)
        env = dict(net.env, FAKE_SSH_REASON=reason)
        return subprocess.run(['/bin/bash', *map(str, script)], capture_output=True, text=True, env=env, timeout=60)

    def test_a_host_key_mismatch_is_not_reported_as_no_answer(self):
        p = self.refuse('Host key verification failed.', RESOLVER)
        self.assertEqual(p.returncode, 1)
        self.assertIn('m4_host: m4-tb: Host key verification failed.', p.stderr)

    def test_a_refused_login_reaches_the_m4_run_caller(self):
        p = self.refuse('rickb@m4-tb: Permission denied (publickey).', SCRIPTS / 'm4_run.sh', 'status', '--host', 'm4')
        self.assertEqual(p.returncode, 1)
        self.assertIn('Permission denied', p.stderr, p.stderr.strip())


class ThePushKeepsTheAliasWhenGitSshCommandIsSetTests(M4RunEndToEndLinkTests):
    """Review MINOR: core.sshCommand is overridden by GIT_SSH_COMMAND (git-config(1)); with one in the
    caller's environment the push went out without the HostKeyAlias."""

    test_deep_on_m4_over_10g = None

    def test_the_push_carries_the_alias_whatever_the_callers_git_environment(self):
        env = dict(self.env, GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10')
        p = subprocess.run(['/bin/bash', str(self.repo / 'scripts/m4_run.sh'), 'deep', '--host', 'm4',
                            '--ref', 'HEAD', '--force'], capture_output=True, text=True, env=env, timeout=120)
        pushes = [c for c in self.net.calls() if 'git-receive-pack' in c]
        self.assertTrue(pushes, p.stdout + p.stderr)
        self.assertTrue(all('HostKeyAlias=ricksm4.local' in c for c in pushes), (pushes, p.stderr.strip()))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)


# ── 2026-12-28: the fake HOME was removed under a host side that was still running ───────────────
# The stand-in launchctl starts the host side DETACHED, as launchd would. A test whose body returned
# before that process ended (the one above: it never waits for an OUTCOME) had its fake HOME removed
# while the host side was still writing there. On the M4 this failed the script tests on 12/28:
#   OSError: [Errno 66] Directory not empty: '…/tmp…/m4run'      (Net.close → TemporaryDirectory.cleanup)
# The gauntlet stand-in below is slow and keeps writing, so the host side is certainly still going
# when the test body ends. Its pid goes to a file OUTSIDE the fake HOME, which is about to be removed.
SLOW_GAUNTLET = r'''#!/bin/sh
echo $$ > "$M4RUN_TEST_PIDFILE"
i=0
while [ $i -lt 30 ]; do : > "$HOME/still-writing.$i"; i=$((i + 1)); sleep 0.1; done
printf 'GAUNTLET PASSED sha=%s total=1s unit=PASSED results=%s publish=queued\n' \
    "$(git rev-parse --short=8 HEAD)" "$M4RUN_TEST_RESULT"
exit 0
'''


class TheFakeHomeOutlivesTheDetachedHostSideTests(M4RunEndToEndLinkTests):
    """Net.close() waits for the host side the stand-in launchctl started, then removes the fake HOME."""

    test_deep_on_m4_over_10g = None        # the parent's own test is not re-run here

    def setUp(self):
        super().setUp()
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        self.pidfile = pathlib.Path(outside.name) / 'gauntlet.pid'
        self.env['M4RUN_TEST_PIDFILE'] = str(self.pidfile)
        g = self.repo / 'scripts' / 'run_gauntlet.sh'
        g.write_text(SLOW_GAUNTLET)
        subprocess.run(['git', '-C', str(self.repo), 'commit', '-qam', 'slow gauntlet'], check=True, env=self.env)
        self.sha = subprocess.run(['git', '-C', str(self.repo), 'rev-parse', 'HEAD'], check=True, env=self.env,
                                  capture_output=True, text=True).stdout.strip()
        (self.net.home / 'result.json').write_text(
            '{"status": "passed", "commit": "%s", "stages": [], "inventory_errors": []}' % self.sha)

    def start(self) -> int:
        """Start a deep run and return the pid of the slow gauntlet stand-in, which is still running."""
        p = subprocess.run(['/bin/bash', str(self.repo / 'scripts/m4_run.sh'), 'deep', '--host', 'm4',
                            '--ref', 'HEAD', '--force'], capture_output=True, text=True, env=self.env, timeout=120)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if self.pidfile.exists() and self.pidfile.read_text().strip():
                break
            time.sleep(0.05)
        self.assertTrue(self.pidfile.exists(), 'the host side reached the gauntlet stand-in')
        pid = int(self.pidfile.read_text())
        self.assertTrue(alive(pid), 'precondition: the host side is still running when the test body ends')
        return pid

    def test_close_waits_for_the_host_side_before_it_removes_the_fake_home(self):
        pid = self.start()
        self.net.close()                   # before the fix: Errno 66, or a HOME removed under a live host side
        self.assertFalse(alive(pid), 'close() returned while the host side was still running')
        self.assertFalse(self.net.home.exists(), 'the fake HOME is gone')

    def test_a_host_side_that_outlives_the_budget_is_stopped_whole(self):
        # Review of c99f91994 (reviewer, 2026-12-28): close() killed the recorded pid's process GROUP and
        # said "killed", while the gauntlet stand-in (another session: run_bounded) went on writing.
        pid = self.start()
        with self.assertRaisesRegex(AssertionError, 'was still running after'):
            self.net.close(budget_s=0.2)
        self.assertFalse(alive(pid), 'close() said "killed"; the gauntlet stand-in (another session) is still running')
        self.assertFalse(self.net.home.exists(), 'the fake HOME is gone')


class NeverProbesTests(unittest.TestCase):
    """A --dry-run, and --host ultra, never run ssh; a dry-run plan never claims a link it did not probe."""

    def dry(self, *argv):
        net = Net('')                       # nothing answers: a probe would also fail the command
        self.addCleanup(net.close)
        p = subprocess.run(['/bin/bash', *map(str, argv)], capture_output=True, text=True, env=net.env,
                           cwd=str(REPO), timeout=60)
        return p, net.calls()

    def test_dry_runs(self):
        for argv in ((SCRIPTS / 'm4_run.sh', 'ui', '--host', 'm4', '--ref', 'HEAD', '--dry-run'),
                     (SCRIPTS / 'm4_run.sh', 'status', '--host', 'm4', '--dry-run'),
                     (SCRIPTS / 'm4_run.sh', 'status', '--host', 'm4', '--json', '--dry-run'),
                     (SCRIPTS / 'corpus_run.sh', 'accept', 'proof', '--dry-run'),
                     (SCRIPTS / 'corpus_run.sh', 'status', '--dry-run'),
                     (SCRIPTS / 'm4_watch_install.sh', 'status', '--dry-run')):
            p, calls = self.dry(*argv)
            self.assertEqual((p.returncode, calls), (0, []), (argv[1:], p.stderr))
            self.assertNotIn('<string>--link</string>', p.stdout, 'a dry-run plan names no link it did not probe')

    def test_host_ultra(self):
        net = Net('')
        self.addCleanup(net.close)
        for extra in ((), ('--json',)):
            p = subprocess.run(['/bin/bash', str(SCRIPTS / 'm4_run.sh'), 'status', '--host', 'ultra', *extra],
                               capture_output=True, text=True, env=net.env, timeout=60)
            self.assertEqual((p.returncode, net.calls()), (0, []), p.stderr)
            self.assertNotIn('link=', p.stdout + p.stderr)


class OtherCallersTests(unittest.TestCase):
    """corpus_run.sh and m4_watch_install.sh reach the M4 through the same resolver."""

    def run_script(self, up, *argv):
        net = Net(up)
        self.addCleanup(net.close)
        p = subprocess.run(['/bin/bash', *map(str, argv)], capture_output=True, text=True, env=net.env, timeout=60)
        return p, [c for c in net.calls() if not c.endswith(' true')]

    def test_corpus_accept_goes_over_the_fast_link(self):
        p, work = self.run_script('m4-10g ricksm4.local', SCRIPTS / 'corpus_run.sh', 'accept', 'proof')
        self.assertTrue(work, p.stderr)
        self.assertTrue(all(' m4-10g python3 - accept proof' in c and 'HostKeyAlias=ricksm4.local' in c
                            for c in work), work)

    def test_corpus_status_probes_once(self):
        net = Net(ALL)
        self.addCleanup(net.close)
        subprocess.run(['/bin/bash', str(SCRIPTS / 'corpus_run.sh'), 'status'], capture_output=True, text=True,
                       env=net.env, timeout=60)
        probes = [c for c in net.calls() if c.endswith(' true')]
        self.assertEqual(len(probes), 1, net.calls())

    def test_corpus_all_down_cannot_reach(self):
        p, work = self.run_script('', SCRIPTS / 'corpus_run.sh', 'accept', 'proof')
        self.assertEqual((p.returncode, work), (1, []))
        self.assertIn('cannot reach the M4', p.stderr)

    @unittest.skipIf(os.uname().nodename.split('.')[0].lower() == 'ricksm4', 'on the M4 itself there is no ssh')
    def test_watch_install_status_goes_over_the_fast_link(self):
        p, work = self.run_script(ALL, SCRIPTS / 'm4_watch_install.sh', 'status')
        self.assertTrue(work, p.stderr)
        self.assertTrue(all(' m4-tb bash -s' in c and 'HostKeyAlias=ricksm4.local' in c for c in work), work)
        self.assertIn('link=tb', p.stdout + p.stderr)


class ResolverIsTheOnePlaceTests(unittest.TestCase):
    """The links, the ssh options and the cannot-reach words live in m4_host.sh alone."""

    def test_no_caller_names_a_link(self):
        for name in ('m4_run.sh', 'corpus_run.sh', 'm4_watch_install.sh', 'run_tests.py'):
            text = (SCRIPTS / name).read_text()
            for link in ('m4-tb', 'm4-10g'):
                self.assertNotIn(link, text, f'{name} names {link}: the candidate list belongs to m4_host.sh')


class RunTestsResolverTests(unittest.TestCase):
    """run_tests.py --host m4 asks the same resolver (one engine) and pins the HostKeyAlias."""

    def test_m4_resolves_through_m4_host_sh(self):
        for up, want in ((ALL, ('m4-tb', 'tb')), ('m4-10g ricksm4.local', ('m4-10g', '10g')),
                         ('ricksm4.local', ('ricksm4.local', 'wifi')), ('', None)):
            net = Net(up)
            try:
                with mock.patch.dict(os.environ, net.env, clear=True):
                    self.assertEqual(rt.resolve_m4(), want, up)
            finally:
                net.close()

    def test_remote_commands_carry_the_host_key_alias(self):
        copy, run = rt.remote_commands('m4-tb', 'a' * 40, 'main', ['--smoke'], key_alias='ricksm4.local')
        self.assertIn('HostKeyAlias=ricksm4.local', copy)
        self.assertIn('HostKeyAlias=ricksm4.local', run)
        self.assertEqual((copy[-2], run[-2]), ('m4-tb', 'm4-tb'))


if __name__ == '__main__':
    unittest.main()
