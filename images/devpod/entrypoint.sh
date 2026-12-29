#!/usr/bin/env bash
set -euo pipefail

user_name="${USER_NAME:-dev}"
if ! user_home="$(getent passwd "$user_name" | cut -d: -f6)"; then
    echo "Unable to determine the home directory for ${user_name}" >&2
    exit 1
fi

if [[ -z "$user_home" ]]; then
    echo "Unable to determine the home directory for ${user_name}" >&2
    exit 1
fi

local_bin="${user_home}/.local/bin"
devpod_path="${local_bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ssh_dir="$user_home/.ssh"
authorized_keys="$ssh_dir/authorized_keys"
codex_home="${CODEX_HOME:-${user_home}/.codex}"
gemini_home="${GEMINI_HOME:-${user_home}/.gemini}"
agy_log_dir="${gemini_home}/antigravity-cli"
tz_value="${TZ:-UTC}"
agy_update_on_start="${AGY_UPDATE_ON_START:-true}"
agy_auto_update_enabled="${AGY_AUTO_UPDATE_ENABLED:-true}"
agy_auto_update_hour="${AGY_AUTO_UPDATE_HOUR:-4}"
haki_sync_enabled="${HAKI_SYNC_ENABLED:-true}"
haki_sync_interval_seconds="${HAKI_SYNC_INTERVAL_SECONDS:-1800}"
dotfiles_repo="${DOTFILES_REPO:-https://github.com/dtavana/dotfiles.git}"
haki_dir="${HAKI_DIR:-${user_home}/src/haki}"
issue_teamwork_enabled="${ISSUE_TEAMWORK_ENABLED:-true}"
issue_teamwork_interval_seconds="${ISSUE_TEAMWORK_INTERVAL_SECONDS:-300}"
issue_teamwork_startup_delay_seconds="${ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS:-30}"
issue_teamwork_repo="${ISSUE_TEAMWORK_REPO:-dtavana/3d-print-queue}"
issue_teamwork_repo_dir="${ISSUE_TEAMWORK_REPO_DIR:-${user_home}/src/3d-print-queue}"
issue_teamwork_project_id="${ISSUE_TEAMWORK_PROJECT_ID:-43afc471-ab1b-4147-9c17-124614e5caf4}"
issue_teamwork_max_concurrency="${ISSUE_TEAMWORK_MAX_CONCURRENCY:-2}"
issue_teamwork_pr_feedback_enabled="${ISSUE_TEAMWORK_PR_FEEDBACK_ENABLED:-true}"
issue_teamwork_pr_debounce_seconds="${ISSUE_TEAMWORK_PR_DEBOUNCE_SECONDS:-45}"
issue_teamwork_pr_conflict_resolve_enabled="${ISSUE_TEAMWORK_PR_CONFLICT_RESOLVE_ENABLED:-true}"
issue_teamwork_pr_conflict_debounce_seconds="${ISSUE_TEAMWORK_PR_CONFLICT_DEBOUNCE_SECONDS:-60}"
pr_previews_enabled="${PR_PREVIEWS_ENABLED:-true}"
pr_previews_interval_seconds="${PR_PREVIEWS_INTERVAL_SECONDS:-300}"
pr_previews_startup_delay_seconds="${PR_PREVIEWS_STARTUP_DELAY_SECONDS:-30}"
pr_previews_repo="${PR_PREVIEWS_REPO:-dtavana/3d-print-queue}"
pr_previews_namespace="${PR_PREVIEWS_NAMESPACE:-printqueue-previews-system}"
pr_previews_image_repo="${PR_PREVIEWS_IMAGE_REPO:-ghcr.io/dtavana/3d-print-queue}"
pr_previews_domain_suffix="${PR_PREVIEWS_DOMAIN_SUFFIX:-internal.dtavana.dev}"
pr_previews_host_prefix="${PR_PREVIEWS_HOST_PREFIX:-prints-pr-}"
pr_previews_max_active="${PR_PREVIEWS_MAX_ACTIVE:-8}"
pr_previews_wait_timeout_seconds="${PR_PREVIEWS_WAIT_TIMEOUT_SECONDS:-180}"

bootstrap_repositories() {
    local repositories_json="${DEFAULT_REPOSITORIES_JSON:-[]}"
    local repository_url repository_path repository_ref parent_dir temp_dir clone_path

    if [[ -z "$repositories_json" ]]; then
        return 0
    fi

    if ! jq -e 'type == "array"' >/dev/null <<<"$repositories_json"; then
        echo "DEFAULT_REPOSITORIES_JSON must be a JSON array; skipping repository bootstrap" >&2
        return 1
    fi

    while IFS=$'\t' read -r repository_url repository_path repository_ref; do
        if [[ -z "$repository_url" || -z "$repository_path" ]]; then
            echo "Skipping repository entry without a URL and path" >&2
            continue
        fi

        if [[ "$repository_path" != "$user_home" && "$repository_path" != "$user_home/"* ]]; then
            echo "Skipping repository outside ${user_home}: ${repository_path}" >&2
            continue
        fi

        if [[ -e "$repository_path/.git" ]]; then
            echo "Repository already exists; leaving it unchanged: ${repository_path}"
            continue
        fi

        if [[ -e "$repository_path" ]] && [[ -n "$(find "$repository_path" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
            echo "Skipping non-empty path that is not a Git checkout: ${repository_path}" >&2
            continue
        fi

        parent_dir="$(dirname "$repository_path")"
        mkdir -p "$parent_dir"
        temp_dir="$(mktemp -d "${parent_dir}/.devpod-bootstrap.XXXXXX")"
        clone_path="${temp_dir}/repository"

        echo "Cloning ${repository_url} into ${repository_path}"
        if [[ -n "$repository_ref" ]]; then
            if ! git clone --branch "$repository_ref" --single-branch "$repository_url" "$clone_path"; then
                echo "Unable to clone ${repository_url}; leaving SSH available for a later retry" >&2
                rm -rf "$temp_dir"
                continue
            fi
        elif ! git clone "$repository_url" "$clone_path"; then
            echo "Unable to clone ${repository_url}; leaving SSH available for a later retry" >&2
            rm -rf "$temp_dir"
            continue
        fi

        if [[ -d "$repository_path" ]] && ! rmdir "$repository_path"; then
            echo "Unable to replace the empty repository path: ${repository_path}" >&2
            rm -rf "$temp_dir"
            continue
        fi

        if ! mv "$clone_path" "$repository_path"; then
            echo "Unable to install cloned repository at ${repository_path}" >&2
            rm -rf "$temp_dir"
            continue
        fi
        rmdir "$temp_dir"

        if [[ "$(id -u)" -eq 0 ]]; then
            chown -R "$user_name:$user_name" "$repository_path"
        fi
    done < <(jq -r '.[] | [(.url // ""), (.path // ""), (.ref // "")] | @tsv' <<<"$repositories_json")
}

if [[ "$(basename "$0")" == "devpod-bootstrap" || "${1:-}" == "bootstrap" ]]; then
    bootstrap_repositories
    exit $?
fi

chown "$user_name:$user_name" "$user_home"
install -d -o "$user_name" -g "$user_name" -m 0755 "${user_home}/.local" "$local_bin"
install -d -o "$user_name" -g "$user_name" -m 0700 "$ssh_dir"
install -d -o "$user_name" -g "$user_name" -m 0700 "$codex_home"
install -d -o "$user_name" -g "$user_name" -m 0700 "$gemini_home"
install -d -o "$user_name" -g "$user_name" -m 0700 "$agy_log_dir"
if [[ "$(id -u)" -eq 0 ]]; then
    chown -R "$user_name:$user_name" "$gemini_home"
fi
if [[ ! -e "$authorized_keys" ]]; then
    install -o "$user_name" -g "$user_name" -m 0600 /dev/null "$authorized_keys"
fi

if [[ -n "${PUBLIC_KEY_URL:-}" ]]; then
    key_file="$(mktemp)"
    trap 'rm -f "$key_file"' EXIT

    if curl --fail --location --silent --show-error "$PUBLIC_KEY_URL" >"$key_file" \
        && grep -qE '^(ssh-|ecdsa-)' "$key_file"; then
        install -o "$user_name" -g "$user_name" -m 0600 "$key_file" "$authorized_keys"
    elif [[ ! -s "$authorized_keys" ]]; then
        echo "Unable to download SSH keys and no existing authorized_keys file is available" >&2
        exit 1
    else
        echo "Unable to download SSH keys; keeping the existing authorized_keys file" >&2
    fi
fi

for key_type in ed25519; do
    host_key="$ssh_dir/sshd_host_${key_type}_key"
    if [[ ! -s "$host_key" ]]; then
        ssh-keygen -q -t "$key_type" -f "$host_key" -N ''
    fi
    chown root:root "$host_key" "${host_key}.pub"
    chmod 0600 "$host_key"
    chmod 0644 "${host_key}.pub"
done

chown "$user_name:$user_name" "$ssh_dir" "$authorized_keys"
chmod 0700 "$ssh_dir"
chmod 0600 "$authorized_keys"

service_account_dir=/var/run/secrets/kubernetes.io/serviceaccount
kubeconfig_path="${KUBECONFIG:-/etc/devpod/kubeconfig}"
if [[ -r "$service_account_dir/token" && -r "$service_account_dir/ca.crt" ]]; then
    install -d -m 0755 "$(dirname "$kubeconfig_path")"
    cat >"$kubeconfig_path" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: in-cluster
  cluster:
    certificate-authority: ${service_account_dir}/ca.crt
    server: https://kubernetes.default.svc.cluster.local:443
users:
- name: ${user_name}
  user:
    tokenFile: ${service_account_dir}/token
contexts:
- name: in-cluster
  context:
    cluster: in-cluster
    namespace: default
    user: ${user_name}
current-context: in-cluster
EOF
    chmod 0644 "$kubeconfig_path"
fi

if [[ -n "${DEFAULT_REPOSITORIES_JSON:-}" ]]; then
    if ! runuser -u "$user_name" -- env HOME="$user_home" USER="$user_name" \
        GIT_TERMINAL_PROMPT=0 \
        DEFAULT_REPOSITORIES_JSON="$DEFAULT_REPOSITORIES_JSON" \
        /usr/local/bin/devpod-bootstrap; then
        echo "Repository bootstrap completed with errors; continuing startup" >&2
    fi
fi

install -d -m 0755 /etc/ssh/sshd_config.d /etc/supervisor /run /run/sshd
cat >/etc/environment <<EOF
PATH="${devpod_path}"
EOF
chmod 0644 /etc/environment

cat >/etc/profile.d/devpod.sh <<EOF
export HOME=${user_home}
export CODEX_HOME=${codex_home}
export KUBECONFIG=${kubeconfig_path}
export PATH=${devpod_path}

# Keep interactive SSH terminals in the single shared development session.
if [[ \$- == *i* && -t 0 && -t 1 && -z "\${TMUX:-}" ]]; then
    exec tmux new-session -A -s work
fi
EOF
chmod 0644 /etc/profile.d/devpod.sh
cat > /etc/ssh/sshd_config.d/10-devpod.conf <<EOF
Port 2222
ListenAddress 0.0.0.0
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile %h/.ssh/authorized_keys
AllowUsers ${user_name}
UsePAM yes
X11Forwarding no
UseDNS no
SetEnv HOME=${user_home} CODEX_HOME=${codex_home} KUBECONFIG=${kubeconfig_path} PATH=${devpod_path}
HostKey ${ssh_dir}/sshd_host_ed25519_key
KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com
Subsystem sftp /usr/lib/openssh/sftp-server
EOF

work_dir="${AGY_WORK_DIR:-${user_home}/src}"
if [[ ! -d "$work_dir" ]]; then
    work_dir="$user_home"
fi

for log_file in "${agy_log_dir}/daemon.log" "${agy_log_dir}/updater.log" "${agy_log_dir}/haki-sync.log" "${agy_log_dir}/issue-teamwork.log" "${agy_log_dir}/pr-previews.log"; do
    if [[ ! -e "$log_file" ]]; then
        install -o "$user_name" -g "$user_name" -m 0644 /dev/null "$log_file"
    else
        chown "$user_name:$user_name" "$log_file"
    fi
done

sshd -t

cat >/etc/supervisor/supervisord.conf <<EOF
[unix_http_server]
file=/run/supervisor.sock
chmod=0770
chown=root:${user_name}

[supervisord]
nodaemon=true
user=root
pidfile=/run/supervisord.pid
logfile=/dev/null
logfile_maxbytes=0

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///run/supervisor.sock

[program:sshd]
command=/usr/sbin/sshd -D -e
priority=10
autorestart=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0

[program:agy]
command=/usr/local/bin/devpod-agy-daemon
user=${user_name}
directory=${work_dir}
priority=20
autorestart=true
startsecs=5
startretries=10
stopwaitsecs=15
stopsignal=TERM
stopasgroup=true
killasgroup=true
environment=HOME="${user_home}",USER="${user_name}",LOGNAME="${user_name}",PATH="${devpod_path}",CODEX_HOME="${codex_home}",GEMINI_HOME="${gemini_home}",KUBECONFIG="${kubeconfig_path}",TZ="${tz_value}",AGY_WORK_DIR="${work_dir}",AGY_UPDATE_ON_START="${agy_update_on_start}"
stdout_logfile=${agy_log_dir}/daemon.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
redirect_stderr=true

[program:agy-updater]
command=/usr/local/bin/devpod-agy-updater
user=${user_name}
directory=${user_home}
priority=30
autorestart=unexpected
exitcodes=0
startsecs=0
stopwaitsecs=5
stopsignal=TERM
stopasgroup=true
killasgroup=true
environment=HOME="${user_home}",USER="${user_name}",LOGNAME="${user_name}",PATH="${devpod_path}",CODEX_HOME="${codex_home}",GEMINI_HOME="${gemini_home}",KUBECONFIG="${kubeconfig_path}",TZ="${tz_value}",AGY_AUTO_UPDATE_ENABLED="${agy_auto_update_enabled}",AGY_AUTO_UPDATE_HOUR="${agy_auto_update_hour}",SUPERVISOR_CONF="/etc/supervisor/supervisord.conf",SUPERVISOR_SOCK="/run/supervisor.sock"
stdout_logfile=${agy_log_dir}/updater.log
stdout_logfile_maxbytes=2MB
stdout_logfile_backups=2
redirect_stderr=true

[program:haki-sync]
command=/usr/local/bin/devpod-haki-sync
user=${user_name}
directory=${user_home}
priority=35
autorestart=unexpected
exitcodes=0
startsecs=0
stopwaitsecs=5
stopsignal=TERM
stopasgroup=true
killasgroup=true
environment=HOME="${user_home}",USER="${user_name}",LOGNAME="${user_name}",PATH="${devpod_path}",CODEX_HOME="${codex_home}",GEMINI_HOME="${gemini_home}",KUBECONFIG="${kubeconfig_path}",TZ="${tz_value}",HAKI_SYNC_ENABLED="${haki_sync_enabled}",HAKI_SYNC_INTERVAL_SECONDS="${haki_sync_interval_seconds}",DOTFILES_REPO="${dotfiles_repo}",HAKI_DIR="${haki_dir}"
stdout_logfile=${agy_log_dir}/haki-sync.log
stdout_logfile_maxbytes=2MB
stdout_logfile_backups=2
redirect_stderr=true

[program:issue-teamwork]
command=/usr/local/bin/devpod-issue-teamwork
user=${user_name}
directory=${user_home}
priority=40
autorestart=unexpected
exitcodes=0
startsecs=0
stopwaitsecs=15
stopsignal=TERM
stopasgroup=true
killasgroup=true
environment=HOME="${user_home}",USER="${user_name}",LOGNAME="${user_name}",PATH="${devpod_path}",CODEX_HOME="${codex_home}",GEMINI_HOME="${gemini_home}",KUBECONFIG="${kubeconfig_path}",TZ="${tz_value}",HAKI_DIR="${haki_dir}",ISSUE_TEAMWORK_ENABLED="${issue_teamwork_enabled}",ISSUE_TEAMWORK_INTERVAL_SECONDS="${issue_teamwork_interval_seconds}",ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS="${issue_teamwork_startup_delay_seconds}",ISSUE_TEAMWORK_REPO="${issue_teamwork_repo}",ISSUE_TEAMWORK_REPO_DIR="${issue_teamwork_repo_dir}",ISSUE_TEAMWORK_PROJECT_ID="${issue_teamwork_project_id}",ISSUE_TEAMWORK_MAX_CONCURRENCY="${issue_teamwork_max_concurrency}",ISSUE_TEAMWORK_PR_FEEDBACK_ENABLED="${issue_teamwork_pr_feedback_enabled}",ISSUE_TEAMWORK_PR_DEBOUNCE_SECONDS="${issue_teamwork_pr_debounce_seconds}",ISSUE_TEAMWORK_PR_CONFLICT_RESOLVE_ENABLED="${issue_teamwork_pr_conflict_resolve_enabled}",ISSUE_TEAMWORK_PR_CONFLICT_DEBOUNCE_SECONDS="${issue_teamwork_pr_conflict_debounce_seconds}"
stdout_logfile=${agy_log_dir}/issue-teamwork.log
stdout_logfile_maxbytes=5MB
stdout_logfile_backups=3
redirect_stderr=true

[program:pr-previews]
command=/usr/local/bin/devpod-pr-previews
user=${user_name}
directory=${user_home}
priority=45
autorestart=unexpected
exitcodes=0
startsecs=0
stopwaitsecs=15
stopsignal=TERM
stopasgroup=true
killasgroup=true
environment=HOME="${user_home}",USER="${user_name}",LOGNAME="${user_name}",PATH="${devpod_path}",CODEX_HOME="${codex_home}",GEMINI_HOME="${gemini_home}",KUBECONFIG="${kubeconfig_path}",TZ="${tz_value}",PR_PREVIEWS_ENABLED="${pr_previews_enabled}",PR_PREVIEWS_INTERVAL_SECONDS="${pr_previews_interval_seconds}",PR_PREVIEWS_STARTUP_DELAY_SECONDS="${pr_previews_startup_delay_seconds}",PR_PREVIEWS_REPO="${pr_previews_repo}",PR_PREVIEWS_NAMESPACE="${pr_previews_namespace}",PR_PREVIEWS_IMAGE_REPO="${pr_previews_image_repo}",PR_PREVIEWS_DOMAIN_SUFFIX="${pr_previews_domain_suffix}",PR_PREVIEWS_HOST_PREFIX="${pr_previews_host_prefix}",PR_PREVIEWS_MAX_ACTIVE="${pr_previews_max_active}",PR_PREVIEWS_WAIT_TIMEOUT_SECONDS="${pr_previews_wait_timeout_seconds}"
stdout_logfile=${agy_log_dir}/pr-previews.log
stdout_logfile_maxbytes=5MB
stdout_logfile_backups=3
redirect_stderr=true
EOF
chmod 0644 /etc/supervisor/supervisord.conf

exec /usr/bin/supervisord -n -c /etc/supervisor/supervisord.conf
