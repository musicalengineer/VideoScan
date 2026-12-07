#!/usr/bin/env bash
# m4_host.sh — which network name reaches the M4 now: the Thunderbolt bridge, else 10 GbE, else Wi-Fi (#566).
#
#   scripts/m4_host.sh           prints "<ssh name> <link>", e.g. "m4-tb tb"
#   scripts/m4_host.sh --name    prints only the ssh name
#   . scripts/m4_host.sh         (bash callers) defines the names below and m4_resolve; runs nothing
#
# The one place that knows the M4's links (adding a link is an edit here and nowhere else), and the one
# resolver (one engine) for every script that talks to the M4 from another Mac: m4_run.sh, corpus_run.sh
# and m4_watch_install.sh source this file; run_tests.py runs it. The first of
#   m4-tb          10.78.0.2  Thunderbolt bridge   ~65 Gbit/s   link=tb
#   m4-10g         10.77.0.2  10 GbE               9.4 Gbit/s   link=10g
#   ricksm4.local  Wi-Fi (mDNS)                    0.7-0.9      link=wifi
# (names from /etc/hosts on the caller; measured 2026-12-07) to answer
#   ssh -o BatchMode=yes -o ConnectTimeout=2 -o HostKeyAlias=ricksm4.local <name> true
# wins. HostKeyAlias: known_hosts is keyed on ricksm4.local, and it is the same Mac whichever link
# carries the bytes, so every ssh to the M4 carries M4_SSH_OPTS. (A ~/.ssh/config block `Host
# ricksm4.local` with User/IdentityFile would NOT apply to m4-tb / m4-10g: ssh matches Host on the
# name typed, not on the alias.)
#
# Each skipped link is said on stderr with ssh's own last line ("m4_host: m4-tb: Host key
# verification failed."), so a refused key or login is never mistaken for a dead link; callers put
# link=<word> in their START line, so a fall back to Wi-Fi is never silent (exo's daemon once wiped
# both fast links).
#
# Exit 0 found · 1 none answered (stderr: each link's reason, then "cannot reach the M4") · 2 usage.
# Cost: at most three ssh connects, ConnectTimeout 2 s each (~6 s worst case, no host answering).
# Tests: tests/test_m4_host.py (a stand-in ssh on PATH).

M4_KEY_ALIAS="ricksm4.local"
M4_CANDIDATES=("m4-tb:tb" "m4-10g:10g" "ricksm4.local:wifi")
M4_PLAN_NAME="ricksm4.local"     # the name a --dry-run plan shows (it never probes)
M4_SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o "HostKeyAlias=$M4_KEY_ALIAS")

# m4_resolve: sets M4_NAME and M4_LINK to the first link that answers, or says why none did and returns 1.
m4_resolve() {
    local c name link err tried=()
    for c in "${M4_CANDIDATES[@]}"; do
        name="${c%%:*}"; link="${c#*:}"
        # stderr kept (stdout dropped): the probe's own reason, its last line, when it fails.
        if err="$(ssh -o BatchMode=yes -o ConnectTimeout=2 -o "HostKeyAlias=$M4_KEY_ALIAS" "$name" true </dev/null 2>&1 >/dev/null)"; then
            [ ${#tried[@]} -gt 0 ] && echo "m4_host: using $name (link=$link)" >&2
            M4_NAME="$name"; M4_LINK="$link"
            return 0
        fi
        err="${err%$'\n'}"; err="${err##*$'\n'}"
        echo "m4_host: $name: ${err:-no answer}" >&2
        tried+=("$name")
    done
    echo "m4_host: cannot reach the M4 (tried ${tried[*]})" >&2
    return 1
}

# Run as a program (not sourced): resolve and print.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "${1:-}" in
        "") m4_resolve || exit 1; echo "$M4_NAME $M4_LINK" ;;
        --name) m4_resolve || exit 1; echo "$M4_NAME" ;;
        *) echo "usage: m4_host.sh [--name]" >&2; exit 2 ;;
    esac
fi
