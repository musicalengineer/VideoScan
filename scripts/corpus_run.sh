#!/usr/bin/env bash
# corpus_run.sh — the real-data corpus harness (docs/guides/operations.md §1a;
# DECISIONS 2026-11-17 "The M4 holds a real-data test corpus").
#
#   scripts/corpus_run.sh prepare             [--wait] [--dry-run]
#   scripts/corpus_run.sh run <check|proof|verbs|coverage> [--ref <rev>] [--deadline <s>] [--limit <n>] [--smoke] [--wait] [--force] [--dry-run]
#   scripts/corpus_run.sh status              [--dry-run]
#   scripts/corpus_run.sh accept <check|proof|verbs> [--dry-run]
#   scripts/corpus_run.sh adopt-volume /Volumes/<name> [--dry-run]
#
# Launched from the Ultra; everything runs ON THE M4, through scripts/m4_run.sh
# (lane `corpus`): the testbed lock, the per-run LaunchAgent in the GUI
# session, the --ref checkout in the M4's testbed worktree. This script only
# translates the words above into that call; the work is scripts/corpus_run.py.
#
#   prepare   builds the sealed state under ~/corpus/state on the M4 (idempotent)
#   run check probe · Check Media (quick) · Verify Audio on every corpus file
#   run proof Balance Audio into ~/corpus/work/<run>/, then the balanced-copy
#             proof, on the one-sided-sound files (needs a --ref with the engine)
#   run verbs the verbs that move, trash and promote, by the app's real engines, on
#             CLONES of ~20 corpus files under ~/corpus/work/<run>/ (cp -c: no extra
#             space): Find + Delete Duplicates, Move to Trash, Remove and Remove
#             from Catalog each followed by a rescan, Promote into a scratch
#             archive. Never the Finder Trash, never a real archive; ~/corpus/media
#             is proven untouched by a size+mtime sweep before and after
#   run coverage  opt-in, ~2 h: check, proof and verbs on an instrumented build, the same
#             build's unit suite and Core's suite beside them; reports which of OUR code
#             only the real corpus runs (scripts/corpus_coverage.py). Counts, areas, our
#             files' and functions' names; the report stays under ~/corpus/reports/coverage
#   --smoke   check, proof or verbs on a small stratified subset (one file per stratum and codec mix,
#             2 proof files, every verb once): proves the harness, the host and the code run end
#             to end; labelled SMOKE; never a baseline. The whole testbed: m4_run.sh testbed --smoke
#   status    the testbed lock, then the newest run of each lane judged against
#             the lane's baseline: counts, outcome words, and each changed file
#             by SHA-256 prefix (old -> new)
#   accept    blesses the lane's newest run as its baseline (records the run, its
#             commit, who and when). A lane's verdict is its diff against the
#             baseline: AMBER when a file's outcome word moved, RED when a file
#             crashed an engine or timed out. Refused for a RED or partial run.
#   adopt-volume  once, by a person: makes the volume mounted at /Volumes/<name> on the
#             M4 the corpus's EXTERNAL root (v2: ~6,100 files on the Crucial X10). Its
#             volume UUID is pinned in ~/corpus/external-volume.json; from then on the
#             external files run only while THAT volume is mounted there (marked
#             THIS_IS_TEST_DATA.txt, not through a link). Unplugged: a lane runs the
#             internal files and says how many it did NOT RUN (AMBER). Refused when a
#             volume is already adopted (move that file into ~/corpus/.trash first).
#
# The corpus is copies of real family media: it never leaves the M4, and this
# script prints nothing but counts, outcome words and codec names. The harness
# refuses any host but the M4 and any state root outside ~/corpus/state.
#
# Exit: m4_run.sh's (0 started / GREEN or AMBER with --wait · 1 RED · 2 usage ·
# 3 busy · 5 nightly window).
#
# Tests: tests/test_corpus_run.py.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The M4's name: the fastest link that answers, asked only before a real ssh (scripts/m4_host.sh, #566:
# the links, the ssh options and the resolver). A --dry-run does not probe and shows the Wi-Fi name.
. "$SCRIPT_DIR/m4_host.sh"
M4_SSH="$M4_PLAN_NAME"
resolve_m4() {
    m4_resolve || { echo "corpus_run: cannot reach the M4 (the m4_host lines above say why)" >&2; exit 1; }
    M4_SSH="$M4_NAME"
    echo "corpus_run: M4 via $M4_SSH (link=$M4_LINK)" >&2
}

usage() {
    sed -n '4,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 2
}

VERB="${1:-}"; [ $# -gt 0 ] && shift
case "$VERB" in
    prepare)
        # The harness's own commit is checked out on the host; prepare reads nothing from the tree.
        exec /bin/bash "$SCRIPT_DIR/m4_run.sh" corpus --host m4 --corpus-lane prepare --ref HEAD "$@" ;;
    run)
        LANE="${1:-}"; [ $# -gt 0 ] && shift
        case "$LANE" in check|proof|verbs|coverage) ;; *) echo "corpus_run: run wants check|proof|verbs|coverage" >&2; exit 2 ;; esac
        # Without --ref, test the commit this script is typed from (m4_run's own default is the M4's
        # main, which ran an older commit than the one being worked on: 2026-11-21).
        case " $* " in *" --ref "*) ;; *) set -- --ref HEAD "$@" ;; esac
        exec /bin/bash "$SCRIPT_DIR/m4_run.sh" corpus --host m4 --corpus-lane "$LANE" "$@" ;;
    status)
        if [ "${1:-}" = --dry-run ]; then
            /bin/bash "$SCRIPT_DIR/m4_run.sh" status --host m4 --dry-run
            echo "+ ssh $M4_SSH python3 - status < $SCRIPT_DIR/corpus_run.py"
            exit 0
        fi
        [ $# -eq 0 ] || usage
        resolve_m4                  # once: m4_run.sh status is told the link (--via), not left to probe again
        /bin/bash "$SCRIPT_DIR/m4_run.sh" status --host m4 --via "$M4_SSH" || exit 1
        # The helper's own source on stdin: status never depends on what is installed on the host.
        ssh "${M4_SSH_OPTS[@]}" "$M4_SSH" "python3 - status" <"$SCRIPT_DIR/corpus_run.py" ;;
    accept)
        LANE="${1:-}"; [ $# -gt 0 ] && shift
        case "$LANE" in check|proof|verbs) ;; *) echo "corpus_run: accept wants check|proof|verbs" >&2; exit 2 ;; esac
        # Who: this account on this Mac, as one word (the helper scrubs it again).
        WHO="$(id -un 2>/dev/null)@$(hostname -s 2>/dev/null)"
        WHO="$(printf '%s' "$WHO" | tr -c 'A-Za-z0-9_.@-' '_')"
        if [ "${1:-}" = --dry-run ]; then
            echo "+ ssh $M4_SSH python3 - accept $LANE --by $WHO < $SCRIPT_DIR/corpus_run.py"
            exit 0
        fi
        [ $# -eq 0 ] || usage
        resolve_m4
        ssh "${M4_SSH_OPTS[@]}" "$M4_SSH" "python3 - accept $LANE --by $WHO" <"$SCRIPT_DIR/corpus_run.py" ;;
    adopt-volume)
        MOUNT="${1:-}"; [ $# -gt 0 ] && shift
        # One plain volume name directly in /Volumes: it goes into an ssh command line.
        [[ "$MOUNT" =~ ^/Volumes/[A-Za-z0-9_.-]+$ ]] && [[ "$MOUNT" != */. ]] && [[ "$MOUNT" != */.. ]] \
            || { echo "corpus_run: adopt-volume wants /Volumes/<name> (letters, digits, _ . -)" >&2; exit 2; }
        WHO="$(id -un 2>/dev/null)@$(hostname -s 2>/dev/null)"
        WHO="$(printf '%s' "$WHO" | tr -c 'A-Za-z0-9_.@-' '_')"
        if [ "${1:-}" = --dry-run ]; then
            echo "+ ssh $M4_SSH python3 - adopt-volume $MOUNT --by $WHO < $SCRIPT_DIR/corpus_run.py"
            exit 0
        fi
        [ $# -eq 0 ] || usage
        resolve_m4
        ssh "${M4_SSH_OPTS[@]}" "$M4_SSH" "python3 - adopt-volume $MOUNT --by $WHO" <"$SCRIPT_DIR/corpus_run.py" ;;
    ""|-h|--help) usage ;;
    *) echo "corpus_run: unknown verb '$VERB' (prepare|run|status|accept|adopt-volume)" >&2; exit 2 ;;
esac
