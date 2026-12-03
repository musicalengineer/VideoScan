#!/usr/bin/env python3
"""Find, and with Rick's standing permission kill, an orphaned ollama runner (2026-12-03).

Why: twice (12/01, 12/03) ollama 0.40.19's scheduler logged "stopping mlx runner
subprocess pid=N", started a new runner, and pid N never exited. `ollama ps` no
longer listed it; it held 99 GB, then 145 GB, until macOS killed it hours later.
Upstream: ollama/ollama#20130.

Rick, 2026-12-03 (DECISIONS): "yes, kill orphaned runners". The permission
covers ONE case, and `orphan_refusal` below is that case, checked again
immediately before EVERY signal (validate the handle under the lock, not
before taking it). A process is killed only when ALL hold:

  1. the host is loopback WITH an explicit port (http://127.0.0.1:P or
     http://localhost:P), so the port we look at is the port that answered;
  2. exactly ONE process listens on that port, and its executable is ollama;
  3. that listener is the same process (pid + start time) as before the unload;
  4. the pid was ollama serve's child BEFORE the replay's unload, and it is
     the same process now (start time): a runner born after the unload is
     someone else's load, and a reused pid is someone else's process;
  5. it is still serve's child, and its executable is ollama;
  6. /api/ps answers 200 with {"models": [...]} and the list is EMPTY. An
     error, a malformed body or no answer is "unknown", never 0.

Anything else is reported, never killed. A zombie (stat Z) is gone: its
memory is free, only its parent has not collected it.

Two subcommands, used by nightly_hallie_replay.sh:
  snapshot --host H --out S.json      before the unload: serve and its children
  reap --host H --snapshot S.json --out R.json [--no-kill]
                                      after it: wait, decide, kill, report

Human lines go to stdout (the replay's log); the result JSON to --out. Its rows
carry the executable's NAME only, never the argv (the row is published).

(For Rick: one predicate object holding every precondition, re-evaluated at the
moment of use, the way you would re-validate a handle under a lock in C++.)
"""
from __future__ import annotations

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.request
from dataclasses import dataclass
from typing import Optional

LOOPBACK = re.compile(r"^http://(127\.0\.0\.1|localhost):([0-9]{1,5})/?$")
SERVE_NAME = os.environ.get("VIDEOSCAN_HALLIE_REPLAY_SERVE_COMM", "ollama")   # tests: the stub's executable
RUNNER_NAME = "ollama"


@dataclass(frozen=True)
class Proc:
    pid: int
    ppid: int
    stat: str
    start: str          # ps lstart: with the pid, the process's identity
    comm: str           # the kernel's executable name (ps ucomm): survives an unreadable argv, not spoofed by argv[0]
    rss_kb: int

    @property
    def zombie(self) -> bool:
        return self.stat.startswith("Z")


class System:
    """The real machine. Tests replace it with a fake."""

    def listeners(self, port: int) -> list[int]:
        r = subprocess.run(["lsof", "-nP", f"-tiTCP:{port}", "-sTCP:LISTEN"], capture_output=True, text=True, timeout=30)
        if r.returncode not in (0, 1):
            raise RuntimeError(f"lsof failed (rc {r.returncode})")
        return sorted({int(x) for x in r.stdout.split() if x.isdigit()})

    def proc(self, pid: int) -> Optional[Proc]:
        def one(fields: str) -> str:    # every field gets "=": an empty header (ps prints one per unsuffixed field)
            spec = ",".join(f + "=" for f in fields.split(","))
            return subprocess.run(["ps", "-o", spec, "-p", str(pid)], capture_output=True, text=True, timeout=30).stdout.strip()
        head = one("ppid,stat,rss").split()
        if len(head) < 3:
            return None
        return Proc(pid, int(head[0]), head[1], one("lstart"), one("ucomm"), int(head[2]))

    def children(self, ppid: int) -> list[int]:
        r = subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True, timeout=30)
        if r.returncode != 0:
            raise RuntimeError(f"ps failed (rc {r.returncode})")
        out = []
        for line in r.stdout.splitlines():
            f = line.split()
            if len(f) == 2 and f[0].isdigit() and f[1] == str(ppid):
                out.append(int(f[0]))
        return out

    def loaded(self, host: str) -> Optional[int]:
        """How many models ollama lists; None for anything but a well-formed 200."""
        try:
            with urllib.request.urlopen(host.rstrip("/") + "/api/ps", timeout=10) as resp:
                if resp.status != 200:
                    return None
                body = json.loads(resp.read())
        except Exception:
            return None
        models = body.get("models") if isinstance(body, dict) else None
        return len(models) if isinstance(models, list) else None

    def signal(self, pid: int, sig: int) -> None:
        os.kill(pid, sig)

    def sleep(self, seconds: float) -> None:
        time.sleep(seconds)


def port_of(host: str) -> Optional[int]:
    m = LOOPBACK.match(host)
    return int(m.group(2)) if m else None


def find_serve(host: str, sys_: System) -> tuple[Optional[Proc], str]:
    """The one ollama listening on the host's port, or (None, why not)."""
    port = port_of(host)
    if port is None:
        return None, f"{host} is not http://127.0.0.1:PORT or http://localhost:PORT"
    pids = sys_.listeners(port)
    if len(pids) != 1:
        return None, f"{len(pids)} processes listen on port {port} (want exactly one ollama serve)"
    p = sys_.proc(pids[0])
    if p is None:
        return None, f"the listener on port {port} (pid {pids[0]}) went away"
    if p.comm != SERVE_NAME:
        return None, f"the listener on port {port} is {p.comm!r} (pid {p.pid}), not {SERVE_NAME}"
    return p, ""


def alive(sys_: System, pid: int, start: str) -> Optional[Proc]:
    """The same process (pid AND start time), not a zombie; else None."""
    p = sys_.proc(pid)
    if p is None or p.zombie or p.start != start:
        return None
    return p


def snapshot(host: str, sys_: System) -> dict:
    serve, why = find_serve(host, sys_)
    if serve is None:
        return {"host": host, "serve": None, "refusal": why, "children": []}
    kids = []
    for pid in sys_.children(serve.pid):
        p = sys_.proc(pid)
        if p is not None and not p.zombie:
            kids.append({"pid": p.pid, "start": p.start, "comm": p.comm, "stat": p.stat, "rss_kb": p.rss_kb})
    return {"host": host, "serve": {"pid": serve.pid, "start": serve.start}, "refusal": "", "children": kids}


def orphan_refusal(host: str, snap: dict, child: dict, sys_: System) -> str:
    """"" when every precondition of Rick's permission holds right now; else why not."""
    serve, why = find_serve(host, sys_)
    if serve is None:
        return why
    if snap.get("serve") is None or serve.pid != snap["serve"]["pid"] or serve.start != snap["serve"]["start"]:
        return "ollama serve is not the process it was before the unload"
    p = alive(sys_, child["pid"], child["start"])
    if p is None:
        return "gone"
    if p.ppid != serve.pid:
        return f"no longer a child of ollama serve (parent {p.ppid})"
    if p.comm != RUNNER_NAME:
        return f"its executable is {p.comm!r}, not {RUNNER_NAME}"
    n = sys_.loaded(host)
    if n is None:
        return "ollama did not answer /api/ps with a model list"
    if n != 0:
        return f"ollama still lists {n} loaded model(s): may be in use"
    return ""


def reap(host: str, snap: dict, sys_: System, *, wait_tenths: int = 150, grace_tenths: int = 50, kill: bool = True) -> dict:
    if snap.get("refusal"):
        return {"status": "not-checked", "reason": snap["refusal"], "rows": []}
    before = snap.get("children", [])
    left: list[dict] = []
    for _ in range(max(1, wait_tenths)):
        left = [c for c in before if alive(sys_, c["pid"], c["start"]) is not None]
        if not left:
            break
        sys_.sleep(0.1)
    if not left:
        return {"status": "clean", "reason": "", "rows": []}
    rows = []
    for c in left:
        if orphan_refusal(host, snap, c, sys_) == "gone":
            continue                                    # exited on its own since the poll
        p = sys_.proc(c["pid"])
        row = {"pid": c["pid"], "comm": c["comm"], "rss_gb": round((p.rss_kb if p else c["rss_kb"]) / 1048576, 1),
               "stat": p.stat if p else c["stat"], "killed": False}
        if not kill:
            row["note"] = "the kill is switched off (VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS=0)"
            rows.append(row)
            continue
        for sig, name in ((signal.SIGTERM, "TERM"), (signal.SIGKILL, "KILL")):
            why = orphan_refusal(host, snap, c, sys_)
            if why == "gone":
                row["killed"] = row.get("signal") is not None
                break
            if why:
                row["note"] = why + ": not killed" if "signal" not in row else f"after {row['signal']}: {why}; not killed further"
                break
            try:
                sys_.signal(c["pid"], sig)
            except ProcessLookupError:
                pass
            row["signal"] = name
            for _ in range(max(1, grace_tenths)):
                if alive(sys_, c["pid"], c["start"]) is None:
                    break
                sys_.sleep(0.1)
            if alive(sys_, c["pid"], c["start"]) is None:
                row["killed"] = True
                break
        if not row["killed"] and "note" not in row:
            row["note"] = "survived TERM and KILL (stuck exiting?)"
        rows.append(row)
    status = "left" if any(not r["killed"] for r in rows) else "killed"
    return {"status": status, "reason": "", "rows": rows}


def describe(rows: list[dict]) -> str:
    return " ".join(f"{r['pid']}({r['rss_gb']} GB,{r.get('signal', '-')})" for r in rows)


def report(host: str, model: str, result: dict) -> list[str]:
    """The replay log's lines. The banner (hallie_replay_alert.py) keys on their prefixes."""
    s, rows = result["status"], result["rows"]
    if s == "not-checked":
        return [f"hallie replay: WARNING — orphaned runners NOT CHECKED: {result['reason']}"]
    if s == "error":
        return [f"hallie replay: WARNING — orphaned runners NOT CHECKED: the check failed: {result['reason']}"]
    if s == "clean":
        return [f"hallie replay: {model} unloaded from {host} (no runner from before the unload is left)"]
    out = []
    killed = [r for r in rows if r["killed"]]
    if killed:
        out.append(f"hallie replay: KILLED orphaned ollama runner(s) {describe(killed)} — ollama listed no model loaded, "
                   "so nothing was using them (Rick 2026-12-03)")
    if any(not r["killed"] for r in rows):
        out.append("hallie replay: WARNING — a runner is still alive after the unload and was not killed: "
                   + json.dumps([r for r in rows if not r["killed"]], separators=(",", ":")))
    return out


def main(argv: Optional[list[str]] = None, sys_: Optional[System] = None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["snapshot", "reap"])
    ap.add_argument("--host", required=True)
    ap.add_argument("--model", default="")
    ap.add_argument("--snapshot")
    ap.add_argument("--out", required=True)
    ap.add_argument("--no-kill", action="store_true")
    a = ap.parse_args(argv)
    sys_ = sys_ or System()
    if a.cmd == "snapshot":
        try:
            snap = snapshot(a.host, sys_)
        except Exception as e:  # fail closed: a snapshot that failed refuses every kill
            snap = {"host": a.host, "serve": None, "refusal": f"the snapshot failed: {e}", "children": []}
        with open(a.out, "w") as f:
            json.dump(snap, f)
        kids = ", ".join(f"{c['pid']} {c['comm']} {c['stat']} {round(c['rss_kb'] / 1048576, 1)} GB" for c in snap["children"])
        serve = snap["serve"]["pid"] if snap["serve"] else f"not found ({snap['refusal']})"
        print(f"hallie replay: ollama serve on {a.host}: {serve}; its children before the unload: {kids or 'none'}")
        return 0
    try:
        with open(a.snapshot) as f:
            snap = json.load(f)
        result = reap(a.host, snap, sys_,
                      wait_tenths=int(os.environ.get("VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS", "150")),
                      grace_tenths=int(os.environ.get("VIDEOSCAN_HALLIE_REPLAY_KILL_GRACE_TENTHS", "50")),
                      kill=not a.no_kill)
    except Exception as e:  # never "[]": say the check failed
        result = {"status": "error", "reason": str(e)[:200], "rows": []}
    with open(a.out, "w") as f:
        json.dump(result, f)
    for line in report(a.host, a.model, result):
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
