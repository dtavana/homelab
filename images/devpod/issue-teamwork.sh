#!/usr/bin/env bash
set -euo pipefail

# Self-contained supervised runner for autonomous GitHub issue-to-PR teamwork
# and PR review-comment iteration. Performs zero-token gh pre-checks every poll
# interval and reuses one top-level `agy` conversation per issue/PR lifecycle
# (via `--conversation <id>`), falling back to a new conversation if none is
# recorded or present locally, up to max_concurrency.

interval_seconds="${ISSUE_TEAMWORK_INTERVAL_SECONDS:-300}"
startup_delay_seconds="${ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS:-30}"
repo="${ISSUE_TEAMWORK_REPO:-dtavana/3d-print-queue}"
repo_dir="${ISSUE_TEAMWORK_REPO_DIR:-${HOME}/src/3d-print-queue}"
project_id="${ISSUE_TEAMWORK_PROJECT_ID:-43afc471-ab1b-4147-9c17-124614e5caf4}"
max_concurrency="${ISSUE_TEAMWORK_MAX_CONCURRENCY:-2}"
print_timeout="${ISSUE_TEAMWORK_PRINT_TIMEOUT:-45m}"
gemini_home="${GEMINI_HOME:-${HOME}/.gemini}"
haki_dir="${HAKI_DIR:-${HOME}/src/haki}"
skill_path="${ISSUE_TEAMWORK_SKILL_PATH:-${haki_dir}/skills/issue-teamwork/SKILL.md}"
pr_feedback_enabled="${ISSUE_TEAMWORK_PR_FEEDBACK_ENABLED:-true}"
pr_debounce_seconds="${ISSUE_TEAMWORK_PR_DEBOUNCE_SECONDS:-45}"
pr_feedback_prompt_path="${ISSUE_TEAMWORK_PR_FEEDBACK_PROMPT_PATH:-${haki_dir}/skills/issue-teamwork/pr-feedback-prompt.md}"
pr_conflict_resolve_enabled="${ISSUE_TEAMWORK_PR_CONFLICT_RESOLVE_ENABLED:-true}"
pr_conflict_debounce_seconds="${ISSUE_TEAMWORK_PR_CONFLICT_DEBOUNCE_SECONDS:-60}"
pr_rebase_prompt_path="${ISSUE_TEAMWORK_PR_REBASE_PROMPT_PATH:-${haki_dir}/skills/issue-teamwork/pr-rebase-prompt.md}"
gh_bin="${GH_BIN:-/usr/local/bin/gh}"
agy_bin="${AGY_BIN:-${HOME}/.local/bin/agy}"
lock_file="${ISSUE_TEAMWORK_LOCK_FILE:-/tmp/issue-teamwork-daemon.lock}"
lock_dir="${ISSUE_TEAMWORK_LOCK_DIR:-/tmp/issue-teamwork-locks}"

child_pid=""
declare -a worker_pids=()

# Shared jq helpers for single-account GitHub workflows (human and agent share
# the same login, so filtering relies on markers, legacy prefixes, bot flags,
# and non-empty bodies).
read -r -d '' jq_feedback_defs <<'JQ' || true
def is_bot:
    ((.user.type // "") == "Bot") or ((.user.login // "") | endswith("[bot]"));
def trimmed_body:
    (.body // "") | gsub("^\\s+|\\s+$"; "");
def is_agent_body:
    contains("<!-- agent:issue-teamwork")
    or startswith("Starting work on #")
    or startswith("Resolving merge conflicts")
    or startswith("Automated run exited unexpectedly")
    or startswith("Automated run ended")
    or contains("[Open conversation in Antigravity](https://antigravity.google.com/");
def is_human_feedback:
    (is_bot | not) and ((trimmed_body | length) > 0) and ((trimmed_body | is_agent_body) | not);
JQ

log() {
    printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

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

count_active_locks_matching() {
    local prefix="$1"
    local count=0
    local lf
    shopt -s nullglob
    for lf in "${lock_dir}/${prefix}"-*.lock; do
        if ! flock -n "$lf" true 2>/dev/null; then
            count=$((count + 1))
        fi
    done
    shopt -u nullglob
    printf '%d\n' "$count"
}

cleanup_worker_orphans() {
    local scratch_prefix="$1"
    if command -v pgrep >/dev/null 2>&1 && pgrep -f "$scratch_prefix" >/dev/null 2>&1; then
        log "cleaning up orphaned child processes matching ${scratch_prefix}"
        pkill -TERM -f "$scratch_prefix" 2>/dev/null || true
        sleep 1
        pkill -KILL -f "$scratch_prefix" 2>/dev/null || true
    fi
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

# Pure helper: extract the last lowercase Antigravity conversation UUID from
# text (passed as $1 or read from stdin). Matches both Remote Control URLs
# (`?p=c%2F<uuid>`) and the fallback markdown format
# (`[Open Antigravity](https://antigravity.google.com) (`<uuid>`)`).
extract_conversation_id_from_text() {
    local text
    if (( $# > 0 )); then
        text="$1"
    else
        text="$(cat)"
    fi
    jq -R -s -r '
        [
            scan("https://antigravity\\.google\\.com/r/[^)\\s]*\\?p=c%2F([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})|\\[Open Antigravity\\]\\(https://antigravity\\.google\\.com\\)\\s*\\(`([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})`\\)")
            | (.[0] // .[1])
            | ascii_downcase
        ]
        | last // ""
    ' <<<"$text"
}

# Pure helper: extract unique lowercase Antigravity conversation UUIDs from a
# GitHub comments JSON array, ordered newest-first (newline-separated).
# Only considers agent-authored comment bodies.
extract_conversation_id_from_comments() {
    local comments_json="${1:-[]}"
    printf '%s\n' "$comments_json" | jq -r "
        ${jq_feedback_defs}
        [
            sort_by(.created_at // \"\")
            | reverse[]
            | select((trimmed_body | length) > 0 and (trimmed_body | is_agent_body))
            | .body
            | [
                scan(\"https://antigravity\\\\.google\\\\.com/r/[^)\\\\s]*\\\\?p=c%2F([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})|\\\\[Open Antigravity\\\\]\\\\(https://antigravity\\\\.google\\\\.com\\\\)\\\\s*\\\\(\`([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\`\\\\)\")
                | (.[0] // .[1])
                | ascii_downcase
              ]
            | reverse[]
        ]
        | reduce .[] as \$id ([]; if index(\$id) then . else . + [\$id] end)
        | .[]
    "
}

# Pure helper: extract the linked GitHub issue number from a PR head branch
# name (preferred: `issue-<num>-...`) or PR body (`Closes/Fixes/Resolves #<num>`).
extract_linked_issue_number() {
    local head_ref="${1:-}"
    local pr_body="${2:-}"
    if [[ "$head_ref" =~ ^issue-([0-9]+)- ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    jq -R -s -r '
        capture("(?i)(?:closes|fixes|resolves)\\s+#(?<num>[0-9]+)\\b").num // ""
    ' <<<"$pr_body" 2>/dev/null || true
}

conversation_exists_locally() {
    local conv_id="${1:-}"
    [[ -n "$conv_id" ]] || return 1
    "$agy_bin" conversations list 2>/dev/null | awk -v id="$conv_id" 'tolower($1) == tolower(id) { found=1; exit } END { exit !found }'
}

resolve_issue_conversation_id() {
    local num="$1"
    local comments_json cid
    comments_json="$(fetch_paginated_json "repos/${repo}/issues/${num}/comments" || echo '[]')"
    while IFS= read -r cid; do
        [[ -z "$cid" ]] && continue
        if conversation_exists_locally "$cid"; then
            printf '%s\n' "$cid"
            return 0
        fi
    done < <(extract_conversation_id_from_comments "$comments_json")
    return 0
}

resolve_pr_conversation_id() {
    local pr_num="$1"
    local head_ref="$2"
    local pr_body="${3:-}"
    local ic_json="${4:-[]}"
    local cid body_cid linked_num linked_cid

    while IFS= read -r cid; do
        [[ -z "$cid" ]] && continue
        if conversation_exists_locally "$cid"; then
            printf '%s\n' "$cid"
            return 0
        fi
    done < <(extract_conversation_id_from_comments "$ic_json")

    body_cid="$(extract_conversation_id_from_text "$pr_body")"
    if [[ -n "$body_cid" ]] && conversation_exists_locally "$body_cid"; then
        printf '%s\n' "$body_cid"
        return 0
    fi

    linked_num="$(extract_linked_issue_number "$head_ref" "$pr_body")"
    if [[ -n "$linked_num" ]]; then
        linked_cid="$(resolve_issue_conversation_id "$linked_num" || true)"
        if [[ -n "$linked_cid" ]]; then
            printf '%s\n' "$linked_cid"
            return 0
        fi
    fi
    return 0
}

# Pure helper: analyze three GitHub REST JSON arrays for a PR (issue comments,
# inline review comments, reviews) and emit:
#   {"watermark":"<iso-or-empty>","unaddressed_count":<n>,"latest_human_ts":"<iso-or-empty>"}
analyze_pr_feedback() {
    local issue_comments_json="${1:-[]}"
    local review_comments_json="${2:-[]}"
    local reviews_json="${3:-[]}"
    printf '%s\n%s\n%s\n' "$issue_comments_json" "$review_comments_json" "$reviews_json" | jq -s -c "
        ${jq_feedback_defs}
        .[0] as \$issue_comments
        | .[1] as \$review_comments
        | .[2] as \$reviews
        | ([
            \$issue_comments[]?
            | (.body // \"\")
            | scan(\"<!-- agent:issue-teamwork:(?:addressed-through|failed-at)=([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) -->\")
            | .[0]
          ] | if length > 0 then max else \"\" end) as \$watermark
        | ([
            (\$issue_comments[]? | . + {ts: (.created_at // \"\")}),
            (\$review_comments[]? | . + {ts: (.created_at // \"\")}),
            (\$reviews[]? | select((.state // \"\") != \"PENDING\") | . + {ts: (.submitted_at // \"\")})
          ]
          | map(select((.ts | length) > 0 and is_human_feedback and (\$watermark == \"\" or .ts > \$watermark)))
        ) as \$unaddressed
        | {
            watermark: \$watermark,
            unaddressed_count: (\$unaddressed | length),
            latest_human_ts: (\$unaddressed | map(.ts) | if length > 0 then max else \"\" end)
          }
    "
}

# Pure helper: evaluate a GitHub REST PR detail object, issue comments array,
# and live base-branch tip SHA, emitting:
#   {"state":"conflict|clean|unknown|already_attempted|not_eligible","base_ref":"...","base_sha":"...","head_sha":"...","attempted_key":"<base_sha>:<head_sha>"}
analyze_pr_conflict() {
    local pr_detail_json="${1:-}"
    local issue_comments_json="${2:-}"
    local base_tip_sha="${3:-}"
    [[ -n "$pr_detail_json" ]] || pr_detail_json='{}'
    [[ -n "$issue_comments_json" ]] || issue_comments_json='[]'
    printf '%s\n%s\n' "$pr_detail_json" "$issue_comments_json" | jq -s -c --arg base_tip_sha "$base_tip_sha" '
        (if (.[0] | type) == "object" then .[0] else {} end) as $pr
        | (if (.[1] | type) == "array" then .[1] else [] end) as $comments
        | ($pr.base.ref // "") as $base_ref
        | ($pr.head.sha // "") as $head_sha
        | ($base_tip_sha + ":" + $head_sha) as $key
        | ("<!-- agent:issue-teamwork:rebased-onto=" + $key + " -->") as $ok_marker
        | ("<!-- agent:issue-teamwork:failed-rebase=" + $key + " -->") as $fail_marker
        | (if (($pr.head | type) == "object") and ($pr.head | has("repo")) and ($pr.head.repo == null) then true else false end) as $deleted_fork
        | (if ((($pr.head.repo.full_name // "") != "") and (($pr.base.repo.full_name // "") != "") and ($pr.head.repo.full_name != $pr.base.repo.full_name)) then true else false end) as $cross_repo_fork
        | (if ($pr.state // "") != "open"
              or ($pr.draft // false) == true
              or $head_sha == ""
              or $base_ref == ""
              or $base_tip_sha == ""
              or $deleted_fork
              or $cross_repo_fork
           then "not_eligible"
           elif $pr.mergeable == null or ($pr.mergeable_state // "") == "unknown"
           then "unknown"
           elif $pr.mergeable == false and ($pr.mergeable_state // "") == "dirty"
           then (
             if any($comments[]?; ((.body // "") | (contains($ok_marker) or contains($fail_marker))))
             then "already_attempted"
             else "conflict"
             end
           )
           else "clean"
           end) as $state
        | {
            state: $state,
            base_ref: $base_ref,
            base_sha: $base_tip_sha,
            head_sha: $head_sha,
            attempted_key: $key
          }
    '
}

# Pure helper: return the created_at timestamp of the latest non-empty comment
# on an issue if (and only if) it is human feedback (non-bot, non-agent).
clarification_latest_human_ts() {
    local issue_comments_json="${1:-[]}"
    printf '%s\n' "$issue_comments_json" | jq -r "
        ${jq_feedback_defs}
        map(select(((.created_at // \"\") | length) > 0 and ((trimmed_body | length) > 0)))
        | sort_by(.created_at)
        | last // null
        | if . != null and is_human_feedback then .created_at else \"\" end
    "
}

fetch_paginated_json() {
    local endpoint="$1"
    "$gh_bin" api "$endpoint" --paginate 2>/dev/null | jq -s 'add // []'
}

requeue_answered_clarifications() {
    local prs_json="$1"
    local clarification_json
    if ! clarification_json="$("$gh_bin" issue list -R "$repo" --state open --label needs-clarification --limit 30 --json number,title,labels 2>&1)"; then
        log "error querying needs-clarification issues for ${repo}: ${clarification_json}"
        return 0
    fi

    local count
    count="$(jq 'length' <<<"$clarification_json")"
    if [[ "$count" -eq 0 ]]; then
        return 0
    fi

    local now_epoch requeued=0
    now_epoch="$(date -u +%s)"
    while IFS=$'\t' read -r num has_ready has_in_progress; do
        [[ -z "$num" ]] && continue
        if [[ "$has_ready" == "true" || "$has_in_progress" == "true" ]]; then
            continue
        fi
        if issue_has_open_pr "$num" "$prs_json"; then
            continue
        fi
        if ! flock -n "${lock_dir}/issue-${num}.lock" true 2>/dev/null; then
            continue
        fi

        local comments_json latest_human_ts latest_epoch age_seconds
        if ! comments_json="$(fetch_paginated_json "repos/${repo}/issues/${num}/comments")"; then
            log "issue #${num}: failed to fetch comments for clarification check; skipping"
            continue
        fi
        latest_human_ts="$(clarification_latest_human_ts "$comments_json")"
        if [[ -z "$latest_human_ts" ]]; then
            continue
        fi
        if ! latest_epoch="$(date -u -d "$latest_human_ts" +%s 2>/dev/null)"; then
            log "issue #${num}: unable to parse comment timestamp ${latest_human_ts}; skipping"
            continue
        fi
        age_seconds=$(( now_epoch - latest_epoch ))
        if (( age_seconds < 10#$pr_debounce_seconds )); then
            log "issue #${num}: clarification reply at ${latest_human_ts} debouncing (${age_seconds}s/${pr_debounce_seconds}s)"
            continue
        fi

        if "$gh_bin" issue edit "$num" -R "$repo" --remove-label needs-clarification --add-label agent-ready >/dev/null 2>&1; then
            log "issue #${num}: requeued needs-clarification -> agent-ready after human reply (${latest_human_ts})"
            requeued=$((requeued + 1))
        else
            log "issue #${num}: failed to requeue needs-clarification -> agent-ready"
        fi
    done < <(jq -r 'sort_by(.number)[] | [.number, ((.labels | map(.name) | index("agent-ready")) != null | tostring), ((.labels | map(.name) | index("in-progress")) != null | tostring)] | @tsv' <<<"$clarification_json")

    if (( requeued > 0 )); then
        # Brief pause so GitHub's label search index reflects newly added agent-ready.
        sleep 2
    fi
}

build_issue_prompt() {
    local num="$1"
    local title="$2"
    local conv_url_base="$3"
    local resumed_conv_id="${4:-}"
    local link_instructions
    if [[ -n "$conv_url_base" ]]; then
        link_instructions="Format every conversation link as: [Open conversation in Antigravity](${conv_url_base}\$ANTIGRAVITY_CONVERSATION_ID) (never bare conversation://)."
    else
        link_instructions="Format every conversation link as: [Open Antigravity](https://antigravity.google.com) (\`\$ANTIGRAVITY_CONVERSATION_ID\`) (never bare conversation://)."
    fi
    local resume_note=""
    local title_step
    if [[ -n "$resumed_conv_id" ]]; then
        resume_note=$'\n'"Resumed conversation: ${resumed_conv_id} (prior context for #${num} is already in this conversation)."
        title_step="1. Keep this resumed conversation's existing lifecycle title/tags (do not overwrite it with a transient action title)."
    else
        title_step="1. Immediately rename this top-level conversation via ConversationService/UpdateConversation to:
   - title: \"Issue #${num}: ${title}\"
   - tags: [\"issue-teamwork\"]"
    fi

    cat <<EOF
You are running in **single-issue mode** following ${skill_path} (and its sibling prompt templates triage-prompt.md, implementer-prompt.md, visual-qa-prompt.md, verifier-prompt.md) for GitHub issue #${num} in ${repo} at ${repo_dir}.

Issue title: ${title}${resume_note}

Required steps:
${title_step}
2. ${link_instructions}
3. End **every** GitHub comment you post with \`<!-- agent:issue-teamwork -->\` on its own last line so single-account automation never confuses agent posts with human replies.
4. Immediately post the mandatory "Starting work" comment on #${num} using ${gh_bin} (the issue is already labeled \`in-progress\`), including the clickable Antigravity link so the reviewer can watch progress live.
5. Execute the 5-stage tiered multi-subagent pipeline strictly for #${num}:
   - Stage 1: Triage & Architect (Model: pro, Workspace: inherit) -> questions.md or brief.md.
     If NEEDS_CLARIFICATION: post numbered questions + clickable Antigravity link + \`<!-- agent:issue-teamwork -->\` on #${num}, swap labels (remove agent-ready & in-progress, add needs-clarification), and stop.
   - Stage 2: Implementer (Model: flash) -> isolated from main@origin. For JJ_Git repos where \`Workspace: "share"\` is unsupported, check \`jj --no-pager workspace list\` (forgetting any stale \`issue-${num}-ws\` and removing \`/tmp/issue-teamwork/issue-${num}/ws\` first), run \`jj --no-pager git fetch\` and \`jj --no-pager workspace add --name issue-${num}-ws -r main@origin /tmp/issue-teamwork/issue-${num}/ws\` as separate commands, and pass that workspace path with \`Workspace: "inherit"\`. Run AGENTS.md quality gates and write report.md.
   - Stage 3: Visual QA / Screenshotter (Model: flash, conditional on frontend/** changes) -> mocked Playwright PNGs with placeholder data only. Launch Vite directly (never \`npx\`), detached with process-group teardown, and bound capture with \`timeout 180\`.
   - Stage 4: Verifier & Red-Teamer (Model: pro, read-only) -> inspect diff, security/edge cases, and every PNG via read_file.
   - Stage 5: Fix Loop (flash r1-r2, escalate to pro r3) -> on PASS upload PNGs to pr-assets, push issue-${num}-<slug>, open PR with \`Closes #${num}\` + clickable Antigravity link, watch CI, swap in-progress -> in-review. If stuck after 3 rounds, post blocker + clickable Antigravity link + \`<!-- agent:issue-teamwork -->\` and swap in-progress -> needs-clarification.
6. Never touch ${repo_dir}'s primary active working copy (@).
EOF
}

build_pr_feedback_prompt() {
    local pr_num="$1"
    local title="$2"
    local head_ref="$3"
    local prev_watermark="$4"
    local target_ts="$5"
    local conv_url_base="$6"
    local resumed_conv_id="${7:-}"
    local link_instructions
    if [[ -n "$conv_url_base" ]]; then
        link_instructions="Format every conversation link as: [Open conversation in Antigravity](${conv_url_base}\$ANTIGRAVITY_CONVERSATION_ID) (never bare conversation://)."
    else
        link_instructions="Format every conversation link as: [Open Antigravity](https://antigravity.google.com) (\`\$ANTIGRAVITY_CONVERSATION_ID\`) (never bare conversation://)."
    fi
    local resume_note=""
    local title_step
    if [[ -n "$resumed_conv_id" ]]; then
        resume_note=$'\n'"Resumed conversation: ${resumed_conv_id} (prior issue/PR context is already in this conversation)."
        title_step="1. Keep this resumed conversation's existing lifecycle title (do not overwrite it with \"review feedback\"), or if updating via ConversationService/UpdateConversation use title \"PR #${pr_num}: ${title}\" with tags [\"issue-teamwork\", \"pr-feedback\"]."
    else
        title_step="1. Immediately rename this top-level conversation via ConversationService/UpdateConversation to:
   - title: \"PR #${pr_num}: ${title}\"
   - tags: [\"issue-teamwork\", \"pr-feedback\"]"
    fi

    cat <<EOF
You are running in **PR review-feedback mode** following ${pr_feedback_prompt_path} and ${skill_path} (plus sibling templates implementer-prompt.md, visual-qa-prompt.md, verifier-prompt.md) for pull request #${pr_num} (branch \`${head_ref}\`) in ${repo} at ${repo_dir}.

PR title: ${title}${resume_note}
Previous watermark: ${prev_watermark:-<none>}
Target timestamp: ${target_ts}
Scratch directory: /tmp/issue-teamwork/pr-${pr_num}/
gh binary: ${gh_bin}

Required steps:
${title_step}
2. ${link_instructions}
3. Post a brief "Addressing review feedback" PR comment with the clickable Antigravity link ending with \`<!-- agent:issue-teamwork -->\` (do NOT emit \`addressed-through\` yet).
4. Collect and filter unaddressed human review feedback with timestamp \`> prev_watermark\` and \`<= ${target_ts}\` from all three REST feeds (issue comments, inline review comments, non-PENDING reviews), evaluate technically against the codebase, implement valid fixes in isolated \`jj\` workspace \`pr-${pr_num}-ws\` at \`/tmp/issue-teamwork/pr-${pr_num}/ws\` rooted at \`${head_ref}@origin\`, run quality gates (and Stage 3 Visual QA if \`frontend/**\` changed), verify with Stage 4 Verifier (\`pro\`), push \`${head_ref}\`, watch CI, and reply inline to each addressed diff thread (ending with \`<!-- agent:issue-teamwork -->\`).
5. Post one final top-level PR summary comment with the clickable Antigravity link and ending on its own last line with:
   \`<!-- agent:issue-teamwork:addressed-through=${target_ts} -->\`
6. Forget \`pr-${pr_num}-ws\`, remove \`/tmp/issue-teamwork/pr-${pr_num}/\`, and never touch ${repo_dir}'s primary active working copy (@).
EOF
}

build_pr_conflict_prompt() {
    local pr_num="$1"
    local title="$2"
    local head_ref="$3"
    local base_ref="$4"
    local base_sha="$5"
    local head_sha="$6"
    local conv_url_base="$7"
    local resumed_conv_id="${8:-}"
    local link_instructions
    if [[ -n "$conv_url_base" ]]; then
        link_instructions="Format every conversation link as: [Open conversation in Antigravity](${conv_url_base}\$ANTIGRAVITY_CONVERSATION_ID) (never bare conversation://)."
    else
        link_instructions="Format every conversation link as: [Open Antigravity](https://antigravity.google.com) (\`\$ANTIGRAVITY_CONVERSATION_ID\`) (never bare conversation://)."
    fi
    local resume_note=""
    local title_step
    if [[ -n "$resumed_conv_id" ]]; then
        resume_note=$'\n'"Resumed conversation: ${resumed_conv_id} (prior issue/PR context is already in this conversation)."
        title_step="1. Keep this resumed conversation's existing lifecycle title (do not overwrite it with \"resolve merge conflicts\"), or if updating via ConversationService/UpdateConversation use title \"PR #${pr_num}: ${title}\" with tags [\"issue-teamwork\", \"pr-conflict\"]."
    else
        title_step="1. Immediately rename this top-level conversation via ConversationService/UpdateConversation to:
   - title: \"PR #${pr_num}: ${title}\"
   - tags: [\"issue-teamwork\", \"pr-conflict\"]"
    fi

    cat <<EOF
You are running in **PR conflict-resolution mode** following ${pr_rebase_prompt_path} and ${skill_path} (plus sibling templates implementer-prompt.md, visual-qa-prompt.md, verifier-prompt.md) for pull request #${pr_num} (branch \`${head_ref}\`, base \`${base_ref}\`) in ${repo} at ${repo_dir}.

PR title: ${title}${resume_note}
Base ref: ${base_ref}
Base tip SHA: ${base_sha}
Pre-rebase head SHA: ${head_sha}
Scratch directory: /tmp/issue-teamwork/pr-${pr_num}/
gh binary: ${gh_bin}

Required steps:
${title_step}
2. ${link_instructions}
3. Post a brief "Resolving merge conflicts" PR comment with the clickable Antigravity link ending with \`<!-- agent:issue-teamwork -->\` (do NOT emit \`rebased-onto\` or \`failed-rebase\` yet).
4. Fetch PR details (and linked issue intent if referenced), create isolated \`jj\` workspace \`pr-${pr_num}-ws\` at \`/tmp/issue-teamwork/pr-${pr_num}/ws\` (checking \`jj --no-pager bookmark list --tracked ${head_ref}\` and tracking \`${head_ref}@origin\` if untracked), rebase \`${base_ref}@origin..@\` onto \`${base_ref}@origin\` with \`-o\` (never \`-A\`), resolve conflicts oldest-first preserving both \`${base_ref}\` and PR intent, run applicable quality gates (and Stage 3 Visual QA if UI files conflicted or were affected), verify with Stage 4 Verifier (\`pro\`), push \`${head_ref}\` (after \`--dry-run\`), and watch CI.
5. Post one final top-level PR summary comment with the clickable Antigravity link and ending on its own last line with:
   \`<!-- agent:issue-teamwork:rebased-onto=${base_sha}:${head_sha} -->\`
   (Or, if genuinely blocked on a product decision, unexpected immutability, or failed verification after 3 rounds, end with \`<!-- agent:issue-teamwork:failed-rebase=${base_sha}:${head_sha} -->\`.)
6. Forget \`pr-${pr_num}-ws\`, remove \`/tmp/issue-teamwork/pr-${pr_num}/\`, and never touch ${repo_dir}'s primary active working copy (@).
EOF
}

run_issue_worker() {
    local num="$1"
    local title="$2"
    local conv_url_base="$3"
    local issue_lock="${lock_dir}/issue-${num}.lock"

    exec 9>&-
    exec 8>"$issue_lock"
    if ! flock -n 8; then
        log "issue #${num}: skipped (lock held by active worker)"
        return 0
    fi

    local conv_id prompt
    conv_id="$(resolve_issue_conversation_id "$num" || true)"
    prompt="$(build_issue_prompt "$num" "$title" "$conv_url_base" "$conv_id")"

    local -a agy_args=(--project "$project_id" --dangerously-skip-permissions --print-timeout "$print_timeout")
    if [[ -n "$conv_id" ]]; then
        agy_args+=(--conversation "$conv_id")
        log "issue #${num}: resuming agy conversation ${conv_id} (${title})"
    else
        log "issue #${num}: spawning top-level agy conversation (${title})"
    fi

    local rc=0
    if (
        cd "$repo_dir"
        "$agy_bin" "${agy_args[@]}" -p="$prompt" </dev/null
    ); then
        log "issue #${num}: agy conversation completed (exit 0)"
    else
        rc=$?
        log "issue #${num}: agy conversation exited with status ${rc}"
    fi

    cleanup_worker_orphans "/tmp/issue-teamwork/issue-${num}/"

    # Unconditional safety check: `agy --print-timeout` exits with status 0, so
    # check for an orphaned `in-progress` label with no open PR regardless of rc.
    local labels_json open_prs_json
    labels_json="$("$gh_bin" issue view "$num" -R "$repo" --json labels --jq '[.labels[].name]' 2>/dev/null || echo '[]')"
    open_prs_json="$("$gh_bin" pr list -R "$repo" --state open --limit 50 --json number,title,body,headRefName 2>/dev/null || echo '[]')"
    if jq -e 'index("in-progress") != null' >/dev/null <<<"$labels_json" && ! issue_has_open_pr "$num" "$open_prs_json"; then
        local fallback_link="[Open Antigravity](https://antigravity.google.com)"
        local comment_body
        if (( rc == 0 )); then
            log "issue #${num}: agy exited 0 while still in-progress with no open PR (likely --print-timeout ${print_timeout}); moving to needs-clarification"
            comment_body="Automated run ended (likely hit \`--print-timeout ${print_timeout}\`) before opening a PR. Moved to \`needs-clarification\`; reply or re-add \`agent-ready\` to retry."
        else
            log "issue #${num}: agy exited ${rc} while still in-progress with no open PR; moving to needs-clarification"
            comment_body="Automated run exited unexpectedly (status \`${rc}\`) before opening a PR. Moved to \`needs-clarification\`; reply or re-add \`agent-ready\` to retry."
        fi
        "$gh_bin" issue comment "$num" -R "$repo" --body "${comment_body}

${fallback_link}

<!-- agent:issue-teamwork -->" >/dev/null 2>&1 || true
        "$gh_bin" issue edit "$num" -R "$repo" --remove-label in-progress --add-label needs-clarification >/dev/null 2>&1 || true
    fi
}

run_pr_feedback_worker() {
    local pr_num="$1"
    local title="$2"
    local head_ref="$3"
    local prev_watermark="$4"
    local target_ts="$5"
    local conv_url_base="$6"
    local pr_body="${7:-}"
    local ic_json="${8:-[]}"
    local pr_lock="${lock_dir}/pr-${pr_num}.lock"

    exec 9>&-
    exec 8>"$pr_lock"
    if ! flock -n 8; then
        log "pr #${pr_num}: skipped (lock held by active worker)"
        return 0
    fi

    local conv_id prompt
    conv_id="$(resolve_pr_conversation_id "$pr_num" "$head_ref" "$pr_body" "$ic_json" || true)"
    prompt="$(build_pr_feedback_prompt "$pr_num" "$title" "$head_ref" "$prev_watermark" "$target_ts" "$conv_url_base" "$conv_id")"

    local -a agy_args=(--project "$project_id" --dangerously-skip-permissions --print-timeout "$print_timeout")
    if [[ -n "$conv_id" ]]; then
        agy_args+=(--conversation "$conv_id")
        log "pr #${pr_num}: resuming agy conversation ${conv_id} for feedback through ${target_ts} (${title})"
    else
        log "pr #${pr_num}: spawning top-level agy conversation for feedback through ${target_ts} (${title})"
    fi

    local rc=0
    if (
        cd "$repo_dir"
        "$agy_bin" "${agy_args[@]}" -p="$prompt" </dev/null
    ); then
        log "pr #${pr_num}: agy conversation completed (exit 0)"
    else
        rc=$?
        log "pr #${pr_num}: agy conversation exited with status ${rc}"
    fi

    cleanup_worker_orphans "/tmp/issue-teamwork/pr-${pr_num}/"

    # Unconditional watermark safety net: if the worker crashed, timed out
    # (exit 0), or omitted the addressed-through marker, record failed-at so
    # the daemon does not loop infinitely on the same comments.
    local comments_json marker="<!-- agent:issue-teamwork:addressed-through=${target_ts} -->"
    comments_json="$(fetch_paginated_json "repos/${repo}/issues/${pr_num}/comments" || echo '[]')"
    if ! jq -e --arg marker "$marker" 'any(.[]; (.body // "") | contains($marker))' >/dev/null <<<"$comments_json"; then
        local fallback_link="[Open Antigravity](https://antigravity.google.com)"
        local body
        if (( rc == 0 )); then
            body="Automated run ended (likely hit \`--print-timeout ${print_timeout}\` or exited without completing feedback through \`${target_ts}\`). Post a follow-up comment to retry."
        else
            body="Automated run exited unexpectedly (status \`${rc}\`) while addressing review feedback through \`${target_ts}\`. Post a follow-up comment to retry."
        fi
        log "pr #${pr_num}: missing addressed-through marker for ${target_ts}; posting failed-at fallback"
        "$gh_bin" pr comment "$pr_num" -R "$repo" --body "${body}

${fallback_link}

<!-- agent:issue-teamwork:failed-at=${target_ts} -->" >/dev/null 2>&1 || true
    fi
}

run_pr_conflict_worker() {
    local pr_num="$1"
    local title="$2"
    local head_ref="$3"
    local base_ref="$4"
    local base_sha="$5"
    local head_sha="$6"
    local conv_url_base="$7"
    local pr_body="${8:-}"
    local ic_json="${9:-[]}"
    local pr_lock="${lock_dir}/pr-${pr_num}.lock"

    exec 9>&-
    exec 8>"$pr_lock"
    if ! flock -n 8; then
        log "pr #${pr_num}: skipped conflict resolution (lock held by active worker)"
        return 0
    fi

    local conv_id prompt
    conv_id="$(resolve_pr_conversation_id "$pr_num" "$head_ref" "$pr_body" "$ic_json" || true)"
    prompt="$(build_pr_conflict_prompt "$pr_num" "$title" "$head_ref" "$base_ref" "$base_sha" "$head_sha" "$conv_url_base" "$conv_id")"

    local -a agy_args=(--project "$project_id" --dangerously-skip-permissions --print-timeout "$print_timeout")
    if [[ -n "$conv_id" ]]; then
        agy_args+=(--conversation "$conv_id")
        log "pr #${pr_num}: resuming agy conversation ${conv_id} to resolve conflicts against ${base_ref}@${base_sha:0:8} (${title})"
    else
        log "pr #${pr_num}: spawning top-level agy conversation to resolve conflicts against ${base_ref}@${base_sha:0:8} (${title})"
    fi

    local rc=0
    if (
        cd "$repo_dir"
        "$agy_bin" "${agy_args[@]}" -p="$prompt" </dev/null
    ); then
        log "pr #${pr_num}: conflict-resolution agy conversation completed (exit 0)"
    else
        rc=$?
        log "pr #${pr_num}: conflict-resolution agy conversation exited with status ${rc}"
    fi

    cleanup_worker_orphans "/tmp/issue-teamwork/pr-${pr_num}/"

    # Unconditional watermark safety net: if the worker crashed, timed out
    # (exit 0), or omitted both rebased-onto and failed-rebase markers, record
    # failed-rebase so the daemon does not loop infinitely on the same SHAs.
    local comments_json ok_marker="<!-- agent:issue-teamwork:rebased-onto=${base_sha}:${head_sha} -->" fail_marker="<!-- agent:issue-teamwork:failed-rebase=${base_sha}:${head_sha} -->"
    comments_json="$(fetch_paginated_json "repos/${repo}/issues/${pr_num}/comments" || echo '[]')"
    if ! jq -e --arg ok "$ok_marker" --arg fail "$fail_marker" 'any(.[]; (.body // "") | (contains($ok) or contains($fail)))' >/dev/null <<<"$comments_json"; then
        local fallback_link="[Open Antigravity](https://antigravity.google.com)"
        local body
        if (( rc == 0 )); then
            body="Automated merge-conflict resolution run ended (likely hit \`--print-timeout ${print_timeout}\` or exited before completing rebase onto \`${base_ref}@${base_sha:0:8}\`). Push a new commit or post a comment to retry."
        else
            body="Automated merge-conflict resolution run exited unexpectedly (status \`${rc}\`) before completing rebase onto \`${base_ref}@${base_sha:0:8}\`. Push a new commit or post a comment to retry."
        fi
        log "pr #${pr_num}: missing rebased-onto/failed-rebase marker for ${base_sha:0:8}:${head_sha:0:8}; posting failed-rebase fallback"
        "$gh_bin" pr comment "$pr_num" -R "$repo" --body "${body}

${fallback_link}

${fail_marker}" >/dev/null 2>&1 || true
    fi
}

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

    local prs_json
    if ! prs_json="$("$gh_bin" pr list -R "$repo" --state open --limit 50 --json number,title,body,headRefName,baseRefName,isDraft,labels 2>&1)"; then
        log "error querying open PRs for ${repo}: ${prs_json}"
        return 1
    fi

    requeue_answered_clarifications "$prs_json"

    local ready_json in_progress_count issue_locks pr_locks active_issue_count active_count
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
    issue_locks="$(count_active_locks_matching issue)"
    pr_locks="$(count_active_locks_matching pr)"
    if (( issue_locks > in_progress_count )); then
        active_issue_count="$issue_locks"
    else
        active_issue_count="$in_progress_count"
    fi
    active_count=$(( active_issue_count + pr_locks ))

    local slots=$(( max_concurrency - active_count ))
    if (( slots <= 0 )); then
        log "throttled: ${ready_count} agent-ready, ${active_count}/${max_concurrency} active (gh=${in_progress_count}, issue_locks=${issue_locks}, pr_locks=${pr_locks}) (${repo})"
        return 0
    fi

    local agy_checked=0
    local agy_ready=0
    local conv_url_base=""
    ensure_agy_ready() {
        if (( agy_checked == 1 )); then
            return "$(( agy_ready == 1 ? 0 : 1 ))"
        fi
        agy_checked=1
        if "$agy_bin" server status >/dev/null 2>&1; then
            agy_ready=1
            conv_url_base="$(resolve_conv_url_base)"
            return 0
        fi
        log "agy server not ready yet; deferring dispatch to next cycle"
        return 1
    }

    local dispatched=0
    while IFS=$'\t' read -r num has_in_progress has_needs_clarification title; do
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

        if ! ensure_agy_ready; then
            return 0
        fi

        # Dedup check 4: atomic GitHub label claim BEFORE spawning agy.
        local -a edit_args=(issue edit "$num" -R "$repo" --remove-label agent-ready --add-label in-progress)
        if [[ "$has_needs_clarification" == "true" ]]; then
            edit_args+=(--remove-label needs-clarification)
        fi
        if ! "$gh_bin" "${edit_args[@]}" >/dev/null 2>&1; then
            log "issue #${num}: failed to claim in-progress label; skipping"
            continue
        fi

        run_issue_worker "$num" "$title" "$conv_url_base" &
        worker_pids+=("$!")
        dispatched=$((dispatched + 1))
        log "issue #${num}: claimed and dispatched (${dispatched}/${slots} slots used)"
    done < <(jq -r 'sort_by(.number)[] | [.number, ((.labels | map(.name) | index("in-progress")) != null | tostring), ((.labels | map(.name) | index("needs-clarification")) != null | tostring), (.title | gsub("[\t\r\n]+"; " "))] | @tsv' <<<"$ready_json")

    local pr_candidates=0
    local check_pr_feedback=0
    local check_pr_conflicts=0
    if [[ "$pr_feedback_enabled" == "true" ]] && [[ -f "$pr_feedback_prompt_path" ]]; then
        check_pr_feedback=1
    fi
    if [[ "$pr_conflict_resolve_enabled" == "true" ]] && [[ -f "$pr_rebase_prompt_path" ]]; then
        check_pr_conflicts=1
    fi

    if (( (check_pr_feedback == 1 || check_pr_conflicts == 1) && dispatched < slots )); then
        local now_epoch
        now_epoch="$(date -u +%s)"
        local -A base_tip_sha_cache=()
        local -A base_tip_date_cache=()
        while IFS=$'\t' read -r pr_num head_ref base_ref pr_title; do
            [[ -z "$pr_num" ]] && continue
            if (( dispatched >= slots )); then
                break
            fi
            pr_candidates=$((pr_candidates + 1))

            if ! flock -n "${lock_dir}/pr-${pr_num}.lock" true 2>/dev/null; then
                log "pr #${pr_num}: skipped (local lock already held)"
                continue
            fi

            local ic_json pr_body
            if ! ic_json="$(fetch_paginated_json "repos/${repo}/issues/${pr_num}/comments")"; then
                log "pr #${pr_num}: failed to fetch issue comments; skipping"
                continue
            fi
            pr_body="$(jq -r --argjson n "$pr_num" '.[] | select(.number == $n) | .body // ""' <<<"$prs_json")"

            if (( check_pr_feedback == 1 )); then
                local rc_json rv_json analysis watermark unaddressed_count latest_human_ts latest_epoch age_seconds
                if ! rc_json="$(fetch_paginated_json "repos/${repo}/pulls/${pr_num}/comments")"; then
                    log "pr #${pr_num}: failed to fetch review comments; skipping"
                    continue
                fi
                if ! rv_json="$(fetch_paginated_json "repos/${repo}/pulls/${pr_num}/reviews")"; then
                    log "pr #${pr_num}: failed to fetch reviews; skipping"
                    continue
                fi

                analysis="$(analyze_pr_feedback "$ic_json" "$rc_json" "$rv_json")"
                unaddressed_count="$(jq -r '.unaddressed_count' <<<"$analysis")"
                if (( unaddressed_count > 0 )); then
                    watermark="$(jq -r '.watermark' <<<"$analysis")"
                    latest_human_ts="$(jq -r '.latest_human_ts' <<<"$analysis")"
                    if ! latest_epoch="$(date -u -d "$latest_human_ts" +%s 2>/dev/null)"; then
                        log "pr #${pr_num}: unable to parse latest feedback timestamp ${latest_human_ts}; skipping"
                        continue
                    fi
                    age_seconds=$(( now_epoch - latest_epoch ))
                    if (( age_seconds < 10#$pr_debounce_seconds )); then
                        log "pr #${pr_num}: ${unaddressed_count} new comment(s) debouncing (${age_seconds}s/${pr_debounce_seconds}s)"
                        continue
                    fi

                    if ! ensure_agy_ready; then
                        return 0
                    fi

                    run_pr_feedback_worker "$pr_num" "$pr_title" "$head_ref" "$watermark" "$latest_human_ts" "$conv_url_base" "$pr_body" "$ic_json" &
                    worker_pids+=("$!")
                    dispatched=$((dispatched + 1))
                    log "pr #${pr_num}: dispatched for ${unaddressed_count} comment(s) through ${latest_human_ts} (${dispatched}/${slots} slots used)"
                    continue
                fi
            fi

            if (( check_pr_conflicts == 1 )); then
                local base_tip_sha="${base_tip_sha_cache[$base_ref]:-}"
                local base_tip_date="${base_tip_date_cache[$base_ref]:-}"
                if [[ -z "$base_tip_sha" ]]; then
                    local base_commit_info
                    if base_commit_info="$("$gh_bin" api "repos/${repo}/commits/${base_ref}" --jq '[(.sha // ""), (.commit.committer.date // .commit.author.date // "")] | @tsv' 2>/dev/null)"; then
                        IFS=$'\t' read -r base_tip_sha base_tip_date <<<"$base_commit_info"
                    fi
                    if [[ -z "$base_tip_sha" ]]; then
                        base_tip_sha_cache["$base_ref"]="__ERR__"
                        base_tip_date_cache["$base_ref"]=""
                        log "pr #${pr_num}: failed to resolve live tip SHA for base branch ${base_ref}; skipping conflict check"
                        continue
                    fi
                    base_tip_sha_cache["$base_ref"]="$base_tip_sha"
                    base_tip_date_cache["$base_ref"]="$base_tip_date"
                elif [[ "$base_tip_sha" == "__ERR__" ]]; then
                    continue
                fi

                local pr_detail_json conflict_analysis conflict_state head_sha
                pr_detail_json="$("$gh_bin" api "repos/${repo}/pulls/${pr_num}" 2>/dev/null || true)"
                if [[ -z "$pr_detail_json" ]]; then
                    log "pr #${pr_num}: failed to fetch PR detail for conflict check; skipping"
                    continue
                fi
                conflict_analysis="$(analyze_pr_conflict "$pr_detail_json" "$ic_json" "$base_tip_sha")"
                conflict_state="$(jq -r '.state' <<<"$conflict_analysis")"
                if [[ "$conflict_state" == "unknown" ]]; then
                    sleep_interruptible 2
                    pr_detail_json="$("$gh_bin" api "repos/${repo}/pulls/${pr_num}" 2>/dev/null || true)"
                    if [[ -n "$pr_detail_json" ]]; then
                        conflict_analysis="$(analyze_pr_conflict "$pr_detail_json" "$ic_json" "$base_tip_sha")"
                        conflict_state="$(jq -r '.state' <<<"$conflict_analysis")"
                    fi
                fi

                if [[ "$conflict_state" == "conflict" ]]; then
                    if [[ -n "$base_tip_date" ]]; then
                        local base_epoch base_age
                        if base_epoch="$(date -u -d "$base_tip_date" +%s 2>/dev/null)"; then
                            base_age=$(( now_epoch - base_epoch ))
                            if (( base_age > -300 && base_age < 10#$pr_conflict_debounce_seconds )); then
                                log "pr #${pr_num}: conflict against ${base_ref}@${base_tip_sha:0:8} debouncing (${base_age}s/${pr_conflict_debounce_seconds}s)"
                                continue
                            fi
                        fi
                    fi

                    if ! ensure_agy_ready; then
                        return 0
                    fi

                    head_sha="$(jq -r '.head_sha' <<<"$conflict_analysis")"
                    run_pr_conflict_worker "$pr_num" "$pr_title" "$head_ref" "$base_ref" "$base_tip_sha" "$head_sha" "$conv_url_base" "$pr_body" "$ic_json" &
                    worker_pids+=("$!")
                    dispatched=$((dispatched + 1))
                    log "pr #${pr_num}: dispatched conflict resolution against ${base_ref}@${base_tip_sha:0:8} (head=${head_sha:0:8}, ${dispatched}/${slots} slots used)"
                elif [[ "$conflict_state" == "unknown" ]]; then
                    log "pr #${pr_num}: mergeability still unknown; will recheck next cycle"
                fi
            fi
        done < <(jq -r '
            map(select((.isDraft | not) and ((.headRefName // "") != "") and ((.baseRefName // "") != "") and (((.headRefName // "") | startswith("issue-")) or ((.labels // [] | map(.name) | index("agent-iterate")) != null))))
            | sort_by(.number)[]
            | [.number, (.headRefName // ""), (.baseRefName // ""), (.title | gsub("[\t\r\n]+"; " "))]
            | @tsv
        ' <<<"$prs_json")
    fi

    if (( dispatched == 0 )); then
        log "idle: ${ready_count} agent-ready, ${pr_candidates} pr(s) scanned, ${active_count}/${max_concurrency} active (gh=${in_progress_count}, issue_locks=${issue_locks}, pr_locks=${pr_locks}) (${repo})"
    fi
}

main() {
    if [[ "${ISSUE_TEAMWORK_ENABLED:-true}" != "true" ]]; then
        echo "$(date -Iseconds) Autonomous issue-teamwork disabled (ISSUE_TEAMWORK_ENABLED=${ISSUE_TEAMWORK_ENABLED:-})"
        exit 0
    fi

    if ! [[ "$interval_seconds" =~ ^[0-9]+$ ]] || (( 10#$interval_seconds < 60 )); then
        echo "$(date -Iseconds) Invalid ISSUE_TEAMWORK_INTERVAL_SECONDS=${interval_seconds}; expected integer >= 60" >&2
        exit 1
    fi

    if ! [[ "$startup_delay_seconds" =~ ^[0-9]+$ ]]; then
        echo "$(date -Iseconds) Invalid ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS=${startup_delay_seconds}; expected integer >= 0" >&2
        exit 1
    fi

    if ! [[ "$pr_debounce_seconds" =~ ^[0-9]+$ ]]; then
        echo "$(date -Iseconds) Invalid ISSUE_TEAMWORK_PR_DEBOUNCE_SECONDS=${pr_debounce_seconds}; expected integer >= 0" >&2
        exit 1
    fi

    if ! [[ "$pr_conflict_debounce_seconds" =~ ^[0-9]+$ ]]; then
        echo "$(date -Iseconds) Invalid ISSUE_TEAMWORK_PR_CONFLICT_DEBOUNCE_SECONDS=${pr_conflict_debounce_seconds}; expected integer >= 0" >&2
        exit 1
    fi

    local once=0
    if [[ "${1:-}" == "--once" ]]; then
        once=1
    fi

    mkdir -p "$lock_dir"
    trap cleanup TERM INT

    # Ensure single running daemon instance.
    exec 9>"$lock_file"
    if ! flock -n 9; then
        log "another issue-teamwork instance is already running (lock: ${lock_file}); exiting"
        exit 0
    fi

    if [[ "$once" -eq 1 ]]; then
        run_cycle
        local local_rc=$?
        local pid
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

    log "starting issue-teamwork for ${repo} (interval=${interval_seconds}s, max_concurrency=${max_concurrency}, pr_feedback=${pr_feedback_enabled}, debounce=${pr_debounce_seconds}s, pr_conflict_resolve=${pr_conflict_resolve_enabled}, conflict_debounce=${pr_conflict_debounce_seconds}s)"
    while true; do
        run_cycle || log "cycle failed; continuing after sleep"
        log "next issue-teamwork poll in ${interval_seconds}s"
        sleep_interruptible "$interval_seconds"
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
