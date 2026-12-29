#!/usr/bin/env bash
set -euo pipefail

# Self-contained supervised runner for autonomous GitHub issue-to-PR teamwork.
# Performs a zero-token gh pre-check every poll interval and spawns one separate
# top-level `agy` conversation per eligible `agent-ready` issue up to max_concurrency.

if [[ "${ISSUE_TEAMWORK_ENABLED:-true}" != "true" ]]; then
    echo "$(date -Iseconds) Autonomous issue-teamwork disabled (ISSUE_TEAMWORK_ENABLED=${ISSUE_TEAMWORK_ENABLED:-})"
    exit 0
fi

interval_seconds="${ISSUE_TEAMWORK_INTERVAL_SECONDS:-300}"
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
gemini_home="${GEMINI_HOME:-${HOME}/.gemini}"
haki_dir="${HAKI_DIR:-${HOME}/src/haki}"
skill_path="${ISSUE_TEAMWORK_SKILL_PATH:-${haki_dir}/skills/issue-teamwork/SKILL.md}"
gh_bin="${GH_BIN:-/usr/local/bin/gh}"
agy_bin="${AGY_BIN:-${HOME}/.local/bin/agy}"
lock_file="${ISSUE_TEAMWORK_LOCK_FILE:-/tmp/issue-teamwork-daemon.lock}"
lock_dir="${ISSUE_TEAMWORK_LOCK_DIR:-/tmp/issue-teamwork-locks}"

once=0
if [[ "${1:-}" == "--once" ]]; then
    once=1
fi

log() {
    printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

mkdir -p "$lock_dir"

child_pid=""
declare -a worker_pids=()

cleanup() {
    if [[ -n "$child_pid" ]]; then
        kill -TERM "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
    fi
    local pid
    for pid in "${worker_pids[@]:-}"; do
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done
    exit 0
}
trap cleanup TERM INT

sleep_interruptible() {
    sleep "$1" 9>&- &
    child_pid=$!
    wait "$child_pid"
    child_pid=""
}

reap_workers() {
    local -a alive=()
    local pid
    for pid in "${worker_pids[@]:-}"; do
        if [[ -z "$pid" ]]; then
            continue
        fi
        if kill -0 "$pid" 2>/dev/null; then
            alive+=("$pid")
        else
            wait "$pid" 2>/dev/null || true
        fi
    done
    worker_pids=("${alive[@]:-}")
}

count_active_locks() {
    local count=0
    local lf
    shopt -s nullglob
    for lf in "${lock_dir}"/issue-*.lock; do
        if ! flock -n "$lf" true 2>/dev/null; then
            count=$((count + 1))
        fi
    done
    shopt -u nullglob
    printf '%d\n' "$count"
}

resolve_conv_url_base() {
    local state_file="${gemini_home}/antigravity-cli/daemon/remote_control_v2.json"
    if [[ ! -r "$state_file" ]]; then
        return 0
    fi
    local instance_id
    # Read only the non-secret instanceId field; never touch or log token.
    instance_id="$(jq -r '.instanceId // empty' "$state_file" 2>/dev/null || true)"
    if [[ -n "$instance_id" ]]; then
        printf 'https://antigravity.google.com/r/%s?p=c%%2F\n' "$instance_id"
    fi
}

issue_has_open_pr() {
    local num="$1"
    local prs_json="$2"
    jq -e --arg num "$num" '
        any(.[];
            ((.headRefName // "") | startswith("issue-" + $num + "-"))
            or (((.title // "") + "\n" + (.body // "")) | test("(?i)(closes|fixes|resolves)\\s+#" + $num + "\\b"))
            or (((.title // "") + "\n" + (.body // "")) | test("#" + $num + "\\b"))
        )
    ' >/dev/null <<<"$prs_json"
}

build_issue_prompt() {
    local num="$1"
    local title="$2"
    local conv_url_base="$3"
    local link_instructions
    if [[ -n "$conv_url_base" ]]; then
        link_instructions="Format every conversation link as: [Open conversation in Antigravity](${conv_url_base}\$ANTIGRAVITY_CONVERSATION_ID) (never bare conversation://)."
    else
        link_instructions="Format every conversation link as: [Open Antigravity](https://antigravity.google.com) (\`\$ANTIGRAVITY_CONVERSATION_ID\`) (never bare conversation://)."
    fi

    cat <<EOF
You are running in **single-issue mode** following ${skill_path} (and its sibling prompt templates triage-prompt.md, implementer-prompt.md, visual-qa-prompt.md, verifier-prompt.md) for GitHub issue #${num} in ${repo} at ${repo_dir}.

Issue title: ${title}

Required steps:
1. Immediately rename this top-level conversation via ConversationService/UpdateConversation to:
   - title: "Issue #${num}: ${title}"
   - tags: ["issue-teamwork"]
2. ${link_instructions}
3. Immediately post the mandatory "Starting work" comment on #${num} using ${gh_bin} (the issue is already labeled \`in-progress\`), including the clickable Antigravity link so the reviewer can watch progress live.
4. Execute the 5-stage tiered multi-subagent pipeline strictly for #${num}:
   - Stage 1: Triage & Architect (Model: pro, Workspace: inherit) -> questions.md or brief.md.
     If NEEDS_CLARIFICATION: post numbered questions + clickable Antigravity link on #${num}, swap labels (remove agent-ready & in-progress, add needs-clarification), and stop.
   - Stage 2: Implementer (Model: flash, Workspace: share) -> isolated from main@origin, run AGENTS.md quality gates, write report.md.
   - Stage 3: Visual QA / Screenshotter (Model: flash, conditional on frontend/** changes) -> mocked Playwright PNGs with placeholder data only.
   - Stage 4: Verifier & Red-Teamer (Model: pro, read-only) -> inspect diff, security/edge cases, and every PNG via read_file.
   - Stage 5: Fix Loop (flash r1-r2, escalate to pro r3) -> on PASS upload PNGs to pr-assets, push issue-${num}-<slug>, open PR with \`Closes #${num}\` + clickable Antigravity link, watch CI, swap in-progress -> in-review. If stuck after 3 rounds, post blocker + clickable Antigravity link and swap in-progress -> needs-clarification.
5. Never touch ${repo_dir}'s primary active working copy (@).
EOF
}

run_issue_worker() {
    local num="$1"
    local title="$2"
    local conv_url_base="$3"
    local issue_lock="${lock_dir}/issue-${num}.lock"
    local prompt
    prompt="$(build_issue_prompt "$num" "$title" "$conv_url_base")"

    exec 9>&-
    exec 8>"$issue_lock"
    if ! flock -n 8; then
        log "issue #${num}: skipped (lock held by active worker)"
        return 0
    fi

    log "issue #${num}: spawning top-level agy conversation (${title})"
    if (
        cd "$repo_dir"
        "$agy_bin" --project "$project_id" --dangerously-skip-permissions --print-timeout "$print_timeout" -p="$prompt" </dev/null
    ); then
        log "issue #${num}: agy conversation completed successfully"
    else
        local rc=$?
        log "issue #${num}: agy conversation exited with status ${rc}"
        # Crash/timeout safety: avoid leaving an orphaned in-progress label with no PR.
        local labels_json open_prs_json
        labels_json="$("$gh_bin" issue view "$num" -R "$repo" --json labels --jq '[.labels[].name]' 2>/dev/null || echo '[]')"
        open_prs_json="$("$gh_bin" pr list -R "$repo" --state open --limit 50 --json number,title,body,headRefName 2>/dev/null || echo '[]')"
        if jq -e 'index("in-progress") != null' >/dev/null <<<"$labels_json" && ! issue_has_open_pr "$num" "$open_prs_json"; then
            local fallback_link="[Open Antigravity](https://antigravity.google.com)"
            "$gh_bin" issue comment "$num" -R "$repo" --body "Automated run exited unexpectedly (status \`${rc}\`) before opening a PR. Moved to \`needs-clarification\`; re-add \`agent-ready\` to retry.

${fallback_link}" >/dev/null 2>&1 || true
            "$gh_bin" issue edit "$num" -R "$repo" --remove-label in-progress --add-label needs-clarification >/dev/null 2>&1 || true
        fi
    fi
}

# Ensure single running daemon instance.
exec 9>"$lock_file"
if ! flock -n 9; then
    log "another issue-teamwork instance is already running (lock: ${lock_file}); exiting"
    exit 0
fi

run_cycle() {
    reap_workers

    if [[ ! -d "$repo_dir" ]]; then
        log "skipping: repo directory ${repo_dir} not found"
        return 0
    fi
    if [[ ! -f "$skill_path" ]]; then
        log "skipping: skill file ${skill_path} not found"
        return 0
    fi

    local ready_json in_progress_count local_active active_count prs_json
    if ! ready_json="$("$gh_bin" issue list -R "$repo" --state open --label agent-ready --limit 30 --json number,title,labels 2>&1)"; then
        log "error querying agent-ready issues for ${repo}: ${ready_json}"
        return 1
    fi
    if ! in_progress_count="$("$gh_bin" issue list -R "$repo" --state open --label in-progress --limit 30 --json number --jq 'length' 2>&1)"; then
        log "error querying in-progress issues for ${repo}: ${in_progress_count}"
        return 1
    fi

    local ready_count
    ready_count="$(jq 'length' <<<"$ready_json")"
    local_active="$(count_active_locks)"
    if (( local_active > in_progress_count )); then
        active_count="$local_active"
    else
        active_count="$in_progress_count"
    fi

    if [[ "$ready_count" -eq 0 ]]; then
        log "idle: 0 agent-ready, ${active_count}/${max_concurrency} active (gh=${in_progress_count}, locks=${local_active}) (${repo})"
        return 0
    fi

    local slots=$(( max_concurrency - active_count ))
    if (( slots <= 0 )); then
        log "throttled: ${ready_count} agent-ready, ${active_count}/${max_concurrency} active (gh=${in_progress_count}, locks=${local_active}) (${repo})"
        return 0
    fi

    if ! prs_json="$("$gh_bin" pr list -R "$repo" --state open --limit 50 --json number,title,body,headRefName 2>&1)"; then
        log "error querying open PRs for ${repo}: ${prs_json}"
        return 1
    fi

    if ! "$agy_bin" server status >/dev/null 2>&1; then
        log "agy server not ready yet; deferring dispatch to next cycle"
        return 0
    fi

    local conv_url_base
    conv_url_base="$(resolve_conv_url_base)"

    local dispatched=0
    while IFS=$'\t' read -r num title has_in_progress; do
        [[ -z "$num" ]] && continue
        if (( dispatched >= slots )); then
            break
        fi

        # Dedup check 1: already labeled in-progress.
        if [[ "$has_in_progress" == "true" ]]; then
            log "issue #${num}: skipped (already has in-progress label)"
            continue
        fi

        # Dedup check 2: already has an open linked PR.
        if issue_has_open_pr "$num" "$prs_json"; then
            log "issue #${num}: skipped (open PR already references #${num})"
            continue
        fi

        # Dedup check 3: per-issue local flock is already held.
        if ! flock -n "${lock_dir}/issue-${num}.lock" true 2>/dev/null; then
            log "issue #${num}: skipped (local lock already held)"
            continue
        fi

        # Dedup check 4: atomic GitHub label claim BEFORE spawning agy.
        if ! "$gh_bin" issue edit "$num" -R "$repo" --remove-label agent-ready --add-label in-progress >/dev/null 2>&1; then
            log "issue #${num}: failed to claim in-progress label; skipping"
            continue
        fi

        run_issue_worker "$num" "$title" "$conv_url_base" &
        worker_pids+=("$!")
        dispatched=$((dispatched + 1))
        log "issue #${num}: claimed and dispatched (${dispatched}/${slots} slots used)"
    done < <(jq -r 'sort_by(.number)[] | [.number, (.title | gsub("[\t\r\n]+"; " ")), ((.labels | map(.name) | index("in-progress")) != null | tostring)] | @tsv' <<<"$ready_json")

    if (( dispatched == 0 )); then
        log "idle: ${ready_count} agent-ready skipped by deduplication, ${active_count}/${max_concurrency} active (${repo})"
    fi
}

if [[ "$once" -eq 1 ]]; then
    run_cycle
    local_rc=$?
    for pid in "${worker_pids[@]:-}"; do
        if [[ -n "$pid" ]]; then
            wait "$pid" || true
        fi
    done
    exit "$local_rc"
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
