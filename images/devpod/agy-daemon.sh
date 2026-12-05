#!/usr/bin/env bash
set -euo pipefail

user_home="${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}"
if [[ -z "$user_home" ]]; then
    echo "$(date -Iseconds) Unable to determine home directory" >&2
    exit 1
fi

local_bin="${user_home}/.local/bin"
agy_bin="${local_bin}/agy"
gemini_home="${GEMINI_HOME:-${user_home}/.gemini}"
lock_file="${gemini_home}/antigravity-cli/.agy-update.lock"
work_dir="${AGY_WORK_DIR:-${user_home}/src}"

export HOME="$user_home"
export PATH="${local_bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export AGY_CLI_DISABLE_AUTO_UPDATE="true"

mkdir -p "$local_bin" "$(dirname "$lock_file")"

child_pid=""
cleanup() {
    if [[ -n "$child_pid" ]]; then
        kill -TERM "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
    fi
    exit 0
}
trap cleanup TERM INT

(
    flock -w 180 9
    if [[ ! -x "$agy_bin" ]]; then
        rm -f "$agy_bin"
        echo "$(date -Iseconds) Installing Antigravity CLI into ${local_bin}"
        timeout 180 bash -c 'curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir "$1"' _ "$local_bin"
    elif [[ "${AGY_UPDATE_ON_START:-true}" == "true" ]]; then
        echo "$(date -Iseconds) Checking for Antigravity CLI updates on startup..."
        if ! env -u AGY_CLI_DISABLE_AUTO_UPDATE timeout 120 "$agy_bin" update; then
            echo "$(date -Iseconds) Warning: agy update failed; starting existing binary" >&2
        fi
    fi
) 9>"$lock_file"

if [[ ! -x "$agy_bin" ]]; then
    echo "$(date -Iseconds) Antigravity CLI binary not found at ${agy_bin}" >&2
    exit 1
fi

if [[ ! -d "$work_dir" ]]; then
    work_dir="$user_home"
fi

version="$("$agy_bin" --version 2>/dev/null || echo unknown)"
echo "$(date -Iseconds) Starting Antigravity daemon (${version}) in ${work_dir}"
cd "$work_dir"

notified_unauthenticated=false
while true; do
    "$agy_bin" remote-control serve &
    child_pid=$!
    rc=0
    wait "$child_pid" || rc=$?
    child_pid=""

    if [[ "$rc" -eq 3 ]]; then
        if [[ "$notified_unauthenticated" == "false" ]]; then
            echo "$(date -Iseconds) Antigravity CLI is not signed in; run 'agy' to authenticate (rechecking every 30s)"
            notified_unauthenticated=true
        fi
        sleep 30 &
    else
        notified_unauthenticated=false
        echo "$(date -Iseconds) Antigravity daemon exited with code ${rc}; restarting in 15s" >&2
        sleep 15 &
    fi
    child_pid=$!
    wait "$child_pid" || true
    child_pid=""
done
