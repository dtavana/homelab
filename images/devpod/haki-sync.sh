#!/usr/bin/env bash
set -euo pipefail

if [[ "${HAKI_SYNC_ENABLED:-true}" != "true" ]]; then
    echo "$(date -Iseconds) Automatic haki/dotfiles sync disabled (HAKI_SYNC_ENABLED=${HAKI_SYNC_ENABLED:-})"
    exit 0
fi

interval_seconds="${HAKI_SYNC_INTERVAL_SECONDS:-1800}"
if ! [[ "$interval_seconds" =~ ^[0-9]+$ ]] || (( 10#$interval_seconds < 60 )); then
    echo "$(date -Iseconds) Invalid HAKI_SYNC_INTERVAL_SECONDS=${interval_seconds}; expected integer >= 60" >&2
    exit 1
fi

dotfiles_repo="${DOTFILES_REPO:-https://github.com/dtavana/dotfiles.git}"
haki_dir="${HAKI_DIR:-${HOME}/src/haki}"
chezmoi_source="${HOME}/.local/share/chezmoi"

child_pid=""
cleanup() {
    if [[ -n "$child_pid" ]]; then
        kill -TERM "$child_pid" 2>/dev/null || true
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

run_sync_cycle() {
    if [[ ! -d "$chezmoi_source" ]]; then
        if [[ -n "$dotfiles_repo" ]]; then
            echo "$(date -Iseconds) Initializing chezmoi from ${dotfiles_repo}..."
            if ! chezmoi init --apply --no-tty "$dotfiles_repo"; then
                echo "$(date -Iseconds) Warning: chezmoi init failed" >&2
            fi
        fi
    else
        echo "$(date -Iseconds) Updating chezmoi dotfiles..."
        if ! chezmoi update --no-tty --force; then
            echo "$(date -Iseconds) Warning: chezmoi update failed" >&2
        fi
    fi

    if [[ -f "${haki_dir}/scripts/sync.py" ]]; then
        echo "$(date -Iseconds) Running haki sync.py..."
        if ! python3 "${haki_dir}/scripts/sync.py" --best-effort; then
            echo "$(date -Iseconds) Warning: haki sync.py failed" >&2
        fi
    else
        echo "$(date -Iseconds) Note: ${haki_dir}/scripts/sync.py not present; skipping haki sync"
    fi
}

while true; do
    run_sync_cycle
    echo "$(date -Iseconds) Next haki/dotfiles sync in ${interval_seconds}s"
    sleep_interruptible "$interval_seconds"
done
