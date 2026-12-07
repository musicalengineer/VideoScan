"""Replay CLI integration tests with stub harness and Ollama tags, never an app."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "scripts/nightly_hallie_replay.sh"
QUERY = "\x1b[36mQuery: where is Donna?\x1b[0m"
ANSWER = "\x1b[32mHallie: Here she is.\x1b[0m"
FLAG = "\x1b[33mFlag: review expected behavior\x1b[0m"
HARNESS = r'''
import json, os, pathlib, sys, time
args = sys.argv[1:]
def arg(key): return args[args.index(key) + 1]
if args[0] == "run":
    if os.environ.get("STUB_ARGS_LOG"):
        with open(os.environ["STUB_ARGS_LOG"], "a") as output:
            output.write(json.dumps(args) + "\n")
    print("ordinary harness diagnostics", flush=True)
    if "--live" in args:
        print("\x1b[36mQuery: where is Donna?\x1b[0m", file=sys.stderr, flush=True)
        print("\x1b[32mHallie: Here she is.\x1b[0m", file=sys.stderr, flush=True)
        print("\x1b[33mFlag: review expected behavior\x1b[0m", file=sys.stderr, flush=True)
    time.sleep(float(os.environ.get("STUB_DELAY", "0")))
    if not os.environ.get("STUB_NO_RUN_ARTIFACT"):
        pathlib.Path(arg("--out")).write_text("{}")
    sys.exit(int(os.environ.get("STUB_RUN_RC", "0")))
else:
    strict = "--strict" in args
    rc = int(os.environ.get("STUB_GRADE_RC", "0")) if strict else 0
    summary = {"status": "failed" if rc else "ok", "expected": 2 if strict else 3,
               "completed": 2 if strict else 3, "clean": (2 if strict else 3) - bool(rc),
               "defects": int(bool(rc)), "incomplete": 0}
    if not os.environ.get("STUB_NO_YELLOW"):
        summary["meta"] = {"liveReviewFlags": 1 if strict else 2}
    pathlib.Path(arg("--run")).with_suffix(".summary.json").write_text(json.dumps(summary))
    sys.exit(rc)
'''


class LiveReplayTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="hallie-live-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / "scripts").mkdir()
        (self.root / "tests").mkdir()
        (self.root / "bin").mkdir()
        (self.root / "scripts/hallie_eval.py").write_text(HARNESS)
        for name in ("hallie_strict_regressions.json", "hallie_eval_corpus.json"):
            (self.root / "tests" / name).write_text("[]")
        curl = self.root / "bin/curl"
        curl.write_text('#!/bin/sh\nprintf \'%s\\n\' \'{"models":[{"name":"test-brain"}]}\'\n')
        curl.chmod(0o755)
        # The host is a loopback port THIS test holds (bound, never listening): the runner's default is the real
        # Ollama's 11434, and its end-of-run orphan check (scripts/ollama_orphans.py: lsof on the host's port,
        # /api/ps through urllib — past the curl stub — then TERM/KILL) reached the real server (#555 review).
        # Nothing answers here, nothing is started (START_OLLAMA=0), and the kill is switched off.
        import socket
        self.port_holder = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.addCleanup(self.port_holder.close)
        self.port_holder.bind(("127.0.0.1", 0))
        self.host = f"http://127.0.0.1:{self.port_holder.getsockname()[1]}"
        self.env = dict(os.environ, REPO=str(self.root), PY=sys.executable,
                        LOGDIR=str(self.root / "logs"),
                        PATH=str(self.root / "bin") + os.pathsep + os.environ["PATH"],
                        VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS="0", VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA="0")
        self.env.pop("VIDEOSCAN_HALLIE_REPLAY_HOST", None)
        self.env.pop("VIDEOSCAN_HALLIE_REPLAY_MODEL", None)

    def command(self, *args):
        return ["bash", str(RUNNER), "--model", "test-brain", "--host", self.host, *args]

    def run_replay(self, *args):
        return subprocess.run(self.command(*args), env=self.env, capture_output=True,
                              text=True, timeout=15)

    def test_live_defaults_stream_both_lanes_and_preserve_json_and_logs(self):
        result = self.run_replay("--live")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        for line in (QUERY, ANSWER, FLAG):
            self.assertEqual(result.stderr.count(line), 2)
            self.assertNotIn(line, result.stdout)
        self.assertNotIn("ordinary harness diagnostics", result.stderr)
        files = list((self.root / "logs").glob("replay-*.summary.json"))
        self.assertEqual(len(files), 1)
        self.assertIn(str(files[0]), result.stderr)
        summary = json.loads(files[0].read_text())
        self.assertEqual(summary["hallie_strict_pass"], 2)
        self.assertEqual(summary["hallie_advisory_pass"], 3)
        self.assertEqual(summary["hallie_strict_yellow"], 1)
        self.assertEqual(summary["hallie_advisory_yellow"], 2)
        # 2026-11-15: the model is loaded before the lanes; a host that answered was not started.
        self.assertIsInstance(summary["hallie_replay_model_load_s"], int)
        self.assertIs(summary["hallie_replay_ollama_started"], False)
        self.assertIn(FLAG + "\n\n\n\n" + "=" * 64 + "\nDONE", result.stderr)
        self.assertEqual(result.stderr.count("DONE"), 1)
        self.assertLess(result.stderr.rindex(ANSWER), result.stderr.index("DONE"))
        self.assertIn("Strict: 2 passed, 0 failed, 0 incomplete; yellow: 1", result.stderr)
        self.assertIn("Advisory: 3 clean, 0 flagged, 0 incomplete; yellow: 2", result.stderr)
        for logfile in (self.root / "logs").glob("*.run.log"):
            self.assertIn(QUERY, logfile.read_text())
            self.assertIn("ordinary harness diagnostics", logfile.read_text())

    def test_live_reaches_terminal_before_lane_finishes(self):
        self.env["STUB_DELAY"] = "1"
        process = subprocess.Popen(self.command("--live", "--strict-only"), env=self.env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            lines = [process.stderr.readline() for _ in range(2)]
            self.assertIn(QUERY, "".join(lines))
            self.assertIsNone(process.poll())
            process.communicate(timeout=15)
            self.assertEqual(process.returncode, 0)
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    def test_explicit_output_and_strict_failure_preserved(self):
        self.env["STUB_GRADE_RC"] = "1"
        output = self.root / "chosen summary.json"
        result = self.run_replay("--live", "--strict-only", "--out", str(output))
        self.assertEqual(result.returncode, 1)
        summary = json.loads(output.read_text())
        self.assertEqual(summary["hallie_replay_status"], "failed")
        self.assertEqual(summary["hallie_strict_fail"], 1)
        self.assertEqual(summary["hallie_advisory_status"], "not-run")
        self.assertIn(ANSWER, result.stderr)
        self.assertIn("Strict: 1 passed, 1 failed, 0 incomplete; yellow: 1", result.stderr)
        self.assertIn("Advisory: not run", result.stderr)
        self.assertFalse(list((self.root / "logs").glob("replay-*.summary.json")))

    def test_run_failure_is_not_hidden_by_successful_grading(self):
        self.env["STUB_RUN_RC"] = "1"
        output = self.root / "summary.json"
        result = self.run_replay("--live", "--strict-only", "--out", str(output))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(json.loads(output.read_text())["hallie_replay_status"], "failed")

    def test_nonlive_keeps_terminal_clean(self):
        output = self.root / "summary.json"
        result = self.run_replay("--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertNotIn("\x1b", result.stdout)
        self.assertEqual(json.loads(output.read_text())["hallie_advisory_pass"], 3)

    def test_nonlive_requires_output(self):
        result = self.run_replay()
        self.assertEqual(result.returncode, 64)
        self.assertIn("--out is required", result.stderr)

    def test_unknown_yellow_is_not_reported_as_zero(self):
        self.env["STUB_NO_YELLOW"] = "1"
        result = self.run_replay("--live", "--strict-only")
        self.assertEqual(result.returncode, 0)
        self.assertIn("yellow: not measured", result.stderr)

    def test_interrupted_harness_does_not_print_done_or_run_next_lane(self):
        self.env["STUB_RUN_RC"] = "130"
        self.env["STUB_NO_RUN_ARTIFACT"] = "1"
        result = self.run_replay("--live")
        self.assertEqual(result.returncode, 130)
        self.assertNotIn("DONE", result.stderr)
        self.assertEqual(result.stderr.count(QUERY), 1)

    def test_help_and_missing_value(self):
        result = self.run_replay("--help")
        self.assertEqual(result.returncode, 0)
        self.assertIn("--live", result.stdout)
        result = self.run_replay("--out")
        self.assertEqual(result.returncode, 64)
        self.assertIn("requires a value", result.stderr)

    def test_speech_implies_live_and_is_forwarded_to_both_lanes(self):
        args_log = self.root / "harness-args.jsonl"
        self.env["STUB_ARGS_LOG"] = str(args_log)
        result = self.run_replay("--speech")
        self.assertEqual(result.returncode, 0, result.stderr)
        invocations = [json.loads(line) for line in args_log.read_text().splitlines()]
        self.assertEqual(len(invocations), 2)
        for args in invocations:
            self.assertIn("--live", args)
            self.assertIn("--speech", args)
        self.assertEqual(result.stderr.count(QUERY), 2)
        self.assertIn("DONE", result.stderr)
        self.assertEqual(len(list((self.root / "logs").glob("replay-*.summary.json"))), 1)

    def test_live_without_speech_remains_silent(self):
        args_log = self.root / "harness-args.jsonl"
        self.env["STUB_ARGS_LOG"] = str(args_log)
        result = self.run_replay("--live", "--strict-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(args_log.read_text())
        self.assertIn("--live", args)
        self.assertNotIn("--speech", args)

    def test_the_live_suite_never_asks_who_listens_on_the_real_ollama_port(self):
        # Review of #555 (adopted): this suite stubbed only `curl`; the runner's default host is
        # http://127.0.0.1:11434 and its end-of-run check ran the REAL scripts/ollama_orphans.py against that
        # port — lsof on 11434, /api/ps through urllib (past the curl stub), then TERM/KILL to the real server's
        # children when it lists no model. Here `lsof` is a recorder that finds nobody, so nothing is signalled.
        asked = self.root / "lsof-calls.txt"
        lsof = self.root / "bin/lsof"
        lsof.write_text(f'#!/bin/sh\necho "$*" >> "{asked}"\nexit 1\n')
        lsof.chmod(0o755)
        p = self.run_replay("--out", str(self.root / "row.json"), "--strict-only")
        calls = asked.read_text() if asked.exists() else ""
        self.assertNotIn("11434", calls, "a test scene with only `curl` stubbed asked the machine who listens on the REAL "
                         f"Ollama port, on the way to signalling its children: lsof {calls.strip()!r}; "
                         f"runner said: {[l for l in p.stdout.splitlines() if 'ollama' in l or 'orphan' in l]}")
        self.assertEqual(self.env.get("VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS"), "0", "the suite may signal a leftover runner")


    # GEDCOM pull dates (2026-10-30): the row says which pulls the replayed tree
    # was built from — export day, short hash, on_disk — and nothing else, because
    # the row is published. The labelled lines go to the private log dir only.
    def _gedcom_fixture(self):
        import hashlib, shutil
        shutil.copy(RUNNER.parent / "gedcom_pulls.py", self.root / "scripts/gedcom_pulls.py")
        ged = self.root / "GEDCOM"
        ged.mkdir()
        pull = ("0 HEAD\n1 SOUR getmyancestors\n1 DATE 26 Aug 2026\n2 TIME 05:07:30\n"
                "0 @I1@ INDI\n1 NAME Pat /Testsurname/\n0 TRLR\n")
        (ged / "test-pull.ged").write_text(pull)
        sha = hashlib.sha256(pull.encode()).hexdigest()
        compiled = self.root / "compiled"
        (compiled / "gen-x").mkdir(parents=True)
        (compiled / "current.json").write_text(json.dumps({"current": "gen-x"}))
        (compiled / "gen-x/manifest.json").write_text(json.dumps({
            "generation": "gen-x", "createdAt": "2026-10-21T21:10:45Z", "logicalSources": [],
            "sources": [{"fileName": "test-pull.ged", "path": str(ged / "test-pull.ged"), "sha256": sha}]}))
        self.env["VIDEOSCAN_FAMILY_TREE_COMPILED_ROOT"] = str(compiled)
        self.env.pop("VIDEOSCAN_HALLIE_REPLAY_GEDCOM", None)
        return ged, sha

    def test_row_records_the_pulls_without_names(self):
        ged, sha = self._gedcom_fixture()
        for extra, name in (((), "archive"), (("--gedcom", str(ged)), "folder")):
            output = self.root / f"summary-{name}.json"
            result = self.run_replay("--out", str(output), *extra)
            self.assertEqual(result.returncode, 0, result.stderr)
            row = json.loads(output.read_text())
            self.assertEqual(row["hallie_replay_gedcom_pulls"],
                             {"status": "ok", "pulls": [{"date": "2026-08-26", "sha": sha[:8], "on_disk": True}]}, name)
            self.assertNotIn("Testsurname", output.read_text())
            self.assertNotIn("test-pull", json.dumps(row["hallie_replay_gedcom_pulls"]))
        logs = list((self.root / "logs").glob("nightly-*-gedcom-pulls.txt"))
        self.assertTrue(logs)
        self.assertIn("Testsurname GEDCOM 26 Aug 2026 05:07:30", logs[0].read_text())

    def test_row_says_unreadable_when_the_helper_cannot_run(self):
        output = self.root / "summary.json"
        result = self.run_replay("--out", str(output))           # no gedcom_pulls.py in this REPO
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(output.read_text())["hallie_replay_gedcom_pulls"],
                         {"status": "unreadable", "pulls": []})


def test_a_missing_gedcom_on_a_real_run_loads_nothing(tmp_path):
    # Review of ce71c7678 (adopted; the reviewer's verification of #555 item 1, pytest's seat for it — the shell
    # self-test's Test 21 says the same). Every HTTP call goes to a stub this test starts on a port of its own.
    import http.server
    import threading
    posts = []

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _send(self, obj):
            body = json.dumps(obj).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self._send({"models": [{"name": "stub-brain:1b"}]})

        def do_POST(self):
            posts.append(json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}"))
            self._send({"done": True})

    server = http.server.HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        env = dict(os.environ, REPO=str(tmp_path / "repo"), LOGDIR=str(tmp_path / "logs"),
                   VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA="0", VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS="0")
        for k in ("VIDEOSCAN_HALLIE_REPLAY_HOST", "VIDEOSCAN_HALLIE_REPLAY_MODEL", "VIDEOSCAN_HALLIE_REPLAY_GEDCOM"):
            env.pop(k, None)
        p = subprocess.run(["/bin/bash", str(RUNNER), "--out", str(tmp_path / "row.json"),
                            "--host", f"http://127.0.0.1:{server.server_address[1]}", "--model", "stub-brain:1b",
                            "--gedcom", str(tmp_path / "no-such-ged"), "--strict-only"],
                           env=env, capture_output=True, text=True, timeout=60)
    finally:
        server.shutdown()
        server.server_close()
    assert p.returncode == 66 and "no-such-ged" in p.stderr, (p.returncode, p.stdout, p.stderr)
    assert posts == [], f"the model was loaded and left loaded: {posts}"


if __name__ == "__main__":
    unittest.main()
