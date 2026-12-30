#!/usr/bin/env python3
"""What is running on each test Mac, since when, and about how long it has left (#580).

Rick, 2026-12-30: "I just want an indicator when I remote in that a testbed is running
and how long it might run" — a web page first, reachable from anywhere in the house.

  testbed_status.py serve     the page, on every interface, port from testbed_status.json
  testbed_status.py show      the same facts as text, once (for a terminal or ssh)

How it knows. launchd is the one place that knows whether a job is running, and every
test lane on the fleet is a launchd job: the 14:00 / 02:00 testbed, the suite the push
watcher starts as com.videoscan.m4run.<stamp>, the sanitizers, the 04:00 analysis
lanes. `launchctl list` gives a running job's pid; `ps` says when that process
started. No lane writes anything, so none can forget to, and a lane that died is not
shown as running. A run started outside launchd (by hand in a terminal) is not seen.

The estimate is the median length of that lane's last runs on this Mac (each run this
program sees end is appended to history.jsonl), or the figure in testbed_status.json
until one has been seen here. It is "typical", never a promise: past it the page says
"longer than usual".

Each Mac serves its own facts at /status.json. The page (/) and /all.json add the other
Macs named in the config, read every few seconds in the background, so the page comes
back at once even when a Mac is off; that Mac then reads "not reachable".

What a failure looks like: when `launchctl list` cannot be read the page says so; it
never falls back to "idle". Text from another Mac is bounded and escaped.

Runs under /usr/bin/python3 (3.9), stdlib only. It restarts itself (exit; launchd's
KeepAlive brings it back) when this file or the config changes on disk.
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
STALE_S = 45             # a reading older than this is not shown as the present
PEER_TIMEOUT_S = 1.5
MAX_BODY = 65536
MAX_TEXT = 120
MAX_ROWS = 20
RECENT = 5
REFRESH_S = 20


class ConfigError(ValueError):
    """The config cannot say which jobs are test lanes."""


def load_config(path: Path) -> dict:
    try:
        cfg = json.loads(Path(path).read_text())
    except (OSError, ValueError) as why:
        raise ConfigError("%s: %s" % (path, why))
    if not isinstance(cfg, dict) or not isinstance(cfg.get("projects"), list) or not isinstance(cfg.get("hosts"), list):
        raise ConfigError("%s: needs a `projects` list and a `hosts` list" % path)
    for project in cfg["projects"]:
        if not isinstance(project, dict) or not project.get("name") or not project.get("prefix"):
            raise ConfigError("%s: every project needs a name and a launchd label prefix" % path)
    for host in cfg["hosts"]:
        if not isinstance(host, dict) or not host.get("name") or not host.get("hostname"):
            raise ConfigError("%s: every host needs a name and a hostname" % path)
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


def lane_for(label: str, cfg: dict) -> Optional[dict]:
    """Pure: the lane a launchd label is, or None when it is not a test lane (outside
    every project's prefix, or on its ignore list). A label under a project's prefix
    that the config does not name is still shown, by its own name: a new lane must
    not be invisible until somebody edits a file."""
    for project in cfg["projects"]:
        prefix = project["prefix"]
        if not label.startswith(prefix):
            continue
        if label in project.get("ignore", []):
            return None
        for lane in project.get("lanes", []):
            want = lane.get("label", "")
            if want and (label == want or (lane.get("prefix") and label.startswith(want))):
                return {"project": project["name"], "lane": lane.get("name") or want, "key": want,
                        "typical_min": lane.get("typical_min")}
        return {"project": project["name"], "lane": label[len(prefix):] or label, "key": label, "typical_min": None}
    return None


def parse_lstart(text: str) -> Optional[float]:
    """Pure (given the time zone): `ps -o lstart=` in the C locale → epoch seconds."""
    try:
        return time.mktime(time.strptime(" ".join(text.split()), "%a %b %d %H:%M:%S %Y"))
    except ValueError:
        return None


def _number(value) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        return None
    return float(value)


def read_history(path: Path, tail_bytes: int = TAIL_BYTES) -> List[dict]:
    """The finished runs in the last `tail_bytes` of history.jsonl, oldest first. A
    line that is not a run (torn, hand-edited, binary) is skipped, never fatal."""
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
        if (isinstance(row, dict) and isinstance(row.get("key"), str) and _number(row.get("elapsed_s")) is not None
                and _number(row.get("ended")) is not None):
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
    minutes = _number(fallback)
    if minutes:
        return int(minutes * 60), "a starting figure; no run seen here yet"
    return None, ""


# ── Reading this Mac ──────────────────────────────────────────────────────────

class Probe:
    """The two questions asked of the machine. Stand-ins replace it in tests."""

    def __init__(self, launchctl: str = "launchctl", ps: str = "ps"):
        self.launchctl, self.ps = launchctl, ps

    def _run(self, command: List[str]) -> Optional[str]:
        try:
            done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10,
                                  env=dict(os.environ, LC_ALL="C"))
        except (OSError, subprocess.SubprocessError):
            return None
        return done.stdout if done.returncode == 0 else None

    def jobs(self) -> Optional[Dict[str, int]]:
        """label → pid, or None when launchd could not be read (unknown, not "nothing")."""
        text = self._run([self.launchctl, "list"])
        return None if text is None else parse_launchctl_list(text)

    def started(self, pid: int) -> Optional[float]:
        text = self._run([self.ps, "-o", "lstart=", "-p", str(pid)])
        return parse_lstart(text) if text else None


class Tracker:
    """This Mac's running lanes, re-read every SAMPLE_S; appends each run it sees end."""

    def __init__(self, cfg: dict, probe: Probe, state_dir: Path, hostname: str,
                 clock: Callable[[], float] = time.time, min_record_s: float = MIN_RECORD_S):
        self.cfg, self.probe, self.hostname, self.clock = cfg, probe, hostname, clock
        self.history_path = Path(state_dir) / "history.jsonl"
        self.min_record_s = min_record_s
        self.running: Dict[str, dict] = {}
        self.error: Optional[str] = "not read yet"
        self.note = ""
        self.sampled = 0.0
        self.lock = threading.Lock()

    def sample(self) -> None:
        now = self.clock()
        jobs = self.probe.jobs()
        with self.lock:
            self.sampled = now
            if jobs is None:
                # Unknown is not "ended": keep what was running, record nothing, say so.
                self.error = "`launchctl list` could not be read on this Mac"
                return
            self.error = None
            seen: Dict[str, dict] = {}
            for label, pid in jobs.items():
                lane = lane_for(label, self.cfg)
                if lane is None:
                    continue
                current = self.running.get(label)
                if current is not None and current["pid"] == pid:
                    seen[label] = current
                    continue
                started = self.probe.started(pid)
                if started is None:
                    continue                  # gone between the two reads
                seen[label] = dict(lane, label=label, pid=pid, started=started)
            for label, run in self.running.items():
                if seen.get(label) is not run:
                    self._record(run, now)
            self.running = seen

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
            self.note = ""
        except OSError as why:
            self.note = "history not written (%s): estimates will not improve" % why.__class__.__name__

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
            recent = [{"project": r.get("project", ""), "lane": r.get("lane", r["key"]), "ended": int(r["ended"]),
                       "elapsed_s": int(r["elapsed_s"])} for r in history[-RECENT:]][::-1]
            return {"schema": 1, "host": self.hostname, "now": int(now), "error": error, "note": self.note,
                    "running": rows, "recent": recent}


# ── The other Macs ────────────────────────────────────────────────────────────

def clean_snapshot(obj) -> Optional[dict]:
    """Pure: another Mac's /status.json reduced to the fields and sizes this page
    shows, or None when it is not a snapshot. Nothing in it is trusted."""
    if not isinstance(obj, dict) or not isinstance(obj.get("running"), list):
        return None

    def text(value) -> str:
        return value[:MAX_TEXT] if isinstance(value, str) else ""

    def whole(value) -> Optional[int]:
        n = _number(value)
        return None if n is None or n > 4e10 else int(n)

    running = []
    for row in obj["running"][:MAX_ROWS]:
        if not isinstance(row, dict) or not text(row.get("lane")) or whole(row.get("started")) is None \
                or whole(row.get("elapsed_s")) is None:
            continue
        running.append({"project": text(row.get("project")), "lane": text(row.get("lane")), "label": text(row.get("label")),
                        "pid": whole(row.get("pid")), "started": whole(row["started"]), "elapsed_s": whole(row["elapsed_s"]),
                        "typical_s": whole(row.get("typical_s")) or None, "typical_from": text(row.get("typical_from"))})
    recent = []
    for row in (obj.get("recent") if isinstance(obj.get("recent"), list) else [])[:RECENT]:
        if isinstance(row, dict) and text(row.get("lane")) and whole(row.get("ended")) is not None \
                and whole(row.get("elapsed_s")) is not None:
            recent.append({"project": text(row.get("project")), "lane": text(row.get("lane")),
                           "ended": whole(row["ended"]), "elapsed_s": whole(row["elapsed_s"])})
    return {"schema": 1, "host": text(obj.get("host")), "now": whole(obj.get("now")),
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
        self.hosts = [dict(h, me=(str(h["hostname"]).lower() == mine)) for h in cfg["hosts"]]
        if not any(h["me"] for h in self.hosts):
            self.hosts.insert(0, {"name": tracker.hostname, "hostname": tracker.hostname, "urls": [], "me": True})
        self.answers: Dict[str, Tuple[dict, float]] = {}
        self.lock = threading.Lock()

    def poll_peers(self) -> None:
        for host in self.hosts:
            if host["me"]:
                continue
            for url in host.get("urls", []):
                snapshot = self.fetch(url)
                if snapshot is not None:
                    with self.lock:
                        self.answers[host["hostname"]] = (snapshot, self.clock())
                    break

    def view(self) -> dict:
        now = self.clock()
        out = []
        for host in self.hosts:
            entry = {"name": host["name"], "hostname": host["hostname"], "me": host["me"], "snapshot": None, "why": ""}
            if host["me"]:
                entry["snapshot"] = self.tracker.snapshot()
            else:
                with self.lock:
                    answer = self.answers.get(host["hostname"])
                if answer is None or now - answer[1] > STALE_S:
                    entry["why"] = "not reachable: off, asleep, or the status page is not installed there"
                else:
                    snapshot, fetched = answer
                    age = max(0, int(now - fetched))
                    entry["snapshot"] = dict(snapshot, running=[dict(r, elapsed_s=r["elapsed_s"] + age)
                                                                for r in snapshot["running"]])
            out.append(entry)
        return {"schema": 1, "now": int(now), "hosts": out}


# ── Pure: facts → words ───────────────────────────────────────────────────────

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


def text_lines(view: dict) -> List[str]:
    """Pure: the view as plain lines (the `show` command)."""
    lines = []
    for host in view["hosts"]:
        snapshot = host["snapshot"]
        if snapshot is None:
            lines.append("%s: %s" % (host["name"], host["why"]))
        elif snapshot.get("error"):
            lines.append("%s: CANNOT TELL — %s" % (host["name"], snapshot["error"]))
        elif not snapshot["running"]:
            last = snapshot["recent"][0] if snapshot["recent"] else None
            lines.append("%s: idle" % host["name"] + (" (last finished: %s, %s, took %s)" % (
                lane_title(last), day_time(last["ended"]), minutes(last["elapsed_s"])) if last else ""))
        for row in (snapshot or {}).get("running", []) if not (snapshot or {}).get("error") else []:
            guess = estimate(row, view["now"])
            lines.append("%s: RUNNING %s — started %s, running for %s, %s%s" % (
                host["name"], lane_title(row), day_time(row["started"]), minutes(row["elapsed_s"]), guess["words"],
                " [%s]" % guess["basis"] if guess["basis"] else ""))
    return lines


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
    busy = []
    sections = []
    for host in view["hosts"]:
        snapshot = host["snapshot"]
        name = e(host["name"])
        if snapshot is None:
            sections.append('<section><h2>%s <span class="pill off">not reachable</span></h2>'
                            '<p class="small">%s</p></section>' % (name, e(host["why"])))
            continue
        if snapshot.get("error"):
            sections.append('<section><h2>%s <span class="pill off">cannot tell</span></h2>'
                            '<p class="small">%s</p></section>' % (name, e(snapshot["error"])))
            continue
        parts = []
        for row in snapshot["running"]:
            guess = estimate(row, now)
            busy.append("%s: %s, %s" % (host["name"], row["lane"], guess["words"]))
            typical = row.get("typical_s")
            bar = ""
            if typical:
                bar = '<progress max="%d" value="%d"></progress>' % (typical, min(typical, row["elapsed_s"]))
            parts.append(
                '<div class="run"><div class="what">%s</div><dl><dt>Started</dt><dd>%s</dd>'
                '<dt>Running for</dt><dd>%s</dd><dt>Estimate</dt><dd>%s</dd></dl>%s<p class="small">%s</p></div>'
                % (e(lane_title(row)), e(day_time(row["started"])), e(minutes(row["elapsed_s"])), e(guess["words"]), bar,
                   e(guess["basis"] or "launchd job %s" % row.get("label", ""))))
        if parts:
            body = '<p class="care">Busy. Leave this Mac running and do not start another run on it.</p>' + "".join(parts)
            pill = '<span class="pill running">running</span>'
        else:
            body = '<p class="small">Nothing is running.</p>'
            pill = '<span class="pill idle">idle</span>'
        if snapshot["recent"]:
            last = snapshot["recent"][0]
            body += '<p class="small">Last finished: %s, %s, took %s.</p>' % (
                e(lane_title(last)), e(day_time(last["ended"])), e(minutes(last["elapsed_s"])))
        if snapshot.get("note"):
            body += '<p class="small">%s</p>' % e(snapshot["note"])
        sections.append("<section><h2>%s %s</h2>%s</section>" % (name, pill, body))
    title = ("▶ " + "; ".join(busy)) if busy else "Testbeds: idle"
    return ('<!doctype html><html lang="en"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width, initial-scale=1">'
            '<meta http-equiv="refresh" content="%d"><title>%s</title><style>%s</style></head><body><main>'
            '<h1>Testbeds</h1><p class="asof">as of %s · refreshes every %d s</p>%s</main></body></html>'
            % (REFRESH_S, e(title), STYLE, e(time.strftime("%a %d %b %H:%M:%S", time.localtime(now))), REFRESH_S,
               "".join(sections)))


# ── Serving ───────────────────────────────────────────────────────────────────

def make_handler(fleet: Fleet):
    class Handler(BaseHTTPRequestHandler):
        server_version = "TestbedStatus/1"
        sys_version = ""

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


def serve(args) -> int:
    cfg = load_config(args.config)
    tracker = Tracker(cfg, Probe(args.launchctl, args.ps), args.state_dir, args.hostname or local_hostname())
    fleet = Fleet(cfg, tracker)
    tracker.sample()
    port = args.port if args.port is not None else int(cfg.get("port", 8791))
    httpd = ThreadingHTTPServer((args.bind, port), make_handler(fleet))
    httpd.daemon_threads = True
    stop = threading.Event()
    watched = [HERE, Path(args.config)]
    born = mtimes(watched)

    def read_this_mac() -> None:
        previous = born
        while not stop.wait(args.sample_s):
            try:
                tracker.sample()
            except Exception as why:  # one bad reading must not end the reader; the page shows its age
                print("testbed status: sample failed: %r" % (why,), file=sys.stderr, flush=True)
            current = mtimes(watched)
            if current != born and current == previous:      # changed, and settled for one reading
                print("testbed status: the program or its config changed on disk; restarting", flush=True)
                stop.set()
                httpd.shutdown()
            previous = current

    def ask_the_others() -> None:
        while not stop.is_set():
            try:
                fleet.poll_peers()
            except Exception as why:
                print("testbed status: peer poll failed: %r" % (why,), file=sys.stderr, flush=True)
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


def show(args) -> int:
    cfg = load_config(args.config)
    tracker = Tracker(cfg, Probe(args.launchctl, args.ps), args.state_dir, args.hostname or local_hostname())
    tracker.sample()
    fleet = Fleet(cfg, tracker)
    fleet.poll_peers()
    print("\n".join(text_lines(fleet.view())))
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="What is running on each test Mac, since when, about how long is left.")
    ap.add_argument("command", choices=["serve", "show"])
    ap.add_argument("--config", type=Path, default=CONFIG)
    ap.add_argument("--state-dir", type=Path, default=STATE_DIR)
    ap.add_argument("--port", type=int, default=None, help="default: the config's port; 0 = any free port")
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--hostname", default="", help="default: this Mac's LocalHostName")
    ap.add_argument("--sample-s", type=float, default=SAMPLE_S)
    ap.add_argument("--launchctl", default="launchctl")
    ap.add_argument("--ps", default="ps")
    args = ap.parse_args(argv)
    try:
        return serve(args) if args.command == "serve" else show(args)
    except ConfigError as why:
        print("testbed status: %s" % why, file=sys.stderr)
        return 2
    except OSError as why:
        print("testbed status: %s" % why, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
