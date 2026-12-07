#!/bin/bash
# test_nightly_hallie_replay.sh — the replay runner's host/model defaults and
# preflight, against a stub ollama. Born of the first nightly run (2026-09-08
# 02:37): the wrong model tag cost 900 s and paired zero turns. Extended
# 2026-09-12 when the defaults moved to the M4's own ollama (127.0.0.1) and
# the app's SELECTED brain, after the M5 slept through the 09/11->12 night.
# Run: scripts/test_nightly_hallie_replay.sh
set -u
# The tree this file lives in, not Rick's checkout: run from a worktree (or the
# nightly's own clone) it must test THAT tree's script (2026-12-01: it tested
# ~/dev/VideoScan's copy, so a fix could not go green before it was on main).
REPO=${REPO:-$(cd "$(dirname "$0")/.." && pwd)}
T=$(mktemp -d /tmp/hallie-replay-test.XXXXXX)
PASS=0; FAIL=0
# Free what the run allocated, however it ends (review 12/03: an abort leaked
# the stubs and their 600 s children): every stub, every child it started.
STUB_PIDS=""
cleanup() {
    for f in "$T"/*.pid; do [ -e "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
    for p in $STUB_PIDS; do kill "$p" 2>/dev/null; done
    rm -rf "$T"
}
trap cleanup EXIT
# The leaked runner's executable is named ollama, as a real runner's is (the
# check reads the kernel's name, ps ucomm, and refuses any other). A copied
# /bin/sleep is killed by code signing and a symlink reads as "sleep", so a
# four-line program is built (the linker signs it ad hoc).
mkdir -p "$T/bin"
printf '#include <unistd.h>\nint main(void) { for (;;) pause(); }\n' | cc -x c -o "$T/bin/ollama" - 2>"$T/cc.log" \
    || { echo "  FAIL could not build the stand-in runner: $(cat "$T/cc.log")"; exit 1; }
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

# A stub /api/tags server listing the models named in its argument. Its
# output is redirected so the $(…) that captures the PID returns at once.
stub() {
    python3 - "$1" "$2" "$T/posts.jsonl" > "$T/stub.log" 2>&1 <<'PYEOF' &
import http.server, json, subprocess, sys, threading
port = int(sys.argv[1]); names = [n for n in sys.argv[2].split(",") if n]
# Tests 17-19 (2026-12-03): loading "leak:1b" or "busy:1b" starts a CHILD of this
# server that the unload does not stop, as ollama's stopped-but-never-exited MLX
# runner was. Its argv is nothing like "ollama runner --model <tag>" (the 02:41
# orphan was invisible to that pgrep). It is reaped like a Go cmd.Wait would.
# "busy:1b" also stays listed in /api/ps (a model ollama says is in use).
loaded = []
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, obj):
        body = json.dumps(obj).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path.startswith("/api/ps"):
            self.send({"models": [{"name": n} for n in loaded]}); return
        self.send({"models": [{"name": n} for n in names]})
    def do_POST(self):
        # The load call (/api/generate, no prompt). "broken:1b" is listed but will not load.
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}")
        with open(sys.argv[3], "a") as f: f.write(json.dumps(req) + "\n")   # every load/unload call, for Tests 16-17
        want = req.get("model")
        if want in ("leak:1b", "busy:1b") and req.get("keep_alive") != 0:
            child = subprocess.Popen([sys.argv[3].rsplit("/", 1)[0] + "/bin/ollama"])
            threading.Thread(target=child.wait, daemon=True).start()
            open(sys.argv[3] + "." + want.split(":")[0] + ".pid", "w").write(str(child.pid))
            if want == "busy:1b": loaded.append(want)
        self.send({"error": "llama runner process has terminated"} if want == "broken:1b" else {"done": True})
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PYEOF
    echo $!
}
PORT=$(( 20000 + RANDOM % 10000 ))
PID=$(stub "$PORT" "qwen3.8:27b-mlx,devstral:24b,broken:1b,leak:1b,busy:1b")
STUB_PIDS="$PID"
STUB="http://127.0.0.1:$PORT"
# Wait until the stub answers, up to 15 s. A fixed half second was not enough on
# a busy M4 (2026-11-10: the first four cases ran before python had bound the
# port and read as "host did not answer"). A stub that never comes up is said so.
STUB_WAIT=${STUB_WAIT_TENTHS:-150}; up=0
for _ in $(seq 1 "$STUB_WAIT"); do
    if curl -s -m 1 -o /dev/null "$STUB/api/tags" 2>/dev/null; then up=1; break; fi
    sleep 0.1
done
if [ "$up" != 1 ]; then
    echo "  FAIL the stub server on $STUB never answered: $(head -c 300 "$T/stub.log" 2>/dev/null)"
    kill "$PID" 2>/dev/null; rm -rf "$T"
    echo "passed 0, failed 1"; exit 1
fi

# The app's Settings > Archivist Brain, stood in for by a plist file so the
# tests never read (or depend on) Rick's real preference. UNSET points at a
# file that does not exist; SET names devstral:24b.
UNSET="$T/no-such-prefs.plist"
SET="$T/app-prefs.plist"
python3 -c 'import plistlib,sys; open(sys.argv[1],"wb").write(plistlib.dumps({"archivist.ollamaModel": "devstral:24b"}))' "$SET"

# Every case scrubs the env overrides first so a developer's shell cannot
# leak into the assertions; the case that tests an override sets it inline.
# START_OLLAMA=0: no case may start a real `ollama serve` on this machine; the
# cases that test the start set it back to 1 with a FAKE executable.
run() { env -u VIDEOSCAN_HALLIE_REPLAY_HOST -u VIDEOSCAN_HALLIE_REPLAY_MODEL -u VIDEOSCAN_HALLIE_REPLAY_GEDCOM \
            -u VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN -u VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIND \
            VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=0 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_LOG="$T/ollama.log" "$@"; }
reason_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("hallie_replay_reason",""))' "$1" 2>/dev/null; }
field_of()  { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],""))' "$1" "$2" 2>/dev/null; }

echo "Test 1: no --model, app setting unset → the documented brain qwen3.8:27b-mlx"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r1.json" --host "$STUB" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q 'model=qwen3.8:27b-mlx source="documented brain' && ok "$out" || fail "rc=$rc $out"

echo "Test 2: no --model, app setting SET → the app's selected brain, not the host's list"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$SET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r2.json" --host "$STUB" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q 'model=devstral:24b source="app setting archivist.ollamaModel"' && ok "$out" || fail "rc=$rc $out"

echo "Test 3: VIDEOSCAN_HALLIE_REPLAY_MODEL outranks the app setting; --model outranks the env"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$SET" VIDEOSCAN_HALLIE_REPLAY_MODEL=qwen3.8:27b-mlx "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r3a.json" --host "$STUB" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q 'model=qwen3.8:27b-mlx source="VIDEOSCAN_HALLIE_REPLAY_MODEL"' && ok "env: $out" || fail "env: rc=$rc $out"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$SET" VIDEOSCAN_HALLIE_REPLAY_MODEL=qwen3.8:27b-mlx "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r3b.json" --host "$STUB" --model devstral:24b --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q 'model=devstral:24b source="--model"' && ok "flag: $out" || fail "flag: rc=$rc $out"

echo "Test 4: the default host is the M4's own ollama at 127.0.0.1:11434; the env override and --host outrank it"
# The default case may pass or fail preflight depending on what is really
# listening on this machine; only the chosen host is asserted.
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r4a.json" --model qwen3.8:27b-mlx --dry-run 2>&1)
echo "$out" | grep -q '^dry-run: host=http://127.0.0.1:11434 ' && ok "default: $out" || fail "default: $out"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_HOST="$STUB" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r4b.json" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "^dry-run: host=$STUB " && ok "env: $out" || fail "env: rc=$rc $out"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_HOST="http://127.0.0.1:1" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r4c.json" --host "$STUB" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "^dry-run: host=$STUB " && ok "flag: $out" || fail "flag: rc=$rc $out"

echo "Test 5: a model the host lacks fails in seconds, names host + tag, lanes not-run"
start=$(date +%s)
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r5.json" --host "$STUB" --model qwen3.8:27b 2>&1); rc=$?
took=$(( $(date +%s) - start ))
reason=$(reason_of "$T/r5.json"); status="$(field_of "$T/r5.json" hallie_replay_status) $(field_of "$T/r5.json" hallie_strict_status) $(field_of "$T/r5.json" hallie_advisory_status)"
if [ "$rc" = 1 ] && [ "$took" -lt 30 ] && [ "$status" = "failed not-run not-run" ] \
   && echo "$reason" | grep -q "^model qwen3.8:27b (--model) is not on $STUB (has: qwen3.8:27b-mlx devstral:24b"; then
    ok "failed fast (${took}s): $reason"
else
    fail "rc=$rc took=${took}s status=$status reason=$reason"
fi

echo "Test 6: a host that does not answer fails with a reason naming host AND the wanted tag"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$SET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r6.json" --host "http://127.0.0.1:1" 2>&1); rc=$?
reason=$(reason_of "$T/r6.json")
[ "$rc" = 1 ] && echo "$reason" | grep -q "^host http://127.0.0.1:1 did not answer /api/tags (or lists no models); wanted model devstral:24b (app setting archivist.ollamaModel)" \
    && [ "$(field_of "$T/r6.json" hallie_replay_model_source)" = "app setting archivist.ollamaModel" ] \
    && ok "$reason" || fail "rc=$rc reason=$reason"

echo "Test 7: --model present on the host passes preflight"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r7.json" --host "$STUB" --model devstral:24b --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "model=devstral:24b" && ok "$out" || fail "rc=$rc $out"

echo "Test 8: a test host without the Master Archive names its tree (2026-10-30): env, then --gedcom outranks it"
mkdir -p "$T/ged-env" "$T/ged-flag"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_GEDCOM="$T/ged-env" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r8a.json" --host "$STUB" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "gedcom=$T/ged-env" && ok "env: $out" || fail "env: rc=$rc $out"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_GEDCOM="$T/ged-env" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r8b.json" --host "$STUB" --gedcom "$T/ged-flag" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "gedcom=$T/ged-flag" && ok "flag: $out" || fail "flag: rc=$rc $out"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r8c.json" --host "$STUB" --dry-run 2>&1); rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "gedcom=archive" && ok "default: $out" || fail "default: rc=$rc $out"

echo "Test 9: the row records which tree a run used; a missing --gedcom path is refused, not silently ignored"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$SET" VIDEOSCAN_HALLIE_REPLAY_GEDCOM="$T/ged-env" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r9a.json" --host "http://127.0.0.1:1" 2>&1); rc=$?
[ "$(field_of "$T/r9a.json" hallie_replay_gedcom)" = "$T/ged-env" ] && ok "recorded" || fail "rc=$rc gedcom=$(field_of "$T/r9a.json" hallie_replay_gedcom)"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r9b.json" --host "$STUB" --gedcom "$T/no-such-ged" --dry-run 2>&1); rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "no-such-ged" && ok "refused: $out" || fail "missing path: rc=$rc $out"

# ── 2026-11-15: a local Ollama that is down is started; the model is loaded ──
# The nights of 11/05, 11/06 and 11/15 replayed nothing: nothing keeps Ollama
# up on the Ultra and the runner only looked. A FAKE `ollama`: it records how
# it was called and serves /api/tags on the port it was told to bind.
FAKE="$T/fake-ollama"
cat > "$FAKE" <<FAKEEOF
#!/bin/bash
echo "\$OLLAMA_HOST \$*" >> "$T/fake-calls.txt"
exec python3 - "\${OLLAMA_HOST##*:}" <<'PYEOF'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        body = json.dumps({"models": [{"name": "some-other:1b"}]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PYEOF
FAKEEOF
chmod +x "$FAKE"
DOWN_PORT=$(( PORT + 1 )); DOWN="http://127.0.0.1:$DOWN_PORT"
started_of() { field_of "$1" hallie_replay_ollama_started; }

echo "Test 10: a remote host that is down is never started from here"
out=$(run VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=1 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$FAKE" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r10.json" --host "http://no-such-host.invalid:11434" 2>&1); rc=$?
[ "$rc" = 1 ] && [ ! -e "$T/fake-calls.txt" ] && [ "$(started_of "$T/r10.json")" = "False" ] && ok "not started: $(reason_of "$T/r10.json")" || fail "rc=$rc calls=$(cat "$T/fake-calls.txt" 2>/dev/null) $out"

echo "Test 11: --dry-run starts nothing; START_OLLAMA=0 starts nothing"
out=$(run VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=1 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$FAKE" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r11a.json" --host "$DOWN" --dry-run 2>&1); rc=$?
[ "$rc" = 1 ] && [ ! -e "$T/fake-calls.txt" ] && ok "dry-run: $out" || fail "dry-run: rc=$rc $out"
out=$(run VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$FAKE" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r11b.json" --host "$DOWN" 2>&1); rc=$?
[ "$rc" = 1 ] && [ ! -e "$T/fake-calls.txt" ] && ok "switched off: $(reason_of "$T/r11b.json")" || fail "switched off: rc=$rc $out"

echo "Test 12: a local host that is down and no ollama executable: failed, and the reason says so"
out=$(run VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=1 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$T/no-such-ollama" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r12.json" --host "$DOWN" 2>&1); rc=$?
reason=$(reason_of "$T/r12.json")
[ "$rc" = 1 ] && echo "$reason" | grep -q "did not answer /api/tags.*it is down and there is no ollama executable to start" \
    && [ "$(started_of "$T/r12.json")" = "False" ] && ok "$reason" || fail "rc=$rc reason=$reason"

echo "Test 13: an executable that never answers: failed in the wait, the reason names the wait and the log"
printf '#!/bin/bash\nexit 0\n' > "$T/dead-ollama"; chmod +x "$T/dead-ollama"
out=$(run VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=1 VIDEOSCAN_HALLIE_REPLAY_START_WAIT_TENTHS=10 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$T/dead-ollama" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r13.json" --host "$DOWN" 2>&1); rc=$?
reason=$(reason_of "$T/r13.json")
[ "$rc" = 1 ] && echo "$reason" | grep -q "it was down; started $T/dead-ollama serve and it did not answer within 1 s (see $T/ollama.log)" \
    && ok "$reason" || fail "rc=$rc reason=$reason"

echo "Test 14: a LOCAL host that is down is started: 'serve', bound to loopback on the host's port, in its own session; the row says so"
out=$(run VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=1 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$FAKE" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r14.json" --host "$DOWN" 2>&1); rc=$?
reason=$(reason_of "$T/r14.json")
FAKE_PIDS=$(lsof -ti "tcp:$DOWN_PORT" -sTCP:LISTEN 2>/dev/null)
if [ "$(cat "$T/fake-calls.txt" 2>/dev/null)" = "127.0.0.1:$DOWN_PORT serve" ] && [ "$(started_of "$T/r14.json")" = "True" ] \
   && echo "$out" | grep -q "^hallie replay: $DOWN was down — started $FAKE serve" \
   && echo "$reason" | grep -q "^model qwen3.8:27b-mlx (documented brain (app setting unset)) is not on $DOWN (has: some-other:1b"; then
    ok "started, then judged on what it serves: $reason"
else
    fail "rc=$rc calls=$(cat "$T/fake-calls.txt" 2>/dev/null) started=$(started_of "$T/r14.json") reason=$reason out=$out"
fi
# It outlives the run that started it (its own session), and a second run finds it up and starts nothing.
if [ -n "$FAKE_PIDS" ] && curl -s -m 2 -o /dev/null "$DOWN/api/tags"; then ok "still serving after the run ended"; else fail "the started server did not outlive the run"; fi
out=$(run VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=1 VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN="$FAKE" VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r14b.json" --host "$DOWN" 2>&1)
[ "$(wc -l < "$T/fake-calls.txt" | tr -d ' ')" = 1 ] && [ "$(started_of "$T/r14b.json")" = "False" ] && ok "a host that answers is not started again" || fail "second run: calls=$(cat "$T/fake-calls.txt") started=$(started_of "$T/r14b.json")"
for p in $FAKE_PIDS; do kill "$p" 2>/dev/null; done

echo "Test 15: a model that is listed but will not load: failed before any lane, in the server's words"
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r15.json" --host "$STUB" --model broken:1b 2>&1); rc=$?
reason=$(reason_of "$T/r15.json"); status="$(field_of "$T/r15.json" hallie_replay_status) $(field_of "$T/r15.json" hallie_strict_status)"
[ "$rc" = 1 ] && [ "$status" = "failed not-run" ] \
    && echo "$reason" | grep -q "^model broken:1b (--model) is on $STUB but did not load: llama runner process has terminated" \
    && ok "$reason" || fail "rc=$rc status=$status reason=$reason"

# ── 2026-12-01: the model is unloaded when the replay ends; a runner that ──
# outlives the unload is reported, not killed. The Ultra ran out of memory at
# 07:15 on 12/01 behind a 99 GB runner ollama had "stopped" at 02:39. The
# lanes are stood in for by a PY that does nothing (each lane then fails at
# once); the stub records every load/unload body.
posts_for() { python3 -c 'import json,sys
for l in open(sys.argv[1]):
    d = json.loads(l)
    if d.get("model") == sys.argv[2]: print(json.dumps(d, sort_keys=True))' "$T/posts.jsonl" "$1" 2>/dev/null; }

# The stub stands in for ollama serve: the check is told its executable's name.
SERVE_COMM=$(ps -o ucomm= -p "$PID" | tr -d ' ')
echo "Test 16: after the lanes the model is unloaded (keep_alive 0); the load asked for the app's 32k window; no leftover runner"
out=$(run PY=/usr/bin/true VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS=5 VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_SERVE_COMM="$SERVE_COMM" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r16.json" --host "$STUB" --model devstral:24b --strict-only 2>&1); rc=$?
posts=$(posts_for devstral:24b)
if echo "$posts" | grep -q '"keep_alive": "60m", "model": "devstral:24b", "options": {"num_ctx": 32768}' \
   && echo "$posts" | tail -1 | grep -q '"keep_alive": 0, "model": "devstral:24b"}' \
   && echo "$out" | grep -q "^hallie replay: devstral:24b unloaded from $STUB" \
   && [ "$(field_of "$T/r16.json" hallie_replay_leftover_runners)" = "[]" ]; then
    ok "loaded at 32k, unloaded at the end"
else
    fail "rc=$rc posts=$posts leftover=$(field_of "$T/r16.json" hallie_replay_leftover_runners) out=$out"
fi

alive() { kill -0 "$1" 2>/dev/null; }
# ── 2026-12-03: an orphan is a child of ollama serve, whatever its argv; it is ──
# KILLED when ollama lists no model (Rick 2026-12-03: "yes, kill orphaned
# runners"), reported and left alone when ollama still lists one.

echo "Test 17: a runner ollama no longer lists, still alive under serve after the unload, is KILLED and the row says so"
out=$(run PY=/usr/bin/true VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS=5 VIDEOSCAN_HALLIE_REPLAY_KILL_GRACE_TENTHS=20 VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_SERVE_COMM="$SERVE_COMM" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r17.json" --host "$STUB" --model leak:1b --strict-only 2>&1); rc=$?
LEAK=$(cat "$T/posts.jsonl.leak.pid" 2>/dev/null)
leftover=$(field_of "$T/r17.json" hallie_replay_leftover_runners)
if [ -n "$LEAK" ] && ! alive "$LEAK" && echo "$leftover" | grep -q "'pid': $LEAK" && echo "$leftover" | grep -q "'killed': True" \
   && echo "$out" | grep -q "KILLED orphaned ollama runner(s) $LEAK(" && echo "$out" | grep -q "children before the unload: $LEAK ollama"; then
    ok "killed: $leftover"
else
    fail "rc=$rc leak=$LEAK alive=$(alive "$LEAK" && echo yes || echo no) leftover=$leftover out=$out"
fi
[ -n "$LEAK" ] && kill "$LEAK" 2>/dev/null

echo "Test 18: KILL_ORPHANS=0 switches the kill off: reported, alive"
rm -f "$T/posts.jsonl.leak.pid"
out=$(run PY=/usr/bin/true VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS=0 VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS=5 VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_SERVE_COMM="$SERVE_COMM" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r19.json" --host "$STUB" --model leak:1b --strict-only 2>&1); rc=$?
LEAK=$(cat "$T/posts.jsonl.leak.pid" 2>/dev/null)
leftover=$(field_of "$T/r19.json" hallie_replay_leftover_runners)
[ -n "$LEAK" ] && alive "$LEAK" && echo "$leftover" | grep -q "'killed': False" && echo "$leftover" | grep -q "the kill is switched off" && ok "switched off: $leftover" || fail "rc=$rc leak=$LEAK leftover=$leftover out=$out"
[ -n "$LEAK" ] && kill "$LEAK" 2>/dev/null

echo "Test 19: ollama still lists a model: the child under serve is reported, NOT killed (refuse rather than guess; its own stub)"
BPORT=$(( PORT + 3 )); BPID=$(stub "$BPORT" "busy:1b"); STUB_PIDS="$STUB_PIDS $BPID"; BSTUB="http://127.0.0.1:$BPORT"
for _ in $(seq 1 150); do curl -s -m 1 -o /dev/null "$BSTUB/api/tags" 2>/dev/null && break; sleep 0.1; done
out=$(run PY=/usr/bin/true VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS=5 VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" VIDEOSCAN_HALLIE_REPLAY_SERVE_COMM="$SERVE_COMM" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r18.json" --host "$BSTUB" --model busy:1b --strict-only 2>&1); rc=$?
BUSY=$(cat "$T/posts.jsonl.busy.pid" 2>/dev/null)
leftover=$(field_of "$T/r18.json" hallie_replay_leftover_runners)
if [ -n "$BUSY" ] && alive "$BUSY" && echo "$leftover" | grep -q "'killed': False" && echo "$leftover" | grep -q "1 loaded model(s): may be in use" \
   && echo "$out" | grep -q "WARNING — a runner is still alive after the unload and was not killed"; then
    ok "reported, alive: $leftover"
else
    fail "rc=$rc busy=$BUSY alive=$(alive "$BUSY" && echo yes || echo no) leftover=$leftover out=$out"
fi
[ -n "$BUSY" ] && kill "$BUSY" 2>/dev/null

echo "Test 20: the listener is not ollama: NOT CHECKED in the log AND in the row, never []"
out=$(run PY=/usr/bin/true VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS=5 VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r20.json" --host "$STUB" --model devstral:24b --strict-only 2>&1); rc=$?
leftover=$(field_of "$T/r20.json" hallie_replay_leftover_runners)
echo "$out" | grep -q "orphaned runners NOT CHECKED: the listener on port $PORT is" && echo "$leftover" | grep -q "not checked: the listener on port $PORT is" \
    && ok "row: $leftover" || fail "rc=$rc leftover=$leftover out=$out"

echo "Test 21: a missing --gedcom path on a REAL run is refused (66) before the model is loaded (#555: it was loaded, then left loaded)"
# qwen3.8:27b-mlx is listed by the stub and loaded by no other case: any post naming it is this run's.
out=$(run VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS="$UNSET" "$REPO/scripts/nightly_hallie_replay.sh" --out "$T/r21.json" --host "$STUB" --model qwen3.8:27b-mlx --gedcom "$T/no-such-ged" --strict-only 2>&1); rc=$?
posts=$(posts_for qwen3.8:27b-mlx)
[ "$rc" = 66 ] && echo "$out" | grep -q "no-such-ged" && [ -z "$posts" ] && ok "refused, nothing loaded: $out" \
    || fail "rc=$rc model loaded and left: posts=$posts out=$out"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
