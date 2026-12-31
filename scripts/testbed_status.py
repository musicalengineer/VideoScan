#!/usr/bin/env python3
"""What is running on each test Mac, since when, and about how long it has left (#580).

Rick, 2026-12-30: "I just want an indicator when I remote in that a testbed is running
and how long it might run" — a web page first, reachable from anywhere in the house.

  testbed_status.py serve     the page, on every interface, port from testbed_status.json
  testbed_status.py show      the same facts as text, once (for a terminal or ssh)
  testbed_status.py check     exit 0 when this program starts with this config

How it knows. launchd is the one place that knows whether a job is running, and every
test lane on the fleet is a launchd job: the 14:00 / 02:00 testbed, the runs m4_run.sh
starts as com.videoscan.m4run.<stamp>, the sanitizers, the 04:00 analysis lanes.
`launchctl list` gives a running job's pid; `ps` says how long that process has run
and with what arguments (m4_run.sh's lane is an argument, not part of the label). No
lane writes anything, so none can forget to, and a lane that died is not shown as
running. Two limits: a run started outside launchd (by hand in a terminal) is not
seen, and a job that is waiting for a lock or a quiet machine reads as running,
because to launchd it is.

The estimate is the median length of that lane's last runs on this Mac (each run this
program sees end is appended to history.jsonl), or the figure in testbed_status.json
until one has been seen here. It is "typical", never a promise: past it the page says
"longer than usual".

Each Mac serves its own facts at /status.json. The page (/) and /all.json add the other
Macs named in the config, asked every few seconds in the background, so the page comes
back at once even when a Mac is off; that Mac then reads "not reachable".

What it never does (hard rule 1, a shown fact comes from evidence): say "idle" for a
Mac it could not read. Every Mac is in one of four states — running, idle, cannot
tell, not reachable — decided in one place (host_state) for the page, its title and
the text. A reading counts only when it completed; an older one is said to be old.
Text from another Mac is bounded, typed and escaped, and is taken only from the Mac
that says it is that Mac.

Runs under /usr/bin/python3 (3.9), stdlib only. It restarts itself (exit; launchd's
KeepAlive brings it back) when this file or the config changes on disk and the
program on disk, asked itself (`check`), says it starts with that config; a change
that does not start is noted on the page and the running one keeps serving. One
server per Mac: two on one state folder would each record the same run.
"""
from __future__ import annotations

import argparse
import html
import json
import math
import os
import socket
import statistics
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

HERE = Path(__file__).resolve()
CONFIG = HERE.with_name("testbed_status.json")
STATE_DIR = Path.home() / "Library" / "Application Support" / "TestbedStatus"
SAMPLE_S = 10.0          # how often launchd is read, and the other Macs asked
MIN_RECORD_S = 60        # a shorter run is not history (a build that failed in 8 s is not "typical")
MEDIAN_OF = 7
TAIL_BYTES = 262144      # history is read from its end; its size does not matter
STALE_S = 45             # this Mac's reading, older than this, is not shown as the present
PEER_STALE_S = 30        # another Mac's answer, older than this, is "not reachable"
PEER_AGE_SHOWN_S = 15    # ...and from this age on the page says how old it is
PEER_TIMEOUT_S = 1.5
PROBE_TIMEOUT_S = 10.0
CHECK_TIMEOUT_S = 30.0
CLIENT_TIMEOUT_S = 10    # a connection is closed this long after it opened, or after it last sent anything
MAX_CLIENTS = 32         # connections served at once; more are closed at the door (launchd allows 256 open files)
MAX_BODY = 65536
MAX_TEXT = 120
MAX_ROWS = 20
MAX_EPOCH = 4e10
MAX_SPAN_S = 4e7         # more than a year is not a run
RECENT = 5
REFRESH_S = 20


class ConfigError(ValueError):
    """The config cannot say which jobs are test lanes."""


class ProbeError(RuntimeError):
    """The machine could not be asked (launchctl or ps did not run): unknown, not "nothing"."""


def _number(value) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        return None
    return float(value)


def _whole(value, limit: float = MAX_EPOCH) -> Optional[int]:
    n = _number(value)
    return None if n is None or n > limit else int(n)


def _typical_ok(value) -> bool:
    if value is None:
        return True
    if isinstance(value, dict):
        return all(isinstance(k, str) and _number(v) is not None for k, v in value.items())
    return _number(value) is not None


def load_config(path: Path) -> dict:
    """The config, or ConfigError naming what is wrong. Everything the reader later
    indexes is checked here, so a hand edit fails at the door and not inside a reading."""
    def bad(why: str) -> ConfigError:
        return ConfigError("%s: %s" % (path, why))

    try:
        cfg = json.loads(Path(path).read_text())
    except (OSError, ValueError) as why:
        raise bad(str(why))
    if not isinstance(cfg, dict) or not isinstance(cfg.get("projects"), list) or not isinstance(cfg.get("hosts"), list):
        raise bad("needs a `projects` list and a `hosts` list")
    port = cfg.get("port", 8791)
    if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= 65535:
        raise bad("`port` must be a whole number from 1 to 65535")
    for project in cfg["projects"]:
        if not isinstance(project, dict) or not isinstance(project.get("name"), str) or not project["name"] \
                or not isinstance(project.get("prefix"), str) or not project["prefix"]:
            raise bad("every project needs a name and a launchd label prefix")
        ignore = project.get("ignore", [])
        if not isinstance(ignore, list) or not all(isinstance(x, str) for x in ignore):
            raise bad("`ignore` is a list of launchd labels")
        lanes = project.get("lanes", [])
        if not isinstance(lanes, list):
            raise bad("`lanes` is a list")
        for lane in lanes:
            if not isinstance(lane, dict) or not isinstance(lane.get("label"), str) or not lane["label"]:
                raise bad("every lane is an object with a `label`")
            if not isinstance(lane.get("name", ""), str) or not _typical_ok(lane.get("typical_min")):
                raise bad("lane %s: `name` is text and `typical_min` a number or {hostname: number}" % lane["label"])
            if not isinstance(lane.get("variant_after", ""), str):
                raise bad("lane %s: `variant_after` is the argument before the variant" % lane["label"])
            flags = lane.get("flags", {})
            if not isinstance(flags, dict) or not all(isinstance(k, str) and isinstance(v, str) and v for k, v in flags.items()):
                raise bad("lane %s: `flags` maps an argument to the word shown for it" % lane["label"])
            variants = lane.get("variants", {})
            if not isinstance(variants, dict) or not all(
                    isinstance(v, dict) and isinstance(v.get("name", ""), str) and _typical_ok(v.get("typical_min"))
                    for v in variants.values()):
                raise bad("lane %s: `variants` maps a variant to {name, typical_min}" % lane["label"])
    for host in cfg["hosts"]:
        if not isinstance(host, dict) or not isinstance(host.get("name"), str) or not host["name"] \
                or not isinstance(host.get("hostname"), str) or not host["hostname"]:
            raise bad("every host needs a name and a hostname")
        urls = host.get("urls", [])
        if not isinstance(urls, list) or not all(isinstance(u, str) and u.startswith(("http://", "https://")) for u in urls):
            raise bad("host %s: `urls` is a list of http:// addresses" % host["name"])
    return cfg


# ── Pure: launchd's words → lanes ─────────────────────────────────────────────

def parse_launchctl_list(text: str) -> Dict[str, int]:
    """Pure: label → pid for the jobs `launchctl list` shows running (a pid, not "-")."""
    out: Dict[str, int] = {}
    for line in text.splitlines():
        parts = line.split("\t")
        if len(parts) != 3:
            continue
        pid, label = parts[0].strip(), parts[2].strip()
        if pid.isdigit() and int(pid) > 1 and label:
            out[label] = int(pid)
    return out


def lane_for(label: str, cfg: dict, command: str = "") -> Optional[dict]:
    """Pure: the lane a launchd label is, or None when it is not a test lane (outside
    every project's prefix, or on its ignore list). A label under a project's prefix
    that the config does not name is still shown, by its own name: a new lane must
    not be invisible until somebody edits a file. Where one label carries several
    kinds of run (m4_run.sh: suite, corpus, testbed), the kind is the argument after
    `variant_after` on the process's command line, and each kind is its own lane with
    its own history. A `flags` argument (m4_run.sh --smoke) makes it another lane
    again: a 15-minute smoke run must not become the full run's estimate."""
    for project in cfg["projects"]:
        prefix = project["prefix"]
        if not label.startswith(prefix):
            continue
        if label in project.get("ignore", []):
            return None
        for lane in project.get("lanes", []):
            want = lane["label"]
            if not (label == want or (lane.get("prefix") and label.startswith(want))):
                continue
            name, key, typical = lane.get("name") or want, want, lane.get("typical_min")
            marker = lane.get("variant_after")
            if marker:
                words = command.split()
                variant = words[words.index(marker) + 1] if marker in words[:-1] else ""
                if variant:
                    chosen = lane.get("variants", {}).get(variant, {})
                    name = chosen.get("name") or "%s: %s" % (name, variant[:40])
                    key, typical = "%s#%s" % (want, variant[:40]), chosen.get("typical_min")
                else:
                    name, typical = "%s (kind not read)" % name, None
            said = sorted(word for flag, word in lane.get("flags", {}).items() if flag in command.split())
            if said:
                name, key, typical = "%s (%s)" % (name, ", ".join(said)), "%s+%s" % (key, "+".join(said)), None
            return {"project": project["name"], "lane": name, "key": key, "typical_min": typical}
        return {"project": project["name"], "lane": label[len(prefix):] or label, "key": label, "typical_min": None}
    return None


def parse_etime(text: str) -> Optional[float]:
    """Pure: `ps -o etime=` ([[dd-]hh:]mm:ss) → seconds. Elapsed time needs no time
    zone, so the hour that happens twice in November cannot move a start."""
    word = text.strip()
    days, _, clock = word.rpartition("-")
    parts = clock.split(":")
    if not word or not 2 <= len(parts) <= 3 or not all(p.isdigit() for p in parts) or (days and not days.isdigit()):
        return None
    seconds = 0
    for part in parts:
        seconds = seconds * 60 + int(part)
    return float(seconds + 86400 * int(days or 0))


def read_history(path: Path, tail_bytes: int = TAIL_BYTES) -> List[dict]:
    """The finished runs in the last `tail_bytes` of history.jsonl, oldest first. A
    line that is not a run (torn, hand-edited, binary, absurd) is skipped, never fatal."""
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - tail_bytes))
            data = f.read(tail_bytes)
    except OSError:
        return []
    lines = data.split(b"\n")
    if size > tail_bytes:
        lines = lines[1:]                     # the first line of a tail may be half a line
    rows: List[dict] = []
    for raw in lines:
        try:
            row = json.loads(raw)
        except ValueError:
            continue
        if (isinstance(row, dict) and isinstance(row.get("key"), str) and _whole(row.get("elapsed_s"), MAX_SPAN_S) is not None
                and _whole(row.get("ended")) is not None):
            rows.append(row)
    return rows


def typical_for(history: List[dict], key: str, fallback, hostname: str) -> Tuple[Optional[int], str]:
    """Pure: (typical seconds, where the figure is from) for a lane on this Mac."""
    spans = [float(r["elapsed_s"]) for r in history if r["key"] == key][-MEDIAN_OF:]
    if spans:
        return int(statistics.median(spans)), ("the last run here" if len(spans) == 1
                                               else "median of the last %d runs here" % len(spans))
    if isinstance(fallback, dict):
        fallback = next((v for k, v in fallback.items() if str(k).lower() == hostname.lower()), None)
    minutes_ = _number(fallback)
    if minutes_:
        return int(minutes_ * 60), "a starting figure; no run seen here yet"
    return None, ""


# ── Reading this Mac ──────────────────────────────────────────────────────────

class Probe:
    """The two questions asked of the machine. Stand-ins replace it in tests."""

    def __init__(self, launchctl: str = "launchctl", ps: str = "ps", timeout: float = PROBE_TIMEOUT_S,
                 clock: Callable[[], float] = time.time):
        self.launchctl, self.ps, self.timeout, self.clock = launchctl, ps, timeout, clock

    def _run(self, command: List[str]) -> Tuple[int, str]:
        try:
            done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, timeout=self.timeout,
                                  env=dict(os.environ, LC_ALL="C"))
        except (OSError, subprocess.SubprocessError) as why:
            raise ProbeError("`%s` could not be run on this Mac (%s)" % (os.path.basename(command[0]), why.__class__.__name__))
        return done.returncode, done.stdout.decode("utf-8", "replace")

    def jobs(self) -> Dict[str, int]:
        """label → pid. ProbeError when launchd could not be read."""
        code, text = self._run([self.launchctl, "list"])
        if code != 0:
            raise ProbeError("`launchctl list` could not be read on this Mac (exit %d)" % code)
        return parse_launchctl_list(text)

    @staticmethod
    def exists(pid: int) -> bool:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except OSError:
            return True
        return True

    def process(self, pid: int) -> Optional[Tuple[float, str]]:
        """(start as epoch seconds, command line) of a pid; None when there is no such
        process; ProbeError when ps could not say. ps exits 1 with nothing to say both
        for a pid that is gone and for errors of its own, so "gone" is confirmed."""
        code, text = self._run([self.ps, "-o", "etime=,command=", "-p", str(pid)])
        line = text.strip()
        if code == 1 and not line and not self.exists(pid):
            return None
        words = line.split(None, 1)
        elapsed = parse_etime(words[0]) if code == 0 and words else None
        if elapsed is None:
            raise ProbeError("`ps` could not say when pid %d started on this Mac (exit %d)" % (pid, code))
        return self.clock() - elapsed, words[1] if len(words) > 1 else ""


class Tracker:
    """This Mac's running lanes, re-read every SAMPLE_S; appends each run it sees end."""

    def __init__(self, cfg: dict, probe: Probe, state_dir: Path, hostname: str,
                 clock: Callable[[], float] = time.time, min_record_s: float = MIN_RECORD_S):
        self.cfg, self.probe, self.hostname, self.clock = cfg, probe, hostname, clock
        self.history_path = Path(state_dir) / "history.jsonl"
        self.min_record_s = min_record_s
        self.running: Dict[str, dict] = {}
        self.error: Optional[str] = "not read yet"
        self.notes: Dict[str, str] = {}
        self.sampled = 0.0
        self.lock = threading.Lock()

    def _read(self) -> Dict[str, dict]:
        """One whole reading of the machine, built aside; ProbeError if any part of it
        is unknown. Only the reader thread changes `running`, so it is read unlocked."""
        seen: Dict[str, dict] = {}
        for label, pid in self.probe.jobs().items():
            current = self.running.get(label)
            if current is not None and current["pid"] == pid:
                seen[label] = current
                continue
            if lane_for(label, self.cfg) is None:
                continue
            found = self.probe.process(pid)
            if found is None:
                continue                      # ended between the two reads: launchd will say so next time
            lane = lane_for(label, self.cfg, found[1])
            if lane is not None:
                seen[label] = dict(lane, label=label, pid=pid, started=found[0])
        return seen

    def sample(self) -> None:
        """A reading is stamped only when it completed. Unknown is not "ended": a
        reading that could not be made keeps what was running, records nothing, and
        says so. Anything unexpected propagates; `failed` is for the caller."""
        now = self.clock()
        try:
            seen = self._read()
        except ProbeError as why:
            with self.lock:
                self.error, self.sampled = str(why), now
            return
        with self.lock:
            ended = [run for label, run in self.running.items() if seen.get(label) is not run]
            self.running, self.error, self.sampled = seen, None, now
        for run in ended:
            self._record(run, now)

    def failed(self, why: str) -> None:
        with self.lock:
            self.error = "the reader failed on this Mac (%s)" % why[:MAX_TEXT]

    def note(self, key: str, words: str) -> None:
        with self.lock:
            if words:
                self.notes[key] = words
            else:
                self.notes.pop(key, None)

    def _record(self, run: dict, now: float) -> None:
        elapsed = now - run["started"]
        if elapsed < self.min_record_s:
            return
        row = {"key": run["key"], "project": run["project"], "lane": run["lane"], "label": run["label"],
               "started": int(run["started"]), "ended": int(now), "elapsed_s": int(elapsed)}
        try:
            self.history_path.parent.mkdir(parents=True, exist_ok=True)
            with open(self.history_path, "a") as f:
                f.write(json.dumps(row) + "\n")
            self.note("history", "")
        except OSError as why:
            self.note("history", "history not written (%s): estimates will not improve" % why.__class__.__name__)

    def snapshot(self) -> dict:
        history = read_history(self.history_path)
        with self.lock:
            now = self.clock()
            rows = []
            for run in sorted(self.running.values(), key=lambda r: r["started"]):
                typical, source = typical_for(history, run["key"], run["typical_min"], self.hostname)
                rows.append({"project": run["project"], "lane": run["lane"], "label": run["label"], "pid": run["pid"],
                             "started": int(run["started"]), "elapsed_s": max(0, int(now - run["started"])),
                             "typical_s": typical, "typical_from": source})
            error = self.error
            if error is None and now - self.sampled > STALE_S:
                error = "this Mac's reading is %d s old (the reader has stopped)" % int(now - self.sampled)
            recent = [{"project": r.get("project", "") if isinstance(r.get("project"), str) else "",
                       "lane": r["lane"] if isinstance(r.get("lane"), str) and r["lane"] else r["key"],
                       "ended": int(r["ended"]), "elapsed_s": int(r["elapsed_s"])} for r in history[-RECENT:]][::-1]
            return {"schema": 1, "host": self.hostname, "now": int(now), "error": error,
                    "note": "; ".join(self.notes[k] for k in sorted(self.notes)), "running": rows, "recent": recent,
                    "server_pid": os.getpid()}


# ── The other Macs ────────────────────────────────────────────────────────────

def clean_snapshot(obj) -> Optional[dict]:
    """Pure: another Mac's /status.json reduced to the fields and sizes this page
    shows, or None when it is not a snapshot. Nothing in it is trusted."""
    if not isinstance(obj, dict) or not isinstance(obj.get("running"), list):
        return None

    def text(value) -> str:
        return value[:MAX_TEXT] if isinstance(value, str) else ""

    running = []
    for row in obj["running"][:MAX_ROWS]:
        if not isinstance(row, dict) or not text(row.get("lane")) or _whole(row.get("started")) is None \
                or _whole(row.get("elapsed_s"), MAX_SPAN_S) is None:
            continue
        running.append({"project": text(row.get("project")), "lane": text(row.get("lane")), "label": text(row.get("label")),
                        "pid": _whole(row.get("pid")), "started": _whole(row["started"]),
                        "elapsed_s": _whole(row["elapsed_s"], MAX_SPAN_S),
                        "typical_s": _whole(row.get("typical_s"), MAX_SPAN_S) or None, "typical_from": text(row.get("typical_from"))})
    recent = []
    for row in (obj.get("recent") if isinstance(obj.get("recent"), list) else [])[:RECENT]:
        if isinstance(row, dict) and text(row.get("lane")) and _whole(row.get("ended")) is not None \
                and _whole(row.get("elapsed_s"), MAX_SPAN_S) is not None:
            recent.append({"project": text(row.get("project")), "lane": text(row.get("lane")),
                           "ended": _whole(row["ended"]), "elapsed_s": _whole(row["elapsed_s"], MAX_SPAN_S)})
    return {"schema": 1, "host": text(obj.get("host")), "now": _whole(obj.get("now")),
            "error": text(obj.get("error")) or None, "note": text(obj.get("note")), "running": running, "recent": recent}


def fetch_snapshot(base_url: str, timeout: float = PEER_TIMEOUT_S) -> Optional[dict]:
    """One Mac's /status.json, bounded in time and size, or None."""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(base_url.rstrip("/") + "/status.json", timeout=timeout) as reply:
            body = reply.read(MAX_BODY + 1)
        if len(body) > MAX_BODY:
            return None
        return clean_snapshot(json.loads(body))
    except (OSError, ValueError):
        return None


class Fleet:
    """This Mac's tracker plus the last answer from each other Mac in the config."""

    def __init__(self, cfg: dict, tracker: Tracker, fetch: Callable[[str], Optional[dict]] = fetch_snapshot,
                 clock: Callable[[], float] = time.time):
        self.cfg, self.tracker, self.fetch, self.clock = cfg, tracker, fetch, clock
        mine = tracker.hostname.lower()
        self.hosts = [dict(h, me=(h["hostname"].lower() == mine)) for h in cfg["hosts"]]
        if not any(h["me"] for h in self.hosts):
            self.hosts.insert(0, {"name": tracker.hostname, "hostname": tracker.hostname, "urls": [], "me": True})
        self.answers: Dict[str, Tuple[dict, float]] = {}
        self.strangers: Dict[str, Tuple[str, float]] = {}   # who answered at a Mac's addresses instead of it
        self.lock = threading.Lock()

    def poll_peers(self) -> None:
        for host in self.hosts:
            if host["me"]:
                continue
            stranger = None
            for url in host.get("urls", []):
                snapshot = self.fetch(url)
                # An address can come to belong to another Mac: the answer counts only
                # when it says it is the Mac that was asked for.
                if snapshot is None:
                    continue
                if snapshot["host"].lower() == host["hostname"].lower():
                    with self.lock:
                        self.answers[host["hostname"]] = (snapshot, self.clock())
                        self.strangers.pop(host["hostname"], None)
                    break
                stranger = snapshot["host"] or "a Mac that gives no name"
            else:
                with self.lock:
                    if stranger is None:
                        self.strangers.pop(host["hostname"], None)
                    else:
                        self.strangers[host["hostname"]] = (stranger, self.clock())

    def view(self) -> dict:
        now = self.clock()
        out = []
        for host in self.hosts:
            entry = {"name": host["name"], "hostname": host["hostname"], "me": host["me"], "snapshot": None, "why": "",
                     "age_s": 0}
            if host["me"]:
                entry["snapshot"] = self.tracker.snapshot()
            else:
                with self.lock:
                    answer = self.answers.get(host["hostname"])
                    stranger = self.strangers.get(host["hostname"])
                if answer is None or now - answer[1] > PEER_STALE_S:
                    entry["why"] = "not reachable: off, asleep, or the status page is not installed there"
                    if stranger is not None and now - stranger[1] <= PEER_STALE_S:
                        entry["why"] = "not shown: its address is answered by %s, not by %s (a renamed Mac, or the config)" % (
                            stranger[0], host["hostname"])
                else:
                    snapshot, fetched = answer
                    age = max(0, int(now - fetched))
                    entry["age_s"] = age
                    entry["snapshot"] = dict(snapshot, running=[dict(r, elapsed_s=r["elapsed_s"] + age)
                                                                for r in snapshot["running"]])
            out.append(entry)
        return {"schema": 1, "now": int(now), "hosts": out}


# ── Pure: facts → words ───────────────────────────────────────────────────────

RUNNING, IDLE, CANNOT_TELL, NOT_REACHABLE = "running", "idle", "cannot tell", "not reachable"


def host_state(host: dict) -> Tuple[str, str]:
    """Pure: the ONE place that decides what a Mac is doing — (state, why). The page,
    its title and the text all read this; "idle" is said only for a Mac that was read,
    without error, and has nothing running."""
    snapshot = host.get("snapshot")
    if snapshot is None:
        return NOT_REACHABLE, host.get("why") or "not reachable"
    if snapshot.get("error"):
        return CANNOT_TELL, snapshot["error"]
    return (RUNNING, "") if snapshot["running"] else (IDLE, "")


def minutes(seconds: float) -> str:
    """Pure: a length of time to the minute, the way Rick asked for it."""
    m = int(seconds / 60.0 + 0.5)             # half up; round() goes to the even minute
    if m < 1:
        return "under a minute"
    if m < 60:
        return "%d min" % m
    return "%d h %02d min" % divmod(m, 60)


def day_time(epoch: float) -> str:
    return time.strftime("%a %d %b %H:%M", time.localtime(epoch))


def estimate(row: dict, now: float) -> dict:
    """Pure: {"words", "finish" (epoch or None), "over" (bool), "basis"} for one running lane."""
    typical = row.get("typical_s")
    if not typical:
        return {"words": "no estimate yet: no run of this lane has been seen on this Mac", "finish": None,
                "over": False, "basis": ""}
    basis = "typical %s (%s)" % (minutes(typical), row.get("typical_from") or "source unknown")
    left = typical - row["elapsed_s"]
    if left < 0:
        return {"words": "longer than usual by %s" % minutes(-left), "finish": None, "over": True, "basis": basis}
    if left < 30:
        return {"words": "finishing about now", "finish": now + left, "over": False, "basis": basis}
    finish = now + left
    return {"words": "about %s left, expected about %s" % (minutes(left), time.strftime("%H:%M", time.localtime(finish))),
            "finish": finish, "over": False, "basis": basis}


def lane_title(row: dict) -> str:
    return "%s · %s" % (row["project"], row["lane"]) if row.get("project") else row["lane"]


def last_finished(snapshot: dict) -> str:
    if not snapshot["recent"]:
        return ""
    last = snapshot["recent"][0]
    return "%s, %s, took %s" % (lane_title(last), day_time(last["ended"]), minutes(last["elapsed_s"]))


def heard(host: dict) -> str:
    return "heard from %d s ago" % host["age_s"] if host.get("age_s", 0) >= PEER_AGE_SHOWN_S else ""


def text_lines(view: dict) -> List[str]:
    """Pure: the view as plain lines (the `show` command)."""
    lines = []
    for host in view["hosts"]:
        state, why = host_state(host)
        snapshot = host["snapshot"]
        age = " (%s)" % heard(host) if heard(host) else ""
        if state == NOT_REACHABLE:
            lines.append("%s: %s" % (host["name"], why))
        elif state == CANNOT_TELL:
            lines.append("%s: CANNOT TELL — %s" % (host["name"], why))
        elif state == IDLE:
            last = last_finished(snapshot)
            lines.append("%s: idle%s%s" % (host["name"], " (last finished: %s)" % last if last else "", age))
        else:
            for row in snapshot["running"]:
                guess = estimate(row, view["now"])
                lines.append("%s: RUNNING %s — started %s, running for %s, %s%s%s" % (
                    host["name"], lane_title(row), day_time(row["started"]), minutes(row["elapsed_s"]), guess["words"],
                    " [%s]" % guess["basis"] if guess["basis"] else "", age))
    return lines


def page_title(view: dict) -> str:
    """Pure: the tab's title. "idle" only when every Mac was read and is idle."""
    busy, unknown, idle = [], [], []
    for host in view["hosts"]:
        state, _ = host_state(host)
        if state == RUNNING:
            busy += ["%s: %s, %s" % (host["name"], row["lane"], estimate(row, view["now"])["words"])
                     for row in host["snapshot"]["running"]]
        elif state == IDLE:
            idle.append(host["name"])
        else:
            unknown.append("%s %s" % (host["name"], state))
    if busy:
        return "▶ " + "; ".join(busy + unknown)
    if unknown:
        return "Testbeds: " + "; ".join(unknown + ["%s idle" % name for name in idle])
    return "Testbeds: idle"


STYLE = """
:root{color-scheme:light dark;--bg:#f6f6f4;--card:#fff;--ink:#1c1c1e;--dim:#6b6b70;--line:#dcdcd8;--run:#b25400;--idle:#2d7a3e;--off:#8a8a8e}
@media (prefers-color-scheme:dark){:root{--bg:#161618;--card:#222225;--ink:#f2f2f4;--dim:#a0a0a6;--line:#3a3a3e;--run:#ffa040;--idle:#6fcf84;--off:#8a8a8e}}
body{margin:0;padding:1.2rem;background:var(--bg);color:var(--ink);font:16px/1.45 -apple-system,system-ui,sans-serif}
main{max-width:44rem;margin:0 auto}
h1{font-size:1.3rem;margin:0}.asof{color:var(--dim);margin:.2rem 0 1rem;font-size:.85rem}
section{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:1rem 1.1rem;margin-bottom:1rem}
h2{font-size:1.1rem;margin:0 0 .6rem;display:flex;gap:.6rem;align-items:center}
.pill{font-size:.72rem;font-weight:600;letter-spacing:.04em;text-transform:uppercase;padding:.12rem .55rem;border-radius:999px;border:1px solid currentColor}
.running{color:var(--run)}.idle{color:var(--idle)}.off{color:var(--off)}
.what{font-weight:600;font-size:1.05rem}
dl{display:grid;grid-template-columns:auto 1fr;gap:.15rem .9rem;margin:.45rem 0}dt{color:var(--dim)}dd{margin:0}
progress{width:100%;height:.6rem;accent-color:var(--run)}
.small{color:var(--dim);font-size:.85rem;margin:.3rem 0 0}.run+.run{border-top:1px solid var(--line);margin-top:.9rem;padding-top:.9rem}
.care{color:var(--run);font-size:.9rem;margin:0 0 .7rem}
"""


def render_html(view: dict) -> str:
    """Pure: the page. Every string from a snapshot is escaped here and nowhere else."""
    e = html.escape
    now = view["now"]
    sections = []
    for host in view["hosts"]:
        state, why = host_state(host)
        snapshot = host["snapshot"]
        name = e(host["name"])
        if state in (NOT_REACHABLE, CANNOT_TELL):
            sections.append('<section><h2>%s <span class="pill off">%s</span></h2><p class="small">%s</p></section>'
                            % (name, e(state), e(why)))
            continue
        parts = []
        for row in snapshot["running"]:
            guess = estimate(row, now)
            typical = row.get("typical_s")
            bar = ""
            if typical:
                bar = '<progress max="%d" value="%d"></progress>' % (typical, min(typical, row["elapsed_s"]))
            parts.append(
                '<div class="run"><div class="what">%s</div><dl><dt>Started</dt><dd>%s</dd>'
                '<dt>Running for</dt><dd>%s</dd><dt>Estimate</dt><dd>%s</dd></dl>%s<p class="small">%s</p></div>'
                % (e(lane_title(row)), e(day_time(row["started"])), e(minutes(row["elapsed_s"])), e(guess["words"]), bar,
                   e(guess["basis"] or "launchd job %s" % row.get("label", ""))))
        if state == RUNNING:
            body = '<p class="care">Busy. Leave this Mac running and do not start another run on it.</p>' + "".join(parts)
            pill = '<span class="pill running">running</span>'
        else:
            body = '<p class="small">Nothing is running.</p>'
            pill = '<span class="pill idle">idle</span>'
        if last_finished(snapshot):
            body += '<p class="small">Last finished: %s.</p>' % e(last_finished(snapshot))
        for words in (snapshot.get("note"), heard(host)):
            if words:
                body += '<p class="small">%s</p>' % e(words)
        sections.append("<section><h2>%s %s</h2>%s</section>" % (name, pill, body))
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width, initial-scale=1">'
            '<meta http-equiv="refresh" content="%d"><title>%s</title><style>%s</style></head><body><main>'
            '<h1>Testbeds</h1><p class="asof">as of %s · refreshes every %d s</p>%s</main></body></html>'
            % (REFRESH_S, e(page_title(view)), STYLE, e(time.strftime("%a %d %b %H:%M:%S", time.localtime(now))), REFRESH_S,
               "".join(sections)))


# ── Serving ───────────────────────────────────────────────────────────────────

def make_handler(fleet: Fleet, client_timeout_s: float = CLIENT_TIMEOUT_S):
    class Handler(BaseHTTPRequestHandler):
        server_version = "TestbedStatus/1"
        sys_version = ""
        timeout = client_timeout_s

        def do_GET(self):  # noqa: N802 (http.server's name)
            path = self.path.split("?", 1)[0]
            if path == "/":
                body, kind = render_html(fleet.view()), "text/html; charset=utf-8"
            elif path == "/status.json":
                body, kind = json.dumps(fleet.tracker.snapshot()), "application/json"
            elif path == "/all.json":
                body, kind = json.dumps(fleet.view()), "application/json"
            else:
                self.send_error(404)
                return
            data = body.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'")
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):  # a request every 20 s per open tab is not a log line
            pass

    return Handler


class Server(ThreadingHTTPServer):
    """At most MAX_CLIENTS connections at once, each closed `request_deadline_s` after
    it opened whatever it is doing: silent, slow or trickling clients on the house
    network cannot use up the slots, or the files the reader needs to ask launchd."""
    daemon_threads = True
    request_deadline_s = float(CLIENT_TIMEOUT_S)

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.slots = threading.BoundedSemaphore(MAX_CLIENTS)
        self.open: Dict[socket.socket, float] = {}          # connection → when it is closed regardless
        self.open_lock = threading.Lock()

    def _done(self, request) -> None:
        with self.open_lock:
            self.open.pop(request, None)
        self.slots.release()

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        with self.open_lock:
            self.open[request] = time.monotonic() + self.request_deadline_s
        try:
            super().process_request(request, client_address)
        except BaseException:
            self._done(request)               # the thread could not start: the slot is not lost with it
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._done(request)

    def service_actions(self):
        """Called by serve_forever between polls: end the connections past their deadline.
        Their handler threads then see end-of-file and give their slots back."""
        super().service_actions()
        now = time.monotonic()
        with self.open_lock:
            late = [request for request, deadline in self.open.items() if now > deadline]
        for request in late:
            try:
                request.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def handle_error(self, request, client_address):
        """A tab closed mid-reply is not news; anything else is one line, not a traceback
        (the log is appended to for as long as the agent lives)."""
        why = sys.exc_info()[1]
        if isinstance(why, (ConnectionError, socket.timeout, TimeoutError)):
            return
        print("testbed status: request from %s failed: %r" % (client_address[0], why), file=sys.stderr, flush=True)


def local_hostname() -> str:
    try:
        name = subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        name = ""
    return name or socket.gethostname().split(".")[0]


def mtimes(paths: List[Path]) -> List[Optional[float]]:
    out: List[Optional[float]] = []
    for path in paths:
        try:
            out.append(os.stat(path).st_mtime)
        except OSError:
            out.append(None)
    return out


def restart_due(born: list, previous: list, current: list) -> bool:
    """Pure: the files differ from the ones this process started from, and have been
    the same for two readings (a pull or an editor is not caught halfway)."""
    return current != born and current == previous


def not_loadable(program: Path, config: Path, timeout: float = CHECK_TIMEOUT_S) -> str:
    """Why what is on disk now cannot replace this process, or "" when it can. Exiting
    into a config that does not parse, a program that cannot start, or a checkout
    without the program would have launchd restart it into a failure every ten seconds.
    The program ON DISK is asked (`check`), not this one: a pull can change the program
    and the shape of its config together, and only the new program can read the new
    config."""
    try:
        done = subprocess.run([sys.executable, str(program), "check", "--config", str(config)], stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as why:
        return "the program on disk could not be asked (%s)" % why.__class__.__name__
    if done.returncode == 0:
        return ""
    said = done.stderr.decode("utf-8", "replace").strip().splitlines()
    last = (said[-1] if said else "it said nothing").replace(str(config), Path(config).name).replace(str(program), Path(program).name)
    return "what is on disk does not start (exit %d: %s)" % (done.returncode, last[:MAX_TEXT * 2])


def guarded(work: Callable[[], None], on_failure: Callable[[str], None]) -> None:
    """Run one turn of a background loop; a failure is reported, never fatal to the loop."""
    try:
        work()
    except Exception as why:  # noqa: BLE001 — the loop must outlive any one turn
        print("testbed status: %r" % (why,), file=sys.stderr, flush=True)
        on_failure(repr(why))


def serve(args) -> int:
    watched = [HERE, Path(args.config)]
    born = mtimes(watched)                    # before anything is read: a change during startup is a change
    cfg = load_config(args.config)
    tracker = Tracker(cfg, Probe(args.launchctl, args.ps), args.state_dir, args.hostname or local_hostname())
    fleet = Fleet(cfg, tracker)
    guarded(tracker.sample, tracker.failed)
    port = args.port if args.port is not None else cfg.get("port", 8791)
    if not 0 <= port <= 65535:
        raise ConfigError("the port must be from 0 to 65535, not %d" % port)
    httpd = Server((args.bind, port), make_handler(fleet, args.client_timeout_s))
    httpd.request_deadline_s = args.client_timeout_s
    stop = threading.Event()

    def read_this_mac() -> None:
        previous = born
        while not stop.wait(args.sample_s):
            guarded(tracker.sample, tracker.failed)
            current = mtimes(watched)
            if restart_due(born, previous, current):
                why = not_loadable(HERE, Path(args.config))
                if why:
                    tracker.note("change", "a change on disk was not taken: %s; still running the earlier one" % why)
                else:
                    print("testbed status: the program or its config changed on disk; restarting", flush=True)
                    stop.set()
                    httpd.shutdown()
            elif current == born:
                tracker.note("change", "")
            previous = current

    def ask_the_others() -> None:
        while not stop.is_set():
            guarded(fleet.poll_peers, lambda why: None)   # an unanswered Mac goes "not reachable" by age
            stop.wait(args.sample_s)

    for work in (read_this_mac, ask_the_others):
        threading.Thread(target=work, daemon=True).start()
    print("testbed status: listening on port %d as %s" % (httpd.server_address[1], tracker.hostname), flush=True)
    try:
        httpd.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    stop.set()
    httpd.server_close()
    return 0


def check(args) -> int:
    """Exit 0: this program, as it is on disk, starts with this config."""
    load_config(args.config)
    return 0


def show(args) -> int:
    cfg = load_config(args.config)
    tracker = Tracker(cfg, Probe(args.launchctl, args.ps), args.state_dir, args.hostname or local_hostname())
    guarded(tracker.sample, tracker.failed)
    fleet = Fleet(cfg, tracker)
    fleet.poll_peers()
    print("\n".join(text_lines(fleet.view())))
    return 0


def parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description="What is running on each test Mac, since when, about how long is left.")
    ap.add_argument("command", choices=["serve", "show", "check"])
    ap.add_argument("--config", type=Path, default=CONFIG)
    ap.add_argument("--state-dir", type=Path, default=STATE_DIR)
    ap.add_argument("--port", type=int, default=None, help="default: the config's port; 0 = any free port")
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--hostname", default="", help="default: this Mac's LocalHostName")
    ap.add_argument("--sample-s", type=float, default=SAMPLE_S)
    ap.add_argument("--client-timeout-s", type=float, default=CLIENT_TIMEOUT_S)
    ap.add_argument("--launchctl", default="launchctl")
    ap.add_argument("--ps", default="ps")
    return ap


def main(argv: Optional[List[str]] = None) -> int:
    args = parser().parse_args(argv)
    try:
        return {"serve": serve, "show": show, "check": check}[args.command](args)
    except ConfigError as why:
        print("testbed status: %s" % why, file=sys.stderr)
        return 2
    except (OSError, OverflowError) as why:
        print("testbed status: %s" % why, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
