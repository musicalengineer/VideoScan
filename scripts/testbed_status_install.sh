#!/bin/bash
# The testbed status page (scripts/testbed_status.py, #580) as a launchd agent on this Mac.
#
#   testbed_status_install.sh plan      [--port N] [--bind ADDR]
#                                       what install would do; changes nothing
#   testbed_status_install.sh install   [--port N] [--bind ADDR] [--wait S]
#                                       write the agent, start it, and prove within S seconds
#                                       (default 25) that the page on the port is THAT agent
#   testbed_status_install.sh uninstall stop it and remove the agent
#
# Run it from the checkout the agent should serve from (~/dev/VideoScan on each Mac):
# the agent runs THAT checkout's testbed_status.py, and the program restarts itself
# when a pull changes it. KeepAlive: launchd brings it back after a crash or a reboot.
# By default the page listens on every interface of this Mac (the house network and
# the links between the Studios); it answers GET only and serves three fixed paths.
#
# What "installed" means here: launchd lists a pid for the agent and /status.json on
# the port reports that same pid. A port answered by something else is a failure, and
# a failed install removes what it wrote. "Removed" means launchd lists no pid for it.
set -eu

REPO="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="com.videoscan.testbed-status"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/VideoScan/testbed_status.log"
PYTHON="/usr/bin/python3"
PROGRAM="$REPO/scripts/testbed_status.py"
CONFIG="$REPO/scripts/testbed_status.json"
DOMAIN="gui/$(id -u)"

usage() {
    echo "usage: $(basename "$0") plan [--port N] [--bind ADDR] | install [--port N] [--bind ADDR] [--wait S] | uninstall" >&2
    exit 2
}
fail() { echo "testbed status: $*" >&2; exit 1; }
whole() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "${#1}" -le 5 ]; }

[ $# -ge 1 ] || usage
ACTION="$1"; shift
case "$ACTION" in plan|install|uninstall) ;; *) usage ;; esac
PORT=""
WAIT=25
BIND="0.0.0.0"
while [ $# -gt 0 ]; do
    [ "$ACTION" != uninstall ] || usage
    case "$1" in
        --port) [ $# -ge 2 ] || usage; PORT="$2"; shift 2
                whole "$PORT" && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] \
                    || { echo "testbed status: the port must be from 1 to 65535, not '$PORT'" >&2; exit 2; } ;;
        --wait) [ $# -ge 2 ] || usage; WAIT="$2"; shift 2
                whole "$WAIT" || { echo "testbed status: the wait must be whole seconds, not '$WAIT'" >&2; exit 2; } ;;
        --bind) [ $# -ge 2 ] || usage; BIND="$2"; shift 2
                case "$BIND" in ''|*[!0-9A-Za-z.:]*) echo "testbed status: '$BIND' is not an address" >&2; exit 2 ;; esac ;;
        *) usage ;;
    esac
done

# The port comes from the config only when a verb needs one and none was given.
config_port() {
    [ -n "$PORT" ] && return 0
    PORT="$("$PYTHON" -c 'import json, sys; p = json.load(open(sys.argv[1]))["port"]; assert type(p) is int and 1 <= p <= 65535; print(p)' "$CONFIG" 2>/dev/null)" \
        || fail "no --port was given and $CONFIG does not give one"
}
# launchd's pid for the agent, or nothing. Fails (1) when launchd could not be asked:
# that is not "no agent".
agent_pid() {
    local listed
    listed="$(launchctl list 2>/dev/null)" || return 1
    printf '%s\n' "$listed" | awk -F'\t' -v l="$LABEL" '$3 == l && $1 ~ /^[0-9]+$/ { print $1; exit }'
}
# The pid the page on the port says it is, or nothing.
page_pid() {
    local host="$BIND"
    [ "$host" = "0.0.0.0" ] && host="127.0.0.1"
    curl -fsS --max-time 2 "http://$host:$PORT/status.json" 2>/dev/null \
        | "$PYTHON" -c 'import json, sys; print(int(json.load(sys.stdin)["server_pid"]))' 2>/dev/null || true
}
# Boot the agent out and wait until launchd lists no pid for it. 1 = it is still there,
# or launchd could not be asked; STILL says which.
STILL=""
stop_agent() {
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    local n=0 pid
    while :; do
        if pid="$(agent_pid)"; then
            [ -z "$pid" ] && return 0
            STILL="launchd still lists pid $pid"
        else
            STILL="\`launchctl list\` could not be read, so it may still be running"
        fi
        n=$((n + 1))
        [ "$n" -ge 5 ] && return 1
        sleep 1
    done
}
page_url() { echo "http://$(scutil --get LocalHostName 2>/dev/null || hostname -s).local:$PORT/"; }

case "$ACTION" in
plan)
    config_port
    echo "would write   $PLIST"
    echo "would run     $PYTHON $PROGRAM serve --port $PORT --bind $BIND   (launchd label $LABEL, KeepAlive)"
    echo "would log to  $LOG"
    echo "the page      $(page_url)"
    ;;
install)
    config_port
    [ -f "$PROGRAM" ] || fail "$PROGRAM is not there"
    stop_agent || fail "the agent already loaded would not stop ($STILL); nothing was changed"
    mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
    # plistlib, not a here-document: a path may hold &, < or a quote.
    "$PYTHON" - "$PLIST" "$LABEL" "$PYTHON" "$PROGRAM" "$PORT" "$BIND" "$LOG" "$HOME" <<'PY'
import plistlib
import sys

plist, label, python, program, port, bind, log, home = sys.argv[1:]
job = {
    "Label": label,
    "ProgramArguments": [python, program, "serve", "--port", port, "--bind", bind],
    "RunAtLoad": True,
    "KeepAlive": True,
    "StandardOutPath": log,
    "StandardErrorPath": log,
    "EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home},
    "ProcessType": "Background",
}
with open(plist, "wb") as f:
    plistlib.dump(job, f)
PY
    undo() { launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; rm -f "$PLIST"; }
    # launchd can refuse a bootstrap for a moment after a bootout ("Bootstrap failed: 5").
    attempt=0
    until said="$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1)"; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 5 ]; then
            undo
            fail "launchd would not load the agent after $attempt tries (${said:-no message}); nothing is left installed"
        fi
        sleep 1
    done
    tries=0
    while :; do
        want="$(agent_pid || true)"
        got="$(page_pid)"
        if [ -n "$want" ] && [ "$want" = "$got" ]; then
            break
        fi
        tries=$((tries + 1))
        if [ "$tries" -ge "$WAIT" ]; then
            undo
            if [ -n "$got" ]; then
                fail "port $PORT is answered by another process (pid $got), not by the agent — see $LOG; the agent was removed again, nothing is left installed"
            fi
            fail "nothing answers on port $PORT — see $LOG; the agent was removed again, nothing is left installed"
        fi
        sleep 1
    done
    echo "installed $LABEL: pid $want is answering on port $PORT"
    echo "the page: $(page_url)"
    ;;
uninstall)
    stop_agent || fail "the agent would not stop ($STILL); its plist was left in place"
    rm -f "$PLIST"
    echo "removed $LABEL (its history stays in ~/Library/Application Support/TestbedStatus)"
    ;;
esac
