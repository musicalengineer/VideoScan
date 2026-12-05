#!/usr/bin/env bash
# sensor_lane_stamp.sh <repo> — record "sensor lane GREEN" for the exact working
# tree of <repo>, so the pre-push hook (scripts/git-hooks/pre-push) can let a
# push of main through when the pushed commit's tree is one that was stamped.
#
# Called by run_sensors.sh after a GREEN run. The tree hash covers tracked and
# untracked-but-not-ignored files (what a `git add -A` would commit), computed
# in a scratch index so the real index is untouched. Prints
#   sensor lane stamp: tree <hash> recorded
# on success and a loud line on failure; exit 1 on failure so the caller can
# tell (a stamp that silently fails means every push is refused — that is what
# happened from 2026-10-23 to 2026-10-25).
#
#   scripts/sensor_lane_stamp.sh /path/to/checkout-or-worktree
#   scripts/sensor_lane_stamp.sh --tree <repo>          # print the tree hash, record nothing
#   scripts/sensor_lane_stamp.sh <repo> <tree>          # record only if the tree is still <tree>
#
# 2026-12-04 (GH #553 review): the hash was taken only AFTER the lane, so an edit made while
# the lane ran was stamped though no sensor or build saw it. run_sensors.sh now takes the hash
# before the lane (--tree) and passes it here: a tree that moved is not stamped, and the lane is red.
set -u
tree_only=false
if [ "${1:-}" = "--tree" ]; then tree_only=true; shift; fi
REPO="${1:?usage: sensor_lane_stamp.sh [--tree] <repo> [<tree the lane started on>]}"

common="$(git -C "$REPO" rev-parse --git-common-dir 2>/dev/null)"
if [ -z "$common" ]; then
    echo "sensor lane stamp NOT recorded: $REPO is not a git repository" >&2
    exit 1
fi
case "$common" in /*) ;; *) common="$REPO/$common" ;; esac

# mktemp CREATES the file, and git refuses an existing zero-length index
# ("index file smaller than expected") — the 10/23–10/25 bug. Git wants the
# path to be absent so it can create the index itself.
tmp_index="$(mktemp)"
rm -f "$tmp_index"
# Seed the scratch index from HEAD, then `add -A`: an EMPTY scratch index would
# skip tracked files that also match .gitignore, and the stamp would never
# equal the tree a commit of this working tree has (second 10/25 flaw).
tree="$(GIT_INDEX_FILE="$tmp_index" git -C "$REPO" read-tree HEAD 2>/dev/null \
        && GIT_INDEX_FILE="$tmp_index" git -C "$REPO" add -A . 2>/dev/null \
        && GIT_INDEX_FILE="$tmp_index" git -C "$REPO" write-tree 2>/dev/null)"
rm -f "$tmp_index"
if [ -z "$tree" ]; then
    echo "sensor lane stamp NOT recorded: could not hash the working tree of $REPO (scratch index failed)" >&2
    exit 1
fi
if $tree_only; then echo "$tree"; exit 0; fi
if [ $# -ge 2 ] && [ "$tree" != "$2" ]; then
    echo "sensor lane stamp NOT recorded: the working tree changed while the lane ran (${2:0:12} at the start, ${tree:0:12} now) — what the lane judged is not this tree; run it again" >&2
    exit 1
fi

stamp="$common/sensor-lane-green"
{ [ -f "$stamp" ] && tail -n 49 "$stamp"; echo "$tree $(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > "$stamp.tmp" && mv "$stamp.tmp" "$stamp"
echo "sensor lane stamp: tree $tree recorded"
