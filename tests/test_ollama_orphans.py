"""The orphaned-ollama-runner check (2026-12-03): kill only in the case Rick allowed.

Rick, 2026-12-03: "yes, kill orphaned runners". The review of the first version
(reviewer, 12/03) reproduced five ways it killed outside that case or reported
wrongly; each has a test here (BLOCKER 1-3, MAJOR 4-5), plus pid reuse and a
crash that must never read as "[]".
"""
import json
import signal
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
import ollama_orphans as oo  # noqa: E402

HOST = "http://127.0.0.1:11434"


class Fake(oo.System):
    """A machine in a dict: procs by pid, listeners by port, /api/ps's answer."""

    def __init__(self):
        self.procs = {100: oo.Proc(100, 1, "Ss", "t-serve", "ollama", 40_000)}
        self.ports = {11434: [100]}
        self.ps_models = 0                  # None = no well-formed answer
        self.signals = []
        self.on_signal = {}                 # pid -> what a signal does: "die", "zombie", "ignore"
        self.after_first_poll = None        # a hook: change the world once the reap has started

    def runner(self, pid, start="t-run", comm="ollama", rss_gb=145.0, ppid=100):
        self.procs[pid] = oo.Proc(pid, ppid, "S", start, comm, int(rss_gb * 1048576))

    def listeners(self, port):
        return list(self.ports.get(port, []))

    def proc(self, pid):
        return self.procs.get(pid)

    def children(self, ppid):
        return [p.pid for p in self.procs.values() if p.ppid == ppid]

    def loaded(self, host):
        return self.ps_models

    def signal(self, pid, sig):
        self.signals.append((pid, sig))
        what = self.on_signal.get(pid, "die")
        if what == "die":
            self.procs.pop(pid, None)
        elif what == "zombie":
            p = self.procs[pid]
            self.procs[pid] = oo.Proc(pid, p.ppid, "Z", p.start, p.comm, 0)
        elif what == "kill-only" and sig == signal.SIGKILL:
            self.procs.pop(pid, None)

    def sleep(self, seconds):
        if self.after_first_poll:
            hook, self.after_first_poll = self.after_first_poll, None
            hook()


def run(fake, *, kill=True, host=HOST):
    snap = oo.snapshot(host, fake)
    return oo.reap(host, snap, fake, wait_tenths=3, grace_tenths=2, kill=kill)


# ── the case Rick allowed ────────────────────────────────────────────────

def test_the_12_03_orphan_is_killed_with_term_and_the_row_names_it_without_argv():
    f = Fake(); f.runner(89679)
    r = run(f)
    assert r["status"] == "killed"
    assert f.signals == [(89679, signal.SIGTERM)]
    assert r["rows"] == [{"pid": 89679, "comm": "ollama", "rss_gb": 145.0, "stat": "S", "killed": True, "signal": "TERM"}]
    line = oo.report(HOST, "qwen3.8:27b-mlx", r)[0]
    assert line.startswith("hallie replay: KILLED orphaned ollama runner(s) 89679(145.0 GB,TERM)")


def test_a_runner_that_ignores_term_gets_kill():
    f = Fake(); f.runner(89679); f.on_signal[89679] = "kill-only"
    r = run(f)
    assert [s for _, s in f.signals] == [signal.SIGTERM, signal.SIGKILL] and r["rows"][0]["signal"] == "KILL"


def test_a_clean_unload_says_so_and_kills_nothing():
    f = Fake(); f.runner(500)
    f.after_first_poll = lambda: f.procs.pop(500)      # exits on its own after the unload
    r = run(f)
    assert r == {"status": "clean", "reason": "", "rows": []} and f.signals == []


# ── BLOCKER 1: an /api/ps that is not a well-formed list is UNKNOWN, never 0 ─

def test_an_api_ps_error_is_not_zero_models():
    f = Fake(); f.runner(89679); f.ps_models = None
    r = run(f)
    assert f.signals == [] and r["status"] == "left"
    assert r["rows"][0]["note"] == "ollama did not answer /api/ps with a model list: not killed"


def test_system_loaded_reads_only_a_dict_with_a_models_list(monkeypatch):
    class Resp:
        def __init__(self, status, body): self.status, self.body = status, body
        def read(self): return self.body
        def __enter__(self): return self
        def __exit__(self, *a): return False
    for status, body, want in [(200, b'{"models":[]}', 0), (200, b'{"models":[{"name":"a"}]}', 1),
                               (200, b'{"error":"busy"}', None), (200, b"{}", None), (200, b'{"models":null}', None),
                               (200, b"[]", None), (200, b"not json", None), (500, b'{"models":[]}', None)]:
        monkeypatch.setattr(oo.urllib.request, "urlopen", lambda *a, _r=Resp(status, body), **k: _r)
        assert oo.System().loaded(HOST) == want, (status, body)
    def boom(*a, **k): raise OSError("refused")
    monkeypatch.setattr(oo.urllib.request, "urlopen", boom)
    assert oo.System().loaded(HOST) is None


def test_a_model_still_listed_means_in_use_not_killed():
    f = Fake(); f.runner(89679); f.ps_models = 1
    r = run(f)
    assert f.signals == [] and r["rows"][0]["note"] == "ollama still lists 1 loaded model(s): may be in use: not killed"


# ── BLOCKER 2: only children from BEFORE the unload are candidates ───────

def test_a_runner_born_after_the_unload_is_never_touched():
    f = Fake(); f.runner(500)
    snap = oo.snapshot(HOST, f)
    f.runner(777, start="t-later")                      # another client's load, after our unload
    f.after_first_poll = lambda: f.procs.pop(500)       # ours exits normally
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert r["status"] == "clean" and f.signals == [] and 777 in f.procs


def test_a_reused_pid_is_not_the_runner_we_saw():
    f = Fake(); f.runner(89679, start="t-old")
    snap = oo.snapshot(HOST, f)
    f.procs.pop(89679); f.runner(89679, start="t-new")  # same pid, different process
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert r["status"] == "clean" and f.signals == []


def test_the_pid_is_rechecked_before_kill_after_term():
    f = Fake(); f.runner(89679); f.on_signal[89679] = "ignore"
    def swap():
        # TERM sent; before KILL the pid is reused by an unrelated process
        f.procs.pop(89679); f.runner(89679, start="t-someone-else", comm="python3", ppid=1)
    snap = oo.snapshot(HOST, f)
    calls = []
    orig = f.signal
    def signal_then_swap(pid, sig):
        orig(pid, sig); calls.append(sig)
        if sig == signal.SIGTERM: swap()
    f.signal = signal_then_swap
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert calls == [signal.SIGTERM]                    # no KILL to the newcomer
    assert r["rows"][0]["killed"] is True               # the process we TERMed is gone


# ── BLOCKER 3: the listener must be exactly one ollama, the child an ollama ──

def test_two_listeners_on_the_port_refuse_everything():
    f = Fake(); f.runner(89679); f.procs[200] = oo.Proc(200, 1, "S", "t-x", "socat", 1000); f.ports[11434] = [100, 200]
    r = run(f)
    assert r["status"] == "not-checked" and "2 processes listen on port 11434" in r["reason"] and f.signals == []
    assert oo.report(HOST, "m", r)[0].startswith("hallie replay: WARNING — orphaned runners NOT CHECKED: 2 processes")


def test_a_listener_that_is_not_ollama_refuses():
    f = Fake(); f.procs[100] = oo.Proc(100, 1, "Ss", "t-serve", "com.docker.backend", 1000); f.runner(89679)
    r = run(f)
    assert r["status"] == "not-checked" and "'com.docker.backend'" in r["reason"] and f.signals == []


def test_a_child_that_is_not_an_ollama_executable_is_not_killed():
    f = Fake(); f.runner(4242, comm="sleep")
    r = run(f)
    assert f.signals == [] and r["rows"][0]["note"] == "its executable is 'sleep', not ollama: not killed"


def test_a_host_without_an_explicit_port_or_with_userinfo_refuses():
    for host in ["http://localhost", "http://127.0.0.1", "http://127.0.0.1:x@remote:11434", "https://127.0.0.1:11434",
                 "http://ricksm4.local:11434", "http://127.0.0.1:11434/api"]:
        f = Fake(); f.runner(89679)
        r = run(f, host=host)
        assert r["status"] == "not-checked" and f.signals == [], host


def test_serve_restarted_between_snapshot_and_reap_refuses():
    f = Fake(); f.runner(89679)
    snap = oo.snapshot(HOST, f)
    f.procs[100] = oo.Proc(100, 1, "Ss", "t-serve-2", "ollama", 40_000)   # same pid, new process
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert f.signals == [] and r["rows"][0]["note"].startswith("ollama serve is not the process it was before the unload")


# ── MAJOR 4: no serve found is NOT CHECKED, never "no runner left" ───────

def test_no_serve_found_is_never_an_all_clear():
    f = Fake(); f.ports = {}; f.runner(89679)
    r = run(f)
    assert r["status"] == "not-checked"
    line = oo.report(HOST, "m", r)[0]
    assert "NOT CHECKED" in line and "unloaded" not in line


def test_a_runner_reparented_away_from_serve_is_reported_not_killed():
    f = Fake(); f.runner(89679)
    snap = oo.snapshot(HOST, f)
    f.procs[89679] = oo.Proc(89679, 1, "S", "t-run", "ollama", 1000)
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert f.signals == [] and r["rows"][0]["note"] == "no longer a child of ollama serve (parent 1): not killed"


# ── MAJOR 5: a zombie is gone ────────────────────────────────────────────

def test_a_killed_but_unreaped_runner_counts_as_killed():
    f = Fake(); f.runner(89679); f.on_signal[89679] = "zombie"
    r = run(f)
    assert r["status"] == "killed" and r["rows"][0]["killed"] is True and f.signals == [(89679, signal.SIGTERM)]
    assert not any("WARNING" in l for l in oo.report(HOST, "m", r))


def test_a_zombie_left_from_an_earlier_night_is_not_a_candidate():
    f = Fake(); f.procs[300] = oo.Proc(300, 100, "Z", "t-z", "ollama", 0)
    r = run(f)
    assert r["status"] == "clean" and f.signals == []


# ── honesty: survivors, the switch, failures ─────────────────────────────

def test_a_runner_that_survives_term_and_kill_is_reported():
    f = Fake(); f.runner(89679); f.on_signal[89679] = "ignore"
    r = run(f)
    assert r["status"] == "left" and r["rows"][0]["note"] == "survived TERM and KILL (stuck exiting?)"
    assert "WARNING — a runner is still alive after the unload and was not killed" in oo.report(HOST, "m", r)[-1]


def test_the_switch_reports_and_kills_nothing():
    f = Fake(); f.runner(89679)
    r = run(f, kill=False)
    assert f.signals == [] and "switched off" in r["rows"][0]["note"]


def test_a_crash_in_the_check_is_said_never_an_empty_row(tmp_path):
    class Broken(Fake):
        def children(self, ppid): raise RuntimeError("ps failed (rc 1)")
    snap = tmp_path / "s.json"; out = tmp_path / "r.json"
    assert oo.main(["snapshot", "--host", HOST, "--out", str(snap)], Broken()) == 0
    assert "the snapshot failed: ps failed" in json.loads(snap.read_text())["refusal"]
    snap.write_text("{not json")
    assert oo.main(["reap", "--host", HOST, "--snapshot", str(snap), "--out", str(out)], Fake()) == 0
    assert json.loads(out.read_text())["status"] == "error"


# ── second review (12/03) ────────────────────────────────────────────────

def test_a_kill_already_made_is_recorded_when_the_check_then_fails(tmp_path):
    f = Fake(); f.runner(501); f.runner(502)
    real = f.signal
    def sig(pid, s):
        if pid == 502: raise PermissionError(1, "Operation not permitted")
        real(pid, s)
    f.signal = sig
    snap = tmp_path / "s.json"; out = tmp_path / "r.json"
    oo.main(["snapshot", "--host", HOST, "--out", str(snap)], f)
    oo.main(["reap", "--host", HOST, "--snapshot", str(snap), "--out", str(out)], f)
    r = json.loads(out.read_text())
    assert 501 not in f.procs
    assert any(row["pid"] == 501 and row["killed"] for row in r["rows"]), r
    assert any(row["pid"] == 502 and not row["killed"] and "TERM refused" in row["note"] for row in r["rows"]), r


def test_a_crash_on_one_runner_keeps_the_others_rows():
    class Flaky(Fake):
        def proc(self, pid):
            if pid == 502 and self.signals: raise RuntimeError("ps timed out")
            return super().proc(pid)
    f = Flaky(); f.runner(501); f.runner(502)
    r = run(f)
    assert [x["pid"] for x in r["rows"]] == [501, 502] and r["rows"][0]["killed"] and "ps timed out" in r["rows"][1]["note"]


def test_the_process_is_identified_after_api_ps_not_before():
    """Every signal reaches the process seen before the unload: a pid reused while /api/ps was slow is never hit.

    The pid is reused during the SECOND /api/ps call. Identity checked before /api/ps (the old order) sends TERM
    to the newcomer; identity checked after it (the fix) TERMs the runner, then finds the newcomer and stops."""
    f = Fake(); f.runner(501); f.on_signal[501] = "ignore"
    snap = oo.snapshot(HOST, f)
    calls, hit = [], []
    def loaded(host):
        calls.append(1)
        if len(calls) == 2:
            f.procs[501] = oo.Proc(501, 100, "S", "t-someone-else", "ollama", 1)   # exits; pid reused meanwhile
        return 0
    real = f.signal
    def signal_(pid, sig):
        hit.append(f.procs[pid].start); real(pid, sig)
    f.loaded, f.signal = loaded, signal_
    oo.reap(HOST, snap, f, wait_tenths=1, grace_tenths=1)
    assert hit and all(start == "t-run" for start in hit), hit


def test_an_unreadable_start_time_is_not_an_identity():
    f = Fake(); f.runner(501, start="")
    snap = oo.snapshot(HOST, f)
    r = oo.reap(HOST, snap, f, wait_tenths=1, grace_tenths=1)
    assert f.signals == [] and r["status"] == "clean", (f.signals, r)
    f2 = Fake(); f2.procs[100] = oo.Proc(100, 1, "Ss", "", "ollama", 1); f2.runner(501)
    assert run(f2)["status"] == "not-checked" and f2.signals == []


def test_parse_ps_needs_every_field():
    words = "100 S 15682704 ollama Thu Dec 3 17:55:38 2026".split()
    p = oo.parse_ps(29310, words)
    assert p == oo.Proc(29310, 100, "S", "Thu Dec 3 17:55:38 2026", "ollama", 15682704)
    assert oo.parse_ps(1, words[:8]) is None                        # no name
    assert oo.parse_ps(1, []) is None and oo.parse_ps(1, ["PPID"] + words[1:]) is None


def test_the_real_system_reads_a_process_a_missing_pid_and_a_zombie():
    import os, subprocess, time
    s = oo.System()
    me = s.proc(os.getpid())
    assert me is not None and me.start and me.comm and me.ppid == os.getppid()
    gone = subprocess.Popen(["/usr/bin/true"]); gone.wait()          # exited and collected: no such process now
    assert s.proc(gone.pid) is None
    live = subprocess.Popen(["/bin/sleep", "60"])                   # this test's own child: alive, then gone
    try:
        seen = s.proc(live.pid)
        assert seen is not None and seen.ppid == os.getpid() and seen.comm == "sleep" and seen.start and not seen.zombie
        assert oo.alive(s, live.pid, seen.start) is not None
    finally:
        live.kill(); live.wait()
    assert s.proc(live.pid) is None and oo.alive(s, live.pid, seen.start) is None
    child = subprocess.Popen(["/usr/bin/true"])
    for _ in range(50):
        z = s.proc(child.pid)
        if z is not None and z.zombie:
            break
        time.sleep(0.05)
    child.wait()
    assert z is not None and z.zombie, z


# ── GH #554: three ways the report could be wrong ────────────────────────

def test_a_runner_that_exits_by_itself_before_any_signal_is_a_clean_unload():
    """(1) It exits while /api/ps is being asked (up to 10 s): nothing was signalled, nothing is alive.
    The row said killed: False / "survived TERM and KILL" and the log "a runner is still alive"."""
    f = Fake(); f.runner(500)
    snap = oo.snapshot(HOST, f)
    def loaded(host):
        f.procs.pop(500, None)
        return 0
    f.loaded = loaded
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert f.signals == []
    assert r == {"status": "clean", "reason": "", "rows": []}, r
    lines = oo.report(HOST, "m", r)
    assert lines == [f"hallie replay: m unloaded from {HOST} (no runner from before the unload is left)"], lines


def test_one_runner_exits_by_itself_and_the_other_is_killed():
    """(1) The one that left on its own has no row; the orphan's row and the KILLED line are unchanged."""
    f = Fake(); f.runner(500); f.runner(501)
    snap = oo.snapshot(HOST, f)
    calls = []
    def loaded(host):
        calls.append(1)
        if len(calls) == 1:
            f.procs.pop(500, None)
        return 0
    f.loaded = loaded
    r = oo.reap(HOST, snap, f, wait_tenths=3, grace_tenths=2)
    assert f.signals == [(501, signal.SIGTERM)]
    assert r["status"] == "killed" and [x["pid"] for x in r["rows"]] == [501], r
    assert not any("WARNING" in l for l in oo.report(HOST, "m", r))


def _ps(rc, stdout="", stderr=""):
    import subprocess
    return lambda *a, **k: subprocess.CompletedProcess(a, rc, stdout, stderr)


def test_system_proc_says_gone_only_when_a_working_ps_did_not_list_the_pid(monkeypatch):
    """(2) A ps that failed, or answered without this process's own row, proves nothing: it raises.
    It read as None ("process gone") whatever ps's exit status was."""
    import os
    import pytest
    me = f"{os.getpid()} 1 S 100 python3.14 Thu Dec 3 17:55:38 2026"
    s = oo.System()
    monkeypatch.setattr(oo.subprocess, "run", _ps(0, me + "\n"))
    assert s.proc(501) is None                                           # ps worked and did not list 501: gone
    monkeypatch.setattr(oo.subprocess, "run", _ps(0, f"  501 100 S 15682704 ollama Thu Dec 3 17:55:38 2026\n{me}\n"))
    assert s.proc(501) == oo.Proc(501, 100, "S", "Thu Dec 3 17:55:38 2026", "ollama", 15682704)
    for rc, stdout, stderr in [(1, "", "ps: Operation not permitted"), (1, "", ""), (-9, "", ""), (0, "", ""),
                               (0, "  501 100 S 15682704 ollama Thu Dec 3 17:55:38 2026\n", ""),   # no witness row
                               (0, f"501 100 S\n{me}\n", "")]:                                     # listed, unreadable
        monkeypatch.setattr(oo.subprocess, "run", _ps(rc, stdout, stderr))
        with pytest.raises(RuntimeError):
            s.proc(501)


def test_a_failed_ps_is_never_reported_as_a_clean_unload(tmp_path, monkeypatch, capsys):
    """(2) The nightly must not say "unloaded … (no runner … is left)" when ps could not be run."""
    class RealPs(Fake):
        def proc(self, pid): return oo.System.proc(self, pid)
    f = Fake(); f.runner(89679)
    snap = tmp_path / "s.json"; out = tmp_path / "r.json"
    oo.main(["snapshot", "--host", HOST, "--out", str(snap)], f)
    capsys.readouterr()
    monkeypatch.setattr(oo.subprocess, "run", _ps(1, "", "ps: Operation not permitted"))
    g = RealPs(); g.runner(89679)
    assert oo.main(["reap", "--host", HOST, "--model", "m", "--snapshot", str(snap), "--out", str(out)], g) == 0
    printed = capsys.readouterr().out
    assert g.signals == []
    assert json.loads(out.read_text())["status"] == "error", out.read_text()
    assert "NOT CHECKED" in printed and "unloaded" not in printed, printed


def test_a_signal_already_sent_stays_on_the_row_when_the_check_then_fails():
    """(3) TERM was delivered, then ps failed: the row keeps signal TERM and says the outcome is unknown.
    The row was replaced by one with no signal at all."""
    class Flaky(Fake):
        def proc(self, pid):
            if pid == 501 and self.signals: raise RuntimeError("ps timed out")
            return super().proc(pid)
    f = Flaky(); f.runner(501); f.on_signal[501] = "ignore"
    r = run(f)
    assert f.signals == [(501, signal.SIGTERM)]
    row = r["rows"][0]
    assert row["pid"] == 501 and row.get("signal") == "TERM" and row["killed"] is False, row
    assert row["note"] == "after TERM: the check failed: ps timed out; whether it exited is not known", row
    assert r["status"] == "left"
    assert '"signal":"TERM"' in oo.report(HOST, "m", r)[-1]


def test_a_check_that_fails_before_any_signal_says_so_with_no_signal():
    """(3) The other side: no signal was sent, so the row carries none."""
    class Flaky(Fake):
        def loaded(self, host): raise RuntimeError("boom")
    f = Flaky(); f.runner(501)
    r = run(f)
    assert f.signals == [] and "signal" not in r["rows"][0] and r["rows"][0]["note"] == "the check failed: boom"


# ── review of 9c0312b2b (GH #554): two more things the report said without evidence ──

class GoneAtTheSignal(Fake):
    """The runner exits by itself between orphan_refusal's last look and the signal: kill(2) says ESRCH.
    `attempts` are the calls; `signals` stays what was DELIVERED. `esrch_on` = which signals find nothing."""

    def __init__(self, esrch_on=(signal.SIGTERM, signal.SIGKILL)):
        super().__init__()
        self.attempts, self.esrch_on = [], esrch_on

    def signal(self, pid, sig):
        self.attempts.append((pid, sig))
        if sig in self.esrch_on:
            self.procs.pop(pid, None)
            raise ProcessLookupError(3, "No such process")
        super().signal(pid, sig)


def test_a_signal_that_found_no_process_is_not_reported_as_a_kill():
    """ESRCH means NO signal was delivered: the runner left by itself, the same fact as #554 fault 1 a few
    ms later. The row said signal TERM / killed True, the log "KILLED orphaned ollama runner(s)
    501(145.0 GB,TERM)", and the banner counted a kill."""
    f = GoneAtTheSignal(); f.runner(501)
    r = run(f)
    assert f.attempts == [(501, signal.SIGTERM)] and f.signals == []          # one attempt, nothing delivered
    lines = oo.report(HOST, "m", r)
    assert not any(l.startswith("hallie replay: KILLED") for l in lines), lines
    assert all(row.get("signal") is None for row in r["rows"]), r
    assert r == {"status": "clean", "reason": "", "rows": []}, r
    assert lines == [f"hallie replay: m unloaded from {HOST} (no runner from before the unload is left)"], lines


def test_a_kill_that_found_no_process_leaves_the_kill_to_the_term_that_was_delivered():
    """TERM was delivered and the runner outlived the grace period; the KILL then found no process. It was
    killed, by TERM: the row keeps signal TERM (KILL was never delivered) and has no "survived" note."""
    f = GoneAtTheSignal(esrch_on=(signal.SIGKILL,)); f.runner(501); f.on_signal[501] = "ignore"
    r = run(f)
    assert f.signals == [(501, signal.SIGTERM)] and f.attempts[-1] == (501, signal.SIGKILL)
    assert r["status"] == "killed", r
    assert r["rows"] == [{"pid": 501, "comm": "ollama", "rss_gb": 145.0, "stat": "S", "killed": True, "signal": "TERM"}], r
    lines = oo.report(HOST, "m", r)
    assert len(lines) == 1 and lines[0].startswith("hallie replay: KILLED orphaned ollama runner(s) 501(145.0 GB,TERM)"), lines


def test_one_runner_gone_at_the_signal_and_the_other_killed():
    """The one the signal did not find has no row; the orphan's row and line are unchanged."""
    class OneGone(Fake):
        def signal(self, pid, sig):
            if pid == 500:
                self.procs.pop(pid, None)
                raise ProcessLookupError(3, "No such process")
            super().signal(pid, sig)
    f = OneGone(); f.runner(500); f.runner(501)
    r = run(f)
    assert f.signals == [(501, signal.SIGTERM)]
    assert r["status"] == "killed" and [x["pid"] for x in r["rows"]] == [501], r


class PsFailsAfterTheSignal(Fake):
    def proc(self, pid):
        if pid == 501 and any(p == 501 for p, _ in self.signals):
            raise RuntimeError("ps timed out")
        return super().proc(pid)


def test_a_row_whose_outcome_is_unknown_is_not_printed_as_still_alive_and_not_killed():
    """TERM was delivered (and in fact killed it), then ps failed. The row is honest ("whether it exited is
    not known"); the line it was printed under stated two things nobody observed: "is still alive" and
    "was not killed". It has its own line, which hallie_replay_alert.py keys on."""
    import hallie_replay_alert as alert
    f = PsFailsAfterTheSignal(); f.runner(501); f.on_signal[501] = "die"
    r = run(f)
    assert f.signals == [(501, signal.SIGTERM)] and 501 not in f.procs
    row = r["rows"][0]
    assert row["note"].endswith("whether it exited is not known") and row["killed"] is False and row["signal"] == "TERM", row
    assert r["status"] == "left"                                      # never "clean", never "killed"
    lines = oo.report(HOST, "m", r)
    assert len(lines) == 1, lines
    assert "is still alive" not in lines[0] and "was not killed" not in lines[0], lines[0]
    assert lines[0].startswith("hallie replay: WARNING — runner state NOT KNOWN after the unload"), lines[0]
    assert lines[0].startswith(alert.UNKNOWN) and not lines[0].startswith(alert.ALIVE)
    assert '"pid":501' in lines[0] and '"signal":"TERM"' in lines[0]


def test_a_survivor_an_unknown_and_a_kill_each_get_their_own_true_line():
    """Three runners, three outcomes: each row is printed once, under the words that are true for it, and
    every WARNING line starts with a prefix the banner keys on (nothing stops alerting)."""
    import hallie_replay_alert as alert
    f = PsFailsAfterTheSignal(); f.runner(500); f.runner(501); f.runner(502); f.on_signal[502] = "ignore"
    r = run(f)
    assert [(x["pid"], x["killed"]) for x in r["rows"]] == [(500, True), (501, False), (502, False)], r
    assert r["status"] == "left"
    lines = oo.report(HOST, "m", r)
    killed, alive, unknown = lines
    assert killed.startswith(alert.KILLED) and "500(" in killed and "501(" not in killed and "502(" not in killed
    assert alive.startswith(alert.ALIVE) and '"pid":502' in alive and '"pid":501' not in alive
    assert unknown.startswith(alert.UNKNOWN) and '"pid":501' in unknown and '"pid":502' not in unknown


def test_every_row_that_was_not_killed_is_printed_under_a_prefix_the_banner_reads():
    """Isolation: whatever a not-killed row holds (a note from an older script, no note, an odd outcome
    value), it is printed, exactly once, under ALIVE or UNKNOWN."""
    import hallie_replay_alert as alert
    odd = [{"pid": 1, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": False},
           {"pid": 2, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": False, "outcome": "unknown"},
           {"pid": 3, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": False, "outcome": 7, "note": "x"},
           {"pid": 4, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": False, "outcome": None}]
    lines = oo.report(HOST, "m", {"status": "left", "reason": "", "rows": odd})
    assert all(l.startswith((alert.ALIVE, alert.UNKNOWN)) for l in lines), lines
    for pid in (1, 2, 3, 4):
        assert sum(l.count(f'"pid":{pid},') for l in lines) == 1, (pid, lines)
    assert [l.startswith(alert.UNKNOWN) for l in lines] == [False, True] and '"pid":2,' in lines[1]


def test_a_hundred_thousand_rows_are_reported_inside_the_time_budget():
    """Scale: the report is linear in the rows (it is built once a night, from a handful)."""
    import time
    rows = [{"pid": i, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": i % 3 == 0,
             **({"outcome": "unknown"} if i % 3 == 1 else {})} for i in range(100_000)]
    t = time.monotonic()
    lines = oo.report(HOST, "m", {"status": "left", "reason": "", "rows": rows})
    assert len(lines) == 3 and time.monotonic() - t < 5.0
