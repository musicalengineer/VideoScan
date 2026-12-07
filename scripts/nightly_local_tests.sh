#!/usr/bin/env bash
# nightly_local_tests.sh — Run all VideoScan tests with coverage at 02:00,
# publish results to metrics/testdriver.jsonl on the metrics branch.
#
# Designed to run unattended via launchd. Logs to ~/Library/Logs/VideoScan/.
# Developer-tool maintenance is manual: run scripts/dev_updater.sh as needed.
#
# DESIGN PRINCIPLE: NEVER SILENTLY SKIP.
#   Between 2 AM and the time Rick wakes up, metrics/testdriver.jsonl on
#   origin/metrics MUST have a new row dated today. It can say "build failed"
#   or "tests failed" — but a row MUST be published. The dashboard's
#   staleness banner is the only signal Rick gets that something is wrong.
#
# Hardening history:
#   2026-06-02: every exit path publishes a `status`+`reason` row.
#   2026-06-14 (am): fixed grep -c idiom that crashed the parser.
#   2026-06-14 (pm) — THIS REVISION:
#     - Removed the off-main and dirty-non-cosmetic SKIP gates.
#       The job now ALWAYS runs against whatever HEAD is, tagged with
#       `dirty=true` and the branch in the `branch` field so the row tells
#       the truth (per memory project_nightly_dirty_tree_rule_change.md).
#     - publish_row gained a pending-rows queue at
#       ~/Library/Logs/VideoScan/nightly-pending.jsonl. Any row we can't
#       push (worktree creation fails, push retries exhausted) gets
#       appended there. On every successful invocation we drain the queue
#       FIRST so backlogged rows get up. This is what kept the dashboard
#       stuck on 2026-06-09 for 5 days even though the cron job was firing
#       (push fail = silent loss).
#     - publish_row now aggressively prunes a stale worktree (different
#       branch / corrupted) before giving up, and uses `git fetch --prune`
#       to keep the worktree-add path healthy.
#     - Every row now carries a `nightly_script_v` field so future me can
#       tell at a glance which version produced a given row.

#   2026-07-09 (r1):
#     - Fixed 3x-inflated FAILED count: the old pattern matched the
#       per-failure ISSUE line ("recorded an issue … Expectation failed"),
#       the per-test summary ("✘ Test x() failed after …") AND the run
#       summary ("✘ Test run with N tests failed after …") — one failing
#       test published failed:3 (digest said "failed-tests:3" on a
#       single-failure night). PASSED had the same +1 from the green run
#       summary, and SKIPPED counted "◇ … started." lines whose display
#       names merely CONTAIN the word "skipped" while missing the real
#       "➜ Test … skipped:" lines entirely. Parsing now lives in
#       parse_test_counts() (extractable by the test harness) and counts
#       only real per-test terminal lines.
#     - Rows gain an ADDITIVE "failed_names" field: JSON array of failing
#       test names, [] on green runs. No existing field renamed/removed.
#
#   2026-07-07 (r1):
#     - Skip the VideoScanUITests target at the xcodebuild level
#       (-skip-testing:VideoScanUITests). Every UI test class is already
#       skipped by VideoScan-CI.xctestplan (skippedTests since bfc1c24,
#       2026-05-29), so the runner app launched each night only to execute
#       ZERO tests — and in the 2 AM launchd context (locked screen,
#       ProcessType=Background) it cannot enable automation mode, times out
#       after 60s, forces rc=65, and stamped every green row since
#       2026-06-15 with reason:"ui-runner-hung". Skipping the target drops
#       no coverage. The UI_RUNNER_HUNG grep below stays as a sensor in
#       case the skip flag is ever removed. UI tests need an interactive
#       Aqua session with Automation/Accessibility TCC grants; if they are
#       ever re-enabled for nightly, that session problem must be solved
#       first (see docs / GH issue from 2026-07-07 investigation).
#
#   2026-08-28 (post-nightly-updates-r1):
#     - Added Homebrew, Claude, and Codex updates after result publication.
#       Superseded 2026-09-19: developer-tool maintenance is now manual only,
#       at Rick's request.
#
#   2026-08-30 (xcodebuild-watchdog-r3):
#     - Build and test xcodebuild invocations run in private process groups
#       behind hard deadlines. Timeout rows take precedence over ordinary
#       return codes and zero-test discovery, so metrics publication remains
#       mandatory even when a removable-volume read wedges in the kernel.
#
#   2026-09-30 (release-r1):
#     - The nightly builds RELEASE (Rick's ruling 2026-09-29 21:00: production
#       parity for the 2 AM run; rapid dev and day testing stay Debug). Same
#       flags as the gauntlet (scripts/gauntlet/Runner.swift): -configuration
#       Release, ENABLE_TESTABILITY=YES so @testable imports resolve, arm64.
#       NIGHTLY_CONFIGURATION is the ONE place the configuration lives; every
#       products path derives from it and every published row carries it as
#       an additive `configuration` field (the gauntlet rows use the same key).
#     - Build watchdog 3,600 s -> 5,400 s (see the note at the value).
#
#   2026-10-18 (core-lane-r1):
#     - The VideoScanCore package's own tests (`swift test`, Release) run every
#       night before the app build: the SQLite catalog's store/commit/import/
#       load suites were proven only in GitHub CI and by hand. Additive core_*
#       row fields; a red/timed-out/not-run Core lane turns a green row red
#       with reason core-<why>. parse_test_counts/parse_crashed_tests moved up
#       (unchanged) so the Core lane can use them before the app build.
#
#   2026-10-21 (machine-setup-r1, GH #360 item 5 "green means green"):
#     - A MACHINE PREFLIGHT before any build: automation mode must be
#       enable-able without a password (`automationmodetool`), Xcode's first
#       launch must be done (`xcodebuild -checkFirstLaunchStatus`), and the
#       Metal toolchain must resolve (`xcrun -f metal`). No sudo. A failing
#       check publishes reason "machine-setup:<what>" and stops: the page shows
#       a "?" (the machine), never a test failure, and no 90-minute build is
#       spent on a Mac that cannot host the tests. (10/21 on the M5: automation
#       mode wanted a password and Xcode 27.1 needed -runFirstLaunch.)
#     - A test HOST that never connects ("The test runner hung before
#       establishing connection", "never finished bootstrapping", automation
#       mode timing out, no sleep assertion) with ZERO tests counted publishes
#       "machine-setup:test-host-hung" (or -sleep-assertion) instead of
#       "zero-tests-ran", and the log says what to check. UI tests stay out of
#       the nightly (-skip-testing:VideoScanUITests): a UI runner can never zero
#       the unit count.
#
#   2026-11-05 (model-smoke-r1):
#     - The MODEL lane, before the app build: scripts/check_models.py (every
#       required weights folder on this Mac) and the real-model audio smoke
#       tests/test_audio_transcribe_smoke.py (a generated clip saying a known
#       sentence, through the app's real Whisper path). The M5 Ultra ran a
#       week without the Whisper weights and every test used a fake. Additive
#       model_smoke_* row fields; a missing model or a red smoke turns a green
#       row red with reason model-smoke-<why>.
#
#   2026-11-10 (summary-r1):
#     - The page's summary (summary_latest.json) is rebuilt when the run ends,
#       on every Mac (tools/publish_metrics.py --summary-only, from an EXIT
#       trap; best effort, never the run's exit code). Until now only the M4's
#       jobs rebuilt it, so the M5 Ultra's 02:00 result waited for the M4's
#       04:00 job and was missing from the page whenever that publish failed
#       (11/09: both failed, and the page showed a day-old summary).
#     - publish_row: a `git commit` that fails is no longer followed by a push.
#       That push "succeeded" as a no-op, the function logged "Published
#       successfully" and cleared the pending queue, and the row was gone at
#       the next reset (Codex #276 F2). The row is queued instead.
#     - NOT here (cut after four Codex rounds, #275–#278; parked in
#       docs/BACKLOG.md): a record for a run that is cut off part-way.
#
#   2026-11-17 (on-demand-r1): ON-DEMAND MODE, for scripts/m4_run.sh suite
#       nightly_local_tests.sh --on-demand <out dir> --repo <worktree> --dd <cache root>
#     The same machine preflight, Core lane, Release build, app suite, parsers
#     and verdict precedence as the scheduled run (one engine), against a
#     checked-out worktree, and NOTHING published: publish_row writes the row
#     to <out dir>/suite-row.json instead of the metrics branch (no worktree,
#     commit, push or pending queue), the page summary is not rebuilt, and no
#     fetch/pull, person/Hallie/coverage metrics, model smoke, complexity
#     baseline or repo-traffic step runs. Its logs and xcresult live in
#     <out dir> (kept), its DerivedData and Core scratch under <cache root>
#     (own caches: the scheduled run's /tmp files and
#     ~/Library/Caches/videoscan-nightly-* are never touched). With no
#     arguments the script behaves exactly as before.
#     Tests: tests/test_m4_run_suite_lane.py.
#
#   2026-11-20: the Core lane's environment sampler kills its `sleep 300` nap
#     when it is stopped. The orphaned nap held the nightly's stdout/stderr
#     for up to five minutes after the lane returned (the failure-modes
#     self-test waited 291 s for it under pytest). Test: failure modes 14.

#
#   2026-11-21 (app-shards-r1): the APP test phase runs as K concurrent test
#     hosts (K = half the cores; Rick 2026-11-20: "we do not want to serialize
#     when we can parallelize") through scripts/xctest_shards.py of the
#     checkout under test — see "App test phase as K test hosts" below. The
#     single host is the fallback, the same command as before: NIGHTLY_APP_JOBS=1,
#     or a checkout whose xctest_shards.py is missing or older than this wiring.
#     Tests: failure modes 19; tests/test_xctest_shards.py.
#
#   2026-12-07 (GH #536): strict timing budgets are pinned only by the scheduled
#     run of the rota's "strict_timing" Mac (the 02:00 host), never on demand:
#     nightly_pin_timing below. Tests: failure modes 8g.

set -u

NIGHTLY_ON_DEMAND=0
NIGHTLY_ON_DEMAND_OUT=""
NIGHTLY_ON_DEMAND_REPO=""
NIGHTLY_ON_DEMAND_DD=""
nightly_usage() {
    echo "usage: nightly_local_tests.sh [--on-demand <out dir> --repo <worktree> --dd <cache root>]" >&2
    exit 2
}
while [ $# -gt 0 ]; do
    case "$1" in
        --on-demand) NIGHTLY_ON_DEMAND=1; NIGHTLY_ON_DEMAND_OUT="${2:-}"; shift 2 || nightly_usage ;;
        --repo) NIGHTLY_ON_DEMAND_REPO="${2:-}"; shift 2 || nightly_usage ;;
        --dd) NIGHTLY_ON_DEMAND_DD="${2:-}"; shift 2 || nightly_usage ;;
        *) nightly_usage ;;
    esac
done
if [ "$NIGHTLY_ON_DEMAND" = 1 ]; then
    [ -d "$NIGHTLY_ON_DEMAND_OUT" ] && [ -d "$NIGHTLY_ON_DEMAND_REPO" ] && [ -n "$NIGHTLY_ON_DEMAND_DD" ] || nightly_usage
elif [ -n "$NIGHTLY_ON_DEMAND_REPO$NIGHTLY_ON_DEMAND_DD" ]; then
    nightly_usage
fi

NIGHTLY_SCRIPT_VERSION="2026-11-21-app-shards-r1"
# THE build configuration for the whole nightly lane (Rick, 2026-09-29 21:00:
# the nightly builds Release for production parity; Debug stays for rapid dev
# and day testing). Build, test, coverage, the person evaluator and the Hallie
# replay all derive their paths from this one value — never spell
# Build/Products/<name> by hand. Row builders read it as
# ${NIGHTLY_CONFIGURATION:-unknown} so a harness that sources them in isolation
# under set -u still publishes valid JSON.
NIGHTLY_CONFIGURATION="Release"
# Timing budgets are STRICT only where the lane pins it, and only ONE lane does:
# the scheduled run of the Mac scripts/nightly_rota.json lists under
# "strict_timing" — the 02:00 host (DECISIONS 2026-10-31; 2026-11-28, GH #536:
# "only the 02:00 nightly host enforces"). Everywhere else a miss within 3x is a
# known issue, visible in the run. Until 2026-12-07 this script exported the pin
# on every run, so the M4's 14:00 testbed and every on-demand suite
# (scripts/m4_run.sh suite) were strict too, on a Mac other runs share.
#   * on demand: never strict, and a pin inherited from the caller is dropped;
#   * scheduled: the rota decides. "no" only when the rota was read, PLACES this
#     Mac (on or off) and does not list it; if it cannot be asked (python3, a
#     broken or older rota) or cannot place this host (a renamed Ultra answers
#     "RicksUltra-2"; review of cb9109dd4) the pin stays, as before, with a
#     WARNING in the log: the one gate is never lost silently.
# Every row this run publishes says which it was: "timing_strict": true|false
# (make_status_row, make_current_test_result_row; absent when a builder is
# sourced without this decision — never a default).
# xcodebuild forwards TEST_RUNNER_<NAME> to the test process as <NAME>; swift
# test reads the plain name. Sets NIGHTLY_TIMING_STRICT (yes|no) and
# NIGHTLY_TIMING_WHY (logged once the run starts). Arg: the on-demand flag.
# Tests: failure modes 8g; tests/test_nightly_gauntlet.py (the rota's answer).
nightly_pin_timing() {
    local host answer
    if [ "$1" = 1 ]; then
        NIGHTLY_TIMING_STRICT=no
        NIGHTLY_TIMING_WHY="load-aware band (an on-demand run is never strict)"
    else
        host="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
        answer="$(python3 "$(dirname "${BASH_SOURCE[0]}")/nightly_rota.py" strict "$host" 2>/dev/null)"
        case "$answer" in
            no)  NIGHTLY_TIMING_STRICT=no
                 NIGHTLY_TIMING_WHY="load-aware band ($host is not a strict_timing Mac in nightly_rota.json)" ;;
            yes) NIGHTLY_TIMING_STRICT=yes
                 NIGHTLY_TIMING_WHY="STRICT ($host is the rota's strict_timing Mac)" ;;
            *)   NIGHTLY_TIMING_STRICT=yes
                 NIGHTLY_TIMING_WHY="STRICT (WARNING: nightly_rota.py could not say whether $host is strict: '${answer:-no answer}'; the pin is kept)" ;;
        esac
    fi
    if [ "$NIGHTLY_TIMING_STRICT" = yes ]; then
        export VIDEOSCAN_TIMING_STRICT=1
        export TEST_RUNNER_VIDEOSCAN_TIMING_STRICT=1
    else
        unset VIDEOSCAN_TIMING_STRICT TEST_RUNNER_VIDEOSCAN_TIMING_STRICT
    fi
}
nightly_pin_timing "$NIGHTLY_ON_DEMAND"
REPO="$HOME/dev/VideoScan"
LOGDIR="$HOME/Library/Logs/VideoScan"
LOGFILE="$LOGDIR/nightly_test_$(date +%Y%m%d_%H%M%S).log"
PENDING_QUEUE="$LOGDIR/nightly-pending.jsonl"
METRICS_WT="/tmp/nightly-metrics-wt"
PERSON_EVAL_MANIFEST="${VIDEOSCAN_PERSON_EVAL_MANIFEST:-$REPO/output/person-eval-private/nightly/manifest.json}"
PERSON_EVAL_REPORT="${VIDEOSCAN_PERSON_EVAL_REPORT:-$REPO/output/person-eval-private/nightly/latest-report.json}"
PERSON_METRICS_JSON='{"person_eval_status":"not-configured","person_eval_reason":"quality-holdout-not-configured","person_eval_readiness_pct":0,"person_eval_readiness_band":"red","person_eval_publish_eligible":false,"person_eval_quality_score":null,"poi_cycle_stream_status":"not-collected"}'
# The Hallie replay lane (2026-09-08, Rick: "I thought we had an automated
# hallie testbed"). Every row carries it, so a night where the replay never
# ran says "not-run" in the row rather than showing nothing at all.
HALLIE_REPLAY_JSON='{"hallie_replay_status":"not-run","hallie_strict_status":"not-run","hallie_advisory_status":"not-run"}'
HALLIE_VOICE_JSON='{"hallie_voice_status":"not-run"}'
MODEL_SMOKE_STATUS="not-run"
MODEL_SMOKE_REASON="lane-not-reached"
MODEL_SMOKE_JSON='{"model_smoke_status":"not-run","model_smoke_reason":"lane-not-reached"}'
# 2026-09-11: the clean DEBUG build of the test target took 1,645 s on the M4 on
# 9/10 and was killed at 1,800 s on 9/11 (M1 too, same tree) — the night published
# ZERO tests. 3,600 s is MITIGATION so a build within normal variance cannot trip
# the watchdog; the underlying slowdown is not yet explained (candidates: the
# uncommitted Package.resolved bump swift-collections 1.5.1→1.6.0 / swift-jinja
# 2.3.6→2.5.0 forcing package rebuilds; test-target growth). Evidence: codex
# #1322/#1323. The watchdog still catches a hung build.
# 2026-09-30 (release-r1): 5,400 s. The Release build is whole-module, and the
# Debug build already took 2,764 s on 9/30 (2,151 s on 9/29) in the warm cache;
# the gauntlet's COLD Release build of app+tests was ~1,740 s. The first Release
# night rebuilds the cache from scratch. 3,600 s left no headroom for a normal
# Release build; the watchdog still catches a hung one. Worst case (two builds
# at the limit + tests at the limit + Hallie) ends before 08:00.
NIGHTLY_BUILD_TIMEOUT_SECONDS="${VIDEOSCAN_NIGHTLY_BUILD_TIMEOUT_SECONDS:-5400}"
NIGHTLY_TEST_TIMEOUT_SECONDS="${VIDEOSCAN_NIGHTLY_TEST_TIMEOUT_SECONDS:-7200}"
NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS="${VIDEOSCAN_NIGHTLY_TERM_GRACE_SECONDS:-10}"
NIGHTLY_WATCHDOG_DID_TIMEOUT=false
# The scheduled run's working files and caches; on demand, the run's own.
NIGHTLY_BUILD_LOG="/tmp/nightly-build-output.log"
NIGHTLY_TEST_LOG="/tmp/nightly-test-output.log"
NIGHTLY_XCRESULT="/tmp/nightly-results.xcresult"
NIGHTLY_DD="${HOME}/Library/Caches/videoscan-nightly-dd"
NIGHTLY_CORE_SCRATCH="$HOME/Library/Caches/videoscan-nightly-core-build"
# The sharded app phase: its run folder (K logs, K result bundles, each host's
# TMPDIR) and the per-suite seconds its next deal balances on.
NIGHTLY_APP_SHARDS_DIR="/tmp/nightly-app-shards"
NIGHTLY_APP_SHARDS_TIMINGS="$HOME/Library/Caches/videoscan-nightly-xctest-timings.json"
if [ "$NIGHTLY_ON_DEMAND" = 1 ]; then
    REPO="$NIGHTLY_ON_DEMAND_REPO"
    LOGFILE="$NIGHTLY_ON_DEMAND_OUT/suite.log"
    NIGHTLY_BUILD_LOG="$NIGHTLY_ON_DEMAND_OUT/suite-app-build.log"
    NIGHTLY_TEST_LOG="$NIGHTLY_ON_DEMAND_OUT/suite-app-test.log"
    NIGHTLY_XCRESULT="$NIGHTLY_ON_DEMAND_OUT/suite-app.xcresult"
    VIDEOSCAN_NIGHTLY_CORE_LOG="$NIGHTLY_ON_DEMAND_OUT/suite-core-test.log"
    NIGHTLY_DD="$NIGHTLY_ON_DEMAND_DD/app"
    NIGHTLY_CORE_SCRATCH="$NIGHTLY_ON_DEMAND_DD/core"
    NIGHTLY_APP_SHARDS_DIR="$NIGHTLY_ON_DEMAND_OUT/suite-app-shards"
    # Beside the cache root, not inside it: the testbed removes the build caches
    # whenever the disk is at its floor (the M4, 2026-11-21: 13 GB after every
    # run), and a deal with no recorded seconds goes by test count (that run:
    # shards of 204 to 483 s). A few kilobytes; its own file, never the
    # scheduled run's.
    NIGHTLY_APP_SHARDS_TIMINGS="${NIGHTLY_ON_DEMAND_DD%/}-xctest-timings.json"
    # Never used on demand (publish_row returns before them). Pointed into the
    # run's own directory anyway, so that no fault in that gate can reach the
    # scheduled run's metrics worktree (publish_row resets it, commits into it
    # and `rm -rf`s it) or its pending-rows queue.
    METRICS_WT="$NIGHTLY_ON_DEMAND_OUT/unused-metrics-wt"
    PENDING_QUEUE="$NIGHTLY_ON_DEMAND_OUT/unused-pending.jsonl"
fi

mkdir -p "$LOGDIR"
exec > "$LOGFILE" 2>&1

log() { echo "[$(date '+%H:%M:%S')] $*"; }

nightly_timeout_reason() { printf '%s-timeout:%ss' "$1" "$2"; }

# run_with_process_group_watchdog lives in scripts/lib/process_group_watchdog.sh
# (lifted 2026-10-01 so the adversarial review's confirm step shares it).
# shellcheck source=lib/process_group_watchdog.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/process_group_watchdog.sh"

# One precedence function owns the published test verdict. In particular, a
# watchdog timeout is never rewritten as zero-tests-ran or a normal test rc.
#
# 2026-09-07 (r4): THE EXIT CODE IS EVIDENCE, NOT DECORATION. A test host that
#   TRAPS (SIGTRAP/EXC_BREAKPOINT — a force-unwrap of nil, a precondition) never
#   prints a per-test failure line, so `failed` stayed 0 while xcodebuild
#   returned 65 and listed the dead tests in its own "Failing tests:" block.
#   `test_rc` was already a parameter here, but was read only inside the
#   total-eq-0 branch, so the night of 2026-09-07 published
#   status=ok / passed=6830 / failed=0 for a run that had died five times
#   (HallieAppositionVitalsTests force-unwrapped tree.people["I2"]; GEDCOM ids
#   carry their at-signs). Nine hours of green that never happened.
#   Two new rungs close the class:
#     * `crashed` — tests named in the "Failing tests:" block that produced no
#       failure line of their own. This outranks ui-runner-hung: a real crash is
#       never excused by a hung UI runner.
#     * a nonzero `test_rc` that NOTHING else explained now fails closed. The
#       text scrapers are best-effort; the exit code is the contract.
#   A runner-hang marker is incomplete execution, not a waiver for nonzero rc.
#   Keep the existing reason key for consumers, but never publish it as green.
#
# 2026-11-21 (app-shards-r1): `shard_reason` — what the sharded app phase says
#   beyond its tests (read_app_shards_summary; empty for a single host, and for
#   a sharded run whose every shard ran its whole plan). With no shard reason
#   the ladder is exactly the single host's. A shard reason means the run is
#   INCOMPLETE or unproven, and an incomplete run is red by that name:
#     * "shard-timeout:<s>s" (a shard hit its own deadline) is a TIMEOUT: like
#       the watchdog's it outranks zero tests and everything below;
#     * every other shard reason (shard-died, shard-short, shard-unproven,
#       shard-no-verdict, shard-summary-mismatch, …) sits below zero tests (so
#       "every host hung" stays the machine-setup diagnosis) and ABOVE failed
#       and crashed tests. Review 2026-11-21 (R3): with failed-tests:1 on top,
#       a run where another shard's host died after 1 of 900 tests published
#       the plain "failed-tests:1", which the page reads as "the suite ran to
#       the end" and paints yellow (tools/publish_metrics.py WATCH). The
#       failed names are in the row either way; the reason says the worst
#       thing that is true.
# Args: timed_out timeout_seconds total failed ui_runner_hung test_rc [crashed] [shard_reason]
classify_nightly_test_result() {
    local timed_out="$1"
    local timeout_seconds="$2"
    local total="$3"
    local failed="$4"
    local ui_runner_hung="$5"
    local test_rc="$6"
    local crashed="${7:-0}"
    local shard_reason="${8:-}"
    STATUS="ok"
    REASON=""
    if $timed_out; then
        STATUS="failed"
        REASON=$(nightly_timeout_reason test "$timeout_seconds")
    elif [ "${shard_reason%%:*}" = "shard-timeout" ]; then
        STATUS="failed"
        REASON="$shard_reason"
    elif [ "$total" -eq 0 ]; then
        STATUS="failed"
        REASON="zero-tests-ran:test-rc=$test_rc"
    elif [ -n "$shard_reason" ]; then
        STATUS="failed"
        REASON="$shard_reason"
    elif [ "$failed" -gt 0 ]; then
        STATUS="failed"
        REASON="failed-tests:$failed"
    elif [ "$crashed" -gt 0 ]; then
        STATUS="failed"
        REASON="crashed-tests:$crashed"
    elif $ui_runner_hung; then
        STATUS="failed"
        REASON="ui-runner-hung"
    elif [ "$test_rc" -ne 0 ]; then
        STATUS="failed"
        REASON="test-rc:$test_rc"
    fi
}

# ── Machine setup (GH #360 item 5) ───────────────────────────────────
# The three things a Mac needs before it can host the unit tests at all, each
# checked WITHOUT sudo. Sets MACHINE_SETUP_REASON to "" (ready) or
# "machine-setup:<what>" for the FIRST failing check, and logs every finding
# with the one-line fix (the fixes need sudo, so they are Rick's). Binaries are
# overridable for the harness: NIGHTLY_AUTOMATIONMODETOOL, NIGHTLY_XCODEBUILD,
# NIGHTLY_XCRUN.
check_machine_setup() {
    local amt="${NIGHTLY_AUTOMATIONMODETOOL:-automationmodetool}"
    local xcb="${NIGHTLY_XCODEBUILD:-xcodebuild}"
    local xcr="${NIGHTLY_XCRUN:-xcrun}"
    local out
    MACHINE_SETUP_REASON=""
    # automationmodetool prints "This device DOES NOT REQUIRE user
    # authentication to enable Automation Mode." when the test host can start
    # unattended, and "... REQUIRES user authentication ..." when it would sit
    # at a password prompt until the watchdog (10/21 on the M5). Only that
    # positive evidence fails; an unrecognised answer is logged, not fatal.
    out=$("$amt" 2>&1)
    if printf '%s' "$out" | grep -q 'REQUIRES user authentication' \
            && ! printf '%s' "$out" | grep -q 'DOES NOT REQUIRE user authentication'; then
        log "MACHINE SETUP: automation mode needs a password, so the test host would hang unattended."
        log "  fix (once, at the Mac): sudo automationmodetool enable-automationmode-without-authentication"
        MACHINE_SETUP_REASON="machine-setup:automation-mode"
    elif ! printf '%s' "$out" | grep -q 'DOES NOT REQUIRE user authentication'; then
        log "machine setup: automationmodetool answer not recognised (not fatal): $(printf '%s' "$out" | head -2 | tr '\n' ' ')"
    fi
    if ! "$xcb" -checkFirstLaunchStatus >/dev/null 2>&1; then
        log "MACHINE SETUP: Xcode's first launch is not done (xcodebuild -checkFirstLaunchStatus failed) — e.g. a CoreSimulator newer than the installed one."
        log "  fix (once, at the Mac): sudo xcodebuild -runFirstLaunch"
        [ -z "$MACHINE_SETUP_REASON" ] && MACHINE_SETUP_REASON="machine-setup:xcode-first-launch"
    fi
    if ! "$xcr" -f metal >/dev/null 2>&1; then
        log "MACHINE SETUP: the Metal toolchain is missing (xcrun -f metal failed); MLX shaders cannot compile."
        log "  fix (once, at the Mac): xcodebuild -downloadComponent MetalToolchain"
        [ -z "$MACHINE_SETUP_REASON" ] && MACHINE_SETUP_REASON="machine-setup:metal-toolchain"
    fi
    [ -z "$MACHINE_SETUP_REASON" ] && log "Machine setup: automation mode, Xcode first launch and Metal toolchain all ready."
    return 0
}

# A run that counted ZERO tests because the test HOST never started (or never
# connected) is the machine, not the code. Rewrites a "zero-tests-ran" reason
# to "machine-setup:<what>" and logs what to check; anything else (a timeout, a
# real failure, tests that ran) is left exactly as classified.
# Args: test_log total
apply_test_host_start_diagnosis() {
    local test_log="$1"
    local total="$2"
    [ "$total" -eq 0 ] || return 0
    case "${REASON:-}" in zero-tests-ran*) ;; *) return 0 ;; esac
    local what=""
    if grep -qE 'test runner hung|never finished bootstrapping|Timed out while enabling automation|Failed to establish communication with the test runner|Test runner never began executing tests|encountered an error \(The test runner' "$test_log" 2>/dev/null; then
        what="test-host-hung"
    elif grep -qE 'Failed to prevent system sleep' "$test_log" 2>/dev/null; then
        what="sleep-assertion"
    fi
    [ -n "$what" ] || return 0
    log "test host could not start: check \`automationmodetool\` / Xcode first-launch / Metal toolchain"
    log "  (zero tests counted and the log shows ${what}; the unit tests never ran — this is the machine, not the code)"
    STATUS="failed"
    REASON="machine-setup:$what"
}

# Refresh the privacy-safe person-recognition fields. With no app argument it
# reports setup readiness only (used even on build-failure rows). After the app
# builds, pass its executable to run the configured private holdout. Evaluator
# failures never fail the main nightly suite; they become a visible orange/red
# person_eval_status in the same durable row.
refresh_person_metrics() {
    local app="${1:-}"
    local output
    local quality_flag=()
    if [ "${VIDEOSCAN_PERSON_EVAL_ALLOW_QUALITY:-0}" = "1" ]; then
        quality_flag=(--allow-quality)
    fi
    if [ -n "$app" ]; then
        output=$(python3 tools/person-eval/nightly_metrics.py \
            --manifest "$PERSON_EVAL_MANIFEST" --report "$PERSON_EVAL_REPORT" \
            --app "$app" \
            --timeout-seconds "${VIDEOSCAN_PERSON_EVAL_TIMEOUT_SECONDS:-1200}" \
            ${quality_flag[@]+"${quality_flag[@]}"} 2>>"$LOGFILE") || output=""
    else
        output=$(python3 tools/person-eval/nightly_metrics.py \
            --manifest "$PERSON_EVAL_MANIFEST" --report "$PERSON_EVAL_REPORT" \
            2>>"$LOGFILE") || output=""
    fi
    if [ -n "$output" ]; then
        PERSON_METRICS_JSON="$output"
    else
        PERSON_METRICS_JSON='{"person_eval_status":"collector-failed","person_eval_reason":"person-metrics-collector-failed","person_eval_readiness_pct":0,"person_eval_readiness_band":"red","person_eval_publish_eligible":false,"person_eval_quality_score":null,"person_eval_quality_band":null,"poi_cycle_stream_status":"collector-failed"}'
    fi
    log "Person recognition metrics: $PERSON_METRICS_JSON"
}

# Merge additive person fields into any normal/failure nightly JSON row. Python
# owns JSON escaping so private dataset names cannot corrupt the public JSONL.
with_person_metrics() {
    BASE_ROW="$1" PERSON_ROW="$PERSON_METRICS_JSON" HALLIE_ROW="${HALLIE_REPLAY_JSON:-}" VOICE_ROW="${HALLIE_VOICE_JSON:-}" CORE_ROW="${CORE_TEST_JSON:-}" MODEL_ROW="${MODEL_SMOKE_JSON:-}" python3 -c '
import json, os
base = json.loads(os.environ["BASE_ROW"])
base.update(json.loads(os.environ["PERSON_ROW"]))
# The Hallie replay lane rides in the same row, and like the person lane it
# may only ADD fields: it can never touch status, reason or the test counts.
# Empty when unset — the shell default is NOT "{}" because ${v:-{}} closes
# the expansion at the first brace and appends a stray "}" (caught by
# test_nightly_failure_modes.sh 9b: "Extra data" at column 125).
hallie = json.loads(os.environ["HALLIE_ROW"] or "{}")
for key in ("status", "reason", "passed", "failed", "skipped", "total", "known_issue_tests"):
    hallie.pop(key, None)
base.update(hallie)
# The Hallie VOICE lane (2026-09-29): only its own hallie_voice_* keys.
voice = json.loads(os.environ.get("VOICE_ROW") or "{}")
base.update({k: v for k, v in voice.items() if k.startswith("hallie_voice_")})
# The VideoScanCore package lane (2026-10-18): only its own core_* keys. Its
# verdict reaches status/reason through apply_core_package_verdict, never here.
core = json.loads(os.environ.get("CORE_ROW") or "{}")
base.update({k: v for k, v in core.items() if k.startswith("core_")})
# The model lane (2026-11-05): only its own model_smoke_* keys; its verdict
# reaches status/reason through apply_model_smoke_verdict, never here.
models = json.loads(os.environ.get("MODEL_ROW") or "{}")
base.update({k: v for k, v in models.items() if k.startswith("model_smoke_")})
print(json.dumps(base, separators=(",", ":")))
'
}

# ── VideoScanCore package lane (2026-10-18) ─────────────────────────
# The app scheme does not build the package's test target, so the catalog's
# SQLite store, commit, import and load suites (Store/, Commit/, Import/,
# Load/ — the cutover's proof) ran only in GitHub CI and by hand. This lane
# runs `swift test` on the package in the nightly's configuration (Release:
# `swift test -c release`; SwiftPM keeps @testable imports on by default) with
# its own scratch path under ~/Library/Caches (not /tmp, same reason as the
# app's DerivedData), behind the same process-group watchdog. It runs BEFORE
# the app build, so a night whose app build fails still proves the package.
#
# Counts come from parse_test_counts (the same per-test terminal-line rules as
# the app lane) and the verdict from classify_nightly_test_result (timeout >
# zero tests > failures > crash > unexplained rc). Row fields are ADDITIVE
# core_* keys; the top-level passed/failed/total stay the app suite's, so the
# dashboard's series do not step. A Core failure, timeout or not-run turns a
# green app verdict red via apply_core_package_verdict (reason "core-<why>").
# Strict timing (GH #208) and the two phases (2026-11-20, Rick: "we do not
# want to serialize when we can parallelize"). Strict means "a quiet machine":
# with suites in parallel in one process, a scale test's wall time and
# resident-size growth include its neighbours' (first real run, 2026-10-18:
# AudioFingerprintEngineTests saw 2.4 GB "growth" while the 100k import ran
# beside it, and a 10 ms freshness budget read 12.9 ms). Until 2026-11-20 the
# whole lane therefore ran `swift test --no-parallel` (16-19 min). Now
# scripts/core_lane.py builds the bundle and runs it in two phases:
#   A: every test NOT marked quiet-machine, in parallel, with
#      VIDEOSCAN_TIMING_STRICT removed. That no test there judges a budget is
#      pinned as far as a source scan can: `core_lane.py check` (sensor lane)
#      is red for an unmarked test that reaches a TimingBudget / resident-size
#      helper or orders a clock reading in an assertion (a heuristic, with a
#      per-line opt-out); and the helpers record an issue if they ever run
#      under VIDEOSCAN_CORE_PHASE=parallel, which core_lane.py sets here;
#   B: only the marked tests (`.tags(.quietMachine)` / QuietMachineXCTestCase,
#      Tests/VideoScanCoreTests/QuietMachine.swift), `--no-parallel`, with the
#      VIDEOSCAN_TIMING_STRICT=1 the top of this script exports on the rota's
#      strict_timing Mac (nightly_pin_timing; unset on every other run).
# core_lane.py refuses a listing that lost a framework or the marks, or that
# disagrees with the test source's own count; checks each phase's count
# against its plan per framework (zero, fewer or more is RED, exit 2) and
# names the phase of every failure; its
# per-test lines are the ones parse_test_counts counts, so the row's core_*
# counts are the sum of the two phases. GitHub CI keeps `swift test`.
NIGHTLY_CORE_TIMEOUT_SECONDS="${VIDEOSCAN_NIGHTLY_CORE_TIMEOUT_SECONDS:-3600}"
NIGHTLY_CORE_LOG="${VIDEOSCAN_NIGHTLY_CORE_LOG:-/tmp/nightly-core-test-output.log}"
NIGHTLY_CORE_STALL_SECONDS="${VIDEOSCAN_NIGHTLY_CORE_STALL_SECONDS:-900}"
NIGHTLY_CORE_SAMPLE_FILE="${VIDEOSCAN_NIGHTLY_CORE_SAMPLE_FILE:-${LOGFILE:-$NIGHTLY_CORE_LOG}.core-hang-sample.txt}"
CORE_STATUS="not-run"
CORE_REASON="lane-not-reached"
CORE_TEST_JSON='{"core_status":"not-run","core_reason":"lane-not-reached"}'

# Every 5 min until killed: load, swap and the three busiest processes, to the
# nightly log, so a slow night records what else the machine was doing.
# The nap is a child the sampler waits on, and the TERM trap kills it: a
# plain `sleep 300` outlived the sampler's kill by up to five minutes, holding
# the nightly's stdout/stderr, so a caller reading them (an ssh session, the
# self-test under pytest) hung until it woke (2026-11-20, test 14).
sample_core_lane_environment() {
    local nap=""
    trap 'kill "$nap" 2>/dev/null; exit 0' TERM
    while :; do
        log "Core lane machine: $(uptime | sed 's/.*load/load/') · swap $(sysctl -n vm.swapusage | awk '{print $6}') used · busiest: $(ps -Ao %cpu,comm -r | sed -n '2,4p' | awk '{n=$2; sub(".*/","",n); printf "%s %s%%; ", n, $1}')"
        sleep 300 &
        nap=$!
        wait "$nap"
        nap=""   # reaped: never signal a PID that may since have been reused
    done
}

# Args: package_path scratch_path. Sets CORE_STATUS, CORE_REASON and
# CORE_TEST_JSON. Leaves the app lane's globals (PASSED, STATUS, …) to be
# recomputed by the app parse; it never publishes on its own.
run_core_package_tests() {
    local package_path="$1"
    local scratch_path="$2"
    local swift_configuration rc timed_out start end elapsed total
    swift_configuration=$(printf '%s' "${NIGHTLY_CONFIGURATION:-Release}" | tr '[:upper:]' '[:lower:]')
    # The lane script beside this one (the package is <repo>/VideoScan/VideoScanCore).
    # It is the checkout UNDER TEST's script (an on-demand run tests another
    # worktree with this file copied beside it: scripts/m4_run.sh), because the
    # quiet-machine marks it reads are that commit's. A commit from before
    # core_lane.py has no marks either: it gets the old single serial pass.
    local core_lane="${VIDEOSCAN_NIGHTLY_CORE_LANE:-$package_path/../../scripts/core_lane.py}"
    local -a core_command
    if [ -f "$core_lane" ]; then
        core_command=(python3 -u "$core_lane" run --package-path "$package_path"
                      -c "$swift_configuration" --scratch-path "$scratch_path")
        log "Core package tests: core_lane.py run -c $swift_configuration --package-path $package_path (two phases; watchdog ${NIGHTLY_CORE_TIMEOUT_SECONDS}s)"
    else
        core_command=(swift test --package-path "$package_path"
                      -c "$swift_configuration" --scratch-path "$scratch_path" --no-parallel)
        log "Core package tests: swift test -c $swift_configuration --package-path $package_path --no-parallel (no scripts/core_lane.py in this checkout: one serial pass; watchdog ${NIGHTLY_CORE_TIMEOUT_SECONDS}s)"
    fi
    start=$(date +%s)
    # 10/22: the M4 core lane ran ~20x slow and the watchdog's kill lost a
    # 16 KB stdout block, so the log ended at a buffer boundary, not at the
    # test that was running, and nothing said what the machine was doing.
    # NSUnbufferedIO makes XCTest write each line as it happens; the sampler
    # logs load, swap and the busiest processes every 5 min of the lane.
    # 10/22 the lane sat silent for 56 min after one test and was killed at
    # the 3,600 s deadline. With unbuffered output every test prints when it
    # starts and ends, and the longest Core test takes ~105 s (100k
    # advances, M4 under load), so no output for NIGHTLY_CORE_STALL_SECONDS
    # (default 900 s, ~9x that) means a hang: stop there, name the test that
    # was running, and leave `sample` stacks of the test process beside the
    # nightly log so the next hang is diagnosable from the morning.
    # 2026-11-20: core_lane.py (python3 -u) writes whole lines as its test
    # processes print them, in the watchdog's process group, so the stall
    # rule and the sampler see the same thing as before. In the parallel
    # phase the last "started" line is not the hung test: on the watchdog's
    # TERM core_lane.py prints every test that started and never finished.
    # 9>&-: the sampler (and its `sleep 300` nap) must not inherit the
    # testbed lock on fd 9 (scripts/testbed_lock.py): belt and braces with the
    # sampler's TERM trap, which now ends the nap with it.
    sample_core_lane_environment 9>&- &
    local sampler_pid=$!
    rm -f "$NIGHTLY_CORE_SAMPLE_FILE"
    NSUnbufferedIO=YES \
    VIDEOSCAN_WATCHDOG_STALL_SECONDS="$NIGHTLY_CORE_STALL_SECONDS" \
    VIDEOSCAN_WATCHDOG_SAMPLE_FILE="$NIGHTLY_CORE_SAMPLE_FILE" \
    run_with_process_group_watchdog \
        "$NIGHTLY_CORE_TIMEOUT_SECONDS" \
        "${NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS:-10}" \
        "$NIGHTLY_CORE_LOG" \
        "${core_command[@]}"
    rc=$?
    kill "$sampler_pid" 2>/dev/null || true
    wait "$sampler_pid" 2>/dev/null || true
    timed_out=$NIGHTLY_WATCHDOG_DID_TIMEOUT
    end=$(date +%s)
    elapsed=$((end - start))
    cat "$NIGHTLY_CORE_LOG" 2>/dev/null || true
    parse_test_counts "$NIGHTLY_CORE_LOG"
    total=$((PASSED + FAILED + SKIPPED))
    classify_nightly_test_result "$timed_out" "$NIGHTLY_CORE_TIMEOUT_SECONDS" \
        "$total" "$FAILED" false "$rc" "${CRASHED:-0}"
    CORE_STATUS="$STATUS"
    CORE_REASON="$REASON"
    # core_lane.py exit 2 with no failed test: a phase did not run its plan
    # (zero, fewer or more tests than the bundle lists for it). Say so; the
    # "core-lane: RED" lines below name the phase and the numbers.
    if ! $timed_out && [ "$CORE_STATUS" != "ok" ] && [ "$rc" -eq 2 ] && [ "$FAILED" -eq 0 ] && [ "$total" -gt 0 ]; then
        CORE_REASON="phase-count-mismatch"
    fi
    if $NIGHTLY_WATCHDOG_STALLED; then
        CORE_REASON="test-stall:${NIGHTLY_CORE_STALL_SECONDS}s"
        log "Core lane STALLED: no output for ${NIGHTLY_CORE_STALL_SECONDS}s; last test started: $(grep -E "started\.?$" "$NIGHTLY_CORE_LOG" 2>/dev/null | tail -n 1)"
    fi
    # One line per phase (counts against the plan, seconds), every RED reason
    # with its phase, what was still running at a stop, and (2026-11-21, phase
    # B in strands) every AMBER: a test that failed beside the other strands
    # and passed when run again alone. Green, and never silent.
    grep -E '^core-lane: (phase [AB] \(.*planned, |total |RED |AMBER |stopped )' "$NIGHTLY_CORE_LOG" 2>/dev/null \
        | while IFS= read -r line; do log "$line"; done
    if $timed_out && [ -s "$NIGHTLY_CORE_SAMPLE_FILE" ]; then
        log "Core lane stacks at the stop: $NIGHTLY_CORE_SAMPLE_FILE"
    fi
    CORE_TEST_JSON=$(CORE_STATUS="$CORE_STATUS" CORE_REASON="$CORE_REASON" \
        CORE_PASSED="$PASSED" CORE_FAILED="$FAILED" CORE_SKIPPED="$SKIPPED" \
        CORE_TOTAL="$total" CORE_KNOWN="$KNOWN_ISSUE_TESTS" CORE_ELAPSED="$elapsed" \
        CORE_RC="$rc" CORE_NAMES="$FAILED_NAMES_JSON" CORE_CFG="$swift_configuration" \
        CORE_LOG_PATH="$NIGHTLY_CORE_LOG" python3 -c '
import json, os
e = os.environ
try:
    names = json.loads(e["CORE_NAMES"])
except Exception:
    names = []
# 2026-11-21: the quiet-machine tests that passed only when run again alone
# (core_lane.py AMBER lines). Green tonight; the list is here so a test that
# is AMBER night after night can be seen in the rows.
amber = []
try:
    with open(e["CORE_LOG_PATH"], errors="replace") as fh:
        amber = sorted({l.rstrip("\n").rsplit(": ", 1)[1] for l in fh
                        if l.startswith("core-lane: AMBER ") and ": passed alone after " in l})
except Exception:
    amber = []
print(json.dumps({
    "core_status": e["CORE_STATUS"], "core_reason": e["CORE_REASON"],
    "core_passed": int(e["CORE_PASSED"]), "core_failed": int(e["CORE_FAILED"]),
    "core_skipped": int(e["CORE_SKIPPED"]), "core_total": int(e["CORE_TOTAL"]),
    "core_known_issue_tests": int(e["CORE_KNOWN"]), "core_elapsed_s": int(e["CORE_ELAPSED"]),
    "core_rc": int(e["CORE_RC"]), "core_configuration": e["CORE_CFG"],
    "core_failed_names": names,
    "core_amber_count": len(amber), "core_amber_names": amber,
}, separators=(",", ":")))
' 2>/dev/null)
    if [ -z "$CORE_TEST_JSON" ]; then
        CORE_STATUS="failed"
        CORE_REASON="core-row-builder-failed"
        CORE_TEST_JSON='{"core_status":"failed","core_reason":"core-row-builder-failed"}'
    fi
    log "Core results: ${PASSED}p / ${FAILED}f / ${SKIPPED}s (${total} total; ${KNOWN_ISSUE_TESTS} passed with known issues) in ${elapsed}s rc=$rc → ${CORE_STATUS}${CORE_REASON:+ ($CORE_REASON)}"
    [ "$FAILED" -gt 0 ] && log "Core failed tests: $FAILED_NAMES_JSON"
    return 0
}

# Fold the Core lane into the published verdict. A green app run with a red,
# timed-out or never-run Core lane is NOT green; an already-red app verdict
# keeps its own reason (the core_* fields still say what Core did).
apply_core_package_verdict() {
    if [ "$STATUS" = "ok" ] && [ "${CORE_STATUS:-not-run}" != "ok" ]; then
        STATUS="failed"
        REASON="core-${CORE_REASON:-not-run}"
    fi
}

# ── Model lane (2026-11-05) ─────────────────────────────────────────
# Rick: "a real media file with real audio with a known audio track as a
# standard test ... red/green so we detect breaks like this in future." The M5
# Ultra ran a week without mlx-community/whisper-medium-mlx-q4 and no test
# noticed: every transcription test used a fake. Two checks, both on THIS Mac:
#   1. scripts/check_models.py --json — every required weights folder present
#      (the one list lives there; it never downloads);
#   2. tests/test_audio_transcribe_smoke.py — a generated clip that says a
#      known sentence, through the app's real Whisper path (venv-mlx, the
#      worker and the per-file script, the app's arguments); a missing model
#      FAILS it, never skips it.
# Runs before the app build (minutes, not hours; a broken build still proves
# the models). Additive model_smoke_* keys; apply_model_smoke_verdict turns a
# green row red (reason model-smoke-<why>). Watchdog: 600 s for the smoke.
# Args: repo. Sets MODEL_SMOKE_STATUS, MODEL_SMOKE_REASON, MODEL_SMOKE_JSON.
run_model_smoke_lane() {
    local repo="$1"
    local py="$repo/venv/bin/python"
    local models_json smoke_log="${NIGHTLY_MODEL_SMOKE_LOG:-/tmp/nightly-model-smoke.log}"
    local smoke_rc models_rc passed failed
    [ -x "$py" ] || py=python3
    models_json=$(python3 "$repo/scripts/check_models.py" --json)
    models_rc=$?
    log "Model check: $(printf '%s' "$models_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("all present" if d["ok"] else "MISSING " + ", ".join(d["missing"]))' 2>/dev/null || echo "check_models.py failed rc=$models_rc")"
    run_with_process_group_watchdog 600 "${NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS:-10}" "$smoke_log" \
        "$py" -m pytest -q -p no:cacheprovider -rA "$repo/tests/test_audio_transcribe_smoke.py"
    smoke_rc=$?
    passed=$(sed -n 's/.* \([0-9][0-9]*\) passed.*/\1/p; s/^\([0-9][0-9]*\) passed.*/\1/p' "$smoke_log" | tail -1)
    failed=$(sed -n 's/.* \([0-9][0-9]*\) failed.*/\1/p; s/^\([0-9][0-9]*\) failed.*/\1/p' "$smoke_log" | tail -1)
    log "Audio smoke: ${passed:-0} passed / ${failed:-0} failed (rc=$smoke_rc)"
    [ "$smoke_rc" -ne 0 ] && grep -E '^E +AssertionError' "$smoke_log" | head -4 | while read -r line; do log "  $line"; done
    MODEL_SMOKE_JSON=$(MODELS_JSON="$models_json" MODELS_RC="$models_rc" SMOKE_RC="$smoke_rc" \
        SMOKE_PASSED="${passed:-0}" SMOKE_FAILED="${failed:-0}" SMOKE_TIMED_OUT="${NIGHTLY_WATCHDOG_DID_TIMEOUT:-false}" python3 -c '
import json, os
e = os.environ
try:
    models = json.loads(e["MODELS_JSON"])
    missing = list(models.get("missing", []))
    models_ok = bool(models.get("ok")) and e["MODELS_RC"] == "0"
except Exception:
    missing, models_ok = ["check_models.py gave no answer"], False
passed, failed, rc = int(e["SMOKE_PASSED"]), int(e["SMOKE_FAILED"]), int(e["SMOKE_RC"])
if not models_ok:
    status, reason = "failed", "missing:" + str(len(missing))
elif e["SMOKE_TIMED_OUT"] == "true":
    status, reason = "failed", "audio-timeout:600s"
elif passed == 0:
    status, reason = "failed", "audio-zero-tests:rc=" + str(rc)
elif failed or rc != 0:
    status, reason = "failed", "audio-failed:" + str(failed or rc)
else:
    status, reason = "ok", ""
print(json.dumps({"model_smoke_status": status, "model_smoke_reason": reason,
                  "model_smoke_missing": missing, "model_smoke_audio_passed": passed,
                  "model_smoke_audio_failed": failed, "model_smoke_audio_rc": rc},
                 separators=(",", ":")))
' 2>/dev/null)
    if [ -z "$MODEL_SMOKE_JSON" ]; then
        MODEL_SMOKE_JSON='{"model_smoke_status":"failed","model_smoke_reason":"row-builder-failed"}'
    fi
    MODEL_SMOKE_STATUS=$(printf '%s' "$MODEL_SMOKE_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["model_smoke_status"])' 2>/dev/null || echo failed)
    MODEL_SMOKE_REASON=$(printf '%s' "$MODEL_SMOKE_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["model_smoke_reason"])' 2>/dev/null || echo row-builder-failed)
    log "Model lane: $MODEL_SMOKE_STATUS${MODEL_SMOKE_REASON:+ ($MODEL_SMOKE_REASON)}"
    return 0
}

# Fold the model lane into the verdict, like the Core lane: a green app run on
# a Mac missing a model (or whose real-model smoke is red) is NOT green; an
# already-red verdict keeps its own reason (model_smoke_* still say why).
apply_model_smoke_verdict() {
    [ "${NIGHTLY_ON_DEMAND:-0}" = 1 ] && return 0      # the lane does not run on demand (app + Core only)
    if [ "$STATUS" = "ok" ] && [ "${MODEL_SMOKE_STATUS:-not-run}" != "ok" ]; then
        STATUS="failed"
        REASON="model-smoke-${MODEL_SMOKE_REASON:-not-run}"
    fi
}

# ── App test phase as K test hosts (2026-11-21, app-shards-r1) ───────
# Until now the app suite ran in ONE test host, every test after the last
# (VideoScan-CI.xctestplan: "parallelizable": false — in-process parallelism
# starves the main actor): 32 min on the M4, 34 on the M5 Ultra. Now
# scripts/xctest_shards.py of the checkout under test deals the manifest's
# test files to K hosts (K = half the cores: M4 8, Ultra 15), each its own
# `xcodebuild test-without-building -xctestrun …` with its own log, TMPDIR and
# result bundle, then runs the SERIAL TAIL (its table, a reason each: the
# performance and stress stages and every suite that needs a quiet machine or
# state all hosts share) in one host, alone. What the nightly promises, kept:
#   * the LOG the parsers read is the K hosts' own logs, whole, one after the
#     other (hosts.log in the run folder; $NIGHTLY_TEST_LOG names it once the
#     phase has ended) — the same lines one host prints, so parse_test_counts,
#     parse_crashed_tests, the runner-hang grep and the test-host diagnosis
#     are the same code on the same grammar, and xcodebuild's "Failing tests:"
#     block is never cut by another host's lines. WHILE the phase runs, the
#     file a reader tails (scripts/run_tests.py --full, m4_run.sh status:
#     suite-app-test.log) is the sharder's live stream of all hosts' lines;
#   * the COUNTS are then trued up from the hosts' result bundles
#     (read_app_shards_summary): a verdict line glued into the middle of an
#     app log line is lost to any log parser (4 of 14,244 on 2026-11-20), the
#     bundle is the host's own record: PASSED and SKIPPED become the bundles'
#     sums (which may be more OR fewer than the logs counted). A failed test
#     the logs did not name is added by its bundle name, and no failure a log
#     counted is ever dropped;
#   * a shard that TIMES OUT, DIES, runs FEWER tests than its files declare or
#     cannot prove its count is red by name (APP_SHARD_REASON → the ladder in
#     classify_nightly_test_result), and that reason OUTRANKS failed tests: an
#     incomplete run must never read as "ran to the end with N failures" (the
#     failed names ride in the row regardless). With every shard whole, a
#     failing test is failed-tests:N as before;
#   * the WATCHDOG is the same one with the same deadline. xctest_shards puts
#     every host in a process group of its own and stops them all on TERM (one
#     shared 10 s grace, then KILL: ≤ 15 s), so the watchdog's own grace is
#     20 s longer here — its KILL must never land while hosts are still alive;
#   * STRICT TIMING: the hosts inherit TEST_RUNNER_VIDEOSCAN_TIMING_STRICT=1
#     where this run pins it (nightly_pin_timing: the rota's strict_timing Mac).
#     A suite whose budget cannot hold beside K-1 other hosts is in
#     xctest_shards' SERIAL_TAIL ("timing budget"), where it runs alone;
#   * COVERAGE: every host records into its own bundle (--coverage) and
#     scripts/xccov_union.py computes the exact union over them: a line is
#     covered when it ran in ANY host; the denominator is the build's
#     executable lines; it refuses unless every bundle has the same executable
#     lines per file and the union is at least the best single bundle's, per
#     file. (NOT `xcresulttool merge`: measured 2026-11-21, it inflates the
#     denominator and reports fewer covered lines than one shard alone has —
#     half a point low, silently.) A run with a shard that did not run its
#     whole plan publishes NO coverage number, never a low one. See
#     union_coverage for the ruler (distinct lines) and why the single host
#     uses it too.
# Fallback, the single host, the same command as ever: NIGHTLY_APP_JOBS=1, or a
# checkout without scripts/xctest_shards.py, or with one from before this
# wiring (no NIGHTLY_SUMMARY_VERSION line: it has no --summary / --coverage).
# Worst-case memory here: the summary JSON (K+1 shards, the failed tests) —
# kilobytes; the logs are streamed by cat/grep, never held. Disk: the hosts'
# logs exist three times while the phase is parsed (the live stream, each
# shard's own, hosts.log: ~50 MB each); hosts.log and the hosts' TMPDIRs go
# when the run ends (remove_test_artifacts).
NIGHTLY_APP_SHARD_TIMEOUT_SECONDS="${VIDEOSCAN_NIGHTLY_APP_SHARD_TIMEOUT_SECONDS:-1800}"
# What the watchdog adds to its TERM grace for the sharded phase: the strand
# runner's own stop (TERM, 10 s shared grace, KILL, 5 s) plus a margin.
NIGHTLY_APP_SHARDS_STOP_SECONDS="${NIGHTLY_APP_SHARDS_STOP_SECONDS:-20}"
NIGHTLY_APP_SHARDS_USED=false
NIGHTLY_APP_SHARDS_KEEP_BUNDLES=false
NIGHTLY_APP_STREAM_LOG=""
APP_SHARD_REASON=""
APP_SHARDS_COMPLETE=false
APP_TEST_HOSTS=1

# How many test hosts: NIGHTLY_APP_JOBS when it is a number (1 = the single
# host), else half the cores.
nightly_app_jobs() {
    local n="${NIGHTLY_APP_JOBS:-}"
    case "$n" in
        ''|*[!0-9]*) n=$(( $(sysctl -n hw.ncpu 2>/dev/null || echo 2) / 2 )) ;;
    esac
    [ "$n" -ge 1 ] 2>/dev/null || n=1
    echo "$n"
}

# 0 when this xctest_shards.py speaks the summary this script reads.
# Args: script
app_shards_usable() {
    [ -f "$1" ] && grep -q '^NIGHTLY_SUMMARY_VERSION = 1$' "$1" 2>/dev/null
}

# Run the app suite as `jobs` hosts under the watchdog, their lines streamed
# live into $NIGHTLY_TEST_LOG; then join the hosts' own logs into hosts.log and
# point $NIGHTLY_TEST_LOG at it for everything that parses (the live file is
# kept as $NIGHTLY_APP_STREAM_LOG). Returns xctest_shards' exit code (0 every
# shard green · 1 red · 2 it could not start · 124 the watchdog).
# Args: shards_script products_dir jobs
run_app_tests_sharded() {
    local script="$1" products="$2" jobs="$3"
    local dir="$NIGHTLY_APP_SHARDS_DIR" rc f seed="$HOME/Library/Caches/videoscan-xctest-timings.json"
    local -a coverage=()
    rm -rf "$dir"
    mkdir -p "$dir"
    # On demand: the verdict only (collect_optional_post_test_metrics), so no
    # profile is recorded and a green shard's bundle is not kept.
    [ "${NIGHTLY_ON_DEMAND:-0}" = 1 ] || coverage=(--coverage)
    # First night on this Mac: start from the day lane's per-suite seconds
    # (run_tests, Debug) rather than from test counts — read, never written.
    if [ ! -s "$NIGHTLY_APP_SHARDS_TIMINGS" ] && [ -s "$seed" ]; then
        mkdir -p "$(dirname "$NIGHTLY_APP_SHARDS_TIMINGS")" && cp "$seed" "$NIGHTLY_APP_SHARDS_TIMINGS"
    fi
    run_with_process_group_watchdog \
        "$NIGHTLY_TEST_TIMEOUT_SECONDS" \
        "$(( ${NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS:-10} + NIGHTLY_APP_SHARDS_STOP_SECONDS ))" \
        "$NIGHTLY_TEST_LOG" \
        python3 -u "$script" --products "$products" --all --stages all \
        --jobs "$jobs" --run-dir "$dir/run" --stream \
        --timeout "$NIGHTLY_APP_SHARD_TIMEOUT_SECONDS" \
        --timings "$NIGHTLY_APP_SHARDS_TIMINGS" \
        --summary "$dir/summary.json" \
        ${coverage[@]+"${coverage[@]}"}
    rc=$?
    NIGHTLY_APP_STREAM_LOG="$NIGHTLY_TEST_LOG"
    NIGHTLY_TEST_LOG="$dir/hosts.log"
    : > "$NIGHTLY_TEST_LOG"
    for f in "$dir"/run/[0-9][0-9][0-9][0-9]/strand.log; do
        [ -f "$f" ] || continue
        cat "$f" >> "$NIGHTLY_TEST_LOG"
        # A host killed mid-line leaves no newline: the next host's first line
        # must not be glued onto it (a verdict line would be lost, or forged).
        [ -n "$(tail -c 1 "$f")" ] && echo >> "$NIGHTLY_TEST_LOG"
    done
    if $NIGHTLY_WATCHDOG_DID_TIMEOUT; then
        # The watchdog stopped the phase: say which hosts had not finished and
        # what each was running (xcodebuild ends a finished host's log with
        # "** TEST EXECUTE SUCCEEDED|FAILED **").
        for f in "$dir"/run/[0-9][0-9][0-9][0-9]/strand.log; do
            [ -f "$f" ] || continue
            grep -q '^\*\* TEST EXECUTE ' "$f" 2>/dev/null && continue
            log "App shards at the watchdog stop: $(sed -n '1s/^# strand \([^:]*\):.*/\1/p' "$f") had not finished ($f); last test started: $(grep -E 'started\.?$' "$f" 2>/dev/null | tail -n 1 | cut -c1-200)"
        done
    fi
    # The deal, the tail with its reasons, each shard's verdict and every
    # failure with its shard's log: xctest_shards' own lines, into the nightly log.
    grep '^xctest-shards: ' "$NIGHTLY_APP_STREAM_LOG" 2>/dev/null \
        | while IFS= read -r f; do log "$f"; done
    if [ ! -s "$NIGHTLY_TEST_LOG" ]; then
        # No host wrote a line: say what the sharder itself said (a usage
        # error, no .xctestrun, a Python traceback).
        log "App shards: no test host wrote a log; the sharder's last lines:"
        tail -n 5 "$NIGHTLY_APP_STREAM_LOG" 2>/dev/null | while IFS= read -r f; do log "  $f"; done
    fi
    return "$rc"
}

# True up the parsed counts from the shards' result bundles and name what a
# shard did beyond its tests. Reads PASSED FAILED SKIPPED KNOWN_ISSUE_TESTS
# FAILED_NAMES_JSON CRASHED_NAMES_JSON (parse_test_counts, over the shards'
# logs) and rewrites PASSED FAILED SKIPPED FAILED_NAMES_JSON; sets
# APP_SHARD_REASON ("" when every shard ran its whole plan), APP_SHARDS_COMPLETE
# (every shard ran its whole plan and its bundle was read: the coverage union
# is the suite's) and APP_TEST_HOSTS.
#   PASSED, SKIPPED         the bundles' sums, when every bundle was read;
#   KNOWN_ISSUE_TESTS       the logs' count, untouched: a bundle marks fewer
#                           tests (measured 2026-11-21: 18 "Expected Failure"
#                           results where one host's log, and the shards'
#                           logs, both say 23 — a parameterized test that
#                           passed with known issues is plain "Passed" there);
#   FAILED                  the logs' count, plus every bundle failure the logs
#                           neither counted nor listed as crashed (named by its
#                           bundle identifier), and never fewer than the
#                           bundles' own failures less the crashed ones — a
#                           crashed test stays "crashed", as with one host.
#                           Names are matched through nightly_name_token_py,
#                           the one rule parse_crashed_tests uses too;
#   the summary is CHECKED against the run: it must list at least one shard,
#                           as many as it planned and as many as there are
#                           host folders on disk — else shard-summary-mismatch
#                           (a summary that does not account for every host
#                           proves nothing about the ones it leaves out);
#   no summary at all       xctest_shards was stopped or died before its
#                           verdict: the logs' counts stand, reason
#                           shard-no-verdict (never green).
# The reader prints ONE JSON object; a reader that fails is shard-no-verdict.
# Args: summary_json
read_app_shards_summary() {
    local summary="$1" parsed field
    parsed=$(SHARD_SUMMARY="$summary" SHARD_RUN="$(dirname "$summary")/run" \
        SHARD_TIMEOUT="$NIGHTLY_APP_SHARD_TIMEOUT_SECONDS" \
        LOG_PASSED="$PASSED" LOG_FAILED="$FAILED" LOG_SKIPPED="$SKIPPED" \
        LOG_NAMES="$FAILED_NAMES_JSON" LOG_CRASHED="${CRASHED_NAMES_JSON:-[]}" python3 -c "$(nightly_name_token_py)"'
import json, os, re, sys
e = os.environ

def names(key):
    try:
        return [str(x) for x in json.loads(e[key])]
    except Exception:
        return []

passed, failed, skipped = (int(e[k]) for k in ("LOG_PASSED", "LOG_FAILED", "LOG_SKIPPED"))
counted, crashed = names("LOG_NAMES"), names("LOG_CRASHED")
notes, reason, complete, hosts = [], "", False, 0
try:
    with open(e["SHARD_SUMMARY"]) as fh:
        d = json.load(fh)
    if d.get("version") != 1 or not isinstance(d.get("shards"), list):
        raise ValueError("not a version 1 summary")
except Exception as error:
    d = None
    reason = "shard-no-verdict"
    notes.append("no shard summary (%s): xctest_shards was stopped or died before its verdict; counts are the logs" % type(error).__name__)
if d is not None:
    shards = d["shards"]
    try:
        on_disk = len([n for n in os.listdir(e["SHARD_RUN"]) if re.match(r"^\d{4}$", n)])
    except OSError:
        on_disk = 0
    planned = d.get("planned_shards")
    accounted = bool(shards) and len(shards) == on_disk and (planned is None or planned == len(shards))
    by_code = {}
    for s in shards:
        for c in s.get("codes") or []:
            by_code.setdefault(c, []).append(str(s.get("name")))
        if not s.get("green"):
            notes.append("RED %s: %s (log %s)" % (s.get("name"), "; ".join(s.get("problems") or ["a failed test"]), s.get("log")))
    # The most telling first. A dead host is coded died AND short (it always ran
    # fewer tests than declared): died is asked first, or it could never be said.
    if not accounted:
        reason = "shard-summary-mismatch"
        notes.append("the summary lists %d shard(s), planned %s, and the run folder holds %d host folder(s): it does not account for the run"
                     % (len(shards), "?" if planned is None else planned, on_disk))
    elif "timeout" in by_code:
        reason = "shard-timeout:%ss" % e["SHARD_TIMEOUT"]
    elif "died" in by_code or "never-ran" in by_code:
        reason = "shard-died:%d" % len(set(by_code.get("died", []) + by_code.get("never-ran", [])))
    elif "short" in by_code:
        reason = "shard-short:%d" % len(by_code["short"])
    elif "unproven" in by_code:
        reason = "shard-unproven:%d" % len(by_code["unproven"])
    elif int(d.get("undealable_files") or 0):
        reason = "shard-undealable:%d" % int(d["undealable_files"])
    elif d.get("verdict") != "GREEN" and not int(d.get("failed") or 0):
        reason = "shard-red"
    # Whole = THE one predicate for "this run is the suite": the summary accounts
    # for every host, no test file was left undealt (its tests ran in no host),
    # and every shard ran its whole plan (no code at all: short is as partial a
    # profile as a timeout) with its bundle read. Failed tests do not unmake it.
    complete = accounted and not int(d.get("undealable_files") or 0) and all(
        s.get("bundle_read") and not s.get("timed_out") and not (s.get("codes") or []) for s in shards)
    # Hosts that actually ran side by side: the parallel shards (a small run
    # deals fewer than the K asked for; the tail is one more host, alone).
    hosts = len([s for s in shards if not s.get("serial")]) or (1 if shards else 0)
    if d.get("counts_from") == "bundles":
        was = (passed, skipped)
        passed, skipped = int(d["passed"]), int(d["skipped"])
        if was != (passed, skipped):
            notes.append("counts trued up from the result bundles: logs said %d passed / %d skipped, bundles %d / %d"
                         % (was[0], was[1], passed, skipped))
        seen = set(counted) | set(crashed) | {token(n) for n in counted + crashed}
        extra = []
        for f in d.get("failures") or []:
            ident, shown = str(f.get("id") or ""), str(f.get("name") or "")
            dotted = ident.replace("/", ".")
            if {shown, "\"%s\"" % shown, dotted, token(dotted), token(shown), token("\"%s\"" % shown)} & seen:
                continue
            extra.append(dotted or shown)
        extra = sorted(set(extra))
        if extra:
            notes.append("failed in a result bundle with no verdict line in any log: " + ", ".join(extra))
        counted = sorted(set(counted) | set(extra))
        failed = max(failed + len(extra), int(d.get("failed") or 0) - len(crashed))
    else:
        notes.append("counts are the logs (not every result bundle could be read: %s)" % d.get("counts_from"))
print(json.dumps({"reason": reason, "passed": passed, "failed": failed, "skipped": skipped,
                  "failed_names": json.dumps(counted), "complete": "true" if complete else "false",
                  "hosts": hosts, "notes": "\n".join(notes)}))
' 2>/dev/null)
    field() { printf '%s' "$parsed" | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1" 2>/dev/null; }
    if [ -z "$parsed" ] || [ -z "$(field passed)" ]; then
        # The reader itself failed: the logs' counts stand, and the run is not green.
        APP_SHARD_REASON="shard-no-verdict"
        APP_SHARDS_COMPLETE=false
        log "App shards: the summary reader failed; counts are the logs"
        return 0
    fi
    APP_SHARD_REASON=$(field reason)
    PASSED=$(field passed)
    FAILED=$(field failed)
    SKIPPED=$(field skipped)
    FAILED_NAMES_JSON=$(field failed_names)
    APP_SHARDS_COMPLETE=$(field complete)
    # (the hosts the summary says ran at once; without a summary, what the phase was started with)
    case "$(field hosts)" in
        ''|*[!0-9]*|0) ;;
        *) APP_TEST_HOSTS=$(field hosts) ;;
    esac
    field notes | while IFS= read -r parsed; do [ -n "$parsed" ] && log "App shards: $parsed"; done
    return 0
}

# ── Coverage: one ruler, the exact union (2026-11-21) ────────────────
# scripts/xccov_union.py over the run's result bundle(s) — K+1 of them for a
# sharded run, the one for a single host — sets COV_LOGIC to the logic-only
# line coverage of VideoScan.app, or leaves it "null" with a line saying why.
# THE RULER IS DISTINCT LINES: a line is covered when it ran in any bundle; the
# denominator is the build's executable lines; the file filter is the awk's.
# Until now the number was Xcode's report, which adds up each FUNCTION's lines
# (a closure's lines count again in the function around it). That ruler cannot
# be merged across hosts exactly (Xcode's own merge is wrong, see the header),
# so the single host is measured with the union tool too: one definition,
# whatever K is. THE SERIES STEPS ONCE on the switch night — same bundle, same
# commit, 2026-11-21: 72.238% function-summed (189,023/261,667) is 79.017%
# distinct lines (157,494/199,317). A single-host row also carries the old
# ruler's number as coverage_logic_report_pct, so the step can be read off.
# COV_BASIS="lines" marks a number on the new ruler (row: coverage_basis).
# A checkout without the tool keeps the old number, unmarked.
# Args: bundle…
union_coverage() {
    local tool="${VIDEOSCAN_NIGHTLY_COVERAGE_UNION:-$REPO/scripts/xccov_union.py}"
    local out="${NIGHTLY_COVERAGE_JSON:-${NIGHTLY_XCRESULT}.coverage.json}" line pct
    [ -f "$tool" ] || { log "Coverage: no scripts/xccov_union.py in this checkout"; return 2; }
    rm -f "$out"
    line=$(python3 "$tool" --target VideoScan.app --logic --json "$out" \
        --xcrun "${NIGHTLY_XCRUN:-xcrun}" "$@" 2>&1 | tail -n 1)
    pct=$(python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
print("%.3f" % d["pct"] if d.get("ok") is True and isinstance(d.get("pct"), (int, float)) else "")' "$out" 2>/dev/null)
    rm -f "$out"
    if [ -z "$pct" ]; then
        COV_LOGIC="null"
        log "Coverage NOT published: ${line:-xccov_union.py printed nothing}"
        return 1
    fi
    COV_LOGIC="$pct"
    COV_BASIS="lines"
    log "Coverage: $line"
    return 0
}

# The sharded run's number: the union over every shard's bundle — or none.
# Refuses (COV_LOGIC stays "null") when a shard did not run its whole plan.
union_app_shards_coverage() {
    local dir="$NIGHTLY_APP_SHARDS_DIR/run" f
    local -a bundles=()
    COV_LOGIC="null"
    if ! ${APP_SHARDS_COMPLETE:-false}; then
        log "Coverage NOT published: a shard did not run its whole plan or its bundle could not be read (a partial profile is not the suite's coverage)"
        return 1
    fi
    for f in "$dir"/[0-9][0-9][0-9][0-9]/shard.xcresult; do
        [ -d "$f" ] && bundles+=("$f")
    done
    if [ "${#bundles[@]}" -eq 0 ] || [ "${#bundles[@]}" -ne "$(ls -d "$dir"/[0-9][0-9][0-9][0-9] 2>/dev/null | wc -l | tr -d ' ')" ]; then
        log "Coverage NOT published: ${#bundles[@]} result bundle(s) for $(ls -d "$dir"/[0-9][0-9][0-9][0-9] 2>/dev/null | wc -l | tr -d ' ') shard(s) in $dir"
        return 1
    fi
    union_coverage "${bundles[@]}"
}

# A GREEN shard's result bundle is evidence of nothing once its coverage has
# been read; a red shard's stays beside its log. Measured 2026-11-21, Release
# with coverage: up to ~620 MB a bundle, 4-9 GB for 15 hosts and the tail (the
# peak on disk until this runs). Without a readable summary NO shard is known
# green: with `all` every bundle goes (the timeout and zero-test paths, where
# the logs are the evidence), otherwise none. Only paths inside the run folder.
# Args: [all]
prune_green_shard_bundles() {
    SHARD_SUMMARY="$NIGHTLY_APP_SHARDS_DIR/summary.json" SHARD_RUN="$NIGHTLY_APP_SHARDS_DIR/run" \
        SHARD_ALL="${1:-}" python3 -c '
import json, os, re, shutil
run = os.path.realpath(os.environ["SHARD_RUN"])
try:
    with open(os.environ["SHARD_SUMMARY"]) as fh:
        shards = json.load(fh).get("shards")
    green = {"%04d" % i for i, s in enumerate(shards) if s.get("green") is True}
except Exception:
    shards, green = None, set()
try:
    folders = [n for n in os.listdir(run) if re.match(r"^\d{4}$", n)]
except OSError:
    folders = []
for n in folders:
    bundle = os.path.join(run, n, "shard.xcresult")
    if (n in green or (shards is None and os.environ["SHARD_ALL"] == "all")) \
            and os.path.isdir(bundle) and not os.path.islink(bundle):
        shutil.rmtree(bundle, ignore_errors=True)
' 2>/dev/null
    return 0
}

# Build and publish the current parsed test result. COV_LOGIC="null" omits the
# coverage field. Keeping this path callable before any optional post-test work
# is what lets a watchdog timeout durably record partial counts immediately.
make_current_test_result_row() {
    local ts cov_field="" crashed_field="" hosts_field="" strict_field=""
    ts=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    # Additive (2026-12-07, GH #536): whether THIS run pinned strict timing budgets
    # (nightly_pin_timing). Absent unless the decision was made: never a default.
    case "${NIGHTLY_TIMING_STRICT:-}" in
        yes) strict_field=',"timing_strict":true' ;;
        no)  strict_field=',"timing_strict":false' ;;
    esac
    if [ "$COV_LOGIC" != "null" ]; then
        cov_field=",\"coverage_logic_pct\":$COV_LOGIC"
        # Additive (2026-11-21): which ruler the number is on ("lines" = distinct
        # lines, union_coverage; absent = Xcode's function-summed report, as
        # every row before), and on a single-host row the old ruler's number.
        if [ "${COV_BASIS:-}" = "lines" ]; then
            cov_field="$cov_field,\"coverage_basis\":\"lines\""
            case "${COV_LOGIC_REPORT:-null}" in
                null|'') ;;
                *) cov_field="$cov_field,\"coverage_logic_report_pct\":$COV_LOGIC_REPORT" ;;
            esac
        fi
    fi
    # Additive, and present ONLY when tests actually died — a green row keeps
    # the exact shape every existing dashboard consumer already parses.
    if [ "${CRASHED_NAMES_JSON:-[]}" != "[]" ]; then
        crashed_field=",\"crashed_names\":${CRASHED_NAMES_JSON}"
    fi
    # Additive, and present ONLY when the app phase ran as several test hosts
    # (2026-11-21): it is why elapsed_s stepped down; a single-host row keeps
    # its exact shape.
    if ${NIGHTLY_APP_SHARDS_USED:-false}; then
        hosts_field=",\"app_test_hosts\":${APP_TEST_HOSTS:-1}"
    fi
    printf '{"ts":"%s","source":"nightly-local","host":"%s","branch":"%s","commit":"%s","commit_date":"%s","app_version":"1.0","dirty":%s,"passed":%d,"failed":%d,"skipped":%d,"total":%d,"known_issue_tests":%d,"elapsed_s":%.3f,"status":"%s","reason":"%s","nightly_script_v":"%s","configuration":"%s","failed_names":%s%s}' \
        "$ts" "$HOST" "$BRANCH" "$COMMIT" "$COMMIT_DATE" "$DIRTY" \
        "$PASSED" "$FAILED" "$SKIPPED" "$TOTAL" "${KNOWN_ISSUE_TESTS:-0}" \
        "$ELAPSED" "$STATUS" "$REASON" "$NIGHTLY_SCRIPT_VERSION" \
        "${NIGHTLY_CONFIGURATION:-unknown}" \
        "$FAILED_NAMES_JSON" "${cov_field}${crashed_field}${hosts_field}${strict_field}"
}

publish_current_test_result() {
    local row
    row=$(with_person_metrics "$(make_current_test_result_row)")
    publish_row "$row"
    PUBLISH_RC=$?
}

# Timeout publication is deliberately tiny: no xcresult traversal, live person
# evaluator, or other optional work can run before publish_row has returned.
record_timed_out_test_result() {
    COV_LOGIC="null"
    publish_current_test_result
}

# Optional post-test work is kept behind orchestrate_post_test_result so the
# actual timeout branch can be exercised without invoking xccov or the live
# person evaluator. Neither command is part of the durable-row critical path.
#
# Coverage under Release (2026-09-30): -enableCodeCoverage YES instruments the
# optimised build (-profile-generate / -profile-coverage-mapping do not depend
# on ENABLE_TESTABILITY), so xccov still reports "Logic-only coverage". But
# inlining and dead-code elimination move the region counts, so the
# coverage_logic_pct series STEPS on the switch night (last Debug night 9/30:
# 67.078%). Compare Release nights with Release nights.
collect_optional_post_test_metrics() {
    COV_LOGIC="null"
    # On demand: the verdict only. Coverage, the person evaluator and the
    # Hallie lanes are the scheduled run's.
    [ "${NIGHTLY_ON_DEMAND:-0}" = 1 ] && return 0
    COV_BASIS=""
    COV_LOGIC_REPORT="null"
    # Sharded: the exact union over the K hosts' bundles, or no number. (There
    # is no /tmp/nightly-results.xcresult then: the block below does not run.)
    # Green bundles go only once the union has READ them: a refused union keeps
    # every bundle — they are the evidence of why (the next run's start, or a
    # green run's cleanup, removes the folder).
    if ${NIGHTLY_APP_SHARDS_USED:-false}; then
        if union_app_shards_coverage; then
            prune_green_shard_bundles
        else
            NIGHTLY_APP_SHARDS_KEEP_BUNDLES=true
            log "Coverage: the shards' result bundles are kept for a look: $NIGHTLY_APP_SHARDS_DIR/run/*/shard.xcresult"
        fi
    fi
    if [ -d /tmp/nightly-results.xcresult ]; then
        log "xcresult exists, extracting coverage..."
        xcrun xccov view --report --only-targets /tmp/nightly-results.xcresult 2>&1 \
            | head -5 | while read -r line; do log "  xccov: $line"; done
        LOGIC_NUMS=$(xcrun xccov view --report --files-for-target VideoScan.app \
            /tmp/nightly-results.xcresult 2>/dev/null \
            | awk '
                NF < 3 { next }
                $0 ~ /^--/ { next }
                $0 ~ /^ID/ { next }
                $2 ~ /(View|Window|Sheet|Dashboard|App|Bar|Row|SplitView)\.swift$/ { next }
                {
                    if (match($5, /\([0-9]+\/[0-9]+\)/)) {
                        frag = substr($5, RSTART+1, RLENGTH-2)
                        split(frag, a, "/")
                        if (a[1] != "" && a[2] != "") {
                            cov += a[1]
                            tot += a[2]
                        }
                    }
                }
                END {
                    if (tot > 0) printf "%.3f", (cov/tot)*100
                    else         printf "null"
                }')
        COV_LOGIC="${LOGIC_NUMS:-null}"
        # One ruler whatever K is (union_coverage): the single host's bundle is
        # measured in distinct lines too, and the report's number above rides
        # along as coverage_logic_report_pct. A refusal publishes no number
        # (never the other ruler's under this name); only a checkout without
        # the tool keeps the report's.
        COV_LOGIC_REPORT="$COV_LOGIC"
        union_coverage /tmp/nightly-results.xcresult
        case $? in
            0) log "Logic-only coverage, Xcode's function-summed report (the ruler before 2026-11-21): ${COV_LOGIC_REPORT}%" ;;
            2) COV_LOGIC="$COV_LOGIC_REPORT"; COV_LOGIC_REPORT="null" ;;
        esac
    fi
    log "Logic-only coverage: ${COV_LOGIC}%"

    # The one derived path (NIGHTLY_APP_BINARY, set beside NIGHTLY_DD) feeds
    # the person evaluator and the Hallie replay, whose row field
    # hallie_replay_binary therefore shows Build/Products/$NIGHTLY_CONFIGURATION.
    PERSON_EVAL_APP="$NIGHTLY_APP_BINARY"
    log "App binary ($NIGHTLY_CONFIGURATION): $PERSON_EVAL_APP"
    refresh_person_metrics "$PERSON_EVAL_APP"
    refresh_hallie_replay "$PERSON_EVAL_APP"
    refresh_hallie_voice
}

# Hallie's VOICE (Rick 2026-09-29: "what is the point of a regression test if
# we don't run it automatically"). After the macOS 27 / Xcode 27 upgrade she
# silently fell back to Apple speech. The lane renders the reference sentence
# with the installed Kokoro engine, compares its signature with the stored
# recording, and counts app fallbacks logged since the last night; anything
# wrong writes a red alert record (~/Library/Logs/VideoScan/hallie-voice/latest.json)
# that the session morning hook prints. Adds hallie_voice_* fields only.
refresh_hallie_voice() {
    local out="/tmp/nightly-hallie-voice.json"
    rm -f "$out"
    run_with_process_group_watchdog 600 "$NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS" \
        "$LOGFILE.hallie-voice" \
        "$REPO/venv/bin/python" "$REPO/scripts/nightly_hallie_voice.py" --out "$out"
    if [ -s "$out" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$out" 2>/dev/null; then
        HALLIE_VOICE_JSON=$(cat "$out")
    else
        HALLIE_VOICE_JSON='{"hallie_voice_status":"incomplete","hallie_voice_reason":"no-artifact"}'
    fi
    log "Hallie voice: $(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("hallie_voice_status"), d.get("hallie_voice_similarity", ""), "fallbacks", d.get("hallie_voice_fallbacks", "?"))' "$HALLIE_VOICE_JSON")"
    return 0
}

# Replay Rick's recorded Hallie questions through the freshly built app and
# the model host, and carry the verdict in the row. Rick, 2026-09-07: "I
# thought we had an automated hallie testbed to identify and prevent
# regressions?" — the recorder and the harness existed; nothing ran them.
# Advisory to the TEST verdict by construction (with_person_metrics strips
# status/reason/counts from the merged lane), but conspicuous on its own:
# hallie_replay_status is ok | failed | incomplete | not-run, and the strict
# lane's pass/fail/incomplete counts are separate from the advisory corpus.
# Budget-bounded and watchdog-wrapped so a hung model host cannot hold the
# row past the 04:30 reviewer; an overrun is INCOMPLETE with its completed
# count, never a small subset presented as the whole (codex #1189).
refresh_hallie_replay() {
    local app="$1"
    local out="/tmp/nightly-hallie-replay.json"
    local budget="${NIGHTLY_HALLIE_BUDGET_SECONDS:-3600}"
    if [ ! -x "$app" ]; then
        log "Hallie replay skipped: no app binary at $app"
        HALLIE_REPLAY_JSON='{"hallie_replay_status":"not-run","hallie_replay_reason":"no-app-binary","hallie_strict_status":"not-run","hallie_advisory_status":"not-run"}'
        return 0
    fi
    rm -f "$out"
    # HOST AND MODEL ARE THE REPLAY SCRIPT'S TO DEFAULT (2026-09-12): the M4's
    # own ollama at 127.0.0.1 and the app's selected brain (Rick's ruling,
    # codex #1359 — Hallie tests run on the M4). This function used to pin
    # ricksm5 here, and the night of 09/11->12 found the M5 asleep at 02:xx
    # and published nothing. Only an explicit override is passed through:
    # VIDEOSCAN_HALLIE_REPLAY_HOST / _MODEL (the replay script's names) or
    # the older NIGHTLY_HALLIE_HOST / _MODEL, for a manual run against the M5.
    local host="${VIDEOSCAN_HALLIE_REPLAY_HOST:-${NIGHTLY_HALLIE_HOST:-}}"
    local model="${VIDEOSCAN_HALLIE_REPLAY_MODEL:-${NIGHTLY_HALLIE_MODEL:-}}"
    log "Hallie replay: strict manifest + advisory corpus, budget ${budget}s, host ${host:-http://127.0.0.1:11434 (the M4 local ollama, replay default)}, model ${model:-the selected app brain (replay default)}"
    run_with_process_group_watchdog         $((budget + 180)) "$NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS"         "$LOGFILE.hallie-replay"         "$REPO/scripts/nightly_hallie_replay.sh"             --out "$out" --bin "$app"             ${host:+--host "$host"}             ${model:+--model "$model"}             --budget-seconds "$budget"
    local rc=$?
    if [ -s "$out" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$out" 2>/dev/null; then
        HALLIE_REPLAY_JSON=$(cat "$out")
        log "Hallie replay: $(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("hallie_replay_status"), "strict", d.get("hallie_strict_pass"), "/", d.get("hallie_strict_expected"), "advisory", d.get("hallie_advisory_pass"), "/", d.get("hallie_advisory_expected"))' "$out") (rc=$rc)"
    else
        # A launch failure before any artifact is INCOMPLETE, never green and
        # never absent (codex #1191).
        log "Hallie replay produced no readable artifact (rc=$rc); recording incomplete"
        HALLIE_REPLAY_JSON="{\"hallie_replay_status\":\"incomplete\",\"hallie_replay_reason\":\"no-artifact-rc-$rc\",\"hallie_strict_status\":\"incomplete\",\"hallie_advisory_status\":\"not-run\"}"
    fi
    return 0
}

# Return 124 after recording a timeout row, 2 for the existing zero-test path,
# or 0 after normal optional metrics. Timeout is checked first by construction.
orchestrate_post_test_result() {
    local timed_out="$1"
    local total="$2"
    if $timed_out; then
        log "FATAL: test watchdog expired; recording partial counts before optional metrics"
        record_timed_out_test_result
        return 124
    fi
    if [ "$total" -eq 0 ]; then
        return 2
    fi
    collect_optional_post_test_metrics
    return 0
}

# ── Test-output parsers (used by the Core lane and the app lane) ─────
# Swift Testing + XCTest markers. Extracted into a function so
# scripts/test_nightly_failure_modes.sh can source and fixture-test it.
#
# 2026-06-14 (still applies): never use `grep -cE ... || echo 0` — when
# grep matched nothing it emitted "0" AND returned 1, the `|| echo 0`
# also fired, and "0\n0" crashed the $(( )) arithmetic BEFORE a row was
# published (dashboard stuck for 5 days from 2026-06-09). grep -c always
# emits exactly one integer, even on empty input, so no fallback needed.
#
# 2026-07-09 (r1): count only REAL per-test terminal lines.
#   FAILED  old pattern matched 3 lines per Swift Testing failure:
#           the issue line   "✘ Test x() recorded an issue …: Expectation failed: …"
#           the test line    "✘ Test x() failed after 1.786 seconds with 1 issue."
#           the run summary  "✘ Test run with 2472 tests … failed after …"
#           → one failure published failed:3. Now: only " failed after "
#           per-test lines, excluding the "Test run with" summary.
#   PASSED  same +1 from "✔ Test run with … passed after …" on green runs.
#   SKIPPED the old '^◇ Test .*skipped' matched STARTED lines whose
#           display names contain the word "skipped" (9 such tests) and
#           missed the actual skip lines, which use "➜ Test … skipped:"
#           (with leading zero-width indent chars — hence no ^ anchor).
# Patterns are deliberately unanchored on the symbol markers: swift-testing
# indents nested lines with U+200B zero-width spaces, so ^-anchored ✔/➜
# patterns silently miss some per-test lines.
#
# 2026-07-09 (r2) hardenings:
#   * Issue lines are excluded by their own shape (' recorded an issue ')
#     — an expectation MESSAGE containing " failed after " (near-miss in
#     the wild: MediaFileOperationsTests.swift:556 asserts a job reached
#     .failed after the stall watchdog) must not double-count a failure
#     or inject message text into failed_names.
#   * The run-summary exclusion is pinned to the summary's real shape
#     ('Test run with <N> test…') so a test whose display name merely
#     contains the words "Test run with" still counts.
#
# 2026-10-02 (GH #208): a Swift Testing test that passed with known issues
# prints "━ Test x() passed after N seconds with K known issue(s)." — no ✔,
# so it used to vanish from PASSED and from the total. It now counts as
# PASSED, and KNOWN_ISSUE_TESTS (row field known_issue_tests) says how many
# of those passes carried a known issue. The "━ Suite …" and "━ Test run
# with …" summaries are excluded like their ✔ counterparts.
parse_test_counts() {
    local out="$1"
    local plain_passed
    plain_passed=$(grep -E '(✔ Test .* passed after |^Test Case .* passed)' "$out" 2>/dev/null \
        | grep -v ' recorded an issue ' \
        | grep -Ecv 'Test run with [0-9]+ test')
    KNOWN_ISSUE_TESTS=$(grep -E '━ Test .* passed after .* known issues?\.?$' "$out" 2>/dev/null \
        | grep -v ' recorded a known issue ' \
        | grep -Ecv 'Test run with [0-9]+ test')
    PASSED=$(( ${plain_passed:-0} + ${KNOWN_ISSUE_TESTS:-0} ))
    FAILED=$(grep -E '(✘ Test .* failed after |^Test Case .* failed)' "$out" 2>/dev/null \
        | grep -v ' recorded an issue ' \
        | grep -Ecv 'Test run with [0-9]+ test')
    SKIPPED=$(grep -E '(➜ Test .* skipped|^Test Case .* skipped)' "$out" 2>/dev/null \
        | grep -v ' recorded an issue ' \
        | grep -Ecv 'Test run with [0-9]+ test')
    PASSED=${PASSED:-0}
    FAILED=${FAILED:-0}
    SKIPPED=${SKIPPED:-0}
    KNOWN_ISSUE_TESTS=${KNOWN_ISSUE_TESTS:-0}
    # failed_names: JSON array of failing test names ([] on green runs).
    # python3 does the JSON escaping; on any hiccup fall back to [] so the
    # published row stays valid JSON.
    FAILED_NAMES_JSON=$(grep -E '(✘ Test .* failed after |^Test Case .* failed)' "$out" 2>/dev/null \
        | grep -v ' recorded an issue ' \
        | grep -Ev 'Test run with [0-9]+ test' \
        | sed -E -e 's/.*✘ Test (.+) failed after .*/\1/' \
                 -e "s/^Test Case '(.+)' failed.*/\1/" \
        | sort -u \
        | python3 -c 'import json,sys; print(json.dumps([l.rstrip("\n") for l in sys.stdin if l.strip()]))' \
        2>/dev/null)
    FAILED_NAMES_JSON=${FAILED_NAMES_JSON:-[]}
    parse_crashed_tests "$out"
}

# THE one rule for "are these two the same test" across the shapes a name comes
# in: a Swift Testing log line (`method()`, `"display name"`, and for a
# parameterized test `parse(_:) with 20 test cases`), an XCTest log line
# (`-[Suite method]`), xcodebuild's "Failing tests:" block (`Suite.method()`)
# and a result bundle's identifier (`Suite/method()`, given here with dots).
# Python source defining token(name); prepended to the two readers that match
# names — parse_crashed_tests (the log's own block) and read_app_shards_summary
# (the bundles) — so they cannot disagree. Review 2026-11-21 (R1): the bundle
# reader had no " with N test cases" rule (scripts/run_tests.py has had it since
# its LineParser), and one failed parameterized test was published as two.
nightly_name_token_py() {
    cat <<'NAME_TOKEN_PY'
import re

def token(name):
    """A test name down to its bare method token, whatever shape it came in."""
    n = re.sub(r" with \d+ test cases?$", "", name.strip()).rstrip(".")
    if n.startswith("-[") or n.startswith("+["):
        n = n[2:].rstrip("]").split()[-1]        # -[Suite method] -> method
    elif "." in n and not n.startswith("\""):
        n = n.rsplit(".", 1)[-1]                  # Suite.method() -> method()
    return n.rstrip("()")
NAME_TOKEN_PY
}

# Tests that DIED rather than failed. A trap takes the host down before any
# per-test terminal line is printed, so the only place these names ever appear
# is xcodebuild's own trailing block:
#
#     Failing tests:
#     	HallieAppositionVitalsTests.theAsideSpeaksTheCorrectedYear()
#
#     ** TEST EXECUTE FAILED **
#
# That block also lists ordinary failures, which parse_test_counts has already
# counted — double-counting them would inflate the row. Entries are matched
# against the counted names by their bare method token, because the block is
# suite-qualified ("Suite.method()") while a Swift Testing failure line is not
# ("method()"). Sets CRASHED and CRASHED_NAMES_JSON; both are empty on a run
# where every failure announced itself normally.
#
# GH #420: a Swift Testing test with a display name fails as `✘ Test "NARROW:
# …" failed`, but the block lists it as `Suite.method()`; no token rule links
# the two, and the log never prints the method of a display-named test. Each
# display-named failure accounts for exactly one block entry the tokens leave
# unmatched, so that many unmatched entries are ordinary failures, not crashes.
# Which ones: first an entry whose suite printed `✘ Suite <Suite> failed` (a
# suite whose host died never prints its verdict), then one not named by a
# "Restarting after unexpected exit … in <entry>" line; the rest are crashes.
# When the pairing is short (display names collapsed by sort -u), the excess
# stays a crash: a false crash is noise, a hidden one is not allowed.
parse_crashed_tests() {
    local out="$1"
    local parsed
    parsed=$(NIGHTLY_LOG="$out" COUNTED_NAMES="$FAILED_NAMES_JSON" python3 -c "$(nightly_name_token_py)"'
import json, os, sys

try:
    counted_names = [str(n) for n in json.loads(os.environ["COUNTED_NAMES"])]
except Exception:
    counted_names = []
counted = {token(n) for n in counted_names}
displayed = sum(1 for n in counted_names if n.strip().startswith("\""))

crashed, in_block = [], False
failed_suites, restarted = set(), set()
try:
    with open(os.environ["NIGHTLY_LOG"], errors="replace") as fh:
        for line in fh:
            stripped = line.strip()
            m = re.match(r"✘ Suite ([A-Za-z_][\w.]*) failed after ", stripped)
            if m:
                failed_suites.add(m.group(1).rsplit(".", 1)[-1])
            m = re.match(r"Restarting after unexpected exit, crash, or test timeout in (\S+?);", stripped)
            if m:
                restarted.add(token(m.group(1)))
            if stripped == "Failing tests:":
                in_block = True
                continue
            if not in_block:
                continue
            # The block ends at the first line that is not an indented entry.
            if not stripped or not line[:1].isspace() or stripped.startswith("**"):
                in_block = False
                continue
            if token(stripped) not in counted:
                crashed.append(stripped)
except OSError:
    pass

def suite_of(entry):
    parts = re.sub(r"\(.*$", "", entry).split(".")
    return parts[-2] if len(parts) >= 2 else ""

entries = sorted(set(crashed))
if displayed:
    ranked = sorted(entries, key=lambda x: (suite_of(x) not in failed_suites, token(x) in restarted))
    explained = set(ranked[:displayed])
    entries = [x for x in entries if x not in explained]
names = entries
print(len(names))
print(json.dumps(names))
' 2>/dev/null)
    CRASHED=$(printf '%s\n' "$parsed" | sed -n '1p')
    CRASHED_NAMES_JSON=$(printf '%s\n' "$parsed" | sed -n '2p')
    case "$CRASHED" in
        ''|*[!0-9]*) CRASHED=0; CRASHED_NAMES_JSON='[]' ;;
    esac
    CRASHED_NAMES_JSON=${CRASHED_NAMES_JSON:-[]}
}


log "=== Nightly local test run starting (script v$NIGHTLY_SCRIPT_VERSION) ==="
log "Host: $(scutil --get ComputerName 2>/dev/null || hostname -s)"
log "Timing budgets: $NIGHTLY_TIMING_WHY"

# ── Pre-conditions ──────────────────────────────────────────────────
cd "$REPO" || { log "FATAL: cannot cd to $REPO"; exit 1; }

# ── Host detection (used by every published row) ────────────────────
HOSTNAME=$(scutil --get ComputerName 2>/dev/null || hostname -s)
case "$HOSTNAME" in
    *[Ss]tudio*) HOST="Mac Studio (local)" ;;
    *[Bb]ook*[Pp]ro*) HOST="MacBook Pro (local)" ;;
    *) HOST="$HOSTNAME" ;;
esac

# ── Row publisher with backlog queue ────────────────────────────────
# Append one or more JSONL rows to metrics/testdriver.jsonl on the orphan
# `metrics` branch via a worktree, then push. Safe to call from any exit
# gate. Single argument is the fully-formed JSON object to publish NOW;
# any rows previously queued in PENDING_QUEUE are drained first.
#
# Return: 0 if everything (queued backlog + new row) landed on origin,
#         1 if push failed and the new row was durably appended to
#           PENDING_QUEUE for the next run to retry,
#         2 if neither remote publication nor the local queue append worked.
publish_row() {
    local new_row="$1"
    if [ "${NIGHTLY_ON_DEMAND:-0}" = 1 ]; then
        # On demand (scripts/m4_run.sh suite): the row is this run's verdict
        # file, never a metrics row — no worktree, no commit, no push, no queue.
        log "On-demand row (not published): $new_row"
        printf '%s\n' "$new_row" > "$NIGHTLY_ON_DEMAND_OUT/suite-row.json" || return 2
        return 0
    fi
    log "Publishing row: $new_row"

    # Always fetch with prune so stale ref state can't block worktree-add.
    git fetch origin metrics --prune --quiet 2>/dev/null || true

    # ── Establish a healthy metrics worktree ────────────────────────
    # Three cases:
    #   (a) worktree exists, on branch `metrics` → fast-forward.
    #   (b) worktree exists, on some other branch / corrupted → nuke + recreate.
    #   (c) worktree doesn't exist → create.
    local wt_ok=false
    if [ -d "$METRICS_WT/.git" ] || [ -f "$METRICS_WT/.git" ]; then
        local current_br
        current_br=$(git -C "$METRICS_WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")
        if [ "$current_br" = "metrics" ]; then
            if git -C "$METRICS_WT" reset --hard origin/metrics --quiet 2>/dev/null; then
                wt_ok=true
            else
                log "  worktree exists but reset to origin/metrics failed — rebuilding"
            fi
        else
            log "  worktree on unexpected branch '$current_br' — rebuilding"
        fi
    fi

    if ! $wt_ok; then
        git worktree remove --force "$METRICS_WT" 2>/dev/null || true
        rm -rf "$METRICS_WT"
        git worktree prune
        if git worktree add "$METRICS_WT" metrics 2>/dev/null \
            || git worktree add "$METRICS_WT" origin/metrics 2>/dev/null; then
            # If we attached to origin/metrics in detached HEAD, switch
            # to the branch so commit/push work.
            git -C "$METRICS_WT" checkout -B metrics origin/metrics --quiet 2>/dev/null || true
            wt_ok=true
        else
            log "ERROR: cannot create metrics worktree even after prune"
            if queue_pending "$new_row"; then
                return 1
            fi
            return 2
        fi
    fi

    mkdir -p "$METRICS_WT/metrics"

    # ── Drain pending backlog FIRST, then append new row ────────────
    # Backlog rows go in chronological order (they were appended in the
    # order they were generated). Drain in a single commit so the diff
    # is reviewable and the push is one round-trip.
    local appended_count=0
    if [ -s "$PENDING_QUEUE" ]; then
        log "  draining $(wc -l < "$PENDING_QUEUE" | tr -d ' ') queued rows from $PENDING_QUEUE"
        while IFS= read -r queued_row; do
            [ -z "$queued_row" ] && continue
            echo "$queued_row" >> "$METRICS_WT/metrics/testdriver.jsonl"
            appended_count=$((appended_count + 1))
        done < "$PENDING_QUEUE"
    fi
    echo "$new_row" >> "$METRICS_WT/metrics/testdriver.jsonl"
    appended_count=$((appended_count + 1))

    git -C "$METRICS_WT" add metrics/testdriver.jsonl
    local commit_msg
    commit_msg=$(printf %s "$new_row" | python3 -c \
        'import json,sys
try:
    d=json.load(sys.stdin)
    print(f"testdriver: nightly on {d.get(\"host\",\"?\")} — {d.get(\"status\",\"?\")} {d.get(\"reason\",\"\")}".strip())
except Exception:
    print("testdriver: nightly row")' 2>/dev/null || echo "testdriver: nightly row")
    if [ "$appended_count" -gt 1 ]; then
        commit_msg="$commit_msg (+ $((appended_count - 1)) backlogged)"
    fi

    if ! git -C "$METRICS_WT" \
        -c user.email="nightly@videoscan" -c user.name="Nightly Tests" \
        commit -m "$commit_msg" --quiet 2>/dev/null; then
        # No commit, nothing to push: a push now would "succeed" as a no-op, the
        # queue would be cleared below and the rows would be gone at the next
        # reset (Codex #276 F2). Queue the new row; the queued ones stay queued.
        log "ERROR: could not commit the row(s) in the metrics worktree — not pushing"
        git -C "$METRICS_WT" reset --hard origin/metrics --quiet 2>/dev/null || true
        if queue_pending "$new_row"; then
            return 1
        fi
        return 2
    fi

    # ── Push with retry-on-conflict ─────────────────────────────────
    # Up to PUSH_MAX_ATTEMPTS tries. Between attempts, pull --rebase to
    # pick up any other publisher's rows (e.g. an M1 ad-hoc run, the
    # static-analysis nightly, or the metrics collector). The `metrics`
    # branch is high-contention, so we also sleep with jittered backoff
    # between attempts — without it all retries fire within a few seconds
    # and a busy window guarantees exhaustion (see 2026-06-22 nightly).
    local push_max_attempts=6
    local push_attempt=1
    local pushed=false
    while [ $push_attempt -le $push_max_attempts ]; do
        if git -C "$METRICS_WT" push origin metrics --quiet 2>/dev/null; then
            pushed=true
            break
        fi
        # Jittered backoff: base 2s * attempt + 0–3s random jitter, so
        # concurrent publishers desynchronize instead of colliding again.
        local backoff=$(( push_attempt * 2 + (RANDOM % 4) ))
        log "  push attempt $push_attempt/$push_max_attempts failed — backing off ${backoff}s, rebasing and retrying"
        sleep "$backoff"
        git -C "$METRICS_WT" fetch origin metrics --quiet 2>/dev/null || true
        if ! git -C "$METRICS_WT" pull --rebase origin metrics --quiet 2>/dev/null; then
            # Rebase failed (conflict on jsonl — both sides appended).
            # Resolve by accepting both: re-add our row to the rebased tip.
            log "  rebase conflict — reconciling by concatenation"
            git -C "$METRICS_WT" rebase --abort 2>/dev/null || true
            git -C "$METRICS_WT" reset --hard origin/metrics --quiet
            # Replay the rows we wanted to append.
            if [ -s "$PENDING_QUEUE" ]; then
                while IFS= read -r queued_row; do
                    [ -z "$queued_row" ] && continue
                    echo "$queued_row" >> "$METRICS_WT/metrics/testdriver.jsonl"
                done < "$PENDING_QUEUE"
            fi
            echo "$new_row" >> "$METRICS_WT/metrics/testdriver.jsonl"
            git -C "$METRICS_WT" add metrics/testdriver.jsonl
            git -C "$METRICS_WT" \
                -c user.email="nightly@videoscan" -c user.name="Nightly Tests" \
                commit -m "$commit_msg" --quiet 2>/dev/null
        fi
        push_attempt=$((push_attempt + 1))
    done

    if $pushed; then
        # Backlog landed — clear the queue.
        : > "$PENDING_QUEUE"
        log "Published successfully ($appended_count row(s))."
        return 0
    else
        log "ERROR: push to metrics branch failed after $((push_attempt - 1)) attempts"
        if queue_pending "$new_row"; then
            return 1
        fi
        return 2
    fi
}

# Append a row to the local pending-rows queue. The next successful
# publish_row call will drain it.
queue_pending() {
    local row="$1"
    if ! printf '%s\n' "$row" >> "$PENDING_QUEUE"; then
        log "ERROR: could not append nightly result row to $PENDING_QUEUE"
        return 1
    fi
    log "  queued row to $PENDING_QUEUE (size now $(wc -l < "$PENDING_QUEUE" | tr -d ' ') rows)"
    return 0
}

# Build a status/skipped/failed row when we don't have real test results.
# Args: status reason [dirty] [commit] [commit_date] [branch]
make_status_row() {
    local status="$1"
    local reason="$2"
    local dirty="${3:-false}"
    local commit="${4:-unknown}"
    local commit_date="${5:-unknown}"
    local branch="${6:-main}"
    local ts strict_field=""
    ts=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
    # Additive (2026-12-07, GH #536): as in make_current_test_result_row.
    case "${NIGHTLY_TIMING_STRICT:-}" in
        yes) strict_field=',"timing_strict":true' ;;
        no)  strict_field=',"timing_strict":false' ;;
    esac
    printf '{"ts":"%s","source":"nightly-local","host":"%s","branch":"%s","commit":"%s","commit_date":"%s","app_version":"1.0","dirty":%s,"passed":0,"failed":0,"skipped":0,"total":0,"elapsed_s":0,"status":"%s","reason":"%s","nightly_script_v":"%s","configuration":"%s"%s}' \
        "$ts" "$HOST" "$branch" "$commit" "$commit_date" "$dirty" "$status" "$reason" "$NIGHTLY_SCRIPT_VERSION" \
        "${NIGHTLY_CONFIGURATION:-unknown}" "$strict_field"
}

# ── Branch + dirty-tree handling (NEW POLICY 2026-06-14) ────────────
# Old policy: skip if off-main OR if dirty-tree-with-non-cosmetic-changes.
# New policy: ALWAYS run. The row's `branch` and `dirty` fields carry
# the truth; the dashboard can highlight non-main / dirty rows in a
# muted color. Never silently skip.
BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")
log "Current branch: $BRANCH"

DIRTY=false
if ! git diff --quiet || ! git diff --cached --quiet; then
    DIRTY=true
    log "Working tree is dirty — running anyway, will tag dirty=true"
    git diff --name-only | head -20 | sed 's/^/  M /'
    git diff --cached --name-only | head -20 | sed 's/^/  S /'
fi

# Sync with origin/main. We don't gate on being IN sync, just attempt
# to fast-forward when we're behind and on main. Ahead-of-origin is
# fine — the SHA in the row makes it traceable.
# On demand: the caller chose the commit; nothing is fetched or pulled.
[ "$NIGHTLY_ON_DEMAND" = 1 ] || git fetch origin main --quiet
if [ "$BRANCH" = "main" ] && [ "$NIGHTLY_ON_DEMAND" != 1 ]; then
    BEHIND=$(git rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
    if [ "$BEHIND" -gt 0 ] && ! $DIRTY; then
        log "Pulling $BEHIND commits from origin/main..."
        git pull --ff-only origin main --quiet || log "  ff-pull failed (not fatal)"
    fi
    AHEAD=$(git rev-list --count origin/main..HEAD 2>/dev/null || echo 0)
    if [ "$AHEAD" -gt 0 ]; then
        log "Note: local is $AHEAD commits ahead of origin/main (running anyway)"
    fi
fi

COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
COMMIT_DATE=$(git log -1 --format=%cd --date=short 2>/dev/null || echo "unknown")
log "Commit: $COMMIT ($COMMIT_DATE)"

# ── The page summary follows every run (2026-11-10) ──────────────────
# See the 2026-11-10 note at the top. Best effort: it never changes this
# run's verdict or exit code (an EXIT trap's return value is not the exit code).
rebuild_page_summary() {
    local tool="$REPO/tools/publish_metrics.py" out
    [ "${VIDEOSCAN_NIGHTLY_SUMMARY:-1}" = 0 ] && return 0
    [ "${NIGHTLY_ON_DEMAND:-0}" = 1 ] && return 0      # an on-demand run never changes the page
    if [ ! -f "$tool" ]; then log "Page summary: skipped ($tool not found)"; return 0; fi
    out="$(python3 "$tool" --summary-only 2>&1 | tail -1)"
    log "Page summary: ${out:-no output}"
}
trap rebuild_page_summary EXIT

# Establish the pre-build readiness state. This guarantees even a build
# failure publishes the desired red 0 when no quality benchmark is configured.
[ "$NIGHTLY_ON_DEMAND" = 1 ] || refresh_person_metrics

# ── Machine preflight (GH #360 item 5): before any build ─────────────
check_machine_setup
if [ -n "$MACHINE_SETUP_REASON" ]; then
    log "FATAL: this Mac is not set up to host the tests ($MACHINE_SETUP_REASON) — publishing a machine row, not a test result"
    publish_row "$(with_person_metrics "$(make_status_row failed "$MACHINE_SETUP_REASON" "$DIRTY" "$COMMIT" "$COMMIT_DATE" "$BRANCH")")"
    PUBLISH_RC=$?
    exit 1
fi

# ── VideoScanCore package tests (before the app build; see the lane note) ──
run_core_package_tests "$REPO/VideoScan/VideoScanCore" \
    "$NIGHTLY_CORE_SCRATCH"

# ── Model lane: required weights + real-model audio smoke (2026-11-05) ──
# On demand: app + Core only. The lane is recorded as not-run in the row and
# stays out of the verdict (it needs this Mac's venv and weights, not the commit).
if [ "$NIGHTLY_ON_DEMAND" = 1 ]; then
    MODEL_SMOKE_REASON="on-demand"
    MODEL_SMOKE_JSON='{"model_smoke_status":"not-run","model_smoke_reason":"on-demand"}'
else
run_model_smoke_lane "$REPO"
fi

# ── Build ───────────────────────────────────────────────────────────
# DerivedData lives under ~/Library/Caches, NOT /tmp. macOS garbage-collects
# /tmp and can leave a half-populated explicit-modules cache, which surfaces
# as `module file '…Foundation….pcm' not found` and fails the build with rc=65
# (nightly false failure 2026-06-23). A stable cache dir avoids that, and a
# clean-and-retry-once guards against any residual module-cache corruption.
# NIGHTLY_DD is set at the top (the scheduled cache, or the on-demand one).
# Every product path derives from NIGHTLY_CONFIGURATION here, in one place.
NIGHTLY_PRODUCTS_DIR="$NIGHTLY_DD/Build/Products/$NIGHTLY_CONFIGURATION"
NIGHTLY_APP_BINARY="$NIGHTLY_PRODUCTS_DIR/VideoScan.app/Contents/MacOS/VideoScan"
# A configuration switch (Debug -> Release, 2026-09-30) leaves the cache full of
# the other configuration's objects, which the new one cannot reuse: wipe once
# and build clean rather than carry gigabytes of dead Debug products and a
# stale Debug binary beside the live one. After the first Release night the
# Release products exist and this never fires again.
if [ -d "$NIGHTLY_DD/Build/Products" ] && [ ! -d "$NIGHTLY_PRODUCTS_DIR" ]; then
    log "DerivedData has no $NIGHTLY_CONFIGURATION products (configuration changed) — wiping $NIGHTLY_DD for a clean $NIGHTLY_CONFIGURATION build"
    rm -rf "$NIGHTLY_DD"
fi

# Same shape as the gauntlet build (scripts/gauntlet/Runner.swift, 2026-09-27):
# Release + ENABLE_TESTABILITY=YES (so @testable imports resolve in an
# optimised build) + arm64, with coverage on top for the dashboard.
run_nightly_build() {
    local build_log="$NIGHTLY_BUILD_LOG"
    run_with_process_group_watchdog \
        "$NIGHTLY_BUILD_TIMEOUT_SECONDS" \
        "$NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS" \
        "$build_log" \
        xcodebuild build-for-testing \
        -project VideoScan/VideoScan.xcodeproj \
        -scheme VideoScan \
        -configuration "$NIGHTLY_CONFIGURATION" \
        -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$NIGHTLY_DD" \
        -enableCodeCoverage YES \
        ENABLE_TESTABILITY=YES \
        CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGN_ENTITLEMENTS= \
        -quiet
    local rc=$?
    tail -10 "$build_log" 2>/dev/null || true
    return "$rc"
}

log "Building ($NIGHTLY_CONFIGURATION, ENABLE_TESTABILITY=YES, arm64, coverage on)..."
BUILD_START=$(date +%s)
run_nightly_build
BUILD_RC=$?
BUILD_TIMED_OUT=$NIGHTLY_WATCHDOG_DID_TIMEOUT
if $BUILD_TIMED_OUT; then
    log "FATAL: build timed out after ${NIGHTLY_BUILD_TIMEOUT_SECONDS}s"
    publish_row "$(with_person_metrics "$(make_status_row failed "$(nightly_timeout_reason build "$NIGHTLY_BUILD_TIMEOUT_SECONDS")" "$DIRTY" "$COMMIT" "$COMMIT_DATE" "$BRANCH")")"
    PUBLISH_RC=$?
    exit 1
elif [ "$BUILD_RC" -ne 0 ]; then
    log "Build failed (rc=$BUILD_RC) — wiping DerivedData and retrying once (stale-module-cache guard)"
    rm -rf "$NIGHTLY_DD"
    run_nightly_build
    BUILD_RC=$?
    BUILD_TIMED_OUT=$NIGHTLY_WATCHDOG_DID_TIMEOUT
fi

if $BUILD_TIMED_OUT; then
    log "FATAL: clean-retry build timed out after ${NIGHTLY_BUILD_TIMEOUT_SECONDS}s"
    publish_row "$(with_person_metrics "$(make_status_row failed "$(nightly_timeout_reason build "$NIGHTLY_BUILD_TIMEOUT_SECONDS")" "$DIRTY" "$COMMIT" "$COMMIT_DATE" "$BRANCH")")"
    PUBLISH_RC=$?
    exit 1
elif [ "$BUILD_RC" -ne 0 ]; then
    log "FATAL: build failed after clean retry (rc=$BUILD_RC)"
    publish_row "$(with_person_metrics "$(make_status_row failed "build-rc:$BUILD_RC" "$DIRTY" "$COMMIT" "$COMMIT_DATE" "$BRANCH")")"
    PUBLISH_RC=$?
    exit 1
fi
BUILD_END=$(date +%s)
log "Build done in $((BUILD_END - BUILD_START))s"

# ── Test ────────────────────────────────────────────────────────────
rm -rf "$NIGHTLY_XCRESULT" "$NIGHTLY_TEST_LOG"
log "Running ALL tests ($NIGHTLY_CONFIGURATION) with coverage..."
log "  (VideoScanUITests target skipped: all its tests are plan-skipped, and the"
log "   locked-screen launchd session can't enable automation mode — see 2026-07-07-r1)"
TEST_START=$(date +%s)
# The scheduled run removes its /tmp test log and xcresult when it ends (the log
# is already in $LOGFILE); an on-demand run keeps its own as evidence.
remove_test_artifacts() {
    # Sharded: what is never evidence goes on every Mac — each host's TMPDIR and
    # the joined copy of the hosts' logs (each shard's own log stays).
    if $NIGHTLY_APP_SHARDS_USED; then
        rm -rf "$NIGHTLY_APP_SHARDS_DIR"/run/*/tmp "$NIGHTLY_APP_SHARDS_DIR/hosts.log"
    fi
    [ "$NIGHTLY_ON_DEMAND" = 1 ] && return 0
    rm -rf "$NIGHTLY_XCRESULT" "$NIGHTLY_TEST_LOG" ${NIGHTLY_APP_STREAM_LOG:+"$NIGHTLY_APP_STREAM_LOG"}
    # The hosts' lines are already in $LOGFILE. A green run's folder goes. A red
    # run keeps every shard's log and the RED shards' result bundles for the
    # morning; green bundles go, and on the paths that never reached a summary
    # (the watchdog, zero tests) every bundle does — gigabytes of partial
    # bundles nothing will read (the next run removes the folder anyway).
    if ${NIGHTLY_APP_SHARDS_KEEP_BUNDLES:-false}; then
        :   # a refused coverage union: its bundles stay, whatever the verdict
    elif [ "${STATUS:-failed}" = "ok" ]; then
        rm -rf "$NIGHTLY_APP_SHARDS_DIR"
    elif $NIGHTLY_APP_SHARDS_USED; then
        prune_green_shard_bundles all
    fi
}
# K test hosts at once (see "App test phase as K test hosts"), or the single
# host below: NIGHTLY_APP_JOBS=1, or a checkout whose xctest_shards.py is
# missing or older than this wiring.
APP_JOBS=$(nightly_app_jobs)
APP_SHARDS_SCRIPT="${VIDEOSCAN_NIGHTLY_APP_SHARDS:-$REPO/scripts/xctest_shards.py}"
if [ "$APP_JOBS" -gt 1 ] && app_shards_usable "$APP_SHARDS_SCRIPT"; then
    NIGHTLY_APP_SHARDS_USED=true
    APP_TEST_HOSTS="$APP_JOBS"
    log "  $APP_JOBS test hosts at once, then the serial tail (xctest_shards.py; each shard ${NIGHTLY_APP_SHARD_TIMEOUT_SECONDS}s, watchdog ${NIGHTLY_TEST_TIMEOUT_SECONDS}s; NIGHTLY_APP_JOBS=1 is the single host)"
    run_app_tests_sharded "$APP_SHARDS_SCRIPT" "$NIGHTLY_DD/Build/Products" "$APP_JOBS"
    TEST_RC=$?
else
if [ "$APP_JOBS" -gt 1 ]; then
    log "  one test host: this checkout has no scripts/xctest_shards.py that writes the nightly summary"
else
    log "  one test host (NIGHTLY_APP_JOBS=1)"
fi
# The single host runs sealed (DECISIONS 2026-11-22: tests never open the real
# catalog): its test host's HOME / CFFIXED_USER_HOME / TMPDIR point into a scratch
# home, handed on by xcodebuild's TEST_RUNNER_ variables (xcodebuild keeps the
# real home for its caches). It holds a copy of App Support when the commit has
# scripts/sealed_home.py (as the K hosts' does), else it is empty. Freed after.
# Made in the per-user temp dir, never $TMPDIR: the app's test-host icon guard trusts a test temp root only
# inside the per-user temp dir, /private/tmp or ~/Library/Caches (TestHostScratch.PinnedRoot, 2026-11-24).
APP_HOME_PARENT=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /private/tmp/)
APP_HOME=$(mktemp -d "${APP_HOME_PARENT%/}/videoscan-app-home.XXXXXX")
mkdir -p "$APP_HOME/Library/Application Support" "$APP_HOME/Library/Logs" \
    "$APP_HOME/Library/Preferences" "$APP_HOME/Library/Caches" "$APP_HOME/tmp"
if [ -f "$REPO/scripts/sealed_home.py" ]; then
    python3 "$REPO/scripts/sealed_home.py" prepare "$APP_HOME" >/dev/null \
        || log "  sealed home: no copy of App Support (sealed_home.py prepare failed) — the host runs with an empty home"
fi
log "  sealed home for the test host: $APP_HOME (freed after)"
# A private-process-group watchdog guarantees this call returns to the
# publication path even if xcodebuild or a test blocks in a kernel read.
run_with_process_group_watchdog \
    "$NIGHTLY_TEST_TIMEOUT_SECONDS" \
    "$NIGHTLY_WATCHDOG_TERM_GRACE_SECONDS" \
    "$NIGHTLY_TEST_LOG" \
    env TEST_RUNNER_HOME="$APP_HOME" TEST_RUNNER_CFFIXED_USER_HOME="$APP_HOME" \
    TEST_RUNNER_TMPDIR="$APP_HOME/tmp/" TEST_RUNNER_VIDEOSCAN_TEST_TMP="$APP_HOME/tmp/" \
    xcodebuild test-without-building \
    -project VideoScan/VideoScan.xcodeproj \
    -scheme VideoScan \
    -configuration "$NIGHTLY_CONFIGURATION" \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$NIGHTLY_DD" \
    -enableCodeCoverage YES \
    -resultBundlePath "$NIGHTLY_XCRESULT" \
    -skip-testing:VideoScanUITests \
    ENABLE_TESTABILITY=YES \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGN_ENTITLEMENTS=
TEST_RC=$?
rm -rf "$APP_HOME"
fi
TEST_TIMED_OUT=$NIGHTLY_WATCHDOG_DID_TIMEOUT
cat "$NIGHTLY_TEST_LOG" 2>/dev/null || true
TEST_END=$(date +%s)
ELAPSED=$((TEST_END - TEST_START))
if $TEST_TIMED_OUT; then
    log "Tests hit hard timeout after ${NIGHTLY_TEST_TIMEOUT_SECONDS}s (rc=$TEST_RC)"
else
    log "Tests completed in ${ELAPSED}s (rc=$TEST_RC)"
fi

# ── Parse results ───────────────────────────────────────────────────
# parse_test_counts / parse_crashed_tests are defined above the run (the
# VideoScanCore lane needs them before the app build; 2026-10-18).
parse_test_counts "$NIGHTLY_TEST_LOG"
# Sharded: true the counts up from the result bundles and read what a shard
# did beyond its tests. Not after the watchdog: there is no summary then, and
# the timeout row carries the logs' partial counts as it always has.
if $NIGHTLY_APP_SHARDS_USED && ! $TEST_TIMED_OUT; then
    read_app_shards_summary "$NIGHTLY_APP_SHARDS_DIR/summary.json"
fi
TOTAL=$((PASSED + FAILED + SKIPPED))
log "Results: ${PASSED}p / ${FAILED}f / ${SKIPPED}s (${TOTAL} total; ${KNOWN_ISSUE_TESTS} passed with known issues)"
[ "$FAILED" -gt 0 ] && log "Failed tests: $FAILED_NAMES_JSON"
[ "${CRASHED:-0}" -gt 0 ] && log "Crashed tests (host died, no failure line): $CRASHED_NAMES_JSON"
# What each failure SAID, here at the end of the log (at most 60 lines): the
# hosts' own lines are megabytes further up, and the testbed keeps only a
# log's last 200 lines once a run is summarized (the M4, 2026-11-21: a timing
# budget failed and the measured figure was gone with the shard's log).
if [ "$FAILED" -gt 0 ]; then
    grep -a -A3 -E '(✘ Test .* recorded an issue|: error: -\[)' "$NIGHTLY_TEST_LOG" 2>/dev/null | grep -av '^--$' \
        | head -n 60 | cut -c1-400 | while IFS= read -r detail; do log "  failure detail: $detail"; done
fi

# Look for the UI test runner timeout/hang marker — the unit-test pass
# count is still honest, but we want the row to flag this so a sudden
# pass-count drop isn't blamed on the wrong thing.
UI_RUNNER_HUNG=false
if grep -qE 'test runner hung|Timed out while enabling automation' "$NIGHTLY_TEST_LOG" 2>/dev/null; then
    UI_RUNNER_HUNG=true
    log "Note: UI test runner hung/timed out (unit-test count is still valid)"
fi

classify_nightly_test_result \
    "$TEST_TIMED_OUT" "$NIGHTLY_TEST_TIMEOUT_SECONDS" \
    "$TOTAL" "$FAILED" "$UI_RUNNER_HUNG" "$TEST_RC" "${CRASHED:-0}" "$APP_SHARD_REASON"
apply_core_package_verdict
apply_model_smoke_verdict

orchestrate_post_test_result "$TEST_TIMED_OUT" "$TOTAL"
POST_TEST_ROUTE_RC=$?
if [ "$POST_TEST_ROUTE_RC" -eq 124 ]; then
    remove_test_artifacts
    exit 1
fi

if [ "$POST_TEST_ROUTE_RC" -eq 2 ]; then
    log "SKIP: no tests ran (likely build issue or test discovery fail)"
    apply_test_host_start_diagnosis "$NIGHTLY_TEST_LOG" "$TOTAL"
    publish_row "$(with_person_metrics "$(make_status_row "$STATUS" "$REASON" "$DIRTY" "$COMMIT" "$COMMIT_DATE" "$BRANCH")")"
    PUBLISH_RC=$?
    # (after the row: nothing optional runs before a row is published)
    $NIGHTLY_APP_SHARDS_USED && remove_test_artifacts
    exit 1
fi

# Note on TEST_RC: non-zero is expected when any test fails. Classification
# above is driven by the parsed result, except that a hard timeout always wins.

# ── Publish JSON row (matches TestDriver MetricsPublisher format) ───
# "failed_names" is additive; make_current_test_result_row also includes
# coverage only when the normal, non-timeout extraction produced it.
publish_current_test_result

# ── Complexity baseline: commit the shrink (Rick 2026-10-05) ────────
# Removals only, verified before commit; works in its own worktree at
# origin/main and never touches this (possibly dirty) checkout. Refused or
# failed = 🔴 in the morning digest. Never changes this run's exit code.
# Neither this nor the traffic step runs on demand (both write outside the run).
if [ "$NIGHTLY_ON_DEMAND" != 1 ]; then
CX_PY="$REPO/venv/bin/python3"
[ -x "$CX_PY" ] || CX_PY=python3
log "Complexity baseline: $("$CX_PY" "$REPO/scripts/complexity_baseline_nightly.py" --repo "$REPO" 2>&1 | tail -1)"
fi

# ── Repo traffic: who looked at / cloned the public repo (Rick 2026-11-10) ──
# GitHub keeps 14 days; this saves each day and names a new fork, star or
# referring site. Always exits 0; the session-start banner reads latest.json.
[ "$NIGHTLY_ON_DEMAND" = 1 ] || log "Repo traffic: $(python3 "$REPO/scripts/repo_traffic.py" 2>&1 | tail -1)"

# ── Cleanup ─────────────────────────────────────────────────────────
remove_test_artifacts
log "=== Nightly test run complete (publish rc=$PUBLISH_RC, status=$STATUS) ==="

# Exit code reflects test result so launchd's status is honest.
# Publish failure is intentionally NOT a non-zero exit — the row sits in
# the pending queue and will be drained on the next run.
if [ "$STATUS" = "failed" ]; then
    exit 1
fi
exit 0
