#!/usr/bin/env bash
# m4_host.sh — which network name reaches the M4 now: the Thunderbolt bridge, else 10 GbE, else Wi-Fi (#566).
#
#   scripts/m4_host.sh           prints "<ssh name> <link>", e.g. "m4-tb tb"
#   scripts/m4_host.sh --name    prints only the ssh name
#
# The one resolver (one engine) for every script that talks to the M4 from another Mac: m4_run.sh,
# corpus_run.sh, m4_watch_install.sh and run_tests.py (which calls this file). The first of
#   m4-tb          10.78.0.2  Thunderbolt bridge   ~65 Gbit/s   link=tb
#   m4-10g         10.77.0.2  10 GbE               9.4 Gbit/s   link=10g
#   ricksm4.local  Wi-Fi (mDNS)                    0.7-0.9      link=wifi
# (names from /etc/hosts on the caller; measured 2026-12-07) to answer
#   ssh -o BatchMode=yes -o ConnectTimeout=2 -o HostKeyAlias=ricksm4.local <name> true
# wins. HostKeyAlias: known_hosts is keyed on ricksm4.local, and it is the same Mac whichever link
# carries the bytes, so every caller passes the same option with the name this prints.
#
# A skipped link is said on stderr ("m4-tb did not answer"), and callers put link=<word> in their
# START line, so a fall back to Wi-Fi is never silent (exo's daemon once wiped both fast links).
#
# Exit 0 found · 1 none answered (stderr: "cannot reach the M4 …") · 2 usage.
# Cost: at most three ssh connects, ConnectTimeout 2 s each (~6 s worst case, no host answering).
# Tests: tests/test_m4_host.py (a stand-in ssh on PATH).

set -uo pipefail

KEY_ALIAS="ricksm4.local"
CANDIDATES=("m4-tb:tb" "m4-10g:10g" "ricksm4.local:wifi")

NAME_ONLY=0
case "${1:-}" in
    "") ;;
    --name) NAME_ONLY=1 ;;
    *) echo "usage: m4_host.sh [--name]" >&2; exit 2 ;;
esac

skipped=()
for c in "${CANDIDATES[@]}"; do
    name="${c%%:*}"; link="${c#*:}"
    if ssh -o BatchMode=yes -o ConnectTimeout=2 -o HostKeyAlias="$KEY_ALIAS" "$name" true </dev/null >/dev/null 2>&1; then
        [ ${#skipped[@]} -gt 0 ] && echo "m4_host: ${skipped[*]} did not answer; using $name (link=$link)" >&2
        if [ "$NAME_ONLY" = 1 ]; then echo "$name"; else echo "$name $link"; fi
        exit 0
    fi
    skipped+=("$name")
done
echo "m4_host: cannot reach the M4 (${skipped[*]} did not answer)" >&2
exit 1
