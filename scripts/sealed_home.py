#!/usr/bin/env python3
"""sealed_home.py — the home folder every test host and Core test process runs with: a COPY of the real
~/Library/Application Support/VideoScan, never the real one.

Why (DECISIONS 2026-11-22, Rick: "Tests always use a synthetic or a copy, they can never open the real
catalog"): the test lanes set HOME = CFFIXED_USER_HOME = <run>/home (scripts/xctest_shards.py,
scripts/core_lane.py), so FileManager's Application Support and Logs resolve inside the run — but
NOT UserDefaults: cfprefsd writes the real user's ~/Library/Preferences whatever HOME / CFFIXED_USER_HOME say (measured 2026-11-25 — a hosted test's .standard is Rick's real Rick-Breen.VideoScan plist); tests keep off it themselves (VideoScanTests TestPreferences, TestDefaultsWriteSensorTests).
An EMPTY home made 35 real-data tests skip (production-shape migrations on a .backup of the live catalog,
the real GEDCOM, search on real data, installed models — measured on the Ultra 2026-11-22: 107 skipped
sealed vs 72 unsealed, 0 failed). So the sealed home holds today's data, copied:

  * every SQLite database that has a -wal or -shm beside it (the ones a running app has open), and the
    catalog, is copied with SQLite's ONLINE BACKUP API from a read-only connection — the only safe copy
    of a live database (CLAUDE.md: copy the catalog only with sqlite .backup); its -wal/-shm are not copied;
  * everything else is an APFS clone (`cp -c`): instant, no extra space on the same volume, and a write
    to the clone never reaches the original (copy-on-write).

Nothing here writes under the real home: the source is only read; the destination must be outside the
real ~/Library (refused otherwise). ≈ C++: handing the test a deep copy of the production state instead of
a pointer to it.

    sealed_home.py prepare <home>      # print the prepared home's path
    sealed_home.py run [--empty] [--plain] -- <command> [args…]

`run` (2026-11-23, every lane sealed): allocate a fresh home in the temp dir, run <command> with the
test process's HOME / CFFIXED_USER_HOME / TMPDIR / VIDEOSCAN_TEST_TMP pointing into it, report what the
tests left in its tmp, free it (also on TERM/HUP/Ctrl-C), exit with the command's code. By default the
variables are TEST_RUNNER_-prefixed: `xcodebuild test` keeps the real home for its own caches and hands
them, prefix stripped, to the test host (`man xcodebuild`, TEST_RUNNER_<VAR>). --plain sets them unprefixed,
for a command that IS the test process (`swift test --skip-build`). --empty: no copy of App Support (a
source-scan lane needs no data; nothing to copy, nothing to free but folders). Worst case on disk: one
App Support copy (clones + ~1 GB of database backups) for the length of the command.
"""
from __future__ import annotations

import os
import re
import shutil
import sqlite3
import subprocess
import sys
import urllib.parse
from pathlib import Path
from typing import Dict, List, NamedTuple, Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))
import catalog_db  # noqa: E402  (the one read-only door to the catalog)

SUBDIRS = ("Library/Application Support", "Library/Logs", "Library/Preferences", "Library/Caches", "tmp")
APP = Path("Library") / "Application Support" / "VideoScan"
DB_SUFFIXES = (".sqlite", ".sqlite3", ".db")
# The marker a test process requires before it trusts VIDEOSCAN_TEST_TMP as the root it may remove scratch from
# (VideoScanCore TestHostScratch.rootMarkerName; Codex 2026-11-23 #352 P1-1).
TMP_MARKER = ".videoscan-test-tmp"
# Proof a folder is a sealed home THIS script made (its pid on the first line). A sweep that frees dead lanes' homes
# deletes only a folder carrying it — a matching folder NAME is not proof (Codex 2026-11-23, runner deletion review).
OWNER_FILE = ".videoscan-sealed-home"


def _create_exclusive(path: Path, text: str) -> None:
    """Create `path` as a NEW regular file — never through a symlink, never truncating an existing file."""
    fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, "w") as f:
        f.write(text)


def _ensure_regular_file(path: Path, text: str) -> None:
    """The file exists as a regular file (left from an earlier prepare of the same home), or is created. A symlink
    or anything else at that name is REFUSED (Codex 2026-11-23: write_text through a symlink truncated its target)."""
    if os.path.lexists(path):
        if path.is_symlink() or not path.is_file():
            raise Refused(f"{path} exists and is not a regular file (a symlink?) — not writing through it")
        return
    _create_exclusive(path, text)
MODEL_CACHES = (Path(".cache") / "huggingface",)     # read by the app from the home; public weights


class Refused(Exception):
    pass


def _real_home() -> Path:
    import pwd
    return Path(pwd.getpwuid(os.getuid()).pw_dir)      # not $HOME: an overridden HOME cannot move the source


def _inside(child: Path, parent: Path) -> bool:
    try:
        child.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def _is_catalog(p: Path) -> bool:
    return p.name == catalog_db.DATABASE_FILE_NAME


def _is_live_db(p: Path) -> bool:
    """A database a running app may hold open: one with a -wal/-shm beside it, or THE catalog (its cutover
    latch beside it). A static backup copy (no latch, no -wal) is safe to clone as it is."""
    if p.suffix not in DB_SUFFIXES:
        return False
    if p.with_name(p.name + "-wal").exists() or p.with_name(p.name + "-shm").exists():
        return True
    return _is_catalog(p) and (p.parent / catalog_db.LATCH_FILE_NAME).exists()


def _open_source(src: Path) -> sqlite3.Connection:
    """Read-only. The catalog only through its one door, scripts/catalog_db.connect (mode=ro + query_only;
    tests/test_no_script_writes_catalog.py); catalog_db.CatalogUnavailable when the door refuses it."""
    if _is_catalog(src):
        return catalog_db.connect(src)
    # The path percent-encoded (#555): bare, a '?' ended it, a '#' ended the query before mode=ro was read (the
    # open could then CREATE a file in the source), and a '%' began an escape.
    return sqlite3.connect(f"file:{urllib.parse.quote(str(src))}?mode=ro", uri=True, timeout=30)


def _backup(src: Path, dst: Path) -> None:
    """SQLite's online backup from a read-only connection: a consistent copy including committed WAL frames."""
    s = _open_source(src)                  # first: a refused source leaves the clone in place
    dst.parent.mkdir(parents=True, exist_ok=True)
    for extra in ("", "-wal", "-shm", "-journal"):
        with_extra = Path(str(dst) + extra)
        if with_extra.exists() or with_extra.is_symlink():
            with_extra.unlink()
    try:
        d = sqlite3.connect(str(dst))
        try:
            s.backup(d)
            # Rollback-journal mode: the copy keeps the source's WAL flag, and a WAL file with no -shm
            # cannot be opened READ-ONLY (the production-shape tests' `sqlite3 file:…?mode=ro .backup`:
            # "unable to open database file", 13 tests RED 2026-11-22). Data and schema are unchanged;
            # a writer that wants WAL switches it back on open, as the app does.
            d.execute("PRAGMA journal_mode=DELETE")
        finally:
            d.close()
    finally:
        s.close()


def prepare(home: Path, real_home: Optional[Path] = None, copy: bool = True) -> Path:
    """Make `home` a sealed home holding a copy of the real App Support (if there is one; copy=False: an
    empty home, nothing copied). Returns it."""
    real = real_home or _real_home()
    home = Path(home)
    # what the seal protects: the real App Support, Logs and Preferences (a run folder under ~/Library/Caches is fine)
    guarded = [real / "Library" / sub for sub in ("Application Support", "Logs", "Preferences")]
    if home.resolve() == real.resolve() or any(_inside(home, g) for g in guarded):
        raise Refused(f"a sealed home at {home} would be inside the real home's App Support, Logs or Preferences")
    if home.is_symlink():                    # the home itself, not only what is beneath it (Codex 2026-11-23 r2)
        raise Refused(f"{home} is a symlink — a sealed home is never prepared (or later freed) through a link")
    home.mkdir(parents=True, exist_ok=True)
    for sub in SUBDIRS:                      # no part of the sealed home may be a symlink out of it
        if any((home / Path(*Path(sub).parts[:i + 1])).is_symlink() for i in range(len(Path(sub).parts))):
            raise Refused(f"{home / sub} is (or passes through) a symlink — not preparing a sealed home through it")
        (home / sub).mkdir(parents=True, exist_ok=True)
    _ensure_regular_file(home / OWNER_FILE, f"{os.getpid()} sealed home made by scripts/sealed_home.py\n"
                                            f"pgid {os.getpgrp()}\n")     # the CALLER's process group (this process makes none): free_dead_runs_homes
    _ensure_regular_file(home / "tmp" / TMP_MARKER, "the runner's sealed test temp root (scripts/sealed_home.py)\n")
    if not copy:
        return home
    # public model caches the app reads from the home (SigLIP's weights: ~/.cache/huggingface) — cloned
    for rel in MODEL_CACHES:
        m_src, m_dst = real / rel, home / rel
        if m_src.is_dir() and not m_dst.exists():
            m_dst.parent.mkdir(parents=True, exist_ok=True)
            if subprocess.run(["/bin/cp", "-cR", str(m_src), str(m_dst)], capture_output=True).returncode != 0:
                shutil.rmtree(m_dst, ignore_errors=True)
                shutil.copytree(m_src, m_dst, symlinks=True)
    src = real / APP
    if not src.is_dir():
        return home
    dst = home / APP
    if dst.exists():
        shutil.rmtree(dst)
    # clone the tree (APFS copy-on-write; a plain copy where cloning is not possible)
    rc = subprocess.run(["/bin/cp", "-cR", str(src), str(dst)], capture_output=True, text=True).returncode
    if rc != 0:
        if dst.exists():
            shutil.rmtree(dst)
        shutil.copytree(src, dst, symlinks=True)
    # the live databases: replace each clone with an online backup
    for p in sorted(src.rglob("*")):
        if p.is_file() and not p.is_symlink() and _is_live_db(p):
            try:
                _backup(p, dst / p.relative_to(src))
            except catalog_db.CatalogUnavailable as e:
                # e.g. the viewer's synced copy has no cutover latch: it keeps its clone (-wal included)
                print(f"sealed_home: {p.relative_to(src)} kept as a clone (no {catalog_db.LATCH_FILE_NAME} beside it)",
                      file=sys.stderr)
                del e
    return home


class Leftover(NamedTuple):
    prefix: str        # the folder name with its UUID / pid / random tail replaced by <id>
    count: int
    bytes: int


def _prefix(name: str) -> str:
    name = re.sub(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}.*$", "<id>", name)
    name = re.sub(r"(?<=[-_.])\d{2,}([-_.][A-Za-z0-9]+)?$", "<id>", name)
    return re.sub(r"(?<=[-_.])[A-Za-z0-9]{6,10}$", "<id>", name) if "<id>" not in name else name


def leftovers(tmp: Path) -> List[Leftover]:
    """What the tests left in the sealed tmp, by prefix, biggest count first. Each line is a test that took
    disk and did not give it back (DECISIONS 2026-11-23: a leak is a bug) — reported, then freed with the home."""
    tmp = Path(tmp)
    if not tmp.is_dir():
        return []
    acc: Dict[str, List[int]] = {}
    for e in tmp.iterdir():
        if e.name in (TMP_MARKER, OWNER_FILE):
            continue
        size = 0
        try:
            size = sum(f.stat().st_size for f in ([e] if e.is_file() else e.rglob("*")) if f.is_file() and not f.is_symlink())
        except OSError:
            pass
        a = acc.setdefault(_prefix(e.name), [0, 0])
        a[0] += 1
        a[1] += size
    return sorted((Leftover(k, c, b) for k, (c, b) in acc.items()), key=lambda r: (-r.count, -r.bytes, r.prefix))


def leftovers_line(tmp: Path, top: int = 6) -> Optional[str]:
    rows = leftovers(tmp)
    if not rows:
        return None
    total = sum(r.count for r in rows)
    mb = sum(r.bytes for r in rows) / 1e6
    return (f"left behind by tests: {total} folder(s), {mb:.1f} MB — " +
            ", ".join(f"{r.prefix} ×{r.count}" for r in rows[:top]) + (" …" if len(rows) > top else "") +
            " (freed with the sealed home; each is a test that does not clean up)")


# confstr(_CS_DARWIN_USER_TEMP_DIR): Python's os.confstr_names lacks the name on macOS, the number is <unistd.h>'s.
_CS_DARWIN_USER_TEMP_DIR = 65537


def scratch_parent() -> Path:
    """Where every sealed home is made: the per-user system temp dir (what Foundation's NSTemporaryDirectory
    returns), resolved — never $TMPDIR (run_tests and the testbed strands point it into a run's --out folder)
    and never a run's log folder. The app's test-host icon guard trusts a test temp root only strictly inside
    the per-user temp dir, /private/tmp or the real ~/Library/Caches (VideoScanCore TestHostScratch.PinnedRoot,
    Codex 2026-11-24 #361/#363); the M4's suite lane made its home under ~/m4run/out/<run>/… and 3 iconGuard
    tests went red (2026-11-24). /private/tmp when the temp dir cannot be read."""
    try:
        d = os.confstr(_CS_DARWIN_USER_TEMP_DIR)
    except (ValueError, OSError):
        d = None
    return Path(d or "/private/tmp").resolve()


def make_home(prefix: str, parent: Optional[Path] = None) -> Path:
    """A fresh, empty, private folder for a sealed home in `parent` (default `scratch_parent()`; mkdtemp: mode
    0700, a new name). The caller prepares it and frees it."""
    import tempfile
    return Path(tempfile.mkdtemp(prefix=prefix, dir=str(parent or scratch_parent())))


def test_env(home: Path, runner: bool = True) -> Dict[str, str]:
    """What points a test process at `home`. runner=True: TEST_RUNNER_-prefixed, for xcodebuild to hand on."""
    tmp = str(Path(home) / "tmp") + "/"      # Foundation ignores TMPDIR: the tests' scratch helpers read VIDEOSCAN_TEST_TMP
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": tmp, "VIDEOSCAN_TEST_TMP": tmp}
    return {f"TEST_RUNNER_{k}": v for k, v in env.items()} if runner else env


RUN_PREFIX = "videoscan-sealed-home-"      # `run`'s homes: <prefix><the runner's pid>-<mkdtemp's random tail>


def hold_home(home: Path) -> int:
    """An exclusive flock on the home's owner file, as an fd the caller keeps open and hands to its child. The
    lock belongs to the open file description, so the kernel holds it until the LAST process with that fd is gone
    (the scheme of the testbed lock, scripts/testbed_lock.py) — "is this home still in use?" is asked of the kernel.
    Blocking: only a sweep looking at this very folder can hold it, for a moment. ≈ C++: a shared_ptr the kernel counts."""
    import fcntl
    fd = os.open(str(Path(home) / OWNER_FILE), os.O_RDONLY | os.O_NOFOLLOW)
    fcntl.flock(fd, fcntl.LOCK_EX)
    return fd


def one_device(root: str) -> bool:
    """True when every entry under `root` (links not followed) is on `root`'s own device and the whole tree
    could be read. THE rule of scripts/corpus_run.py `_one_device` (Codex #332 F2), the same code
    (tests/test_sealed_home.py pins them equal): shutil.rmtree does not stop at a mount point, so a home with a
    volume mounted anywhere inside it (a disk image a test attached under tmp/) is never handed to it — the
    volume would be emptied. Checked just before the removal; a mount made between the two is not seen.
    Cost: one lstat per entry, nothing kept."""
    unreadable = []
    try:
        dev = os.lstat(root).st_dev
    except OSError:
        return False
    for parent, dirs, names in os.walk(root, onerror=unreadable.append):
        for name in dirs + names:
            try:
                if os.lstat(os.path.join(parent, name)).st_dev != dev:
                    return False
            except OSError:
                return False
    return not unreadable


def free_home(home: Path, who: str = "sealed-home") -> bool:
    """Remove a sealed home its owner is done with (the run's own `finally`; the Core lane's). Refused, and said
    on stderr, when a volume is mounted inside it or part of it cannot be read (one_device): the home is KEPT
    whole. True when the removal was attempted. shutil.rmtree never follows a symlink out of the home."""
    if os.path.lexists(home) and not one_device(str(home)):
        print(f"{who}: NOT freed {home}: a volume is mounted inside it, or part of it cannot be read — kept whole; "
              f"detach the volume and remove the folder", file=sys.stderr, flush=True)
        return False
    shutil.rmtree(home, ignore_errors=True)
    return True


def _group_is_empty(pgid: int) -> bool:
    """True only when the kernel says no process is in group `pgid` (signal 0: a question, nothing is sent)."""
    if pgid <= 1:
        return False
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return True
    except (PermissionError, OverflowError):     # someone else's, zombies, or a number no group can be: not proven
        return False
    return False


def _remove_home(d: Path) -> List[str]:
    """Remove the home `d`, its owner file LAST and only when everything else went — a removal that cannot finish
    (a read-only folder a test left) keeps its proof, so the next sweep tries again. What could not be removed
    ([] = the home is gone). Never follows a symlink out of the home (shutil.rmtree does not; a link is unlinked)."""
    failed: List[str] = []
    if not one_device(str(d)):               # rmtree would not stop at the mount point: nothing is removed
        return ["a volume is mounted inside it, or part of it cannot be read — nothing was removed"]
    try:
        entries = sorted(d.iterdir())
    except OSError as e:
        return [f"{d.name}: {type(e).__name__}"]
    for e in entries:
        if e.name == OWNER_FILE:
            continue
        try:
            if e.is_dir() and not e.is_symlink():
                shutil.rmtree(e)
            else:
                e.unlink()
        except OSError as exc:
            failed.append(f"{e.name}: {type(exc).__name__}")
    if not failed:
        try:
            (d / OWNER_FILE).unlink()
            d.rmdir()
        except OSError as exc:
            failed.append(f"{d.name}: {type(exc).__name__}")
    return failed


def free_dead_runs_homes(parent: Optional[Path] = None) -> None:
    """Free what a SIGKILLed `run` left in `parent` (default `scratch_parent()`): a kill that cannot be caught
    skips run's `finally`, and nothing else ever removed the home (#555; a copy of App Support each). A folder is
    removed only when ALL of these hold — anything else is kept, never guessed at (CLAUDE.md rule 2 in spirit):
      1. it is a real folder (not a link), ours, named <RUN_PREFIX><pid>-<tail>;
      2. its owner file is a regular file (opened O_NOFOLLOW|O_NONBLOCK: a link is refused, a FIFO cannot hang
         the open) whose first word is that same pid and which names a process group (prepare wrote both);
      3. that pid is not running (a pid reused by another process reads as running: kept);
      4. nobody is left in that process group. It is the group the run was STARTED IN — its caller's: the runner
         makes none of its own, and must not (setpgid would take it out of the m4_run watchdog's group KILL). The
         run's child, and whatever the child started, stay in it whether or not they kept a file descriptor
         (a reused group number reads as in use: kept);
      5. nobody holds the owner file's lock — the run's child inherited it (hold_home), also in a group of its own;
      6. no volume is mounted inside it and all of it can be read (one_device) — else nothing is removed.
    KNOWN LIMITS: a descendant that closed the lock AND left the group (its own session: a daemon, a test host
    started through launchd) is seen by neither 4 nor 5; finding it would take a scan of every process. And by 4
    the next run from the same still-living caller (a script running lane after lane) KEEPS a killed run's home
    until that caller's group is gone — a later caller frees it.
    The lock is kept for the length of the removal; the owner file goes last (_remove_home). One line on stderr
    per home freed and per home that could not be finished. Cost: one listing of the temp dir; no memory to speak of."""
    import fcntl
    import stat
    root = Path(parent) if parent is not None else scratch_parent()
    for d in sorted(root.glob(f"{RUN_PREFIX}*")):
        m = re.fullmatch(re.escape(RUN_PREFIX) + r"(\d+)-[A-Za-z0-9_]+", d.name)
        if not m or d.is_symlink() or not d.is_dir():
            continue
        pid = int(m.group(1))
        try:
            if d.lstat().st_uid != os.getuid():
                continue
            fd = os.open(str(d / OWNER_FILE), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            continue                         # no owner file, or a link: not proven
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                continue
            words = os.read(fd, 256).split()
            if words[:1] != [str(pid).encode()] or b"pgid" not in words[:-1]:
                continue                     # not this folder's run, or not written by a run at all
            group = words[words.index(b"pgid") + 1]
            if not group.isdigit():
                continue
            try:
                os.kill(pid, 0)              # signal 0: an existence check only
                continue                     # running (or reused): keep
            except ProcessLookupError:
                pass
            except (PermissionError, OverflowError):
                continue                     # running as someone else, or a number no pid can be: keep
            if not _group_is_empty(int(group)):
                continue                     # something the run started is still alive: in use
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)      # BlockingIOError (an OSError): still in use
            failed = _remove_home(d)
            if failed:
                print(f"sealed-home: could NOT finish freeing {d} (left by run pid {pid}, which is gone): "
                      f"{', '.join(failed[:3])}{' …' if len(failed) > 3 else ''} — its owner file is kept, the next run "
                      f"tries again", file=sys.stderr, flush=True)
            else:
                print(f"sealed-home: freed {d} — left by run pid {pid}, which is gone; nobody is in its process group "
                      f"{int(group)} and nobody holds its lock", file=sys.stderr, flush=True)
        except OSError:
            continue
        finally:
            os.close(fd)


def run(cmd: List[str], copy: bool = True, plain: bool = False) -> int:
    """Allocate a sealed home, run `cmd` pointed at it, free it (whoever allocates frees). The command's exit
    code; 128+N when a signal N ended it or this runner. ≈ C++: an RAII guard around one child process.
    A run that is SIGKILLed frees nothing: the next run frees its home (free_dead_runs_homes)."""
    import signal
    free_dead_runs_homes()
    home = make_home(f"{RUN_PREFIX}{os.getpid()}-")

    def stop(signum, frame):                 # TERM/HUP become an exception, so `finally` frees the home
        raise SystemExit(128 + signum)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    child = None
    held = -1
    try:
        src = os.environ.get("VIDEOSCAN_SEAL_SOURCE_HOME")       # tests: a fake source; never changes the destination
        prepare(home, Path(src) if src else None, copy=copy)
        held = hold_home(home)               # the child inherits it: the home reads "in use" while either lives
        print(f"sealed-home: the test process runs with HOME = {home} ({'a copy of App Support' if copy else 'empty'}; "
              f"freed after)", file=sys.stderr, flush=True)
        try:
            child = subprocess.Popen(cmd, env=dict(os.environ, **test_env(home, runner=not plain)), pass_fds=(held,))
        except OSError as e:
            print(f"sealed-home: cannot run {cmd[0]}: {e}", file=sys.stderr)
            return 127
        rc = child.wait()
        return 128 - rc if rc < 0 else rc
    finally:
        if child is not None and child.poll() is None:            # we were stopped: the child goes too
            child.terminate()
            try:
                child.wait(30)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        line = leftovers_line(home / "tmp")
        if line:
            print(f"sealed-home: {line}", file=sys.stderr, flush=True)
        free_home(home)                      # refused (and said) when a volume is mounted inside it
        if held >= 0:
            os.close(held)


def main(argv=None) -> int:
    a = list(sys.argv[1:] if argv is None else argv)
    if a[:1] == ["run"] and "--" in a:
        opts, cmd = a[1:a.index("--")], a[a.index("--") + 1:]
        if cmd and set(opts) <= {"--empty", "--plain"}:
            return run(cmd, copy="--empty" not in opts, plain="--plain" in opts)
    if len(a) != 2 or a[0] != "prepare":
        print("usage: sealed_home.py prepare <home> | run [--empty] [--plain] -- <command> [args…]", file=sys.stderr)
        return 2
    try:
        src = os.environ.get("VIDEOSCAN_SEAL_SOURCE_HOME")
        print(prepare(Path(a[1]), Path(src) if src else None))
    except Refused as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
