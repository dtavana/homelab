#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=pr-previews.sh
source "${script_dir}/pr-previews.sh"

failures=0
assert_eq() {
    local name="$1"
    local expected="$2"
    local actual="$3"
    if [[ "$expected" != "$actual" ]]; then
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$name" "$expected" "$actual" >&2
        failures=$((failures + 1))
    else
        printf 'PASS: %s\n' "$name"
    fi
}

# 1. filter_eligible_prs excludes fork PRs and undeployed drafts, keeps deployed in-flight draft PRs.
prs_fixture='[
  {"number": 10, "isDraft": false, "updatedAt": "2026-12-29T10:00:00Z", "headRepositoryOwner": {"login": "dtavana"}, "headRepository": {"name": "3d-print-queue"}},
  {"number": 11, "isDraft": true,  "updatedAt": "2026-12-29T11:00:00Z", "headRepositoryOwner": {"login": "dtavana"}, "headRepository": {"name": "3d-print-queue"}},
  {"number": 12, "isDraft": true,  "updatedAt": "2026-12-29T12:00:00Z", "headRepositoryOwner": {"login": "dtavana"}, "headRepository": {"name": "3d-print-queue"}},
  {"number": 13, "isDraft": false, "updatedAt": "2026-12-29T13:00:00Z", "headRepositoryOwner": {"login": "someone-else"}, "headRepository": {"name": "3d-print-queue"}},
  {"number": 14, "isDraft": false, "updatedAt": "2026-12-29T14:00:00Z", "headRepositoryOwner": {"login": "dtavana"}, "headRepository": {"name": "other-repo"}}
]'
deployed_fixture='[12]'

eligible_nums="$(filter_eligible_prs "dtavana" "3d-print-queue" "$deployed_fixture" "$prs_fixture" | jq -c '[.[].number]')"
assert_eq "filter_eligible_prs excludes forks and undeployed drafts, keeps deployed draft" "[10,12]" "$eligible_nums"

same_repo_prs="$(filter_same_repo_prs "dtavana" "3d-print-queue" "$prs_fixture")"
same_repo_nums="$(jq -c '[.[].number]' <<<"$same_repo_prs")"
assert_eq "filter_same_repo_prs keeps all same-repo PRs including drafts" "[10,11,12]" "$same_repo_nums"

# 2. find_stale_pr_numbers returns closed/merged PRs only, never open in-flight draft PRs.
stale="$(find_stale_pr_numbers '[10,11,12,99]' "$same_repo_prs" | tr '\n' ' ' | xargs || true)"
assert_eq "find_stale_pr_numbers flags only closed PR 99" "99" "$stale"

# 3. select_active_prs uses sticky/FIFO overflow: keeps deployed PRs even if older, fills remaining by updatedAt desc.
overflow_fixture='[
  {"number": 1, "updatedAt": "2026-12-29T01:00:00Z"},
  {"number": 2, "updatedAt": "2026-12-29T02:00:00Z"},
  {"number": 3, "updatedAt": "2026-12-29T05:00:00Z"},
  {"number": 4, "updatedAt": "2026-12-29T04:00:00Z"},
  {"number": 5, "updatedAt": "2026-12-29T03:00:00Z"}
]'
active_nums="$(select_active_prs 3 '[1,2]' "$overflow_fixture" | jq -c '[.[].number]')"
assert_eq "select_active_prs keeps deployed [1,2] and fills newest remaining [3]" "[1,2,3]" "$active_nums"

active_cap_zero="$(select_active_prs 0 '[1,2]' "$overflow_fixture")"
assert_eq "select_active_prs with cap 0 returns []" "[]" "$active_cap_zero"

# 4. find_preview_comment_id matches only the exact preview marker.
comments_fixture='[
  {"id": 101, "body": "Starting work on #10\n\n<!-- agent:issue-teamwork -->"},
  {"id": 202, "body": "### Preview Environment Ready\n\n<!-- agent:issue-teamwork:preview -->"},
  {"id": 303, "body": "Human comment"}
]'
assert_eq "find_preview_comment_id finds preview comment 202" "202" "$(find_preview_comment_id "$comments_fixture")"

comments_no_preview='[
  {"id": 101, "body": "Starting work on #10\n\n<!-- agent:issue-teamwork -->"}
]'
assert_eq "find_preview_comment_id ignores non-preview agent marker" "" "$(find_preview_comment_id "$comments_no_preview")"

if (( failures > 0 )); then
    printf '\n%d test(s) failed.\n' "$failures" >&2
    exit 1
fi

printf '\nAll tests passed.\n'
