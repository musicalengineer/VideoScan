#!/usr/bin/env bash
# build_vs.sh — build the VideoScan app from the command line, like `make`.
#
#   scripts/build_vs.sh              Debug build (the default; incremental, for iteration)
#   scripts/build_vs.sh --debug      the same, said out loud
#   scripts/build_vs.sh --release    Release build (optimised; for perf, demos, spot tests of speed)
#
#   --clean                clean first, then build (like `make clean all`)
#   --derived-data <dir>   build into <dir> instead of Xcode's default DerivedData. Agents and
#                          worktrees MUST pass this (CLAUDE.md rule 11); Rick, in his checkout, does not:
#                          the default is the folder Xcode itself uses, so the two stay incremental.
#   --verbose              show xcodebuild's full output (default: warnings and errors only)
#   --dry-run              print the xcodebuild command and exit; builds nothing
#   -h, --help             this text
#
# The one place that knows which scheme and configuration each kind of build uses:
#   debug    scheme VideoScan          configuration Debug
#   release  scheme VideoScan-Release  configuration Release
# The project is found from this script's own location, so it builds the checkout or worktree it
# lives in, from any current directory.
#
# Exit: xcodebuild's own status (0 built) · 2 usage.
# Tests: tests/test_build_vs.py (a stand-in xcodebuild on PATH).

set -u

usage() { sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; }
die_usage() { echo "build_vs: $1" >&2; echo "usage: build_vs.sh [--debug|--release] [--clean] [--derived-data <dir>] [--verbose] [--dry-run]" >&2; exit 2; }

kind=""
clean=0
verbose=0
dry=0
derived=""

while [ $# -gt 0 ]; do
    case "$1" in
        --debug|--release)
            want="${1#--}"
            [ -n "$kind" ] && [ "$kind" != "$want" ] && die_usage "--debug and --release together; pick one"
            kind="$want" ;;
        --clean) clean=1 ;;
        --verbose) verbose=1 ;;
        --dry-run) dry=1 ;;
        --derived-data)
            [ $# -ge 2 ] && [ -n "$2" ] || die_usage "--derived-data needs a directory"
            derived="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die_usage "unknown option: $1" ;;
    esac
    shift
done
kind="${kind:-debug}"

case "$kind" in
    debug)   scheme="VideoScan";         config="Debug" ;;
    release) scheme="VideoScan-Release"; config="Release" ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project="$(dirname "$here")/VideoScan/VideoScan.xcodeproj"
[ -d "$project" ] || { echo "build_vs: no project at $project" >&2; exit 2; }

cmd=(xcodebuild -project "$project" -scheme "$scheme" -configuration "$config")
[ -n "$derived" ] && cmd+=(-derivedDataPath "$derived")
[ "$verbose" = 1 ] || cmd+=(-quiet)
actions=()
[ "$clean" = 1 ] && actions+=(clean)
actions+=(build)

if [ "$dry" = 1 ]; then
    printf '%q ' "${cmd[@]}" "${actions[@]}"; echo
    exit 0
fi

echo "build_vs: START $kind (scheme $scheme, configuration $config${derived:+, derived data $derived})"
start=$SECONDS
"${cmd[@]}" "${actions[@]}"
status=$?
took=$((SECONDS - start))

if [ $status -ne 0 ]; then
    echo "build_vs: FAILED $kind after ${took}s (xcodebuild exit $status)" >&2
    exit $status
fi

# Where the app landed: asked of xcodebuild, never guessed from a path pattern.
app="$("${cmd[@]}" -showBuildSettings 2>/dev/null | awk -F' = ' '
    $1 ~ /^ *BUILT_PRODUCTS_DIR$/ && !d { d = $2 }
    $1 ~ /^ *FULL_PRODUCT_NAME$/  && !n { n = $2 }
    END { if (d && n) print d "/" n }')"
echo "build_vs: OK $kind in ${took}s${app:+ — $app}"
