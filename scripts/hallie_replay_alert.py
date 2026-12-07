#!/usr/bin/env python3
"""One banner line when the newest nightly's Hallie replay did not pass (2026-11-15).

By design the replay lane can never touch the nightly's own status (it only
ADDS fields to the row), so a replay that did not run rode under a green
nightly unseen: 11/05, 11/06 and 11/15, Ollama was down on the Ultra each time.

The nightly keeps the replay runner's output beside its log
(nightly_test_<stamp>.log.hallie-replay); the runner's last
"hallie replay <status>…" line is the verdict. This prints

  🔴 Hallie replay, nightly of <day>: <verdict>     anything but "ok"
  🔴 Hallie replay left no verdict …                 no file, or cut off
  (nothing)                                          ok, or no nightly here

and, separately (2026-12-03: ollama's stopped-but-never-exited runner ran the
Ultra out of memory on 12/01 and 12/03), one line about its runners:

  🔴 Hallie replay, nightly of <day>: an ollama runner is still alive …   not killed
  🔴 Hallie replay, nightly of <day>: an ollama runner was signalled …     the check then failed: not known if it exited
  🟡 Hallie replay, nightly of <day>: killed an orphaned ollama runner …  killed (memory back)
  🟡 Hallie replay, nightly of <day>: could not check for orphaned …       the check refused or failed

Read-only. Never fails the banner (exit 0 always).
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

LOGS = Path.home() / "Library" / "Logs" / "VideoScan"
PREFIX = "hallie replay "
MAX_WORDS = 300


def verdict_line(text: str) -> str:
    """The runner's verdict: its last "hallie replay <status>" line. Its progress
    lines start "hallie replay: " and are not verdicts."""
    for line in reversed([l.strip() for l in text.splitlines()]):
        if line.startswith(PREFIX) and not line.startswith("hallie replay:"):
            return line
    return ""


def alert(logs: Path) -> str:
    nightlies = sorted(logs.glob("nightly_test_*.log"))
    if not nightlies:
        return ""
    newest = nightlies[-1]
    stamp = newest.name[len("nightly_test_"):-len(".log")]
    day = f"{stamp[0:4]}-{stamp[4:6]}-{stamp[6:8]}" if len(stamp) >= 8 and stamp[:8].isdigit() else stamp
    try:
        text = Path(str(newest) + ".hallie-replay").read_text(encoding="utf-8", errors="replace")
    except OSError:
        text = ""
    verdict = verdict_line(text)
    if not verdict:
        return f"🔴 Hallie replay left no verdict in the nightly of {day} (it did not run, or was cut off)"
    if verdict.startswith(PREFIX + "ok"):
        return ""
    return f"🔴 Hallie replay, nightly of {day}: {verdict[len(PREFIX):][:MAX_WORDS]}"


KILLED = "hallie replay: KILLED orphaned ollama runner(s) "
ALIVE = "hallie replay: WARNING — a runner is still alive after the unload"
# 2026-12-07 (GH #554 review): signalled, then the check failed. Nobody saw whether it exited, so it is
# not printed as "still alive … not killed" any more; the same strings as ollama_orphans.ALIVE_LINE /
# UNKNOWN_LINE (pinned equal by tests/test_hallie_replay_alert.py).
UNKNOWN = "hallie replay: WARNING — runner state NOT KNOWN after the unload"
NOT_CHECKED = "hallie replay: WARNING — orphaned runners NOT CHECKED: "


def runner_alert(logs: Path) -> str:
    """The newest nightly's orphaned-runner line, or "" (alive or not-known outranks a KILLED)."""
    nightlies = sorted(logs.glob("nightly_test_*.log"))
    if not nightlies:
        return ""
    newest = nightlies[-1]
    stamp = newest.name[len("nightly_test_"):-len(".log")]
    day = f"{stamp[0:4]}-{stamp[4:6]}-{stamp[6:8]}" if len(stamp) >= 8 and stamp[:8].isdigit() else stamp
    try:
        lines = [l.strip() for l in Path(str(newest) + ".hallie-replay").read_text(encoding="utf-8", errors="replace").splitlines()]
    except OSError:
        return ""
    alive, unknown = any(l.startswith(ALIVE) for l in lines), any(l.startswith(UNKNOWN) for l in lines)
    if alive:
        also = "; another was signalled and its state is not known" if unknown else ""
        return (f"🔴 Hallie replay, nightly of {day}: an ollama runner is still alive after the unload and was not "
                f"killed — it holds memory until it goes{also} (see the .hallie-replay log)")
    if unknown:
        return (f"🔴 Hallie replay, nightly of {day}: an ollama runner was signalled after the unload and the check "
                f"then failed — whether it exited is not known; if it did not, it holds memory until it goes "
                f"(see the .hallie-replay log)")
    killed = next((l for l in lines if l.startswith(KILLED)), "")
    if killed:
        pids = killed[len(KILLED):].split(" — ")[0]
        return f"🟡 Hallie replay, nightly of {day}: killed an orphaned ollama runner {pids[:120]} — ollama leaked it again"
    unchecked = next((l for l in lines if l.startswith(NOT_CHECKED)), "")
    if unchecked:
        return f"🟡 Hallie replay, nightly of {day}: could not check for orphaned ollama runners — {unchecked[len(NOT_CHECKED):][:160]}"
    return ""


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--logs", default=str(LOGS))
    args = ap.parse_args(argv)
    # Each line on its own: a failure in one never hides the other (review 12/03).
    for what, fn in (("verdict", alert), ("runner check", runner_alert)):
        try:
            line = fn(Path(args.logs))
            if line:
                print(line)
        except Exception as e:  # never fail the banner, but say so
            print(f"🟡 Hallie replay {what} unavailable: {e}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
