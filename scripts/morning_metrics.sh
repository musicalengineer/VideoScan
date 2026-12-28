#!/usr/bin/env bash
# Morning test-metrics digest.
#
# Pulls the test-result rows from origin/metrics (testdriver.jsonl) plus a
# little static-analysis context, prints a compact per-host summary of the
# most recent nightly run, and flags any major day-over-day change so we can
# decide whether it needs investigation.
#
# Used two ways:
#   - scripts/morning_metrics.sh           — run it by hand any time
#   - .claude/scripts/session_morning_hook — first Claude session of the day
#
# Read-only: fetches origin/metrics, never touches your working tree/branch.

set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

git fetch origin metrics --quiet 2>/dev/null || true

# New high-severity nightly findings go at the very top, ahead of the test
# table (Rick 2026-10-01). Silent when there are none. Never fails the
# digest: the helper exits 0 on anything it cannot read.
NF="$(git show origin/metrics:metrics/nightly_findings_latest.json 2>/dev/null || true)"
if [ -n "$NF" ]; then
    printf '%s' "$NF" | python3 "$REPO_ROOT/scripts/nightly_findings_alert.py" || true
fi

# Complexity debt (Rick 2026-10-05: nothing gets quietly baselined): 🔴 for
# every NEW / WORSE offender and every gate override (function, CCN, lines,
# reason, commit, author); 🔴 if the 2 AM nightly refused or failed to commit
# the shrunk baseline (local status file, M4 only). Never fails the digest.
CXS="$HOME/Library/Logs/VideoScan/complexity_baseline_commit.json"
if [ -f "$CXS" ]; then
    python3 "$REPO_ROOT/scripts/complexity_baseline_nightly.py" --alert "$CXS" || true
fi
CX="$(git show origin/metrics:metrics/complexity_debt_latest.json 2>/dev/null || true)"
if [ -n "$CX" ]; then
    printf '%s' "$CX" | python3 "$REPO_ROOT/scripts/complexity_metrics.py" --alert - || true
fi

# Over-exposure (Rick 2026-10-07: catch "it's easier this way for now"): 🔴
# for every NEW internal declaration that could be private or was widened for
# a T+*.swift split, vs the shrink-only ci/baselines/exposure_baseline.json.
# Then ONE "problem files" table, worst first, across every signal (complexity
# offenders, new/worse, length, exposure, 7-day churn); the nightly refactor
# picks from it. Both from the GitHub nightly. Never fail the digest.
EXN="$(git show origin/metrics:metrics/exposure_new_latest.json 2>/dev/null || true)"
if [ -n "$EXN" ]; then
    printf '%s' "$EXN" | python3 "$REPO_ROOT/scripts/exposure_metrics.py" --alert - || true
fi
PF="$(git show origin/metrics:metrics/problem_files_latest.json 2>/dev/null || true)"
if [ -n "$PF" ]; then
    printf '%s' "$PF" | python3 "$REPO_ROOT/scripts/problem_files.py" --table - || true
fi

# Weekly Address/Thread Sanitizer runs (2026-10-04): 🔴 on findings or a
# failed run, 🟡 if skipped, silent when green. The runs are on the M4: there
# the local latest-*.json files are read; elsewhere (the Ultra) the counts the
# M4 published to metrics/sanitizer.jsonl (2026-11-04). Never fails the digest.
SAN="$(git show origin/metrics:metrics/sanitizer.jsonl 2>/dev/null || true)"
printf '%s' "$SAN" | python3 "$REPO_ROOT/scripts/sanitizer_alert.py" --published - || true

# The Swift 6 nightly analysis lane (stage 2, 2026-10-25): one line with the
# lane's numbers (warnings vs baseline, escape hatches, swiftlint analyze,
# periphery, -strict-memory-safety, a sanitizer pass when one ran), the red
# reasons under it, 🟡 when it has not run for 36 h. Local file on the Mac
# that ran it; quiet elsewhere. Never fails the digest.
python3 "$REPO_ROOT/scripts/analysis_lane.py" alert || true

# Nightly Hallie replay (Rick 2026-10-06: the 10/5 eval caught "People
# profiles are unavailable" and nothing surfaced it): 🔴 when the decline
# rate jumps > 5 pts night over night or a NEW decline reason covers ≥ 5
# questions; one plain numbers line every morning. Local files on the M4,
# so quiet on other hosts. Never fails the digest.
python3 "$REPO_ROOT/scripts/hallie_eval_alert.py" || true

# The two row files reach the digest program as FILES it is given the paths of
# (TD_ROWS_FILE, TD_SA_FILE), never as text in its environment (2026-12-26).
# They used to ride in TD_ROWS="$TD": testdriver.jsonl only grows, on
# 2026-12-14 it reached 1,049,760 bytes, macOS lets one exec carry 1,048,576
# (ARG_MAX: arguments + environment), and the digest ended at "python3:
# Argument list too long" with no table. Scratch copies in a folder of their
# own, removed when the script exits. A file the metrics branch does not have
# is an empty one: no rows. Memory, worst case: the program holds each file
# once as text plus its parsed rows (testdriver.jsonl is ~1 MB, ~2 KB a row).
#
# What the shell variable did for free is kept: NUL bytes are dropped (the
# program does it), a file of nothing but newlines is "no rows" (below), and
# the digest needs no usable TMPDIR: when the folder cannot be made there
# (TMPDIR missing or read-only), it is made under /tmp.
ROWS_TMP="${TMPDIR:-/tmp}"
ROWS_DIR="$(mktemp -d "${ROWS_TMP%/}/morning_metrics.XXXXXX" 2>/dev/null || mktemp -d /tmp/morning_metrics.XXXXXX)"
trap 'rm -rf "$ROWS_DIR"' EXIT
TD_FILE="$ROWS_DIR/testdriver.jsonl"
SA_FILE="$ROWS_DIR/static_analysis.jsonl"
git show origin/metrics:metrics/testdriver.jsonl > "$TD_FILE" 2>/dev/null || true
git show origin/metrics:metrics/static_analysis.jsonl > "$SA_FILE" 2>/dev/null || true

# No rows = no byte that is not a newline or a NUL: exactly when "$(git show ...)"
# was empty (it strips trailing newlines and drops NULs). LC_ALL=C: bytes, so
# no "Illegal byte sequence" on a damaged file.
if [ -z "$(LC_ALL=C tr -d '\n\000' < "$TD_FILE" | head -c 1)" ]; then
    echo "VideoScan — Test Metrics: no testdriver rows found on origin/metrics."
    exit 0
fi

TD_ROWS_FILE="$TD_FILE" TD_SA_FILE="$SA_FILE" ROTA_FILE="$REPO_ROOT/scripts/nightly_rota.json" python3 - <<'PY'
import sys, os, json, datetime

def norm_host(h):
    h = (h or "").lower()
    if "ultra" in h: return "Ultra"   # RicksUltra, the M5 Ultra Mac Studio
    if "m5" in h: return "M5"          # ricksm5, the M5 Pro laptop (off the rota)
    if "m4" in h: return "M4"
    if "m1" in h or "macbook" in h: return "M1"
    return (h or "?").upper()[:6]

def load(stream):
    rows = []
    for line in stream:
        line = line.strip()
        if not line: continue
        try: rows.append(json.loads(line))
        except Exception: continue
    return rows

def datestr(ts): return str(ts or "")[:10]

def rows_text(env_name):
    """The text of the row file that environment variable names; "" when unset or unreadable.
    NUL bytes are dropped, as bash dropped them from the variable the rows used to ride in:
    kept, json refuses the line and the row (today's green run, a failure) goes missing."""
    try:
        with open(os.environ[env_name], encoding="utf-8", errors="surrogateescape", newline="") as fh:
            return fh.read().replace("\x00", "")
    except (KeyError, OSError):
        return ""

sensor_rows = load(rows_text("TD_ROWS_FILE").splitlines())
for r in sensor_rows:
    r["_host"] = norm_host(r.get("host"))
    r["_date"] = datestr(r.get("ts"))
sensor_rows.sort(key=lambda r: str(r.get("ts","")))

# A dedicated POI replay is sensor evidence, not evidence that product tests
# ran. Keep it out of every host/latest/green/delta calculation.
test_rows = [r for r in sensor_rows if r.get("source") not in ("poi-cycle-metrics", "gauntlet")]
# Gauntlet runs share the file but are not nightlies (no host, no total): one
# line each, GREEN / AMBER / RED (Rick 2026-11-05). A row from before AMBER
# says "incomplete" and is shown as such.
GAUNTLET_WORD = {"passed": "GREEN", "amber": "AMBER", "failed": "RED"}
gauntlet_rows = [r for r in sensor_rows if r.get("source") == "gauntlet"]

# Person metrics ride additively on nightly-local rows. Manual TestDriver rows
# may omit them, so retain the newest metric-bearing row. No row yet is the
# deliberate red readiness zero—not a fabricated 0% recognition result.
person_rows = [r for r in test_rows
               if r.get("person_eval_readiness_pct") is not None
               and r.get("source") == "nightly-local"
               and r.get("branch") == "main"
               and r.get("dirty") is not True]
cycle_rows = [r for r in sensor_rows
              if r.get("poi_cycle_stream_status") is not None
              and r.get("source") in {"nightly-local", "poi-cycle-metrics"}
              and (r.get("source") == "poi-cycle-metrics"
                   or (r.get("branch") == "main" and r.get("dirty") is not True))]
cycle_sensor = cycle_rows[-1] if cycle_rows else None
cycle_sensor_stale = True
if cycle_sensor:
    try:
        cycle_time = datetime.datetime.fromisoformat(str(cycle_sensor.get("ts", "")).replace("Z", "+00:00"))
        cycle_sensor_stale = (datetime.datetime.now(datetime.timezone.utc) - cycle_time).total_seconds() / 3600 > 36
    except (TypeError, ValueError):
        cycle_sensor_stale = True
person = person_rows[-1] if person_rows else {
    "person_eval_readiness_pct": 0,
    "person_eval_readiness_band": "red",
    "person_eval_publish_eligible": False,
    "person_eval_quality_score": None,
    "person_eval_status": "not-configured",
    "person_eval_reason": "quality-holdout-not-configured",
}
if person_rows:
    try:
        metric_time = datetime.datetime.fromisoformat(str(person.get("ts", "")).replace("Z", "+00:00"))
        metric_age_h = (datetime.datetime.now(datetime.timezone.utc) - metric_time).total_seconds() / 3600
    except (TypeError, ValueError):
        metric_age_h = float("inf")
    if metric_age_h > 36:
        person = dict(person)
        prior_readiness = float(person.get("person_eval_readiness_pct") or 0)
        person.update({
            "person_eval_status": "stale",
            "person_eval_reason": "last-clean-main-person-metric-older-than-36h",
            "person_eval_readiness_pct": min(prior_readiness, 75),
            "person_eval_readiness_band": "red" if prior_readiness < 25 else "orange",
            "person_eval_publish_eligible": False,
            "person_eval_quality_score": None,
        })

today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")

# Latest row per host (any status) — drives the table.
latest = {}
for r in test_rows:
    latest[r["_host"]] = r   # rows are sorted ascending, so last wins

# "Current run" = newest GREEN row overall; baseline = newest green row on an
# earlier date, for day-over-day deltas.
greens = [r for r in test_rows if r.get("status") == "ok" and int(r.get("total") or 0) > 0]
current = greens[-1] if greens else None
baseline = None
if current:
    cd = current["_date"]
    for r in reversed(greens):
        if r["_date"] < cd:
            baseline = r
            break

W = datetime.datetime.now(datetime.timezone.utc).strftime("%a %b %d")
print(f"VideoScan — Test Metrics   {W} (UTC)")
print("─" * 46)
print(f"{'Host':<5} {'Status':<8} {'P/F/S':<13} {'Cov':>6}  {'When':<11}")

order = ["M4", "Ultra"]
# Rick 2026-10-28: the nightly is the two Mac Studios. A Mac OFF the rotation
# (scripts/nightly_rota.json "off": the laptops) is not shown at all.
try:
    off_rota = set((json.load(open(os.environ.get("ROTA_FILE", ""))).get("off") or {}))
except Exception:
    off_rota = set()
seen = set()
def emit(h):
    if h in off_rota:
        seen.add(h)
        return
    r = latest.get(h)
    if not r:
        print(f"{h:<5} {'(no row)':<8}")
        return
    st = r.get("status") or "—"
    icon = "✅" if st == "ok" else ("❌" if st == "failed" else "·")
    pfs = f"{r.get('passed',0)}/{r.get('failed',0)}/{r.get('skipped',0)}"
    cov = r.get("coverage_logic_pct")
    covs = f"{cov:.1f}%" if isinstance(cov,(int,float)) else "—"
    when = r["_date"]
    if st == "failed":
        pfs = f"{r.get('reason','failed')}"
        covs = "—"
    print(f"{h:<5} {icon} {st:<5} {pfs:<13} {covs:>6}  {when:<11}")
    seen.add(h)

for h in order:
    if h in latest: emit(h)
for h in latest:
    if h not in seen and h not in order: emit(h)

latest_gauntlet = {}
for r in gauntlet_rows:
    latest_gauntlet[str(r.get("machine") or "?").upper()] = r
for m, r in sorted(latest_gauntlet.items()):
    word = GAUNTLET_WORD.get(r.get("status"), "incomplete (before AMBER)")
    print(f"Gauntlet {m}: {word} {str(r.get('commit') or '')[:9]} {r['_date']}")

readiness = float(person.get("person_eval_readiness_pct") or 0)
band = person.get("person_eval_readiness_band") or "red"
band_icon = {"red": "🔴", "yellow": "🟡", "orange": "🟠", "green": "🟢"}.get(band, "🔴")
eligible = person.get("person_eval_publish_eligible") is True
quality = person.get("person_eval_quality_score") if eligible else None
quality_text = f"{quality:.1f}/100" if isinstance(quality, (int, float)) else "N/A"
print("─" * 46)
print(f"Person recognition: {band_icon} readiness {readiness:.0f}% | quality {quality_text}")
if eligible:
    p = person.get("person_eval_identity_precision")
    r = person.get("person_eval_identity_recall")
    ps = f"{100*p:.1f}%" if isinstance(p, (int, float)) else "N/A"
    rs = f"{100*r:.1f}%" if isinstance(r, (int, float)) else "N/A"
    print(f"   precision {ps} | recall {rs} | FP {person.get('person_eval_false_positives', '—')} | FN {person.get('person_eval_false_negatives', '—')}")
else:
    print(f"   {person.get('person_eval_status', 'not-configured')}: {person.get('person_eval_reason', 'quality not measured')}")
if cycle_sensor:
    cycle_state = "stale" if cycle_sensor_stale else cycle_sensor.get("poi_cycle_stream_status", "invalid")
    print(f"POI cycle sensor: {cycle_state} | latest {cycle_sensor.get('poi_cycle_latest_label', '—')} ({cycle_sensor.get('poi_cycle_latest_evidence_tier', '—')}) | production {cycle_sensor.get('poi_cycle_production_label', '—')}")
else:
    print("POI cycle sensor: no sensor row")

# ── Flags: things worth a look ───────────────────────────────────────
flags = []

if cycle_sensor is None:
    flags.append("POI cycle stream has not reported through its sensor.")
elif cycle_sensor_stale:
    flags.append("POI cycle sensor is older than 36 hours.")
elif cycle_sensor.get("poi_cycle_stream_status") != "ok":
    flags.append(f"POI cycle stream is {cycle_sensor.get('poi_cycle_stream_status', 'invalid')}.")

if readiness < 80:
    flags.append(f"Person-recognition benchmark readiness is {readiness:.0f}% ({person.get('person_eval_status','not-configured')}).")
elif not eligible:
    flags.append("Person-recognition benchmark is prepared but has no publishable quality result.")
elif isinstance(quality, (int, float)) and quality < 80:
    flags.append(f"Person-recognition identity F1 is {quality:.1f}/100 (target: 80+).")

green_today = any(r["_date"] == today and r.get("status")=="ok" and int(r.get("total") or 0)>0 for r in test_rows)
if not green_today:
    flags.append("CRITICAL: no green nightly run for today yet — failover may still be in progress, or all hosts failed.")

for h in order:
    r = latest.get(h)
    if r and r.get("status") == "failed" and h not in off_rota:
        flags.append(f"{h} last run FAILED ({r.get('reason','?')}, {r['_date']}).")
    elif r and (today_minus := (datetime.date.fromisoformat(today) - datetime.date.fromisoformat(r["_date"])).days) >= 3:
        flags.append(f"{h} hasn't reported in {today_minus} days (last {r['_date']}).")

if current and int(current.get("failed") or 0) > 0:
    flags.append(f"{current.get('failed')} TEST(S) FAILING in newest green run ({current['_host']} {current['_date']}).")

# The nightly's coverage number changed RULER on 2026-11-21: rows with
# coverage_basis "lines" count distinct lines (the exact union over the test
# hosts); rows without it are Xcode's function-summed report, ~7 points lower
# for the same tests. Two rows on different rulers are not compared — not as a
# rise, not as a DROP; the change of ruler is said once instead.
RULER = {"lines": "distinct lines"}
def ruler(row):
    return RULER.get(row.get("coverage_basis"), "function-summed")
cov_note = ruler_note = ""
if current and baseline:
    cc = current.get("coverage_logic_pct"); bc = baseline.get("coverage_logic_pct")
    if isinstance(cc,(int,float)) and isinstance(bc,(int,float)):
        d = cc - bc
        if ruler(current) != ruler(baseline):
            ruler_note = f"coverage ruler changed to {ruler(current)}: {cc:.1f}% (was {bc:.1f}% {ruler(baseline)})"
        else:
            cov_note = f"  (coverage {d:+.1f}% vs {baseline['_date']})"
            if d <= -1.0:
                flags.append(f"Coverage DROPPED {d:+.1f}% ({bc:.1f}% → {cc:.1f}%) vs {baseline['_date']}.")
    ct = int(current.get("total") or 0); bt = int(baseline.get("total") or 0)
    if bt and ct - bt <= -20:
        flags.append(f"Test count DROPPED {ct-bt:+d} ({bt} → {ct}) vs {baseline['_date']} — tests removed or not compiled?")

# Static-analysis day-over-day (concurrency warnings are the live regression knob).
# Only the M4 analysis lane's rows, compared with each other (#426): the stream
# interleaves GitHub's nightly rows (these fields null, the build jobs are off)
# and a lane row next to a GitHub row is never a day-over-day. The lane does not
# measure CodeQL, so CodeQL is not compared here.
sa_rows = load(rows_text("TD_SA_FILE").splitlines())
sa_rows = [r for r in sa_rows if r.get("source") == "m4-analysis-lane"]
sa_rows.sort(key=lambda r: str(r.get("ts","")))
if len(sa_rows) >= 2:
    a, b = sa_rows[-2], sa_rows[-1]
    for key, label in (("concurrency_warnings","concurrency warnings"),
                       ("swiftlint_strict","swiftlint-strict")):
        av, bv = a.get(key), b.get(key)
        if isinstance(av,int) and isinstance(bv,int) and bv - av >= 5:
            flags.append(f"{label} rose {bv-av:+d} ({av} → {bv}).")

print("─" * 46)
if flags:
    print("⚠  Needs a look:")
    for f in flags:
        print(f"   • {f}")
else:
    print(f"✅ No major change vs previous day.{cov_note}")
if ruler_note:
    print(f"   ℹ {ruler_note}")
PY
