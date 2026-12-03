#!/bin/bash
# nightly_hallie_replay.sh — replay Rick's recorded Hallie questions through
# the real app and the real model, and say honestly what passed.
#
# Rick, 2026-09-07: "I thought we had an automated hallie testbed to identify
# and prevent regressions?" We had the recorder (hallie_harvest_queries.py,
# every session) and the harness (hallie_eval.py), and NOTHING ran them: the
# last full replay was 09/03 and the harness exited 0 whatever happened. codex
# fixed the harness semantics (#1190); this is the runner.
#
# Two lanes, reported separately and never blended:
#   STRICT    tests/hallie_strict_regressions.json — live misses whose fix has
#             a unit test. A defect on ANY entry fails the strict verdict.
#   ADVISORY  tests/hallie_eval_corpus.json — every harvested question. Graded
#             and counted; unreviewed expectations never count as "passed".
#
# Output: one JSON object (--out) the nightly merges into its durable row, with
# provenance a reader can reproduce from: git SHA, binary and its mtime, model,
# host, corpus and manifest SHA-256, compiled-tree generation. Status is one of
# ok | failed | incomplete | not-run, and a lane that did not finish inside the
# budget is INCOMPLETE with its completed count — never a subset presented as
# the whole (codex #1189).
#
# On demand:  scripts/nightly_hallie_replay.sh --out /tmp/hallie.json
# Options:    --bin <VideoScan binary>  --host <ollama url>  --model <tag>
#             --budget-seconds <N>  --strict-only  --advisory-only  --dry-run
#             --live (colored queries and answers in this terminal)
#             --speech (read answers with Hallie's selected app voice)
# Defaults:   host  http://127.0.0.1:11434 — the M4's OWN ollama (GH #181:
#                   it binds loopback only, so never RicksM4.local)
#             model the app's SELECTED Hallie brain (Settings > Archivist
#                   Brain, read-only from UserDefaults), else qwen3.8:27b-mlx
# Overrides:  VIDEOSCAN_HALLIE_REPLAY_HOST / VIDEOSCAN_HALLIE_REPLAY_MODEL for
#             a manual run against the M5; --host / --model outrank them.
# Preflight: /api/tags must answer AND list that exact tag, or the row is
# `failed` in seconds with a one-line reason naming host + tag.
# A LOCAL host that is down is STARTED first (2026-11-15), and the model is
# LOADED before the first question; see "THE LOCAL OLLAMA" below.
set -u
REPO=${REPO:-$HOME/dev/VideoScan}
# This script's own folder: its helpers ship beside it (REPO may be a test stub).
HERE=$(cd "$(dirname "$0")" && pwd)
PY=${PY:-$REPO/venv/bin/python}
[ -x "$PY" ] || PY=python3
LOGDIR=${LOGDIR:-$HOME/Library/Logs/VideoScan/hallie-eval}
mkdir -p "$LOGDIR"

OUT=""; BIN=""; HOST=""; MODEL=""; GEDCOM="${VIDEOSCAN_HALLIE_REPLAY_GEDCOM:-}"; BUDGET=${NIGHTLY_HALLIE_BUDGET_SECONDS:-3600}
LANES="strict advisory"; DRY_RUN=0; LIVE=0; SPEECH=0
usage() {
    cat <<'USAGE'
Usage: scripts/nightly_hallie_replay.sh --live [--out summary.json] [options]
       scripts/nightly_hallie_replay.sh --out summary.json [options]

  --live                Show queries in cyan, answers in green, flags in yellow.
                        Without --out, save a timestamped summary in LOGDIR.
  --speech              Enable --live and use Hallie's selected app voice/pace.
                        Each spoken answer finishes before the next query.
  --out PATH            Save the final graded JSON summary to PATH.
  --strict-only         Run only the strict regression questions.
  --advisory-only       Run only the full advisory corpus.
  --bin PATH            VideoScan binary to test.
  --gedcom PATH         Family tree (.ged or a folder of pulls) for a host without
                        the Master Archive (the M4 test host since 2026-10-27).
                        Default: the archive's promoted tree, as in the app.
                        Env: VIDEOSCAN_HALLIE_REPLAY_GEDCOM.
  --host URL            Ollama host (default: http://127.0.0.1:11434).
  --model TAG           Override the app's selected Hallie model.
  --budget-seconds N    Total replay budget (default: 3600).
  --dry-run             Check model/host availability without running questions.
  --help                Show this help.
USAGE
}
while [ $# -gt 0 ]; do
    case "$1" in
        --out|--bin|--host|--model|--gedcom|--budget-seconds)
            [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 64; } ;;
    esac
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        --bin) BIN="$2"; shift 2 ;;
        --host) HOST="$2"; shift 2 ;;
        --model) MODEL="$2"; shift 2 ;;
        --gedcom) GEDCOM="$2"; shift 2 ;;
        --budget-seconds) BUDGET="$2"; shift 2 ;;
        --strict-only) LANES="strict"; shift ;;
        --advisory-only) LANES="advisory"; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --live) LIVE=1; shift ;;
        --speech) SPEECH=1; LIVE=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 64 ;;
    esac
done
if [ "$LIVE" = 1 ]; then
    OUT=${OUT:-$LOGDIR/replay-$(date +%Y%m%dT%H%M%S)-$$.summary.json}
    # run_lane is captured with $(...), so keep live output on the caller's
    # stderr, never on the stdout reserved for its lane summary JSON.
    exec 3>&2
    [ "$DRY_RUN" = 1 ] || echo "Hallie summary will be saved to: $OUT" >&3
fi
[ -n "$OUT" ] || { echo "--out is required (or use --live)" >&2; exit 64; }

# WHICH HOST, WHICH MODEL (2026-09-12). Rick's standing ruling (codex #1359):
# Hallie tests run on the M4, against the M4's own brain. This script used to
# default to ricksm5, and on the night of 09/11->12 the M5 was asleep at
# 02:xx: "host http://ricksm5.local:11434 did not answer /api/tags" and the
# night produced nothing. The M4's ollama binds 127.0.0.1 only (GH #181), so
# the default is the loopback address — never RicksM4.local, which resolves
# to IPv6 link-local and times out from the M4 itself.
#
# The model is the one Rick actually uses: the app's SELECTED brain, read
# (read-only) from the same UserDefaults key the Settings pane writes
# (archivist.ollamaModel in Rick-Breen.VideoScan; `defaults` follows the
# sandbox container). Unset -> the documented brain, qwen3.8:27b-mlx. The
# host's tag list no longer chooses: a replay against whichever model
# happens to be installed measures a different brain than the one Rick
# talks to, and that is how the 09/08 night paired zero turns.
#
# Env overrides exist so a hand run can point at the M5:
#   VIDEOSCAN_HALLIE_REPLAY_HOST / VIDEOSCAN_HALLIE_REPLAY_MODEL
# (--host / --model outrank them). VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS is
# for the tests only: a plist path standing in for the app's domain.
HOST=${HOST:-${VIDEOSCAN_HALLIE_REPLAY_HOST:-http://127.0.0.1:11434}}
APP_DEFAULTS=${VIDEOSCAN_HALLIE_REPLAY_APP_DEFAULTS:-Rick-Breen.VideoScan}
DOCUMENTED_BRAIN="qwen3.8:27b-mlx"
MODEL_SOURCE="--model"
if [ -z "$MODEL" ]; then
    if [ -n "${VIDEOSCAN_HALLIE_REPLAY_MODEL:-}" ]; then
        MODEL=$VIDEOSCAN_HALLIE_REPLAY_MODEL; MODEL_SOURCE="VIDEOSCAN_HALLIE_REPLAY_MODEL"
    else
        MODEL=$(defaults read "$APP_DEFAULTS" archivist.ollamaModel 2>/dev/null | tr -d '[:space:]')
        if [ -n "$MODEL" ]; then
            MODEL_SOURCE="app setting archivist.ollamaModel"
        else
            MODEL=$DOCUMENTED_BRAIN; MODEL_SOURCE="documented brain (app setting unset)"
        fi
    fi
fi

# PREFLIGHT: THE HOST MUST ANSWER AND LIST THAT EXACT TAG, OR SAY SO IN
# SECONDS. First nightly run, 2026-09-08 02:37: the wrong tag sat for its
# whole 900 s share pairing zero turns. The row said "incomplete" — honest,
# but an hour of the night for a name. A host that does not answer, or a
# model the host does not have, is `failed` with host + tag in the reason —
# never a 900 s wait.
#
# THE LOCAL OLLAMA (Rick, 2026-11-15: "the testbed for hallie should ensure
# the default model is loaded"). On the Ultra nothing keeps Ollama up: the app
# starts it on a Hallie turn and it then lives until something stops it. The
# nights of 11/05, 11/06 and 11/15 found it down and replayed nothing, and
# every good night in between rode on a server someone had started days
# before. So:
#   1. A LOOPBACK host that does not answer is started here (`ollama serve`,
#      its own session so it outlives this run, appended to the same
#      ollama.log the app writes). Bound to loopback only: an unattended
#      script does not open an unauthenticated port on the LAN (GH #181).
#      VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIND=0.0.0.0 is the app's own bind.
#      A remote host is never started from here. --dry-run starts nothing.
#      VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA=0 turns it off (the tests).
#   2. The chosen model is LOADED (an empty /api/generate, the documented
#      load call) before the lanes run, so the first strict question does not
#      pay the load out of its own timeout, and a model that is listed but
#      will not load is `failed` with the server's own words.
# Both facts ride in the row: hallie_replay_ollama_started, hallie_replay_model_load_s.
PREFLIGHT_REASON=""
OLLAMA_STARTED=false; OLLAMA_NOTE=""; MODEL_LOAD_S=""
host_alive() { curl -s -o /dev/null --max-time 5 "$HOST/api/version" 2>/dev/null; }
tags_of() {
    curl -s --max-time 15 "$HOST/api/tags" 2>/dev/null \
        | python3 -c 'import json,sys
try: print("\n".join(m["name"] for m in json.load(sys.stdin).get("models",[])))
except Exception: pass' 2>/dev/null
}
is_loopback() {
    case "$1" in http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*) return 0 ;; esac
    return 1
}
start_local_ollama() {
    local bin="${VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIN:-}" c
    if [ -z "$bin" ]; then
        for c in /opt/homebrew/bin/ollama /usr/local/bin/ollama; do [ -x "$c" ] && { bin=$c; break; }; done
    fi
    if [ -z "$bin" ] || [ ! -x "$bin" ]; then
        OLLAMA_NOTE="it is down and there is no ollama executable to start (looked in /opt/homebrew/bin, /usr/local/bin)"; return 1
    fi
    local port=${HOST##*:}; port=${port%%/*}
    case "$port" in ''|*[!0-9]*) port=11434 ;; esac
    local log="${VIDEOSCAN_HALLIE_REPLAY_OLLAMA_LOG:-$HOME/Library/Logs/VideoScan/ollama.log}"
    mkdir -p "$(dirname "$log")"
    # Its own session (setsid): the nightly runs this script under a
    # process-group watchdog, and the server must outlive the run.
    OLLAMA_HOST="${VIDEOSCAN_HALLIE_REPLAY_OLLAMA_BIND:-127.0.0.1}:$port" nohup python3 -c \
        'import os,sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$bin" serve >> "$log" 2>&1 < /dev/null &
    local tenths=${VIDEOSCAN_HALLIE_REPLAY_START_WAIT_TENTHS:-300}
    for _ in $(seq 1 "$tenths"); do
        if host_alive; then OLLAMA_STARTED=true; echo "hallie replay: $HOST was down — started $bin serve (log: $log)"; return 0; fi
        sleep 0.1
    done
    OLLAMA_NOTE="it was down; started $bin serve and it did not answer within $((tenths / 10)) s (see $log)"; return 1
}
# Loads $MODEL on $HOST; prints the seconds it took, or returns 1 with the
# server's reason on stdout.
load_model() {
    local started=$(date +%s) body resp rc
    # num_ctx = the app's own window (OllamaQueryTranslator.defaultContextTokens),
    # so a GGUF model is loaded once at the size every question asks for, not
    # loaded at its default and reloaded by the first question. (ollama
    # 0.40.19's MLX engine ignores it and sizes for 262k regardless — see
    # unload_model below for why that matters.)
    body=$(MODEL="$MODEL" python3 -c 'import json,os; print(json.dumps({"model": os.environ["MODEL"], "keep_alive": "60m", "options": {"num_ctx": 32768}}))')
    resp=$(curl -s --max-time "${VIDEOSCAN_HALLIE_REPLAY_LOAD_SECONDS:-600}" -H 'Content-Type: application/json' \
                -d "$body" "$HOST/api/generate" 2>/dev/null); rc=$?
    if [ "$rc" != 0 ]; then echo "no answer to the load call (curl rc $rc)"; return 1; fi
    local err
    err=$(printf '%s' "$resp" | python3 -c 'import json,sys
try:
    lines = [json.loads(l) for l in sys.stdin.read().splitlines() if l.strip()]
except ValueError:
    lines = []
print(next((str(d["error"])[:200] for d in lines if isinstance(d, dict) and d.get("error")), ""))' 2>/dev/null)
    if [ -n "$err" ]; then echo "$err"; return 1; fi
    echo $(( $(date +%s) - started ))
}

# THE MODEL GOES WHEN THE REPLAY DOES (2026-12-01, 2026-12-03). Twice (11/30->12/01
# at 02:39, 12/02->12/03 at 02:41) a failed /api/chat made ollama's own scheduler
# swap the runner: it logged "stopping mlx runner subprocess pid=N", started a
# new one, and pid N never exited. It held 99 GB, then 145 GB, until the
# kernel's out-of-memory kill at 07:15 / 07:13. `ollama ps` no longer lists it.
# The MLX engine sizes every load for 262k tokens (~45 GB of KV on top of 18 GB
# of weights) whatever num_ctx asks. So when the lanes are done:
#   1. unload the model now (keep_alive 0, ollama's documented unload) rather
#      than leave it resident for its 60-minute keep_alive;
#   2. find every runner still alive: a CHILD OF THE `ollama serve` process that
#      listens on the host's port, whatever its state or command line. (The
#      12/01 check matched `pgrep -f "ollama runner --model <tag>"`: a live
#      runner matches it — verified 12/03 — but the 02:41 orphan did not, most
#      likely because a process stuck exiting has no readable argv. `ps` still
#      lists it, with its parent.)
#   3. if ollama lists NO model loaded (/api/ps empty), every child left is an
#      orphan: KILL it (TERM, then KILL after 5 s) and say so. Rick, 2026-12-03:
#      "yes, kill orphaned runners" (DECISIONS). If ollama still lists a model,
#      a child may be a real runner someone is using: report, never kill
#      (refuse rather than guess).
# Every child's pid/ppid/state/rss/command is printed before and after the
# unload, so the log says what an orphan was. Loopback hosts only: a remote
# host's processes are not ours to look at.
LEFTOVER_RUNNERS="[]"
host_port() { local port=${HOST##*:}; port=${port%%/*}; case "$port" in ''|*[!0-9]*) port=11434 ;; esac; echo "$port"; }
# The pid(s) listening on the host's port (ollama serve).
serve_pids() { lsof -nP -ti "tcp:$(host_port)" -sTCP:LISTEN 2>/dev/null | sort -u | tr '\n' ' '; }
# Children of the serve process(es), from ps (sees a process that is exiting).
serve_children() {
    local serve="$1"
    [ -n "${serve// /}" ] || return 0
    ps -axo pid=,ppid= 2>/dev/null | SERVE="$serve" python3 -c 'import os,sys
serve = set(os.environ["SERVE"].split())
for line in sys.stdin:
    f = line.split()
    if len(f) == 2 and f[1] in serve: print(f[0])' | tr '\n' ' '
}
describe_pids() {
    [ -n "${1// /}" ] || { echo "none"; return; }
    # shellcheck disable=SC2086
    ps -o pid=,ppid=,stat=,rss=,etime=,command= -p "$(echo $1 | tr ' ' ',')" 2>/dev/null | cut -c1-240 | sed 's/^ */    /'
}
# How many models ollama says are loaded; -1 when it does not answer.
loaded_models() {
    curl -s --max-time 10 "$HOST/api/ps" 2>/dev/null | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin).get("models") or []))
except Exception: print(-1)' 2>/dev/null || echo -1
}
SERVE_PIDS=""
note_runners_before_unload() {
    is_loopback "$HOST" || return 0
    SERVE_PIDS=$(serve_pids)
    echo "hallie replay: ollama serve on $HOST: ${SERVE_PIDS:-not found}; its children before the unload:"
    describe_pids "$(serve_children "$SERVE_PIDS")"
}
unload_model() {
    local body
    body=$(MODEL="$MODEL" python3 -c 'import json,os; print(json.dumps({"model": os.environ["MODEL"], "keep_alive": 0}))')
    curl -s -o /dev/null --max-time 30 -H 'Content-Type: application/json' -d "$body" "$HOST/api/generate" 2>/dev/null || true
    is_loopback "$HOST" || return 0
    [ -n "${SERVE_PIDS// /}" ] || SERVE_PIDS=$(serve_pids)
    local tenths=${VIDEOSCAN_HALLIE_REPLAY_UNLOAD_WAIT_TENTHS:-150} pids=""
    for _ in $(seq 1 "$tenths"); do
        pids=$(serve_children "$SERVE_PIDS")
        [ -z "${pids// /}" ] && break
        sleep 0.1
    done
    [ -z "${pids// /}" ] && { echo "hallie replay: $MODEL unloaded from $HOST (no runner left under ollama serve)"; return 0; }
    echo "hallie replay: runners still alive under ollama serve after the unload:"
    describe_pids "$pids"
    local loaded kill=0 why=""
    loaded=$(loaded_models)
    if [ "${VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS:-1}" != 1 ]; then why="the kill is switched off (VIDEOSCAN_HALLIE_REPLAY_KILL_ORPHANS=0): not killed"
    elif [ "$loaded" = -1 ]; then why="ollama did not answer /api/ps: not killed"
    elif [ "$loaded" != 0 ]; then why="ollama still lists $loaded loaded model(s): may be in use, not killed"
    else kill=1; fi
    # shellcheck disable=SC2086
    LEFTOVER_RUNNERS=$(KILL=$kill WHY="$why" SERVE="$SERVE_PIDS" GRACE="${VIDEOSCAN_HALLIE_REPLAY_KILL_GRACE_TENTHS:-50}" python3 - $pids <<'PYEOF'
import json, os, signal, subprocess, sys, time
serve = set(os.environ["SERVE"].split()); kill = os.environ["KILL"] == "1"
def row(pid):
    r = subprocess.run(["ps", "-o", "ppid=,stat=,rss=,command=", "-p", str(pid)], capture_output=True, text=True)
    f = r.stdout.strip().split(None, 3)
    return None if len(f) < 3 else {"ppid": f[0], "stat": f[1], "rss_kb": int(f[2]), "command": (f[3] if len(f) > 3 else "")[:200]}
out = []
for p in sys.argv[1:]:
    pid = int(p); r = row(pid)
    if r is None:
        continue                                   # gone on its own since the listing
    item = {"pid": pid, "rss_gb": round(r["rss_kb"] / 1048576, 1), "stat": r["stat"], "command": r["command"], "killed": False}
    if kill and r["ppid"] in serve:                # still ollama serve's child: not a reused pid
        for sig, name in ((signal.SIGTERM, "TERM"), (signal.SIGKILL, "KILL")):
            try: os.kill(pid, sig)
            except ProcessLookupError: break
            for _ in range(int(os.environ["GRACE"])):
                if row(pid) is None: break
                time.sleep(0.1)
            if row(pid) is None:
                item["killed"] = True; item["signal"] = name; break
        if not item["killed"]:
            item["note"] = "survived TERM and KILL (stuck exiting?)"
    elif not kill:
        item["note"] = os.environ["WHY"]
    else:
        item["note"] = "no longer a child of ollama serve (pid reused?): not killed"
    out.append(item)
print(json.dumps(out, separators=(",", ":")))
PYEOF
)
    local killed
    killed=$(printf '%s' "$LEFTOVER_RUNNERS" | python3 -c 'import json,sys
rows = json.load(sys.stdin)
print(" ".join("%d(%s GB,%s)" % (r["pid"], r["rss_gb"], r.get("signal", "-")) for r in rows if r["killed"]))')
    if [ -n "$killed" ]; then
        echo "hallie replay: KILLED orphaned ollama runner(s) $killed — ollama listed no model loaded, so nothing was using them (Rick 2026-12-03)"
    fi
    if printf '%s' "$LEFTOVER_RUNNERS" | python3 -c 'import json,sys; sys.exit(0 if any(not r["killed"] for r in json.load(sys.stdin)) else 1)'; then
        echo "hallie replay: WARNING — a runner is still alive after the unload and was not killed: $LEFTOVER_RUNNERS"
    fi
}

if [ "$DRY_RUN" != 1 ] && [ "${VIDEOSCAN_HALLIE_REPLAY_START_OLLAMA:-1}" = 1 ] && is_loopback "$HOST" && ! host_alive; then
    start_local_ollama || true
fi
TAGS=$(tags_of)
if [ -z "$TAGS" ]; then
    PREFLIGHT_REASON="host $HOST did not answer /api/tags (or lists no models); wanted model $MODEL ($MODEL_SOURCE)${OLLAMA_NOTE:+ — $OLLAMA_NOTE}"
elif ! printf '%s\n' "$TAGS" | grep -qx "$MODEL"; then
    PREFLIGHT_REASON="model $MODEL ($MODEL_SOURCE) is not on $HOST (has: $(printf '%s' "$TAGS" | tr '\n' ' '))"
elif [ "$DRY_RUN" != 1 ]; then
    if MODEL_LOAD_S=$(load_model); then
        echo "hallie replay: $MODEL is loaded on $HOST (${MODEL_LOAD_S}s)"
    else
        PREFLIGHT_REASON="model $MODEL ($MODEL_SOURCE) is on $HOST but did not load: $MODEL_LOAD_S"; MODEL_LOAD_S=""
    fi
fi
if [ -n "$GEDCOM" ] && [ ! -e "$GEDCOM" ]; then
    echo "--gedcom: no such file or folder: $GEDCOM" >&2; exit 66
fi
if [ "$DRY_RUN" = 1 ]; then
    echo "dry-run: host=$HOST model=$MODEL source=\"$MODEL_SOURCE\" gedcom=${GEDCOM:-archive} ${PREFLIGHT_REASON:+reason=$PREFLIGHT_REASON}"
    [ -z "$PREFLIGHT_REASON" ]; exit $?
fi
if [ -n "$PREFLIGHT_REASON" ]; then
    python3 - "$OUT" "$PREFLIGHT_REASON" "$HOST" "$MODEL" "$MODEL_SOURCE" "$(date +%Y%m%dT%H%M%S)" \
        "$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)" "${GEDCOM:-}" "$OLLAMA_STARTED" <<'PYEOF'
import json, sys
out, reason, host, model, source, stamp, sha, gedcom = sys.argv[1:9]
row = {"hallie_replay_status": "failed", "hallie_replay_reason": reason,
       "hallie_replay_ollama_started": sys.argv[9] == "true",
       "hallie_replay_elapsed_s": 0, "hallie_replay_stamp": stamp,
       "hallie_replay_git_sha": sha, "hallie_replay_host": host,
       "hallie_replay_model": model or None, "hallie_replay_model_source": source,
       "hallie_replay_gedcom": gedcom or "archive"}
for lane in ("strict", "advisory"):
    row.update({f"hallie_{lane}_status": "not-run", f"hallie_{lane}_expected": 0,
                f"hallie_{lane}_completed": 0, f"hallie_{lane}_pass": 0,
                f"hallie_{lane}_fail": 0, f"hallie_{lane}_incomplete": 0})
json.dump(row, open(out, "w"), separators=(",", ":"))
print(f"hallie replay failed before any lane: {reason}")
PYEOF
    exit 1
fi

STRICT_CORPUS="$REPO/tests/hallie_strict_regressions.json"
ADVISORY_CORPUS="$REPO/tests/hallie_eval_corpus.json"
STAMP=$(date +%Y%m%dT%H%M%S)
SHA=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)
TREE_GEN=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["current"])' \
    "$HOME/Library/Application Support/VideoScan/family-tree/compiled/current.json" 2>/dev/null || echo unknown)
sha256() { shasum -a 256 "$1" 2>/dev/null | cut -c1-16; }
# Which GEDCOM pulls the replayed tree was built from (scripts/gedcom_pulls.py,
# read-only; the same rules as the Family Tree tab's "<Surname> GEDCOM <date>"
# lines). The row is PUBLIC (metrics branch), so it carries only each pull's
# export day, short hash and on_disk — no surname, no file name (privacy rule
# 13). The labelled lines go to the private log dir.
GEDCOM_PULLS=$(python3 "$REPO/scripts/gedcom_pulls.py" --public ${GEDCOM:+--gedcom "$GEDCOM"} 2>/dev/null) \
    || GEDCOM_PULLS='{"status":"unreadable","pulls":[]}'
python3 "$REPO/scripts/gedcom_pulls.py" ${GEDCOM:+--gedcom "$GEDCOM"} > "$LOGDIR/nightly-$STAMP-gedcom-pulls.txt" 2>&1 || true

# The lane runner. Writes <lane>.summary.json via the harness and returns the
# harness's own verdict; a lane that overruns its share of the budget is
# reported incomplete, not skipped.
run_lane() {
    local lane="$1" corpus="$2" strict_flag="$3" budget="$4"
    local run="$LOGDIR/nightly-$STAMP-$lane.json"
    local args=(run --corpus "$corpus" --out "$run" --timeout "$budget")
    [ -n "$BIN" ]   && args+=(--bin "$BIN")
    [ -n "$HOST" ]  && args+=(--host "$HOST")
    [ -n "$MODEL" ] && args+=(--model "$MODEL")
    [ -n "$GEDCOM" ] && args+=(--gedcom "$GEDCOM")
    args+=(--build-sha "$SHA")
    [ "$SPEECH" = 1 ] && args+=(--speech)
    local run_log="$LOGDIR/nightly-$STAMP-$lane.run.log"
    local run_rc
    if [ "$LIVE" = 1 ]; then
        args+=(--live)
        : > "$run_log"
        # Both writers append: ordinary harness output cannot overwrite a
        # colored stderr line. Route stderr into the pipe BEFORE redirecting
        # stdout to the log; the foreground pipeline drains tee before grading.
        "$PY" "$REPO/scripts/hallie_eval.py" "${args[@]}" 2>&1 >> "$run_log" | tee -a "$run_log" >&3
        run_rc=${PIPESTATUS[0]}
    else
        "$PY" "$REPO/scripts/hallie_eval.py" "${args[@]}" > "$run_log" 2>&1
        run_rc=$?
    fi
    [ "$run_rc" -lt 128 ] || return "$run_rc"
    if [ ! -s "$run" ]; then
        echo "{\"status\":\"failed\",\"expected\":0,\"completed\":0,\"clean\":0,\"defects\":0,\"incomplete\":0,\"runRC\":$run_rc,\"reason\":\"$(python3 "$HERE/hallie_replay_reason.py" "$run_log" 0 2>/dev/null)\"}"
        return 1
    fi
    "$PY" "$REPO/scripts/hallie_eval.py" grade --run "$run" $strict_flag > "$LOGDIR/nightly-$STAMP-$lane.grade.log" 2>&1
    local grade_rc=$?
    # codex's harness writes <run>.summary.json; the GRADE_SUMMARY line is the
    # fallback if the file is missing.
    local summary="${run%.json}.summary.json"
    if [ -s "$summary" ]; then
        python3 - "$summary" "$run_rc" "$grade_rc" "$run_log" "$HERE" <<'PYEOF'
import json, sys
sys.path.insert(0, sys.argv[5])
try:
    from hallie_replay_reason import reason   # 2026-11-04: WHY a lane answered nothing, as a code
except ImportError:                           # never lose the lane's summary over its reason
    reason = lambda text, completed: None     # noqa: E731
s = json.load(open(sys.argv[1]))
s["runRC"] = int(sys.argv[2]); s["gradeRC"] = int(sys.argv[3])
try:
    log_text = open(sys.argv[4], encoding="utf-8", errors="replace").read()
except OSError:
    log_text = ""
s["reason"] = reason(log_text, int(s.get("completed", 0) or 0))
print(json.dumps(s, separators=(",", ":")))
PYEOF
    else
        grep -m1 '^GRADE_SUMMARY: ' "$LOGDIR/nightly-$STAMP-$lane.grade.log" | sed 's/^GRADE_SUMMARY: //' \
            || echo "{\"status\":\"failed\",\"expected\":0,\"completed\":0,\"clean\":0,\"defects\":0,\"incomplete\":0,\"runRC\":$run_rc,\"gradeRC\":$grade_rc}"
    fi
    [ "$run_rc" = 0 ] || return "$run_rc"
    return "$grade_rc"
}

STARTED=$(date +%s)
STRICT_JSON='null'; ADVISORY_JSON='null'; STRICT_RC=""; ADVISORY_RC=""
for lane in $LANES; do
    elapsed=$(( $(date +%s) - STARTED ))
    remaining=$(( BUDGET - elapsed ))
    case "$lane" in
        strict)
            # The strict lane is small and runs first with its own generous
            # share; the gate must never be starved by the advisory lane.
            share=$(( remaining < 900 ? remaining : 900 ))
            STRICT_JSON=$(run_lane strict "$STRICT_CORPUS" "--strict" "$share"); STRICT_RC=$? ;;
        advisory)
            share=$remaining
            if [ "$share" -le 60 ]; then
                ADVISORY_JSON='{"status":"not-run","reason":"no budget left after the strict lane"}'; ADVISORY_RC=2
            else
                ADVISORY_JSON=$(run_lane advisory "$ADVISORY_CORPUS" "" "$share"); ADVISORY_RC=$?
            fi ;;
    esac
    # A stopped harness is not a completed replay: do not launch another lane
    # or print the completion banner after Ctrl-C / signal termination.
    [ "${STRICT_RC:-0}" -lt 128 ] || exit "$STRICT_RC"
    [ "${ADVISORY_RC:-0}" -lt 128 ] || exit "$ADVISORY_RC"
done
ELAPSED=$(( $(date +%s) - STARTED ))
note_runners_before_unload
unload_model

# One verdict for the lane that gates: ok only when the strict lane completed
# clean. Incomplete stays incomplete. The advisory lane never changes it.
STATUS=$(python3 - "$STRICT_JSON" "${STRICT_RC:-}" <<'PYEOF'
import json, sys
s = json.loads(sys.argv[1]) if sys.argv[1] != 'null' else None
rc = sys.argv[2]
if s is None: print("not-run")
elif s.get("status") == "incomplete" or rc == "2": print("incomplete")
elif s.get("status") == "failed" or int(s.get("defects", 0) or 0) > 0 or rc not in ("0", ""): print("failed")
else: print("ok")
PYEOF
)

python3 - "$OUT" "$STATUS" "$STRICT_JSON" "$ADVISORY_JSON" "$ELAPSED" "$SHA" "$BIN" "$HOST" "$MODEL" "$TREE_GEN" \
        "$(sha256 "$STRICT_CORPUS")" "$(sha256 "$ADVISORY_CORPUS")" "$STAMP" "$MODEL_SOURCE" "$LIVE" "${GEDCOM:-}" \
        "$GEDCOM_PULLS" "$OLLAMA_STARTED" "$MODEL_LOAD_S" "$LEFTOVER_RUNNERS" <<'PYEOF'
import json, os, sys, time
out, status, strict, advisory, elapsed, sha, binary, host, model, tree, msha, csha, stamp, source = sys.argv[1:15]
def incomplete_count(s):
    # The harness summary says incomplete: true/false; the row wants how many.
    v = s.get("incomplete", 0)
    if isinstance(v, bool):
        return max(0, int(s.get("expected", s.get("total", 0)) or 0) - int(s.get("completed", 0) or 0)) if v else 0
    return int(v or 0)

def pulls_field(js):
    try:
        v = json.loads(js)
        if isinstance(v, dict) and v.get("status") in ("ok", "no-tree") and isinstance(v.get("pulls"), list):
            return {"status": v["status"],
                    "pulls": [{"date": p.get("date"), "sha": str(p.get("sha", ""))[:8], "on_disk": bool(p.get("on_disk"))}
                              for p in v["pulls"] if isinstance(p, dict)]}
    except ValueError:
        pass
    return {"status": "unreadable", "pulls": []}

def lane(js, name):
    s = json.loads(js) if js and js != 'null' else {"status": "not-run"}
    return {f"hallie_{name}_status": s.get("status", "not-run"),
            f"hallie_{name}_expected": s.get("expected", s.get("total", 0)),
            f"hallie_{name}_completed": s.get("completed", 0),
            f"hallie_{name}_pass": s.get("clean", 0),
            f"hallie_{name}_fail": s.get("defects", 0),
            f"hallie_{name}_incomplete": incomplete_count(s),
            # A code (hallie_replay_reason.py) when the lane completed nothing; else null.
            f"hallie_{name}_reason": s.get("reason"),
            f"hallie_{name}_yellow": (s.get("meta") or {}).get("liveReviewFlags"),
            f"hallie_{name}_run_id": s.get("runID"),
            f"hallie_{name}_flags": s.get("flags"),
            f"hallie_{name}_latency": s.get("latency")}
row = {"hallie_replay_status": status,
       "hallie_replay_elapsed_s": int(elapsed),
       "hallie_replay_stamp": stamp,
       "hallie_replay_git_sha": sha,
       "hallie_replay_binary": binary or None,
       "hallie_replay_binary_mtime": (time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(os.path.getmtime(binary))) if binary and os.path.exists(binary) else None),
       "hallie_replay_host": host or None,
       "hallie_replay_model": model or None,
       "hallie_replay_model_source": source,
       # 2026-11-15: did this run have to start the local Ollama, and how long the model took to load.
       "hallie_replay_ollama_started": len(sys.argv) > 18 and sys.argv[18] == "true",
       "hallie_replay_model_load_s": (int(sys.argv[19]) if len(sys.argv) > 19 and sys.argv[19].isdigit() else None),
       # 2026-12-01: model runners still alive after the end-of-run unload (the ollama leak behind the 12/01 out-of-memory).
       "hallie_replay_leftover_runners": (json.loads(sys.argv[20]) if len(sys.argv) > 20 and sys.argv[20] else []),
       # Which family tree answered: "archive" (the promoted tree, as in the
       # app) or the explicit --gedcom a test host without the archive used.
       "hallie_replay_gedcom": (sys.argv[16] if len(sys.argv) > 16 and sys.argv[16] else "archive"),
       "hallie_replay_tree_generation": tree,
       # Per pull the tree used: export day, short sha, on_disk. No names (public row).
       "hallie_replay_gedcom_pulls": pulls_field(sys.argv[17] if len(sys.argv) > 17 else ""),
       "hallie_replay_manifest_sha256": msha,
       "hallie_replay_corpus_sha256": csha}
row.update(lane(strict, "strict"))
row.update(lane(advisory, "advisory"))
json.dump(row, open(out, "w"), separators=(",", ":"))
print(f"hallie replay {status}: strict {row['hallie_strict_pass']}/{row['hallie_strict_expected']} pass, "
      f"{row['hallie_strict_fail']} fail, {row['hallie_strict_incomplete']} incomplete; "
      f"advisory {row['hallie_advisory_pass']}/{row['hallie_advisory_expected']} pass, "
      f"{row['hallie_advisory_fail']} fail ({row['hallie_advisory_status']}); {elapsed}s")
if sys.argv[15] == "1":
    print("\n\n\n" + "=" * 64 + f"\nDONE — replay {status}", file=sys.stderr)
    for name in ("strict", "advisory"):
        prefix = f"hallie_{name}_"
        if row[prefix + "status"] == "not-run":
            print(f"{name.title()}: not run", file=sys.stderr)
            continue
        yellow = row[prefix + "yellow"]
        yellow = "not measured" if yellow is None else str(yellow)
        good, bad = ("passed", "failed") if name == "strict" else ("clean", "flagged")
        print(f"{name.title()}: {row[prefix + 'pass']} {good}, "
              f"{row[prefix + 'fail']} {bad}, "
              f"{row[prefix + 'incomplete']} incomplete; yellow: {yellow}", file=sys.stderr)
    print("Advisory clean results are not verified passes. Yellow marks heuristic review flags, not grading failures.", file=sys.stderr)
    print(f"Summary saved to: {out}", file=sys.stderr)
PYEOF
case "$STATUS" in ok) exit 0 ;; incomplete) exit 2 ;; *) exit 1 ;; esac
