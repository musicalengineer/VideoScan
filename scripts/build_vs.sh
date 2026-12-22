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
#   --target <dir>         put the built app in <dir> instead of the standard place (below)
#   --verbose              show xcodebuild's full output (default: warnings and errors only)
#   --dry-run              print the xcodebuild command and where the app would go; builds nothing
#   -h, --help             this text
#
# Where the app ends up. After a good build the app is copied out of DerivedData to one known place:
#   <checkout>/build/Debug/VideoScan.app      or      <checkout>/build/Release/VideoScan.app
# (build/ is git-ignored). The copy is an APFS clone: instant, no extra disk. Its date is set to the
# time of this build, so the Finder shows how current each one is. The build itself still happens in
# DerivedData, so it stays incremental with Xcode; a build made in the Xcode window does not refresh
# the copy until this script runs again. The old copy is swapped out only once the new one is whole;
# a failed build leaves the last good copy in place.
#
# The one place that knows which scheme and configuration each kind of build uses:
#   debug    scheme VideoScan          configuration Debug
#   release  scheme VideoScan-Release  configuration Release
# The project is found from this script's own location, so it builds the checkout or worktree it
# lives in, from any current directory.
#
# Exit: xcodebuild's own status (0 built and placed) · 1 built but not placed · 2 usage.
# Tests: tests/test_build_vs.py (a stand-in xcodebuild on PATH).

set -u
unset CDPATH        # an inherited CDPATH would change what `cd <relative dir>` means below

usage() { sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; }
die_usage() { echo "build_vs: $1" >&2; echo "usage: build_vs.sh [--debug|--release] [--clean] [--derived-data <dir>] [--target <dir>] [--verbose] [--dry-run]" >&2; exit 2; }

kind=""
clean=0
verbose=0
dry=0
derived=""
target=""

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
        --target)
            [ $# -ge 2 ] && [ -n "$2" ] || die_usage "--target needs a directory"
            target="$2"; shift ;;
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
target="${target:-$(dirname "$here")/build/$config}"

cmd=(xcodebuild -project "$project" -scheme "$scheme" -configuration "$config")
[ -n "$derived" ] && cmd+=(-derivedDataPath "$derived")
[ "$verbose" = 1 ] || cmd+=(-quiet)
actions=()
[ "$clean" = 1 ] && actions+=(clean)
actions+=(build)

if [ "$dry" = 1 ]; then
    printf '%q ' "${cmd[@]}" "${actions[@]}"; echo
    echo "build_vs: would place the app in $target"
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

not_placed() { echo "build_vs: FAILED $kind — built in ${took}s, but not placed: $1" >&2; exit 1; }

# Where the app was built: asked of xcodebuild, never guessed from a path pattern.
product="$("${cmd[@]}" -showBuildSettings 2>/dev/null | awk -F' = ' '
    $1 ~ /^ *BUILT_PRODUCTS_DIR$/ && !d { d = $2 }
    $1 ~ /^ *FULL_PRODUCT_NAME$/  && !n { n = $2 }
    END { if (d && n) print d "/" n }')"
[ -n "$product" ] || not_placed "xcodebuild did not say where the app is"
[ -d "$product" ] || not_placed "no app at $product"

# Place it. Stage a whole copy beside the destination, then swap: the old app is moved aside only
# once the new one is complete, and put back if the swap fails. An app still running from the old
# copy keeps what it has already loaded; quit and relaunch it to run the new build.
name="$(basename "$product")"
case "$target" in /*) ;; *) target="./$target" ;; esac      # a relative name, even "-", is a folder here
mkdir -p -- "$target" 2>/dev/null || not_placed "cannot make $target"
dir="$(cd -- "$target" 2>/dev/null && pwd -P)" || not_placed "cannot enter $target"
built_in="$(cd -- "$(dirname "$product")" && pwd -P)"
if [ "$dir" -ef "$built_in" ]; then        # --target is the build folder itself (same folder, however
                                           # it is spelled): nothing to copy
    echo "build_vs: OK $kind in ${took}s — $built_in/$name"
    exit 0
fi
placed="$dir/$name"; new="$dir/.$name.new"; old="$dir/.$name.old"
# Leftovers of a run that was killed mid-swap: if the only good copy is the one set aside, put it
# back before anything is cleared.
if [ -d "$old" ] && [ ! -e "$placed" ] && [ ! -L "$placed" ]; then
    mv "$old" "$placed" || not_placed "cannot put back the copy an interrupted run set aside ($old)"
fi
rm -rf "$new" "$old" || not_placed "cannot clear an earlier run's leftovers in $dir"
# -c: APFS clone where the volume allows it, an ordinary copy where it does not. -R keeps symlinks.
cp -Rcp "$product" "$new" || { rm -rf "$new"; not_placed "copy to $dir failed"; }
touch "$new"                               # the date the Finder shows = the time of this build
if [ -e "$placed" ] || [ -L "$placed" ]; then
    mv "$placed" "$old" || { rm -rf "$new"; not_placed "cannot move the old $placed aside"; }
fi
if ! mv "$new" "$placed"; then
    rm -rf "$new"
    if [ -e "$old" ] || [ -L "$old" ]; then
        mv "$old" "$placed" || not_placed "cannot move the new app into $dir, and the last good copy is still at $old"
    fi
    not_placed "cannot move the new app into $dir"
fi
rm -rf "$old"
echo "build_vs: OK $kind in ${took}s — $placed"
