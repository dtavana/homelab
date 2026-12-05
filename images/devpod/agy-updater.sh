#!/usr/bin/env bash
set -euo pipefail

if [[ "${AGY_AUTO_UPDATE_ENABLED:-true}" != "true" ]]; then
    echo "$(date -Iseconds) Automatic Antigravity CLI updates disabled (AGY_AUTO_UPDATE_ENABLED=${AGY_AUTO_UPDATE_ENABLED:-})"
    exit 0
fi

update_hour="${AGY_AUTO_UPDATE_HOUR:-4}"
if ! [[ "$update_hour" =~ ^[0-9]+$ ]] || (( 10#$update_hour < 0 || 10#$update_hour > 23 )); then
    echo "$(date -Iseconds) Invalid AGY_AUTO_UPDATE_HOUR=${update_hour}; expected an integer from 0 to 23" >&2
    exit 1
fi
printf -v padded_hour '%02d' "$((10#$update_hour))"

child_pid=""
cleanup() {
    if [[ -n "$child_pid" ]]; then
        kill "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
    fi
    exit 0
}
trap cleanup TERM INT

sleep_interruptible() {
    sleep "$1" &
    child_pid=$!
    wait "$child_pid"
    child_pid=""
}

while true; do
    now_epoch="$(date +%s)"
    target_epoch="$(date -d "today ${padded_hour}:00:00" +%s)"
    if (( target_epoch <= now_epoch )); then
        target_epoch="$(date -d "tomorrow ${padded_hour}:00:00" +%s)"
    fi
    sleep_seconds=$(( target_epoch - now_epoch ))
    next_run="$(date -d "@${target_epoch}" -Iseconds)"
    echo "$(date -Iseconds) Next scheduled Antigravity CLI update check at ${next_run} (in ${sleep_seconds}s)"

    sleep_interruptible "$sleep_seconds"

    echo "$(date -Iseconds) Running scheduled Antigravity CLI update check..."
    if ! /usr/local/bin/devpod-agy-update; then
        echo "$(date -Iseconds) Scheduled Antigravity CLI update check failed" >&2
    fi

    sleep_interruptible 65
done
