#!/usr/bin/env bash
set -euo pipefail

# Deterministic reconciler for ephemeral PrintQueue PR preview environments.
# Zero LLM tokens: polls open same-repo PRs on PR_PREVIEWS_REPO, deploys
# isolated preview pods (PrintQueue + ephemeral Postgres 16 native sidecar)
# with internal-only HTTPRoutes, posts/updates a single PR preview comment,
# and garbage-collects closed/merged PRs.

enabled="${PR_PREVIEWS_ENABLED:-true}"
interval_seconds="${PR_PREVIEWS_INTERVAL_SECONDS:-60}"
startup_delay_seconds="${PR_PREVIEWS_STARTUP_DELAY_SECONDS:-30}"
repo="${PR_PREVIEWS_REPO:-dtavana/3d-print-queue}"
namespace="${PR_PREVIEWS_NAMESPACE:-printqueue-previews-system}"
image_repo="${PR_PREVIEWS_IMAGE_REPO:-ghcr.io/dtavana/3d-print-queue}"
domain_suffix="${PR_PREVIEWS_DOMAIN_SUFFIX:-internal.dtavana.dev}"
host_prefix="${PR_PREVIEWS_HOST_PREFIX:-prints-pr-}"
max_active="${PR_PREVIEWS_MAX_ACTIVE:-8}"
wait_timeout_seconds="${PR_PREVIEWS_WAIT_TIMEOUT_SECONDS:-180}"
daemon_wait_timeout_seconds="${PR_PREVIEWS_DAEMON_WAIT_TIMEOUT_SECONDS:-60}"
lock_file="${PR_PREVIEWS_LOCK_FILE:-/tmp/pr-previews-daemon.lock}"
gh_bin="${GH_BIN:-/usr/local/bin/gh}"
kubectl_bin="${KUBECTL_BIN:-/usr/local/bin/kubectl}"
preview_marker="<!-- agent:issue-teamwork:preview -->"

child_pid=""

log() {
    printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

cleanup() {
    if [[ -n "$child_pid" ]]; then
        kill -TERM "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
    fi
    exit 0
}

sleep_interruptible() {
    sleep "$1" 9>&- &
    child_pid=$!
    wait "$child_pid"
    child_pid=""
}

# Pure helper: filter open PRs to same-repo PRs that are either non-draft
# or already deployed (prevents premature GC of in-flight draft PRs).
# Args: <owner> <repo_name> <deployed_prs_json_array> <prs_json_array>
filter_eligible_prs() {
    local owner="$1"
    local repo_name="$2"
    local deployed_json="${3:-[]}"
    local prs_json="${4:-[]}"
    printf '%s\n%s\n' "$deployed_json" "$prs_json" | jq -s -c \
        --arg owner "$owner" \
        --arg repo_name "$repo_name" '
        (.[0] // [] | map(tonumber)) as $deployed
        | (.[1] // [])
        | map(select(
            (.number | tonumber) as $num
            | ((.headRepositoryOwner.login // "") | ascii_downcase) == ($owner | ascii_downcase)
            and ((.headRepository.name // "") | ascii_downcase) == ($repo_name | ascii_downcase)
            and (((.isDraft // false) | not) or ($deployed | index($num) != null))
        ))
    '
}

# Pure helper: filter open PRs to same-repo PRs (including drafts).
# Args: <owner> <repo_name> <prs_json_array>
filter_same_repo_prs() {
    local owner="$1"
    local repo_name="$2"
    local prs_json="${3:-[]}"
    jq -c \
        --arg owner "$owner" \
        --arg repo_name "$repo_name" '
        (. // [])
        | map(select(
            ((.headRepositoryOwner.login // "") | ascii_downcase) == ($owner | ascii_downcase)
            and ((.headRepository.name // "") | ascii_downcase) == ($repo_name | ascii_downcase)
        ))
    ' <<<"$prs_json"
}

# Pure helper: sticky/FIFO active selection up to max_active.
# Keeps already-deployed eligible PRs first, then fills remaining slots by
# updatedAt descending (ties broken by PR number ascending).
# Args: <max_active> <deployed_prs_json_array> <eligible_prs_json_array>
select_active_prs() {
    local cap="$1"
    local deployed_json="${2:-[]}"
    local eligible_json="${3:-[]}"
    printf '%s\n%s\n' "$deployed_json" "$eligible_json" | jq -s -c \
        --argjson cap "$cap" '
        if $cap <= 0 then
            []
        else
            (.[0] // [] | map(tonumber)) as $deployed
            | (.[1] // []) as $eligible
            | ($eligible | map(select((.number | tonumber) as $num | $deployed | index($num) != null)) | sort_by(.number | tonumber)) as $keep
            | ($eligible | map(select((.number | tonumber) as $num | $deployed | index($num) == null)) | sort_by([(.updatedAt // ""), ((.number | tonumber) * -1)]) | reverse) as $candidates
            | ($keep + $candidates)[0:$cap]
        end
    '
}

# Pure helper: return newline-separated PR numbers present in deployed_prs_json
# that are no longer in open_same_repo_prs_json.
# Args: <deployed_prs_json_array> <open_same_repo_prs_json_array>
find_stale_pr_numbers() {
    local deployed_json="${1:-[]}"
    local open_json="${2:-[]}"
    printf '%s\n%s\n' "$deployed_json" "$open_json" | jq -s -r '
        (.[0] // [] | map(tonumber) | unique) as $deployed
        | (.[1] // [] | map(.number | tonumber)) as $open
        | $deployed
        | map(select(. as $num | $open | index($num) == null))
        | sort[]
    '
}

# Pure helper: return the numeric ID of the first comment containing the
# exact preview marker (ignores regular <!-- agent:issue-teamwork --> comments).
# Args: <comments_json_array>
find_preview_comment_id() {
    local comments_json="${1:-[]}"
    jq -r --arg marker "$preview_marker" '
        (. // [])
        | map(select((.body // "") | contains($marker)))
        | first // null
        | if . != null then (.id | tostring) else "" end
    ' <<<"$comments_json"
}

check_ghcr_manifest_exists() {
    local img_repo="$1"
    local tag="$2"
    local repo_path="${img_repo#ghcr.io/}"
    local token
    token="$(curl -fsSL "https://ghcr.io/token?scope=repository:${repo_path}:pull" | jq -r '.token // empty')" || return 1
    [[ -n "$token" ]] || return 1
    curl -fsSI \
        -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json" \
        "https://ghcr.io/v2/${repo_path}/manifests/${tag}" >/dev/null 2>&1
}

wait_for_ghcr_manifest() {
    local img_repo="$1"
    local tag="$2"
    local deadline="$3"
    while true; do
        if check_ghcr_manifest_exists "$img_repo" "$tag"; then
            return 0
        fi
        if (( $(date -u +%s) >= deadline )); then
            log "timed out waiting for GHCR image ${img_repo}:${tag}"
            return 1
        fi
        sleep 5
    done
}

list_deployed_prs_json() {
    "$kubectl_bin" -n "$namespace" get deployments,services,httproutes \
        -l "app.kubernetes.io/part-of=printqueue-previews" \
        -o json 2>/dev/null \
        | jq -c '[.items[]?.metadata.labels["preview/pr"] // empty | select(test("^[0-9]+$")) | tonumber] | unique | sort' \
        || printf '[]\n'
}

get_deployed_sha() {
    local pr_num="$1"
    "$kubectl_bin" -n "$namespace" get deployment "pr-${pr_num}" \
        -o jsonpath='{.metadata.labels.preview/sha}' 2>/dev/null || true
}

get_deployment_available_replicas() {
    local pr_num="$1"
    "$kubectl_bin" -n "$namespace" get deployment "pr-${pr_num}" \
        -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true
}

apply_preview_manifests() {
    local pr_num="$1"
    local short_sha="$2"
    local host="${host_prefix}${pr_num}.${domain_suffix}"
    local image="${image_repo}:pr-${pr_num}-${short_sha}"

    "$kubectl_bin" -n "$namespace" apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pr-${pr_num}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/part-of: printqueue-previews
    app.kubernetes.io/name: printqueue-preview
    preview/pr: "${pr_num}"
    preview/sha: "${short_sha}"
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: printqueue-preview
      preview/pr: "${pr_num}"
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: printqueue-previews
        app.kubernetes.io/name: printqueue-preview
        preview/pr: "${pr_num}"
        preview/sha: "${short_sha}"
    spec:
      initContainers:
        - name: postgres
          image: postgres:16-alpine
          restartPolicy: Always
          env:
            - name: POSTGRES_DB
              value: printqueue
            - name: POSTGRES_USER
              value: printqueue
            - name: POSTGRES_PASSWORD
              value: preview
            - name: PGDATA
              value: /var/lib/postgresql/data/pgdata
          ports:
            - name: postgres
              containerPort: 5432
              protocol: TCP
          volumeMounts:
            - name: pgdata
              mountPath: /var/lib/postgresql/data
          startupProbe:
            exec:
              command: ["pg_isready", "-U", "printqueue", "-d", "printqueue"]
            periodSeconds: 2
            failureThreshold: 30
          readinessProbe:
            exec:
              command: ["pg_isready", "-U", "printqueue", "-d", "printqueue"]
            periodSeconds: 5
          resources:
            requests:
              cpu: 25m
              memory: 64Mi
            limits:
              cpu: 250m
              memory: 256Mi
      containers:
        - name: printqueue
          image: ${image}
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
          env:
            - name: PORT
              value: "8080"
            - name: FRONTEND_DIR
              value: /app/frontend/dist
            - name: PUBLIC_BASE_URL
              value: https://${host}
            - name: DATABASE_URL
              value: postgres://printqueue:preview@127.0.0.1:5432/printqueue
            - name: DATA_DIR
              value: /tmp/data
            - name: SIGNING_SECRET
              value: preview-ephemeral-signing-secret-pr-${pr_num}
            - name: DEMO_MODE
              value: "true"
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
            seccompProfile:
              type: RuntimeDefault
          volumeMounts:
            - name: tmp
              mountPath: /tmp
          livenessProbe:
            httpGet:
              path: /api/health
              port: http
            initialDelaySeconds: 5
            periodSeconds: 15
          readinessProbe:
            httpGet:
              path: /api/health
              port: http
            initialDelaySeconds: 3
            periodSeconds: 10
          resources:
            requests:
              cpu: 25m
              memory: 64Mi
            limits:
              cpu: 500m
              memory: 256Mi
      volumes:
        - name: pgdata
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pr-${pr_num}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/part-of: printqueue-previews
    app.kubernetes.io/name: printqueue-preview
    preview/pr: "${pr_num}"
    preview/sha: "${short_sha}"
spec:
  type: ClusterIP
  selector:
    app.kubernetes.io/name: printqueue-preview
    preview/pr: "${pr_num}"
  ports:
    - name: http
      port: 8080
      targetPort: http
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: pr-${pr_num}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/part-of: printqueue-previews
    app.kubernetes.io/name: printqueue-preview
    preview/pr: "${pr_num}"
    preview/sha: "${short_sha}"
spec:
  parentRefs:
    - name: internal
      namespace: nginx-gateway-system
      sectionName: https-internal
  hostnames:
    - ${host}
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      filters:
        - type: ResponseHeaderModifier
          responseHeaderModifier:
            set:
              - name: Strict-Transport-Security
                value: max-age=31536000
      backendRefs:
        - name: pr-${pr_num}
          port: 8080
EOF
}

delete_preview_resources() {
    local pr_num="$1"
    log "pr #${pr_num}: tearing down stale preview resources"
    "$kubectl_bin" -n "$namespace" delete httproute "pr-${pr_num}" --ignore-not-found >/dev/null
    "$kubectl_bin" -n "$namespace" delete service "pr-${pr_num}" --ignore-not-found >/dev/null
    "$kubectl_bin" -n "$namespace" delete deployment "pr-${pr_num}" --ignore-not-found >/dev/null
}

wait_for_preview_healthy() {
    local pr_num="$1"
    local deadline="$2"
    local remaining=$(( deadline - $(date -u +%s) ))
    if (( remaining <= 0 )); then
        log "pr #${pr_num}: no time remaining for rollout status"
        return 1
    fi

    if ! "$kubectl_bin" -n "$namespace" rollout status "deployment/pr-${pr_num}" --timeout="${remaining}s"; then
        log "pr #${pr_num}: deployment rollout failed or timed out"
        return 1
    fi

    local health_url="http://pr-${pr_num}.${namespace}.svc.cluster.local:8080/api/health"
    while true; do
        local status_code
        status_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$health_url" || true)"
        if [[ "$status_code" == "200" ]]; then
            log "pr #${pr_num}: health check OK (${health_url})"
            return 0
        fi
        if (( $(date -u +%s) >= deadline )); then
            log "pr #${pr_num}: timed out waiting for HTTP 200 from ${health_url} (last status: ${status_code:-none})"
            return 1
        fi
        sleep 2
    done
}

build_preview_comment_body() {
    local host="$1"
    local short_sha="$2"
    cat <<EOF
### Preview Environment Ready

- **URL (LAN / VPN):** https://${host}
- **Commit:** \`${short_sha}\`
- **Isolation:** Ephemeral PostgreSQL + local disk storage (isolated from production DB, Garage S3, and printer MQTT; resets on new commits).

${preview_marker}
EOF
}

upsert_preview_comment() {
    local pr_num="$1"
    local short_sha="$2"
    local host="$3"
    local comments_json comment_id existing_body body

    comments_json="$("$gh_bin" api "repos/${repo}/issues/${pr_num}/comments" --paginate | jq -s 'add // []')"
    comment_id="$(find_preview_comment_id "$comments_json")"
    body="$(build_preview_comment_body "$host" "$short_sha")"

    if [[ -n "$comment_id" ]]; then
        existing_body="$(jq -r --arg id "$comment_id" 'map(select((.id | tostring) == $id)) | first.body // ""' <<<"$comments_json")"
        if [[ "$existing_body" == *"\`${short_sha}\`"* && "$existing_body" == *"https://${host}"* ]]; then
            return 0
        fi
        "$gh_bin" api -X PATCH "repos/${repo}/issues/comments/${comment_id}" -f body="$body" >/dev/null
        log "pr #${pr_num}: updated preview comment ${comment_id} (${short_sha})"
    else
        "$gh_bin" api -X POST "repos/${repo}/issues/${pr_num}/comments" -f body="$body" >/dev/null
        log "pr #${pr_num}: posted preview comment (${short_sha})"
    fi
}

reconcile_single_pr() {
    local pr_num="$1"
    local short_sha="$2"
    local wait_mode="$3"
    local host="${host_prefix}${pr_num}.${domain_suffix}"
    local tag="pr-${pr_num}-${short_sha}"
    local pr_lock="/tmp/pr-previews-pr-${pr_num}.lock"

    exec 7>"$pr_lock"
    if ! flock -w 30 7; then
        log "pr #${pr_num}: skipped (could not acquire lock ${pr_lock})"
        return 1
    fi

    local deadline=$(( $(date -u +%s) + wait_timeout_seconds ))
    local current_sha available_replicas
    current_sha="$(get_deployed_sha "$pr_num")"
    available_replicas="$(get_deployment_available_replicas "$pr_num")"

    if [[ "$current_sha" == "$short_sha" && "${available_replicas:-0}" -ge 1 ]]; then
        if [[ "$wait_mode" == "true" ]]; then
            wait_for_preview_healthy "$pr_num" "$deadline" || { exec 7>&-; return 1; }
        fi
        upsert_preview_comment "$pr_num" "$short_sha" "$host" || { exec 7>&-; return 1; }
        exec 7>&-
        return 0
    fi

    if [[ "$wait_mode" == "true" ]]; then
        wait_for_ghcr_manifest "$image_repo" "$tag" "$deadline" || { exec 7>&-; return 1; }
    else
        if ! check_ghcr_manifest_exists "$image_repo" "$tag"; then
            log "pr #${pr_num}: image ${image_repo}:${tag} not in GHCR yet; skipping"
            exec 7>&-
            return 0
        fi
    fi

    log "pr #${pr_num}: deploying ${image_repo}:${tag} -> https://${host}"
    apply_preview_manifests "$pr_num" "$short_sha" || { exec 7>&-; return 1; }

    if [[ "$wait_mode" == "true" ]]; then
        wait_for_preview_healthy "$pr_num" "$deadline" || { exec 7>&-; return 1; }
        upsert_preview_comment "$pr_num" "$short_sha" "$host" || { exec 7>&-; return 1; }
    else
        # Daemon pass: wait briefly so newly deployed previews get their PR comment immediately.
        local daemon_deadline=$(( $(date -u +%s) + daemon_wait_timeout_seconds ))
        if wait_for_preview_healthy "$pr_num" "$daemon_deadline"; then
            upsert_preview_comment "$pr_num" "$short_sha" "$host" || true
        else
            log "pr #${pr_num}: not ready within ${daemon_wait_timeout_seconds}s; will retry comment on next cycle"
        fi
    fi

    exec 7>&-
    return 0
}

run_single_pr_mode() {
    local pr_num="$1"
    local wait_mode="$2"
    local pr_json head_sha short_sha owner repo_name head_owner head_repo_name

    owner="${repo%%/*}"
    repo_name="${repo#*/}"

    if ! pr_json="$("$gh_bin" pr view "$pr_num" -R "$repo" --json number,state,headRefOid,headRepository,headRepositoryOwner 2>&1)"; then
        log "pr #${pr_num}: failed to query PR metadata: ${pr_json}"
        return 1
    fi

    head_owner="$(jq -r '.headRepositoryOwner.login // ""' <<<"$pr_json")"
    head_repo_name="$(jq -r '.headRepository.name // ""' <<<"$pr_json")"
    if [[ "${head_owner,,}" != "${owner,,}" || "${head_repo_name,,}" != "${repo_name,,}" ]]; then
        log "pr #${pr_num}: refusing preview for fork PR (${head_owner}/${head_repo_name})"
        return 1
    fi

    local state
    state="$(jq -r '.state // ""' <<<"$pr_json")"
    if [[ "$state" != "OPEN" ]]; then
        log "pr #${pr_num}: PR state is ${state}; skipping deploy"
        return 1
    fi

    head_sha="$(jq -r '.headRefOid // ""' <<<"$pr_json")"
    short_sha="$(printf '%s' "$head_sha" | cut -c1-7 | tr '[:upper:]' '[:lower:]')"
    if [[ -z "$short_sha" ]]; then
        log "pr #${pr_num}: empty headRefOid"
        return 1
    fi

    reconcile_single_pr "$pr_num" "$short_sha" "$wait_mode"
}

run_cycle() {
    local owner repo_name prs_json deployed_json open_same_repo_json eligible_json active_json
    owner="${repo%%/*}"
    repo_name="${repo#*/}"

    if ! prs_json="$("$gh_bin" pr list -R "$repo" --state open --limit 50 \
        --json number,headRefOid,headRefName,isDraft,updatedAt,headRepository,headRepositoryOwner 2>&1)"; then
        log "error listing open PRs for ${repo}: ${prs_json}"
        return 1
    fi

    deployed_json="$(list_deployed_prs_json)"
    open_same_repo_json="$(filter_same_repo_prs "$owner" "$repo_name" "$prs_json")"
    eligible_json="$(filter_eligible_prs "$owner" "$repo_name" "$deployed_json" "$prs_json")"
    active_json="$(select_active_prs "$max_active" "$deployed_json" "$eligible_json")"

    # Reconcile active eligible PRs.
    local reconciled=0
    while IFS=$'\t' read -r pr_num head_sha; do
        [[ -z "$pr_num" ]] && continue
        local short_sha
        short_sha="$(printf '%s' "$head_sha" | cut -c1-7 | tr '[:upper:]' '[:lower:]')"
        reconcile_single_pr "$pr_num" "$short_sha" "false" || log "pr #${pr_num}: reconcile failed (continuing)"
        reconciled=$((reconciled + 1))
    done < <(jq -r '.[] | [.number, .headRefOid] | @tsv' <<<"$active_json")

    # Garbage-collect only closed/merged (or non-same-repo) PRs; never evict open draft PRs.
    local deleted=0
    while IFS= read -r stale_pr; do
        [[ -z "$stale_pr" ]] && continue
        delete_preview_resources "$stale_pr" || log "pr #${stale_pr}: failed to delete stale resources"
        deleted=$((deleted + 1))
    done < <(find_stale_pr_numbers "$deployed_json" "$open_same_repo_json")

    log "reconcile complete: active=${reconciled}/${max_active}, deleted=${deleted} (${repo})"
}

main() {
    if [[ "$enabled" != "true" ]]; then
        log "PR previews disabled (PR_PREVIEWS_ENABLED=${enabled})"
        exit 0
    fi

    local once=false
    local target_pr=""
    local wait_mode=false

    while (( $# > 0 )); do
        case "$1" in
            --once)
                once=true
                shift
                ;;
            --pr)
                target_pr="${2:-}"
                if [[ ! "$target_pr" =~ ^[0-9]+$ ]]; then
                    echo "Invalid --pr value: ${target_pr}" >&2
                    exit 1
                fi
                shift 2
                ;;
            --wait)
                wait_mode=true
                shift
                ;;
            *)
                echo "Unknown argument: $1" >&2
                exit 1
                ;;
        esac
    done

    if [[ -n "$target_pr" ]]; then
        run_single_pr_mode "$target_pr" "$wait_mode"
        exit $?
    fi

    if [[ "$once" == "true" ]]; then
        run_cycle
        exit $?
    fi

    if ! [[ "$interval_seconds" =~ ^[0-9]+$ ]] || (( 10#$interval_seconds < 30 )); then
        echo "Invalid PR_PREVIEWS_INTERVAL_SECONDS=${interval_seconds}; expected integer >= 30" >&2
        exit 1
    fi

    trap cleanup TERM INT

    exec 9>"$lock_file"
    if ! flock -n 9; then
        log "another pr-previews daemon is already running (lock: ${lock_file}); exiting"
        exit 0
    fi

    if (( 10#$startup_delay_seconds > 0 )); then
        log "waiting ${startup_delay_seconds}s before first PR preview reconcile..."
        sleep_interruptible "$startup_delay_seconds"
    fi

    log "starting pr-previews daemon for ${repo} (interval=${interval_seconds}s, max_active=${max_active}, ns=${namespace})"
    while true; do
        run_cycle || log "cycle failed; continuing after sleep"
        log "next PR preview reconcile in ${interval_seconds}s"
        sleep_interruptible "$interval_seconds"
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
