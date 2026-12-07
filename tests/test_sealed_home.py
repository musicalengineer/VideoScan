"""scripts/sealed_home.py — the test hosts' home: a COPY of the real App Support, never the real one
(DECISIONS 2026-11-22: tests never open the real catalog; they use a synthetic catalog or an injected copy)."""
from __future__ import annotations

import importlib.util
import os
import sqlite3
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sealed_home", ROOT / "scripts" / "sealed_home.py")
sh = importlib.util.module_from_spec(spec)
sys.modules["sealed_home"] = sh
spec.loader.exec_module(sh)


def live_db(path: Path, rows: int) -> sqlite3.Connection:
    """A WAL-mode database with `rows` committed rows still in its -wal (as the running app leaves it)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    c = sqlite3.connect(str(path))
    c.execute("PRAGMA journal_mode=WAL")
    c.execute("PRAGMA wal_autocheckpoint=0")
    c.execute("CREATE TABLE r(id INTEGER PRIMARY KEY, v TEXT)")
    c.executemany("INSERT INTO r(v) VALUES (?)", [(f"row{i}",) for i in range(rows)])
    c.commit()
    return c                                    # held open: the WAL is not checkpointed


def snapshot(root: Path) -> dict:
    return {str(p.relative_to(root)): (p.stat().st_size, p.stat().st_mtime_ns, p.read_bytes())
            for p in sorted(root.rglob("*")) if p.is_file()}


def test_the_sealed_home_holds_a_copy_of_app_support_and_the_real_one_is_never_written(tmp_path):
    real = tmp_path / "real" / "Library" / "Application Support" / "VideoScan"
    keep = live_db(real / "catalog.sqlite", 50)
    (real / "catalog.cutover").write_text("")          # the latch the catalog door requires (catalog_db.preflight)
    live_db(real / "viewer-catalog" / "catalog.sqlite", 7).close()
    (real / "family-tree" / "compiled").mkdir(parents=True)
    (real / "family-tree" / "compiled" / "tree.json").write_text('{"people": 3}')
    assert (real / "catalog.sqlite-wal").exists(), "fixture: the live catalog has a WAL"
    before = snapshot(tmp_path / "real")

    home = sh.prepare(tmp_path / "run" / "home", real_home=tmp_path / "real")
    copy = home / "Library" / "Application Support" / "VideoScan"
    assert not (copy / "catalog.sqlite-wal").exists(), "a cloned -wal beside a backed-up database"
    # the copy: every committed row (WAL included), the other files, the standard folders
    with sqlite3.connect(str(copy / "catalog.sqlite")) as c:
        assert c.execute("SELECT count(*) FROM r").fetchone()[0] == 50
        assert c.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
    with sqlite3.connect(str(copy / "viewer-catalog" / "catalog.sqlite")) as c:
        assert c.execute("SELECT count(*) FROM r").fetchone()[0] == 7
    assert (copy / "family-tree" / "compiled" / "tree.json").read_text() == '{"people": 3}'
    for sub in ("Logs", "Preferences", "Caches"):
        assert (home / "Library" / sub).is_dir()
    # writing through the copy never reaches the real files
    with sqlite3.connect(str(copy / "catalog.sqlite")) as c:
        c.execute("DELETE FROM r")
    (copy / "family-tree" / "compiled" / "tree.json").write_text("changed")
    keep.close()
    after = snapshot(tmp_path / "real")
    for name in ("family-tree/compiled/tree.json",):
        assert before["Library/Application Support/VideoScan/" + name] == after["Library/Application Support/VideoScan/" + name]
    with sqlite3.connect(f"file:{real / 'catalog.sqlite'}?mode=ro", uri=True) as c:
        assert c.execute("SELECT count(*) FROM r").fetchone()[0] == 50, "the real catalog lost rows"


def test_no_real_app_support_gives_an_empty_sealed_home(tmp_path):
    home = sh.prepare(tmp_path / "home", real_home=tmp_path / "nobody")
    assert (home / "Library" / "Application Support").is_dir()
    assert not (home / "Library" / "Application Support" / "VideoScan").exists()


def test_the_sealed_home_is_refused_inside_the_real_home_library(tmp_path):
    real = tmp_path / "real"
    (real / "Library" / "Application Support" / "VideoScan").mkdir(parents=True)
    for bad in (real / "Library" / "Application Support" / "x", real):
        try:
            sh.prepare(bad, real_home=real)
        except sh.Refused:
            continue
        raise AssertionError(f"a sealed home at {bad} was accepted")


def test_a_sealed_home_under_the_real_caches_is_allowed(tmp_path):
    # RED 2026-11-22 (the first full run with the copy): run_tests keeps its runs in ~/Library/Caches;
    # "anywhere inside ~/Library" was refused, the app phase started no host and ran zero tests.
    real = tmp_path / "real"
    (real / "Library" / "Application Support" / "VideoScan").mkdir(parents=True)
    home = sh.prepare(real / "Library" / "Caches" / "videoscan-runall" / "runs" / "r1" / "home", real_home=real)
    assert (home / "Library" / "Application Support").is_dir()
    for bad in (real / "Library" / "Logs" / "x", real / "Library" / "Preferences" / "x"):
        try:
            sh.prepare(bad, real_home=real)
        except sh.Refused:
            continue
        raise AssertionError(f"a sealed home at {bad} was accepted")


def test_the_copied_catalog_opens_read_only_as_the_production_shape_tests_open_it(tmp_path):
    # RED 2026-11-22 (full run with the copy, c6bbe6765): 13 production-shape tests take a .backup of
    # "the live catalog" through a READ-ONLY open; a WAL-mode copy with no -shm cannot be opened read-only
    # ("unable to open database file", sqlite3_backup_step 14). The copy is left in rollback-journal mode.
    real = tmp_path / "real" / "Library" / "Application Support" / "VideoScan"
    keep = live_db(real / "catalog.sqlite", 9)
    (real / "catalog.cutover").write_text("")
    home = sh.prepare(tmp_path / "run" / "home", real_home=tmp_path / "real")
    keep.close()
    copy = home / "Library" / "Application Support" / "VideoScan" / "catalog.sqlite"
    assert list(copy.read_bytes()[18:20]) == [1, 1], "the copy is left in WAL mode (header bytes 18-19)"
    import subprocess
    p = subprocess.run(["/usr/bin/sqlite3", f"file:{copy}?mode=ro", f".backup '{tmp_path / 'cli.sqlite'}'"],
                       capture_output=True, text=True)
    assert p.returncode == 0, f"the system sqlite3 cannot back up the copy read-only: {p.stderr.strip()}"
    ro = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
    try:
        assert ro.execute("SELECT count(*) FROM r").fetchone()[0] == 9
        out = sqlite3.connect(str(tmp_path / "b.sqlite"))
        ro.backup(out)                                   # what the tests' sqlite3 .backup does
        assert out.execute("SELECT count(*) FROM r").fetchone()[0] == 9
        out.close()
    finally:
        ro.close()


def test_the_model_cache_is_cloned_into_the_sealed_home(tmp_path):
    # 2026-11-22 (full sealed run 8ad9b0c7e: GREEN, but 2 SigLIP tests skipped — their weights live in
    # ~/.cache/huggingface, outside App Support). Public model files: cloned, never written back.
    real = tmp_path / "real"
    w = real / ".cache" / "huggingface" / "hub" / "models--google--siglip2" / "model.safetensors"
    w.parent.mkdir(parents=True)
    w.write_bytes(b"weights")
    home = sh.prepare(tmp_path / "home", real_home=real)
    copy = home / ".cache" / "huggingface" / "hub" / "models--google--siglip2" / "model.safetensors"
    assert copy.read_bytes() == b"weights"
    copy.write_bytes(b"changed")
    assert w.read_bytes() == b"weights", "a write to the clone reached the real model cache"


def test_the_sealed_home_has_its_own_tmp_and_leftovers_are_reported_by_prefix(tmp_path):
    # 2026-11-23: test hosts used the system temp dir; tests that never removed their folders left
    # ~18 GB there (MediaRepairEngineTests, SigVerify-…, CouplePortraitTests-…). The sealed home has its own
    # tmp (removed with it), and what a run leaves there is REPORTED by prefix — a leak is a bug.
    home = sh.prepare(tmp_path / "home", real_home=tmp_path / "nobody")
    tmp = home / "tmp"
    assert tmp.is_dir()
    for name in ("SigVerify-8F0C2E4B-1111-2222-3333-444455556666", "SigVerify-0A0B0C0D-1111-2222-3333-444455556666",
                 "test_media_repair_repeated_9D9D9D9D-1111-2222-3333-444455556666", "VideoScanTestLogs-31337"):
        (tmp / name).mkdir()
    (tmp / "SigVerify-8F0C2E4B-1111-2222-3333-444455556666" / "duplicate.mov").write_bytes(b"x" * 2048)
    report = sh.leftovers(tmp)
    assert [(r.prefix, r.count) for r in report][:1] == [("SigVerify-<id>", 2)], report
    assert {r.prefix for r in report} == {"SigVerify-<id>", "test_media_repair_repeated_<id>", "VideoScanTestLogs-<id>"}
    assert report[0].bytes >= 2048
    assert sh.leftovers(tmp_path / "absent") == []


def test_the_sealed_tmp_carries_the_runners_marker_and_the_report_ignores_it(tmp_path):
    # Codex 2026-11-23 #352 P1-1: TestHostScratch trusts VIDEOSCAN_TEST_TMP as a removal root only when it carries
    # the runner's marker (.videoscan-test-tmp) — the sealed tmp must carry it, and it is not a leftover.
    home = sh.prepare(tmp_path / "home", real_home=tmp_path / "nobody")
    assert (home / "tmp" / ".videoscan-test-tmp").is_file()
    assert sh.leftovers(home / "tmp") == [], "the marker is reported as a test's leftover"


def test_the_marker_never_follows_a_symlink_and_a_symlinked_tmp_is_refused(tmp_path):
    # Codex 2026-11-23 (runner deletion review) P1: write_text on an existing symlinked marker truncated its target.
    outside = tmp_path / "outside.txt"
    outside.write_text("precious")
    home = tmp_path / "home"
    (home / "tmp").mkdir(parents=True)
    (home / "tmp" / ".videoscan-test-tmp").symlink_to(outside)
    try:
        sh.prepare(home, real_home=tmp_path / "nobody")
        refused = False
    except sh.Refused:
        refused = True
    assert outside.read_text() == "precious", "the marker write followed a symlink and truncated its target"
    assert refused
    home2 = tmp_path / "home2"
    home2.mkdir()
    (tmp_path / "elsewhere").mkdir()
    (home2 / "tmp").symlink_to(tmp_path / "elsewhere")
    try:
        sh.prepare(home2, real_home=tmp_path / "nobody")
        raise AssertionError("a symlinked tmp was accepted")
    except sh.Refused:
        pass
    assert not (tmp_path / "elsewhere" / ".videoscan-test-tmp").exists()


def test_a_prepared_home_carries_its_owner_proof(tmp_path):
    home = sh.prepare(tmp_path / "home", real_home=tmp_path / "nobody")
    owner = home / ".videoscan-sealed-home"
    assert owner.is_file() and not owner.is_symlink()
    assert owner.read_text().split()[0] == str(os.getpid())


def test_a_home_that_is_itself_a_symlink_is_refused_and_nothing_is_written_through_it(tmp_path):
    # Codex 2026-11-23 (runner deletion review, round 2) P1: only components BENEATH home were checked.
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "sentinel.txt").write_text("keep")
    (tmp_path / "run").mkdir()
    (tmp_path / "run" / "home").symlink_to(outside)
    try:
        sh.prepare(tmp_path / "run" / "home", real_home=tmp_path / "nobody")
        raise AssertionError("a symlinked home was accepted")
    except sh.Refused:
        pass
    assert sorted(p.name for p in outside.iterdir()) == ["sentinel.txt"], "something was written through the link"


# ---- `run`: allocate a sealed home, run one command in it, free it (2026-11-23: every lane sealed) ----

import json as _json
import signal as _signal
import subprocess as _subprocess
import time as _time

SCRIPT = ROOT / "scripts" / "sealed_home.py"
# The child: records what it was given and whether the home it was pointed at exists and is a sealed home.
PROBE = r'''
import json, os, sys
keys = ("HOME", "CFFIXED_USER_HOME", "TMPDIR", "VIDEOSCAN_TEST_TMP")
env = {k: os.environ.get(k) for k in keys} | {"TEST_RUNNER_" + k: os.environ.get("TEST_RUNNER_" + k) for k in keys}
home = env["TEST_RUNNER_HOME"] or env["HOME"]
env["owner"] = os.path.isfile(os.path.join(home, ".videoscan-sealed-home"))
env["logs"] = os.path.isdir(os.path.join(home, "Library", "Logs"))
env["app"] = os.path.isdir(os.path.join(home, "Library", "Application Support", "VideoScan"))
json.dump(env, open(sys.argv[1], "w"))
sys.exit(int(sys.argv[2]))
'''


def _run(tmp_path, opts, rc=0, source=None):
    out = tmp_path / "probe.json"
    env = dict(os.environ, HOME="/Users/the-real-home", TMPDIR=str(tmp_path / "t") + "/")
    (tmp_path / "t").mkdir(exist_ok=True)
    if source:
        env["VIDEOSCAN_SEAL_SOURCE_HOME"] = str(source)
    p = _subprocess.run([sys.executable, str(SCRIPT), "run", *opts, "--", sys.executable, "-c", PROBE, str(out), str(rc)],
                        env=env, capture_output=True, text=True, timeout=60)
    return p, _json.loads(out.read_text())


def test_run_hands_the_test_runner_a_sealed_home_keeps_its_own_home_and_frees_it(tmp_path):
    p, got = _run(tmp_path, ["--empty"], rc=3)
    assert p.returncode == 3, p.stderr                       # the command's code, unchanged
    home = got["TEST_RUNNER_HOME"]
    assert home and home != "/Users/the-real-home" and got["owner"] and got["logs"], got
    assert got["TEST_RUNNER_CFFIXED_USER_HOME"] == home
    assert got["TEST_RUNNER_TMPDIR"] == got["TEST_RUNNER_VIDEOSCAN_TEST_TMP"] == home + "/tmp/"
    assert got["HOME"] == "/Users/the-real-home", "xcodebuild itself must keep the real home (its caches)"
    assert not got["app"], "--empty copies nothing"
    assert not Path(home).exists(), "the sealed home was not freed"
    # allocated in the per-user temp dir, NOT $TMPDIR (here a stand-in for a run's --out folder): the app's icon
    # guard trusts a test temp root only there, in /private/tmp or ~/Library/Caches (M4 2026-11-24)
    assert Path(home).parent == Path(os.confstr(65537)).resolve(), home
    assert not home.startswith(str(tmp_path / "t")), "allocated under $TMPDIR"


def test_run_plain_points_the_process_itself_at_the_home_and_copies_app_support_by_default(tmp_path):
    src = tmp_path / "src"
    (src / "Library" / "Application Support" / "VideoScan").mkdir(parents=True)
    p, got = _run(tmp_path, ["--plain"], source=src)
    assert p.returncode == 0, p.stderr
    home = got["HOME"]
    assert home != "/Users/the-real-home" and got["CFFIXED_USER_HOME"] == home and got["owner"], got
    assert got["VIDEOSCAN_TEST_TMP"] == home + "/tmp/" and got["TEST_RUNNER_HOME"] is None
    assert got["app"], "a copy of App Support by default"
    assert not Path(home).exists()


def test_a_stopped_run_frees_its_home_and_stops_its_child(tmp_path):
    marker = tmp_path / "home.txt"
    child = f"import os, time; open({str(marker)!r}, 'w').write(os.environ['TEST_RUNNER_HOME']); time.sleep(60)"
    p = _subprocess.Popen([sys.executable, str(SCRIPT), "run", "--empty", "--", sys.executable, "-c", child],
                          stderr=_subprocess.PIPE, start_new_session=True)
    for _ in range(200):
        if marker.exists() and marker.read_text():
            break
        _time.sleep(0.05)
    home = Path(marker.read_text())
    assert home.is_dir()
    os.kill(p.pid, _signal.SIGTERM)                          # the wrapper only, as a lane's watchdog would
    assert p.wait(30) == 128 + _signal.SIGTERM
    assert not home.exists(), "a stopped run left its sealed home behind"


def test_run_without_a_command_is_a_usage_error(tmp_path):
    p = _subprocess.run([sys.executable, str(SCRIPT), "run", "--"], capture_output=True, text=True, timeout=30)
    assert p.returncode == 2 and "usage" in p.stderr


# ---- #555: the source path in the read-only URI; a SIGKILLed run's home ----

def test_a_live_database_under_a_folder_with_uri_characters_is_backed_up_and_nothing_is_made_beside_it(tmp_path):
    # #555: the read-only URI was built from the bare path. '?' ended the path, '#' ended the query (so mode=ro
    # was never read), '%' began an escape: the open failed — or made a new empty file in the SOURCE.
    real = tmp_path / "real" / "Library" / "Application Support" / "VideoScan"
    odd = real / "100% mine? #1"
    keep = live_db(odd / "notes.sqlite", 5)
    before = sorted(str(q.relative_to(real)) for q in real.rglob("*"))
    home = sh.prepare(tmp_path / "run" / "home", real_home=tmp_path / "real")
    after = sorted(str(q.relative_to(real)) for q in real.rglob("*"))
    keep.close()
    assert after == before, f"the copy wrote in the source: {sorted(set(after) - set(before))}"
    copy = home / "Library" / "Application Support" / "VideoScan" / "100% mine? #1" / "notes.sqlite"
    assert not Path(str(copy) + "-wal").exists(), "the live database was cloned, not backed up"
    with sqlite3.connect(str(copy)) as c:
        assert c.execute("SELECT count(*) FROM r").fetchone()[0] == 5


def _fake_run_home(parent, tail, owner_pid, pgid="same"):
    """A folder as `run` leaves it. The owner file names the run's pid and its process group (`pgid`: "same" = the
    pid's own number — for a reaped pid, a group nobody is in; None = no group line, as a file `run` did not write)."""
    d = parent / f"videoscan-sealed-home-{tail}"
    (d / "Library").mkdir(parents=True)
    (d / "keep.txt").write_text("keep")
    if owner_pid is not None:
        group = "" if pgid is None else f"pgid {owner_pid if pgid == 'same' else pgid}\n"
        (d / ".videoscan-sealed-home").write_text(f"{owner_pid} sealed home made by scripts/sealed_home.py\n{group}")
    return d


def _dead_pid() -> int:
    p = _subprocess.Popen(["/usr/bin/true"])
    p.wait()
    return p.pid


def test_only_a_run_home_proven_ours_dead_and_unused_is_freed(tmp_path):
    # #555: a SIGKILLed `sealed_home.py run` left its home (a copy of App Support) with no sweeper. The sweep frees
    # a folder only on proof: the run's name with its pid, the owner file naming the same pid, that pid gone,
    # and nobody holding the owner file's lock (a child that outlived the run still uses the home).
    gone = _subprocess.Popen(["/usr/bin/true"])
    gone.wait()
    dead = gone.pid
    stale = _fake_run_home(tmp_path, f"{dead}-abc12345", dead)
    alive = _fake_run_home(tmp_path, f"{os.getpid()}-def12345", os.getpid())
    unowned = _fake_run_home(tmp_path, f"{dead}-noowner1", None)
    wrong = _fake_run_home(tmp_path, f"{dead}-wrongpid", dead + 1)
    legacy = _fake_run_home(tmp_path, "abc12345", dead)                    # the name before #555: no pid in it
    linked = _fake_run_home(tmp_path, f"{dead}-linked12", None)
    (tmp_path / "owner-elsewhere").write_text(f"{dead} sealed home\n")
    (linked / ".videoscan-sealed-home").symlink_to(tmp_path / "owner-elsewhere")
    in_use = _fake_run_home(tmp_path, f"{dead}-inuse123", dead)
    held = sh.hold_home(in_use)                                            # as a surviving child holds it
    try:
        sh.free_dead_runs_homes(tmp_path)
        assert not stale.exists(), "a dead run's home was not freed"
        for kept in (alive, unowned, wrong, legacy, linked, in_use):
            assert (kept / "keep.txt").read_text() == "keep", f"{kept.name} was freed without proof"
    finally:
        os.close(held)
    sh.free_dead_runs_homes(tmp_path)
    assert not in_use.exists(), "freed once nothing holds it"
    assert (tmp_path / "owner-elsewhere").exists()


def test_a_killed_runs_home_is_kept_while_its_child_lives_and_freed_by_the_next_run_after(tmp_path):
    # #555, end to end: SIGKILL cannot be caught, so the run's `finally` never frees the home.
    marker = tmp_path / "child.txt"
    child = (f"import os, time; open({str(marker)!r}, 'w').write(os.environ['TEST_RUNNER_HOME'] + '\\n' + "
             f"str(os.getpid()) + '\\n'); time.sleep(120)")
    p = _subprocess.Popen([sys.executable, str(SCRIPT), "run", "--empty", "--", sys.executable, "-c", child],
                          stderr=_subprocess.DEVNULL, start_new_session=True)
    for _ in range(400):
        if marker.exists() and marker.read_text().count("\n") == 2:
            break
        _time.sleep(0.05)
    home, child_pid = Path(marker.read_text().split("\n")[0]), int(marker.read_text().split("\n")[1])

    def next_run():
        done = _subprocess.run([sys.executable, str(SCRIPT), "run", "--empty", "--", "/usr/bin/true"],
                               capture_output=True, text=True, timeout=60)
        assert done.returncode == 0, done.stderr

    try:
        try:
            os.kill(p.pid, _signal.SIGKILL)                  # this test's own wrapper
            p.wait(30)
            assert home.is_dir()
            next_run()
            assert home.is_dir(), "freed while the killed run's child still used it"
        finally:
            os.kill(child_pid, _signal.SIGKILL)              # this test's own child (re-parented to launchd)
        for _ in range(400):
            try:
                os.kill(child_pid, 0)
            except ProcessLookupError:
                break
            _time.sleep(0.05)
        next_run()
        assert not home.exists(), "a SIGKILLed run's sealed home was never freed"
    finally:
        if home.name.startswith("videoscan-sealed-home-"):   # a red run must not leak the folder this test made
            import shutil
            shutil.rmtree(home, ignore_errors=True)


# ---- review of fa42a737b (the sweep, a new deleter): the reviewer's red tests, adopted ----

def _gone(pid: int, seconds: float = 20.0) -> None:
    end = _time.monotonic() + seconds
    while _time.monotonic() < end:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        _time.sleep(0.05)


def test_a_home_still_used_by_a_grandchild_is_kept(tmp_path):
    # The lock proves "in use" only for a process that KEPT the fd. Anything the direct child starts with fds closed
    # (Python's default close_fds, Foundation's Process) does not hold it: once the runner and its direct child are
    # killed the next run freed the home under a live test process. Now the run's process GROUP is asked too.
    marker = tmp_path / "grandchild.txt"
    grandchild = (f"import os, time; open({str(marker)!r}, 'w').write(os.environ['TEST_RUNNER_HOME'] + '\\n' + "
                  f"str(os.getpid()) + '\\n' + str(os.getppid()) + '\\n'); time.sleep(120)")
    middle = f"import subprocess, sys; subprocess.Popen([sys.executable, '-c', {grandchild!r}]).wait()"
    env = dict(os.environ, VIDEOSCAN_SEAL_SOURCE_HOME=str(tmp_path / "no-real-home"))
    (tmp_path / "no-real-home").mkdir()
    runner = _subprocess.Popen([sys.executable, str(SCRIPT), "run", "--empty", "--", sys.executable, "-c", middle],
                               stderr=_subprocess.DEVNULL, start_new_session=True, env=env)
    for _ in range(400):
        if marker.exists() and marker.read_text().count("\n") == 3:
            break
        _time.sleep(0.05)
    home, grand_pid, middle_pid = marker.read_text().split("\n")[:3]
    home, grand_pid, middle_pid = Path(home), int(grand_pid), int(middle_pid)
    import shutil
    try:
        os.kill(runner.pid, _signal.SIGKILL)          # this test's own runner
        runner.wait(30)
        os.kill(middle_pid, _signal.SIGKILL)          # this test's own direct child
        _gone(middle_pid)
        os.kill(grand_pid, 0)                         # the grandchild lives, HOME still pointing at the home
        assert home.is_dir()
        nxt = _subprocess.run([sys.executable, str(SCRIPT), "run", "--empty", "--", "/usr/bin/true"],
                              capture_output=True, text=True, timeout=60, env=env)
        assert nxt.returncode == 0, nxt.stderr
        assert home.is_dir(), f"freed while process {grand_pid} (a grandchild of the killed run) still runs with HOME={home}"
        os.kill(grand_pid, _signal.SIGKILL)           # this test's own grandchild: now nothing uses the home
        _gone(grand_pid)
        nxt = _subprocess.run([sys.executable, str(SCRIPT), "run", "--empty", "--", "/usr/bin/true"],
                              capture_output=True, text=True, timeout=60, env=env)
        assert not home.exists(), f"kept after its whole group was gone: {nxt.stderr}"
        assert home.name in nxt.stderr, "freed, and the run that freed it did not say so"
    finally:
        for pid in (grand_pid, middle_pid):
            try:
                os.kill(pid, _signal.SIGKILL)         # this test's own processes
            except ProcessLookupError:
                pass
        if home.name.startswith("videoscan-sealed-home-"):
            shutil.rmtree(home, ignore_errors=True)


def test_a_descendant_that_left_the_runs_group_is_a_known_limit_of_the_sweep(tmp_path):
    # KNOWN LIMIT, pinned so it is never mistaken for covered: a descendant that closed the lock fd AND left the
    # run's process group (its own session: a daemon, a test host started through launchd / testmanagerd) is seen
    # by neither proof. Finding it would take a scan of every process's environment — not done (review round 2).
    gone = _dead_pid()
    home = _fake_run_home(tmp_path, f"{gone}-detached", gone)
    code = "import os, sys, time; os.closerange(3, 256); print('up', flush=True); time.sleep(120)"
    detached = _subprocess.Popen([sys.executable, "-c", code], start_new_session=True, stdout=_subprocess.PIPE,
                                 env=dict(os.environ, HOME=str(home)))
    try:
        assert detached.stdout.readline().strip() == b"up"
        sh.free_dead_runs_homes(tmp_path)
        assert not home.exists(), "the limit moved: the sweep now sees a detached user — rewrite this test as a keep"
    finally:
        detached.kill()                               # this test's own process
        detached.wait()


def test_an_owner_file_that_is_a_fifo_does_not_hang_the_sweep(tmp_path):
    # os.open(O_RDONLY|O_NOFOLLOW) of a FIFO blocks until a writer comes; the S_ISREG check was never reached.
    # One such folder in the temp dir and every `sealed_home.py run` hung before it started.
    pid = _dead_pid()
    d = tmp_path / f"videoscan-sealed-home-{pid}-fifo1234"
    d.mkdir()
    os.mkfifo(d / ".videoscan-sealed-home")
    code = (f"import importlib.util, pathlib; s = importlib.util.spec_from_file_location('m', {str(SCRIPT)!r}); "
            f"m = importlib.util.module_from_spec(s); s.loader.exec_module(m); m.free_dead_runs_homes(pathlib.Path({str(tmp_path)!r}))")
    try:
        p = _subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=10)
    except _subprocess.TimeoutExpired:
        raise AssertionError("the sweep hung opening an owner file that is a FIFO (no O_NONBLOCK before the S_ISREG check)")
    assert p.returncode == 0, p.stderr
    assert d.is_dir(), "a folder whose owner file is a FIFO was freed"


def test_a_folder_named_with_a_number_no_pid_can_be_does_not_stop_the_run(tmp_path):
    # os.kill(<a number past C int>, 0) raises OverflowError, which is not an OSError: the sweep (and so `run`,
    # which calls it first) died with a traceback and no lane ran until the folder was removed.
    huge = 10 ** 20
    d = _fake_run_home(tmp_path, f"{huge}-abc12345", huge)
    try:
        sh.free_dead_runs_homes(tmp_path)
    except OverflowError as e:
        raise AssertionError(f"the sweep raised on a look-alike folder: {e}")
    assert d.is_dir(), "an unproven folder was freed"
    gone = _dead_pid()
    g = _fake_run_home(tmp_path, f"{gone}-hugegrp1", gone, pgid=huge)      # the same number as the GROUP
    sh.free_dead_runs_homes(tmp_path)
    assert g.is_dir(), "a folder whose group cannot be asked about was freed"


def test_a_removal_that_cannot_finish_keeps_the_proof_for_the_next_sweep(tmp_path, capsys):
    # rmtree(ignore_errors=True) removed the owner file with everything else it could. When one entry cannot be
    # removed (a read-only folder a test left, a locked file) the rest of the home stayed WITHOUT its proof, so no
    # later sweep ever freed it, and nothing was said. The proof goes last, and only when everything else went.
    import shutil
    pid = _dead_pid()
    d = _fake_run_home(tmp_path, f"{pid}-abc12345", pid)
    locked = d / "tmp" / "read-only-fixture"
    locked.mkdir(parents=True)
    (locked / "clip.mov").write_text("x")
    locked.chmod(0o500)
    try:
        sh.free_dead_runs_homes(tmp_path)
        assert not d.exists() or (d / ".videoscan-sealed-home").is_file(), (
            f"the home survived the sweep but its owner proof did not: left {sorted(str(p.relative_to(d)) for p in d.rglob('*'))}"
            " — no later sweep can free it")
        said = capsys.readouterr().err
        assert d.name in said and "could NOT" in said, f"a removal that did not finish was not said: {said!r}"
        locked.chmod(0o700)
        sh.free_dead_runs_homes(tmp_path)                    # the next sweep, the obstacle gone, finishes the job
        assert not d.exists(), "the kept proof did not let the next sweep free the home"
    finally:
        if locked.exists():
            locked.chmod(0o700)
        shutil.rmtree(d, ignore_errors=True)


def test_the_sweep_says_what_it_freed(tmp_path, capsys):
    # A deleter with no line: which home went, and on what proof, was in no log (CLAUDE.md rule 5 "nothing runs
    # silently"; rule 4 "one proof, one log line").
    pid = _dead_pid()
    d = _fake_run_home(tmp_path, f"{pid}-abc12345", pid)
    sh.free_dead_runs_homes(tmp_path)
    said = capsys.readouterr()
    assert not d.exists()
    assert d.name in said.err + said.out, "a dead run's home was deleted and nothing was printed"
    assert str(pid) in said.err, "the line does not name the run whose home it was"


def test_an_owner_file_with_no_group_line_is_not_a_runs_and_is_kept(tmp_path):
    # `run` always records its process group; a file without one was not written by a run (core_lane's homes,
    # `prepare <home>` by hand): the sweep has no in-use answer for it and keeps it.
    pid = _dead_pid()
    d = _fake_run_home(tmp_path, f"{pid}-nogroup1", pid, pgid=None)
    alive_group = _fake_run_home(tmp_path, f"{pid}-livegrp1", pid, pgid=os.getpgrp())   # this test's own group: in use
    sh.free_dead_runs_homes(tmp_path)
    assert d.is_dir() and alive_group.is_dir()


def test_a_run_killed_during_the_copy_leaves_a_home_the_next_run_frees(tmp_path):
    # Review round 2 asked: the lock is taken AFTER prepare's copy — is a run killed during the copy unsweepable?
    # No: the owner file is written before the copy and nobody holds its lock. Pinned end to end.
    src = tmp_path / "src"
    (src / "Library" / "Application Support" / "VideoScan").mkdir(parents=True)
    (src / "Library" / "Application Support" / "VideoScan" / "notes.txt").write_text("x")
    marker = tmp_path / "home.txt"
    code = (
        "import importlib.util, os, signal, sys\n"
        f"s = importlib.util.spec_from_file_location('sealed_home', {str(SCRIPT)!r}); m = importlib.util.module_from_spec(s)\n"
        "sys.modules['sealed_home'] = m; s.loader.exec_module(m)\n"
        "real_make, real_run = m.make_home, m.subprocess.run\n"
        "def make(*a, **k):\n"
        "    h = real_make(*a, **k)\n"
        f"    open({str(marker)!r}, 'w').write(str(h) + '\\n')\n"
        "    return h\n"
        "def run(cmd, **k):\n"
        "    if list(cmd[:2]) == ['/bin/cp', '-cR']:\n"
        "        os.kill(os.getpid(), signal.SIGKILL)     # the copy of App Support has begun: die here\n"
        "    return real_run(cmd, **k)\n"
        "m.make_home, m.subprocess.run = make, run\n"
        "m.run(['/usr/bin/true'])\n")
    env = dict(os.environ, VIDEOSCAN_SEAL_SOURCE_HOME=str(src))
    p = _subprocess.Popen([sys.executable, "-c", code], env=env, stderr=_subprocess.DEVNULL, start_new_session=True)
    assert p.wait(60) == -_signal.SIGKILL
    home = Path(marker.read_text().strip())
    import shutil
    try:
        assert home.is_dir() and (home / ".videoscan-sealed-home").is_file(), "the scene: a home left mid-prepare"
        nxt = _subprocess.run([sys.executable, str(SCRIPT), "run", "--empty", "--", "/usr/bin/true"],
                              capture_output=True, text=True, timeout=60, env=env)
        assert nxt.returncode == 0, nxt.stderr
        assert not home.exists(), "a run killed during prepare left a home no later run frees"
    finally:
        if home.name.startswith("videoscan-sealed-home-"):
            shutil.rmtree(home, ignore_errors=True)


# ---- review of 214ca932d's neighbours (#555 review D): three other read-only SQLite URI builders had the hole ----
# A '#' in the path ends the URI before ?mode=ro is read: SQLite opens (and CREATES, read-write) the path cut at
# the '#'. Kept here, beside sealed_home's own case of it. Nothing outside tmp_path is touched.

import pytest as _pytest

CASES = [("scripts/provenance_harvest.py", "load_catalog", 255),
         ("tools/video-llm-bench/bench.py", "open_readonly", 332),
         ("tools/household-roster/roster.py", "open_ro", 550)]


@_pytest.mark.parametrize("rel,name,line", CASES, ids=[f"{c[0]}:{c[2]}" for c in CASES])
def test_a_hash_in_the_path_does_not_open_and_create_another_file_read_write(tmp_path, rel, name, line, monkeypatch):
    monkeypatch.syspath_prepend(str((ROOT / rel).parent))
    monkeypatch.syspath_prepend(str(ROOT / "scripts"))
    spec = importlib.util.spec_from_file_location("under_review_" + name, ROOT / rel)
    module = importlib.util.module_from_spec(spec)
    monkeypatch.setitem(sys.modules, spec.name, module)      # dataclasses look the module up by name
    try:
        spec.loader.exec_module(module)
    except ImportError as e:
        _pytest.skip(f"{rel} needs a module this interpreter lacks: {e}")
    folder = tmp_path / "backups" / "catalog #2"
    folder.mkdir(parents=True)
    db = folder / "catalog.sqlite"
    with sqlite3.connect(str(db)) as c:
        c.execute("CREATE TABLE files (id INTEGER PRIMARY KEY, path TEXT)")
        c.execute("INSERT INTO files (path) VALUES ('a.mov')")
    before = sorted(str(p.relative_to(tmp_path)) for p in tmp_path.rglob("*"))
    try:
        got = getattr(module, name)(db if name == "open_readonly" else str(db))
        if isinstance(got, sqlite3.Connection):
            got.close()
    except sqlite3.Error:
        pass                                                 # load_catalog goes on to tables this fixture lacks
    after = sorted(str(p.relative_to(tmp_path)) for p in tmp_path.rglob("*"))
    assert after == before, (f"{rel}:{line} opened another path, read-write, and created it: "
                             f"{sorted(set(after) - set(before))}")


# ---- round 2 of the review (af3bf3c83): what the removal reaches; whose group is written ----

@_pytest.fixture
def attach_volume(tmp_path):
    """attach_volume(mount_point) -> True: a 4 MB disk image this test makes, mounted -nobrowse at `mount_point`.
    Every image attached is detached (-force) when the test ends, pass or fail; no hdiutil = the test is skipped."""
    mounted = []

    def attach(mount):
        mount.mkdir(parents=True, exist_ok=True)
        image = tmp_path / f"volume-{len(mounted)}.dmg"
        made = _vol_run(["/usr/bin/hdiutil", "create", "-size", "4m", "-fs", "HFS+", "-volname", "review555", str(image)])
        if made.returncode != 0:
            _pytest.skip(f"hdiutil create: {made.stderr.strip()[:200]}")
        mounted.append(mount)                                # before the attach: a half-made mount is detached too
        at = _vol_run(["/usr/bin/hdiutil", "attach", str(image), "-nobrowse", "-mountpoint", str(mount)])
        if at.returncode != 0:
            _pytest.skip(f"hdiutil attach: {at.stderr.strip()[:200]}")
        return True
    try:
        yield attach
    finally:
        for mount in mounted:
            _vol_run(["/usr/bin/hdiutil", "detach", str(mount), "-force"])


def _vol_run(cmd):
    import subprocess
    return subprocess.run(cmd, capture_output=True, text=True, timeout=120)


def test_a_volume_mounted_inside_a_dead_home_is_not_emptied(tmp_path, attach_volume, capsys):
    # _remove_home's rmtree did not stop at a mount point: a volume a test attached inside its sealed home (a disk
    # image under tmp/) was EMPTIED by the sweep; only the final rmdir of the mount point failed.
    # scripts/corpus_run.py has the rule for its own removals (_one_device, Codex #332 F2); the sweep follows it.
    pid = _dead_pid()
    d = _fake_run_home(tmp_path, f"{pid}-abc12345", pid)
    mount = d / "tmp" / "attached"
    attach_volume(mount)
    assert os.stat(mount).st_dev != os.stat(d).st_dev
    keep = mount / "on-the-volume.mov"
    keep.write_text("not the home's")
    sh.free_dead_runs_homes(tmp_path)
    assert keep.exists(), "the sweep crossed a mount point inside the dead home and deleted a file on ANOTHER volume"
    assert (d / ".videoscan-sealed-home").is_file() and (d / "keep.txt").exists(), "refused, yet part of the home went"
    said = capsys.readouterr().err
    assert d.name in said and "volume" in said, f"the refusal was not said: {said!r}"


def test_a_volume_a_test_left_mounted_in_its_home_is_not_emptied_when_the_run_ends(tmp_path, attach_volume):
    # The same trait in run()'s own `finally` (older than #555): shutil.rmtree(home) when the command has ended.
    # The command here leaves the volume this test attaches for it mounted under its sealed tmp.
    marker, go = tmp_path / "home.txt", tmp_path / "go"
    child = (f"import os, time; open({str(marker)!r}, 'w').write(os.environ['TEST_RUNNER_HOME'] + '\\n')\n"
             f"while not os.path.exists({str(go)!r}): time.sleep(0.05)")
    p = _subprocess.Popen([sys.executable, str(SCRIPT), "run", "--empty", "--", sys.executable, "-c", child],
                          stderr=_subprocess.PIPE, text=True)
    import shutil
    home = None
    try:
        for _ in range(400):
            if marker.exists() and marker.read_text().endswith("\n"):
                break
            _time.sleep(0.05)
        home = Path(marker.read_text().strip())
        mount = home / "tmp" / "attached"
        attach_volume(mount)
        keep = mount / "on-the-volume.mov"
        keep.write_text("not the home's")
        go.touch()                                           # the command ends; the run frees its home
        err = p.communicate(timeout=60)[1]
        assert p.returncode == 0, err
        assert keep.exists(), "the run's own cleanup crossed a mount point in its home and deleted a file on ANOTHER volume"
        assert home.name in err and "volume" in err, f"the home was kept and nothing said why: {err!r}"
    finally:
        go.touch()
        if p.poll() is None:
            p.kill()                                         # this test's own runner
            p.wait()
        _vol_run(["/usr/bin/hdiutil", "detach", str(home / "tmp" / "attached"), "-force"]) if home else None
        if home is not None and home.name.startswith("videoscan-sealed-home-"):
            shutil.rmtree(home, ignore_errors=True)          # detached above: only the test's own folder is left


def test_the_one_device_rule_is_the_corpus_harness_rule(tmp_path):
    # One rule, two homes (as the testbed lock text is): sealed_home.one_device is corpus_run._one_device.
    import inspect
    sys.path.insert(0, str(ROOT / "scripts"))
    import corpus_run
    body = lambda f: inspect.getsource(f).split('"""', 2)[2]         # noqa: E731  (the code after the docstring)
    assert body(sh.one_device) == body(corpus_run._one_device)
    (tmp_path / "a" / "b").mkdir(parents=True)
    (tmp_path / "a" / "link").symlink_to("/dev")                     # a link is not followed
    assert sh.one_device(str(tmp_path / "a")) and not sh.one_device(str(tmp_path / "absent"))


def test_links_inside_a_dead_home_never_lead_the_removal_out(tmp_path):
    # Reviewer's probe (held off, adopted): a symlink to a folder, to a file, a hard link, a '..' in a link's target.
    outside = tmp_path / "outside"
    (outside / "sub").mkdir(parents=True)
    (outside / "sub" / "keep.txt").write_text("keep")
    (outside / "one.txt").write_text("keep")
    pid = _dead_pid()
    d = _fake_run_home(tmp_path, f"{pid}-abc12345", pid)
    (d / "dirlink").symlink_to(outside)
    (d / "Library" / "deep").mkdir()
    (d / "Library" / "deep" / "dirlink").symlink_to("../../../outside/sub")
    (d / "filelink").symlink_to(outside / "one.txt")
    os.link(outside / "one.txt", d / "hard.txt")
    sh.free_dead_runs_homes(tmp_path)
    assert not d.exists()
    assert (outside / "sub" / "keep.txt").read_text() == "keep" and (outside / "one.txt").read_text() == "keep"


@_pytest.mark.parametrize("owner", ["{pid} x\npgid 0\n", "{pid} x\npgid 1\n", "{pid} x\npgid -5\n", "{pid} x\npgid\n",
                                    "{pid} x\npgid abc\n", "{pid} x\npgid 99999999999999999999\n", "{pid} pgid\n",
                                    "{pid} x\npgid {mine}\n", "{pid} x\npgid \u0662\n"])
def test_a_crafted_group_line_only_ever_keeps_the_home(tmp_path, owner, monkeypatch):
    # Reviewer's probe (held off, adopted): 0, 1, negative, missing, non-numeric, huge, a non-ASCII digit, this
    # test's own (live) group. And the kernel is only ever ASKED (signal 0), never for group 0 or 1.
    pid = _dead_pid()
    d = _fake_run_home(tmp_path, f"{pid}-abc12345", None)
    (d / ".videoscan-sealed-home").write_text(owner.replace("{pid}", str(pid)).replace("{mine}", str(os.getpgrp())))
    asked = []
    real = os.killpg

    def spy(pgid, sig):
        asked.append((pgid, sig))
        return real(pgid, sig)
    monkeypatch.setattr(sh.os, "killpg", spy)
    sh.free_dead_runs_homes(tmp_path)
    assert d.is_dir(), "freed on a group line that proves nothing"
    assert all(sig == 0 and pgid > 1 for pgid, sig in asked), asked


def test_a_killed_runs_home_is_kept_while_the_caller_that_started_it_lives_a_known_limit(tmp_path):
    # KNOWN LIMIT, pinned (reviewer's round-2 test, asserting the keep): the owner file's `pgid` is the CALLER's
    # process group — the runner makes none of its own, and must not (setpgid would take it out of the m4_run
    # watchdog's group KILL). The next run started by the same still-living caller is itself in that group, so a
    # script that runs lane after lane keeps a killed lane's home until it ends. Safe side: a keep, never a delete.
    marker = tmp_path / "child.txt"
    child = (f"import os, time; open({str(marker)!r}, 'w').write(os.environ['TEST_RUNNER_HOME'] + '\\n' + "
             f"str(os.getpid()) + '\\n'); time.sleep(120)")
    (tmp_path / "no-real-home").mkdir()
    env = dict(os.environ, VIDEOSCAN_SEAL_SOURCE_HOME=str(tmp_path / "no-real-home"))
    runner = _subprocess.Popen([sys.executable, str(SCRIPT), "run", "--empty", "--", sys.executable, "-c", child],
                               stderr=_subprocess.DEVNULL, env=env)          # same group as this test: one caller
    for _ in range(400):
        if marker.exists() and marker.read_text().count("\n") == 2:
            break
        _time.sleep(0.05)
    home, child_pid = Path(marker.read_text().split("\n")[0]), int(marker.read_text().split("\n")[1])
    import shutil
    try:
        os.kill(runner.pid, _signal.SIGKILL)          # this test's own runner
        runner.wait(30)
        os.kill(child_pid, _signal.SIGKILL)           # this test's own child
        _gone(child_pid)
        nxt = _subprocess.run([sys.executable, str(SCRIPT), "run", "--empty", "--", "/usr/bin/true"],
                              capture_output=True, text=True, timeout=60, env=env)
        assert nxt.returncode == 0, nxt.stderr
        assert (home / ".videoscan-sealed-home").read_text().split()[-2:] == ["pgid", str(os.getpgrp())], "whose group is written"
        assert home.exists(), ("the limit moved: the next run of the same caller now frees a killed run's home — "
                               "rewrite this test as the reviewer wrote it (assert not home.exists())")
    finally:
        try:
            os.kill(child_pid, _signal.SIGKILL)
        except ProcessLookupError:
            pass
        if home.name.startswith("videoscan-sealed-home-"):
            shutil.rmtree(home, ignore_errors=True)
