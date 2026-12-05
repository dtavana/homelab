#!/usr/bin/env bash
set -euo pipefail

user_name="${USER_NAME:-dev}"
if [[ "$(id -u)" -eq 0 ]]; then
    exec runuser -u "$user_name" -- "$0" "$@"
fi

usage() {
    cat <<'EOF'
Usage: devpod-agy-update [--force-restart | --no-restart]

Install or update the persistent Antigravity CLI binary (~/.local/bin/agy) and
restart the supervised agy daemon if the running process uses an older binary.
EOF
}

force_restart=false
no_restart=false

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --force-restart)
            force_restart=true
            ;;
        --no-restart)
            no_restart=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

if [[ "$force_restart" == "true" && "$no_restart" == "true" ]]; then
    echo "Cannot combine --force-restart and --no-restart" >&2
    exit 2
fi

user_home="${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}"
if [[ -z "$user_home" ]]; then
    echo "$(date -Iseconds) Unable to determine home directory" >&2
    exit 1
fi

local_bin="${user_home}/.local/bin"
agy_bin="${local_bin}/agy"
gemini_home="${GEMINI_HOME:-${user_home}/.gemini}"
lock_file="${gemini_home}/antigravity-cli/.agy-update.lock"
supervisor_conf="${SUPERVISOR_CONF:-/etc/supervisor/supervisord.conf}"
supervisor_sock="${SUPERVISOR_SOCK:-/run/supervisor.sock}"

export HOME="$user_home"
export PATH="${local_bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

mkdir -p "$local_bin" "$(dirname "$lock_file")"

before_inode="$(stat -L -c '%d:%i' "$agy_bin" 2>/dev/null || true)"

(
    flock -w 180 9
    if [[ ! -x "$agy_bin" ]]; then
        rm -f "$agy_bin"
        echo "$(date -Iseconds) Installing Antigravity CLI into ${local_bin}"
        timeout 180 bash -c 'curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir "$1"' _ "$local_bin"
    else
        before_version="$("$agy_bin" --version 2>/dev/null || echo unknown)"
        echo "$(date -Iseconds) Checking for Antigravity CLI updates (current: ${before_version})"
        env -u AGY_CLI_DISABLE_AUTO_UPDATE timeout 120 "$agy_bin" update
        after_version="$("$agy_bin" --version 2>/dev/null || echo unknown)"
        echo "$(date -Iseconds) Antigravity CLI update check finished (version: ${after_version})"
    fi
) 9>"$lock_file"

after_inode="$(stat -L -c '%d:%i' "$agy_bin" 2>/dev/null || true)"

if [[ "$no_restart" == "true" ]]; then
    exit 0
fi

if ! command -v supervisorctl >/dev/null 2>&1 || [[ ! -S "$supervisor_sock" ]]; then
    echo "$(date -Iseconds) Supervisor is not running; skipping agy daemon restart"
    exit 0
fi

find_agy_pid() {
    local sup_pid="$1"
    if [[ "$(cat "/proc/${sup_pid}/comm" 2>/dev/null || true)" == "agy" ]]; then
        echo "$sup_pid"
        return 0
    fi
    pgrep -P "$sup_pid" -x agy 2>/dev/null | head -n1 || true
}

daemon_pid="$(supervisorctl -c "$supervisor_conf" pid agy 2>/dev/null || echo 0)"
daemon_pid="${daemon_pid//[[:space:]]/}"

agy_pid=""
restart_reason=""
if [[ "$force_restart" == "true" ]]; then
    restart_reason="--force-restart requested"
elif ! [[ "$daemon_pid" =~ ^[1-9][0-9]*$ ]]; then
    restart_reason="agy daemon is not running"
else
    agy_pid="$(find_agy_pid "$daemon_pid")"
    if [[ -n "$agy_pid" ]]; then
        proc_inode="$(stat -L -c '%d:%i' "/proc/${agy_pid}/exe" 2>/dev/null || true)"
        proc_link="$(readlink "/proc/${agy_pid}/exe" 2>/dev/null || true)"
        if [[ -z "$proc_inode" || "$after_inode" != "$proc_inode" || "$proc_link" == *" (deleted)" ]]; then
            restart_reason="running agy process (pid ${agy_pid}) differs from ${agy_bin}"
        fi
    elif [[ -n "$before_inode" && "$before_inode" != "$after_inode" ]]; then
        restart_reason="agy binary updated while waiting for sign-in"
    fi
fi

if [[ -n "$restart_reason" ]]; then
    echo "$(date -Iseconds) Restarting agy daemon (${restart_reason})"
    supervisorctl -c "$supervisor_conf" restart agy
elif [[ -n "$agy_pid" ]]; then
    echo "$(date -Iseconds) Running agy daemon (pid ${agy_pid}) already matches ${agy_bin}; no restart needed"
else
    echo "$(date -Iseconds) agy daemon is waiting for sign-in and ${agy_bin} did not change; no restart needed"
fi
