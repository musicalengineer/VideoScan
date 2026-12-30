#!/bin/bash
# The testbed status page (scripts/testbed_status.py, #580) as a launchd agent on this Mac.
#
#   testbed_status_install.sh plan                 what install would do; changes nothing
#   testbed_status_install.sh install [--port N] [--wait S]
#                                                  write the agent, start it, prove it answers
#                                                  within S seconds (default 25)
#   testbed_status_install.sh uninstall            stop it and remove the agent
#
# Run it from the checkout the agent should serve from (~/dev/VideoScan on each Mac):
# the agent runs THAT checkout's testbed_status.py, and the program restarts itself
# when a pull changes it. KeepAlive: launchd brings it back after a crash or a reboot.
# The page listens on every interface of this Mac (the house network and the links
# between the Studios); it answers GET only and serves three fixed paths.
set -eu

REPO="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="com.videoscan.testbed-status"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/VideoScan/testbed_status.log"
PYTHON="/usr/bin/python3"
PROGRAM="$REPO/scripts/testbed_status.py"
CONFIG="$REPO/scripts/testbed_status.json"
DOMAIN="gui/$(id -u)"

usage() { echo "usage: $(basename "$0") plan | install [--port N] [--wait S] | uninstall" >&2; exit 2; }

[ $# -ge 1 ] || usage
ACTION="$1"; shift
PORT=""
WAIT=25
while [ $# -gt 0 ]; do
    case "$1" in
        --port) [ $# -ge 2 ] || usage; PORT="$2"; shift 2 ;;
        --wait) [ $# -ge 2 ] || usage; WAIT="$2"; shift 2 ;;
        *) usage ;;
    esac
done
if [ -z "$PORT" ]; then
    PORT="$("$PYTHON" -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["port"]))' "$CONFIG")"
fi
case "$PORT" in ''|*[!0-9]*) echo "testbed status: the port must be a number, not '$PORT'" >&2; exit 2 ;; esac
case "$WAIT" in ''|*[!0-9]*) echo "testbed status: the wait must be whole seconds, not '$WAIT'" >&2; exit 2 ;; esac

answers() { curl -fsS --max-time 2 "http://127.0.0.1:$PORT/status.json" >/dev/null 2>&1; }

case "$ACTION" in
plan)
    echo "would write   $PLIST"
    echo "would run     $PYTHON $PROGRAM serve --port $PORT   (launchd label $LABEL, KeepAlive)"
    echo "would log to  $LOG"
    echo "the page      http://$(scutil --get LocalHostName 2>/dev/null || hostname -s).local:$PORT/"
    ;;
install)
    [ -f "$PROGRAM" ] || { echo "testbed status: $PROGRAM is not there" >&2; exit 1; }
    mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
    cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$PYTHON</string>
        <string>$PROGRAM</string>
        <string>serve</string>
        <string>--port</string>
        <string>$PORT</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key>
        <string>$HOME</string>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
</dict>
</plist>
PLIST
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    launchctl bootstrap "$DOMAIN" "$PLIST"
    tries=0
    until answers; do
        tries=$((tries + 1))
        if [ "$tries" -ge "$WAIT" ]; then
            echo "testbed status: installed $LABEL, but nothing answers on port $PORT — see $LOG" >&2
            exit 1
        fi
        sleep 1
    done
    echo "installed $LABEL: answering on port $PORT"
    echo "the page: http://$(scutil --get LocalHostName 2>/dev/null || hostname -s).local:$PORT/"
    ;;
uninstall)
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    echo "removed $LABEL (its history stays in ~/Library/Application Support/TestbedStatus)"
    ;;
*)
    usage
    ;;
esac
