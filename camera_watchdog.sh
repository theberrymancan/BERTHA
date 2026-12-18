#!/bin/bash
# ---------------------------------------------------------------------------
# camera_watchdog.sh -- restart crowsnest when the webcam stops producing video
#
# Background (BERTHA, 2026-11-11):
#   camera-streamer stayed running but /webcam/?action=stream started
#   answering HTTP 500 for hours until crowsnest was restarted. This script
#   polls the camera once a minute and asks Moonraker to restart crowsnest
#   after two consecutive failures.
#
# Background (BERTHA, 2026-11-28):
#   The USB camera wedged (uvcvideo "Failed to set UVC probe control : -71")
#   and ustreamer kept answering HTTPS 200 at /webcam/?action=snapshot while
#   serving a 27 KB "NO LIVE VIDEO" placeholder. A bare HTTP-200 check logged
#   "heartbeat: HTTP 200" all afternoon and never restarted anything, so the
#   health test now reads ustreamer's own /state (source.online, captured_fps)
#   and falls back to requiring a real JPEG of plausible size.
#
# Usage:  camera_watchdog.sh start | stop | status | check
# ---------------------------------------------------------------------------

SNAPSHOT_URL="http://127.0.0.1/webcam/?action=snapshot"
STATE_URL="http://127.0.0.1/webcam/state"
RESTART_URL="http://127.0.0.1:7125/machine/services/restart?service=crowsnest"
LOG_FILE="/home/theberrymancan/printer_data/logs/camera_watchdog.log"
PID_FILE="/tmp/camera_watchdog.pid"
INTERVAL=60           # seconds between checks
MAX_FAILS=2           # consecutive failures before restarting crowsnest
RESTART_COOLDOWN=300  # never restart more often than this (seconds)
MIN_BYTES=40000       # a real 1280x720 frame; the "no video" placeholder is ~27 KB

# Fall back to /tmp when printer_data/logs is not writable by the caller.
if ! : >>"$LOG_FILE" 2>/dev/null; then
    LOG_FILE="/tmp/camera_watchdog.log"
fi

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE" 2>/dev/null
}

# Echo the pid of a live watchdog loop, or return 1.
running_pid() {
    local pid
    [ -r "$PID_FILE" ] || return 1
    pid=$(cat "$PID_FILE" 2>/dev/null)
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q "camera_watchdog.sh" || return 1
    echo "$pid"
}

# Print a short failure reason, or nothing when the camera is healthy.
# HTTP 200 alone is not enough: ustreamer serves a placeholder JPEG when the
# capture device is wedged, so ask ustreamer whether the source is live.
check_camera() {
    local body code reason state_reason=""

    body=$(curl -s --max-time 10 -w $'\n%{http_code}' "$STATE_URL" 2>/dev/null)
    code=${body##*$'\n'}
    body=${body%$'\n'*}
    if [ "$code" = "200" ]; then
        reason=$(printf '%s' "$body" | python3 -c '
import json, sys
try:
    src = json.load(sys.stdin)["result"]["source"]
except Exception:
    print("state: unparseable")
    raise SystemExit
if not src.get("online"):
    print("state: source offline")
elif not (src.get("captured_fps") or 0) > 0:
    print("state: no frames captured")
' 2>/dev/null)
        [ -n "$reason" ] && { echo "$reason"; return; }
    else
        # The state API is the best signal, but a proxy/slow-start hiccup on it
        # alone should not restart crowsnest, so fall through to the snapshot.
        state_reason="state: HTTP ${code:-000}"
    fi

    # Belt and braces: the snapshot must be a JPEG, not a tiny placeholder.
    body=$(curl -s -o /dev/null --max-time 10 \
        -w $'%{http_code} %{content_type} %{size_download}' "$SNAPSHOT_URL" 2>/dev/null)
    read -r code reason body <<<"$body"
    if [ "$code" != "200" ]; then
        echo "${state_reason:-snapshot: HTTP ${code:-000}}"
        return
    fi
    case "$reason" in
        image/jpeg) ;;
        *) echo "${state_reason:-snapshot: content-type ${reason:-unknown}}"; return ;;
    esac
    if [ "${body:-0}" -lt "$MIN_BYTES" ]; then
        echo "${state_reason:-snapshot: only ${body:-0} bytes (placeholder?)}"
    fi
}

stop_loop() {
    local pid
    if pid=$(running_pid); then
        kill "$pid" 2>/dev/null
        log "watchdog stopped (pid $pid)"
    fi
    rm -f "$PID_FILE"
}

loop() {
    echo $$ >"$PID_FILE"
    log "watchdog started (pid $$): interval ${INTERVAL}s, max_fails $MAX_FAILS, log $LOG_FILE"
    local fails=0 last_restart=0 now reason resp checks=0
    while true; do
        reason=$(check_camera)
        now=$(date +%s)
        checks=$((checks + 1))
        # heartbeat every 30 checks (~30 min) so the log proves the loop is alive
        [ $((checks % 30)) -eq 0 ] && log "heartbeat: healthy (checks: $checks)"
        if [ -z "$reason" ]; then
            [ "$fails" -ge "$MAX_FAILS" ] && log "camera healthy again"
            fails=0
        else
            fails=$((fails + 1))
            log "camera check failed ($reason), consecutive failures: $fails"
            if [ "$fails" -ge "$MAX_FAILS" ]; then
                if [ $((now - last_restart)) -lt "$RESTART_COOLDOWN" ]; then
                    log "skipping restart: last restart was $((now - last_restart))s ago"
                else
                    resp=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
                        -X POST -H 'Content-Type: application/json' -d '{}' "$RESTART_URL")
                    last_restart=$(date +%s)
                    log "crowsnest restart requested, Moonraker returned HTTP $resp"
                fi
                fails=0
            fi
        fi
        sleep "$INTERVAL"
    done
}

case "$1" in
    start)
        if pid=$(running_pid); then
            exit 0                       # already running
        fi
        loop
        ;;
    stop)
        stop_loop
        ;;
    restart)
        stop_loop
        sleep 1
        loop
        ;;
    status)
        if pid=$(running_pid); then
            echo "running (pid $pid), log: $LOG_FILE"
            tail -n 5 "$LOG_FILE" 2>/dev/null
            exit 0
        fi
        echo "not running, log: $LOG_FILE"
        exit 1
        ;;
    check)
        # one-shot health check, useful from the console
        reason=$(check_camera)
        if [ -z "$reason" ]; then
            echo "camera healthy"
            exit 0
        fi
        echo "camera FAILED: $reason"
        exit 1
        ;;
    *)
        echo "usage: $0 {start|stop|restart|status|check}" >&2
        exit 2
        ;;
esac
