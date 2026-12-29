#!/usr/bin/env bash
set -euo pipefail

# Self-contained supervised runner for autonomous GitHub issue-to-PR teamwork.
# Performs a zero-token gh pre-check and only invokes `agy` when eligible
# `agent-ready` issues exist and concurrency slots are free.

if [[ "${ISSUE_TEAMWORK_ENABLED:-true}" != "true" ]]; then
    echo "$(date -Iseconds) Autonomous issue-teamwork disabled (ISSUE_TEAMWORK_ENABLED=${ISSUE_TEAMWORK_ENABLED:-})"
    exit 0
fi

interval_seconds="${ISSUE_TEAMWORK_INTERVAL_SECONDS:-1800}"
if ! [[ "$interval_seconds" =~ ^[0-9]+$ ]] || (( 10#$interval_seconds < 60 )); then
    echo "$(date -Iseconds) Invalid ISSUE_TEAMWORK_INTERVAL_SECONDS=${interval_seconds}; expected integer >= 60" >&2
    exit 1
fi

startup_delay_seconds="${ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS:-30}"
if ! [[ "$startup_delay_seconds" =~ ^[0-9]+$ ]]; then
    echo "$(date -Iseconds) Invalid ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS=${startup_delay_seconds}; expected integer >= 0" >&2
    exit 1
fi

repo="${ISSUE_TEAMWORK_REPO:-dtavana/3d-print-queue}"
repo_dir="${ISSUE_TEAMWORK_REPO_DIR:-${HOME}/src/3d-print-queue}"
project_id="${ISSUE_TEAMWORK_PROJECT_ID:-43afc471-ab1b-4147-9c17-124614e5caf4}"
max_concurrency="${ISSUE_TEAMWORK_MAX_CONCURRENCY:-2}"
print_timeout="${ISSUE_TEAMWORK_PRINT_TIMEOUT:-45m}"
haki_dir="${HAKI_DIR:-${HOME}/src/haki}"
skill_path="${ISSUE_TEAMWORK_SKILL_PATH:-${haki_dir}/skills/issue-teamwork/SKILL.md}"
gh_bin="${GH_BIN:-/usr/local/bin/gh}"
agy_bin="${AGY_BIN:-${HOME}/.local/bin/agy}"
lock_file="${ISSUE_TEAMWORK_LOCK_FILE:-/tmp/issue-teamwork-daemon.lock}"

once=0
if [[ "${1:-}" == "--once" ]]; then
    once=1
fi

log() {
    printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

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

# Ensure single running daemon instance.
exec 9>"$lock_file"
if ! flock -n 9; then
    log "another issue-teamwork instance is already running (lock: ${lock_file}); exiting"
    exit 0
fi

build_prompt() {
    cat <<EOF
Follow ${skill_path} (and its sibling prompt templates triage-prompt.md, implementer-prompt.md, visual-qa-prompt.md, verifier-prompt.md) for repository ${repo} at ${repo_dir}:

1. Poll open issues and open PRs using ${gh_bin}:
   - ${gh_bin} issue list -R ${repo} --state open --label agent-ready --limit 30 --json number,title,body,labels,comments
   - ${gh_bin} issue list -R ${repo} --state open --label in-progress --limit 30 --json number,title,labels
   - ${gh_bin} pr list -R ${repo} --state open --limit 50 --json number,title,body,headRefName,isDraft
2. Enforce concurrency cap of ${max_concurrency} parallel in-progress issues. Skip any issue that already has an open linked PR.
3. Run the 5-stage tiered multi-subagent pipeline for each eligible issue (up to available slots):
   - Stage 1: Triage & Architect (Model: pro, Workspace: inherit) -> questions.md or brief.md.
     If NEEDS_CLARIFICATION: post numbered questions + \`Conversation: \\\`conversation://\$ANTIGRAVITY_CONVERSATION_ID\\\`\` on GitHub and swap agent-ready -> needs-clarification.
   - Stage 2: Implementer (Model: flash, Workspace: share) -> isolated from main@origin, run AGENTS.md quality gates, write report.md.
   - Stage 3: Visual QA / Screenshotter (Model: flash, conditional on frontend/** changes) -> mocked Playwright PNGs with placeholder data only.
   - Stage 4: Verifier & Red-Teamer (Model: pro, read-only) -> inspect diff, security/edge cases, and every PNG via read_file.
   - Stage 5: Fix Loop (flash r1-r2, escalate to pro r3) -> on PASS upload PNGs to pr-assets, push issue-<num>-<slug>, open PR with \`Closes #<num>\` + conversation link, watch CI, swap in-progress -> in-review. If stuck after 3 rounds, comment blocker + conversation link and swap in-progress -> needs-clarification.
4. Never touch ${repo_dir}'s primary active working copy (@). Stop quietly if nothing is eligible.
EOF
}

run_cycle() {
    if [[ ! -d "$repo_dir" ]]; then
        log "skipping: repo directory ${repo_dir} not found"
        return 0
    fi
    if [[ ! -f "$skill_path" ]]; then
        log "skipping: skill file ${skill_path} not found"
        return 0
    fi

    local ready_count in_progress_count
    if ! ready_count="$("$gh_bin" issue list -R "$repo" --state open --label agent-ready --limit 30 --json number --jq 'length' 2>&1)"; then
        log "error querying agent-ready issues for ${repo}: ${ready_count}"
        return 1
    fi
    if ! in_progress_count="$("$gh_bin" issue list -R "$repo" --state open --label in-progress --limit 30 --json number --jq 'length' 2>&1)"; then
        log "error querying in-progress issues for ${repo}: ${in_progress_count}"
        return 1
    fi

    if [[ "$ready_count" -eq 0 ]]; then
        log "idle: 0 agent-ready, ${in_progress_count}/${max_concurrency} in-progress (${repo})"
        return 0
    fi

    if [[ "$in_progress_count" -ge "$max_concurrency" ]]; then
        log "throttled: ${ready_count} agent-ready, ${in_progress_count}/${max_concurrency} in-progress (${repo})"
        return 0
    fi

    if ! "$agy_bin" server status >/dev/null 2>&1; then
        log "agy server not ready yet; deferring dispatch to next cycle"
        return 0
    fi

    local prompt
    prompt="$(build_prompt)"
    log "dispatching fresh agy conversation: ${ready_count} agent-ready, ${in_progress_count}/${max_concurrency} in-progress (${repo})"

    if (
        cd "$repo_dir"
        "$agy_bin" -p --server --project "$project_id" --mode auto --print-timeout "$print_timeout" "$prompt" </dev/null
    ); then
        log "agy run completed successfully"
    else
        log "agy run exited with status $?"
        return 1
    fi
}

if [[ "$once" -eq 1 ]]; then
    run_cycle
    exit $?
fi

if (( 10#$startup_delay_seconds > 0 )); then
    log "waiting ${startup_delay_seconds}s before first issue-teamwork poll..."
    sleep_interruptible "$startup_delay_seconds"
fi

log "starting issue-teamwork for ${repo} (interval=${interval_seconds}s, max_concurrency=${max_concurrency})"
while true; do
    run_cycle || log "cycle failed; continuing after sleep"
    log "next issue-teamwork poll in ${interval_seconds}s"
    sleep_interruptible "$interval_seconds"
done
