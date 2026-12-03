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
    assert s.proc(999_999) is None
    child = subprocess.Popen(["/usr/bin/true"])
    for _ in range(50):
        z = s.proc(child.pid)
        if z is not None and z.zombie:
            break
        time.sleep(0.05)
    child.wait()
    assert z is not None and z.zombie, z
