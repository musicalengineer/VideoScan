"""scripts/morning_metrics.sh: the row files reach the digest program as files (2026-12-26).

metrics/testdriver.jsonl only grows. On 2026-12-14 it reached 1,049,760 bytes; macOS lets one exec
carry 1,048,576 (ARG_MAX: argv + environment). The digest handed the whole file to its inline
program in an environment variable (TD_ROWS="$TD" … python3 -), so from that day it ended at
"python3: Argument list too long" and printed no table. scripts/nightly_guarded.sh had the same
transport (tests/test_nightly_gauntlet.py GuardRetryTests).

The real script runs here from a scratch copy, with a fake git on PATH (`show` prints the planted
files) and a scratch HOME / TMPDIR. No network, no real metrics branch."""
from __future__ import annotations

import datetime
import json
import os
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

FAKE_GIT = r'''#!/bin/sh
# Stand-in for git: `fetch` is a no-op; `show origin/metrics:metrics/<name>` prints $FAKE/<name>
# and fails when it was not planted (a file the metrics branch does not have).
case "$1" in
    fetch) exit 0 ;;
    show) f="$FAKE/${2##*/}"; [ -e "$f" ] || exit 128; cat "$f"; exit 0 ;;
esac
exit 1
'''


def digest(tmp_path: Path, files: dict[str, list | bytes], tmpdir: Path | None = None) -> subprocess.CompletedProcess:
    """Run the digest. files: what the metrics branch holds, each as rows or as the exact bytes.
    tmpdir: the TMPDIR the script is given (default: an empty scratch folder of this test)."""
    repo, fake, bin_, home, scratch = (tmp_path / n for n in ("repo", "fake", "bin", "home", "tmp"))
    for d in (repo / "scripts", fake, bin_, home, scratch):
        d.mkdir(parents=True)
    for name in ("morning_metrics.sh", "nightly_rota.json"):
        shutil.copy(ROOT / "scripts" / name, repo / "scripts" / name)
    (bin_ / "git").write_text(FAKE_GIT)
    (bin_ / "git").chmod(0o755)
    for name, rows in files.items():
        (fake / name).write_bytes(rows if isinstance(rows, bytes)
                                  else "".join(json.dumps(r) + "\n" for r in rows).encode())
    env = dict(os.environ, HOME=str(home), FAKE=str(fake), TMPDIR=str(tmpdir or scratch),
               PATH=f"{bin_}:{os.environ['PATH']}")
    # /bin/bash by name: the shell the digest's shebang finds on a stock Mac (3.2), whatever is on PATH.
    p = subprocess.run(["/bin/bash", str(repo / "scripts/morning_metrics.sh")], env=env,
                       capture_output=True, text=True, timeout=120)
    p.left_behind = sorted(x.name for x in scratch.iterdir())
    return p


def now() -> datetime.datetime:
    return datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)


def suite_row(when: datetime.datetime, **extra) -> dict:
    return dict({"ts": when.isoformat().replace("+00:00", "Z"), "source": "nightly-local", "host": "RicksM4",
                 "branch": "main", "dirty": False, "status": "ok", "passed": 100, "failed": 0, "skipped": 0,
                 "total": 100}, **extra)


def history_past_arg_max() -> list:
    """Valid older rows: more bytes than one exec may carry in argv + environment."""
    need = int(1.5 * max(os.sysconf("SC_ARG_MAX"), 1 << 20))
    rows, size = [], 0
    start = now() - datetime.timedelta(days=400)
    while size < need:
        row = suite_row(start + datetime.timedelta(minutes=len(rows)), failed_names=["x" * 60] * 30)
        rows.append(row)
        size += len(json.dumps(row)) + 1
    assert size > os.sysconf("SC_ARG_MAX")
    return rows


def lane(when: datetime.datetime, warnings: int) -> dict:
    return {"ts": when.isoformat().replace("+00:00", "Z"), "source": "m4-analysis-lane",
            "concurrency_warnings": warnings, "swiftlint_strict": 1}


def test_rows_past_arg_max_still_make_the_digest_and_the_last_row_is_read(tmp_path):
    today = suite_row(now(), passed=13579, total=13579)          # the LAST line: the whole file must arrive
    sa = [lane(now() - datetime.timedelta(days=1), 10), lane(now(), 17)]
    p = digest(tmp_path, {"testdriver.jsonl": history_past_arg_max() + [today], "static_analysis.jsonl": sa})
    assert "Argument list too long" not in p.stderr, p.stderr[-2000:]
    assert p.returncode == 0, p.stderr[-2000:]
    assert "VideoScan — Test Metrics" in p.stdout, p.stdout
    assert "13579/0/0" in p.stdout, p.stdout                      # today's row, not an older one
    assert "CRITICAL: no green nightly run for today yet" not in p.stdout, p.stdout
    assert "concurrency warnings rose +7 (10 → 17)." in p.stdout, p.stdout   # the second file arrived too
    assert p.left_behind == [], p.left_behind                     # the scratch copies are removed


def test_no_metrics_branch_still_says_so_and_exits_zero(tmp_path):
    p = digest(tmp_path, {})
    assert p.returncode == 0, p.stderr[-2000:]
    assert "no testdriver rows found on origin/metrics." in p.stdout, p.stdout
    assert p.left_behind == [], p.left_behind


def test_a_missing_static_analysis_file_is_no_rows_not_a_failure(tmp_path):
    p = digest(tmp_path, {"testdriver.jsonl": [suite_row(now(), passed=42, total=42)]})
    assert p.returncode == 0, p.stderr[-2000:]
    assert "42/0/0" in p.stdout and "rose" not in p.stdout, p.stdout
    assert p.left_behind == [], p.left_behind


# ── review of 47de751e4: what the shell variable did for free is kept ──

def test_a_nul_byte_before_a_row_does_not_hide_the_row(tmp_path):
    """bash dropped NUL bytes from the variable the rows used to ride in; read from the file as-is,
    json refuses the line and today's green run is reported as missing."""
    row = json.dumps(suite_row(now(), passed=42, total=42)).encode() + b"\n"
    p = digest(tmp_path, {"testdriver.jsonl": b"\x00" + row})
    assert p.returncode == 0, p.stderr[-2000:]
    assert "42/0/0" in p.stdout, p.stdout
    assert "CRITICAL: no green nightly run for today yet" not in p.stdout, p.stdout


def test_an_unusable_tmpdir_still_makes_the_digest(tmp_path):
    """The scratch copies must not cost the table: a TMPDIR that does not exist falls back to /tmp."""
    p = digest(tmp_path, {"testdriver.jsonl": [suite_row(now(), passed=42, total=42)]},
               tmpdir=tmp_path / "no-such-folder")
    assert p.returncode == 0, p.stderr[-2000:]
    assert "42/0/0" in p.stdout, p.stdout
    assert not (tmp_path / "no-such-folder").exists()


def test_a_file_of_only_blank_lines_is_no_rows(tmp_path):
    """As before the change of transport: nothing but newlines (or NULs) is "no testdriver rows"."""
    for blank in (b"\n\n", b"\x00\n"):
        case = tmp_path / str(len(list(tmp_path.iterdir())))
        p = digest(case, {"testdriver.jsonl": blank})
        assert p.returncode == 0, p.stderr[-2000:]
        assert "no testdriver rows found on origin/metrics." in p.stdout, (blank, p.stdout)
        assert "CRITICAL" not in p.stdout, (blank, p.stdout)
        assert p.left_behind == [], p.left_behind
