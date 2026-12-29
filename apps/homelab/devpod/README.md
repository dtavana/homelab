# Development pod

`devpod` is a persistent SSH-accessible development environment based on
Microsoft's Ubuntu Dev Container image. The container's `/home/dev` directory is
backed by Longhorn, so development files and SSH host keys survive pod restarts
and image updates.

The image is built from `mcr.microsoft.com/devcontainers/base:ubuntu-24.04` by
the `Build devpod image` GitHub Actions workflow and published as
`ghcr.io/dtavana/homelab-devpod`. The image includes Git, Jujutsu, chezmoi, Go,
Node.js, Python, Nano, ripgrep, fd, tmux, common build tools, Codex CLI,
kubectl, Helm, Flux, Kustomize, GitHub CLI, SOPS, age, and yq. Packages are
installed while the image is built instead of on every pod startup.

Pull requests that change the image build it without publishing it. Image
releases use `ubuntu-24.04-<version>`, where the version is stored in
`images/devpod/VERSION`; the workflow verifies that `values.yaml` selects the
same tag and rejects image changes that do not bump the version. After the
change reaches `main`, the workflow publishes that tag and Flux rolls the pod.
The versioned tag keeps image deployment compatible with branch protection:
the manifest change goes through the same reviewed PR as the image change.

Renovate tracks the pinned Kubernetes and utility CLI releases in the
Dockerfile. Codex is intentionally updated manually to the version used by
Codex Desktop; check the desktop machine with `codex --version`, update
`CODEX_VERSION`, bump `images/devpod/VERSION`, update the tag in `values.yaml`,
and let the pull-request image build verify `codex app-server` before merging.

Before the HelmRelease can pull the image, make the GitHub Container Registry
package public, or add an image pull secret to the deployment. The first image
is published after the workflow runs on `main`.

## Connect

After Flux reconciles the HelmRelease, retrieve the MetalLB address:

```sh
kubectl -n devpod-system get service devpod
```

Then connect from a host on the WireGuard or home LAN network:

```sh
ssh -p 2222 dev@devpod.internal.dtavana.dev
```

SSH is limited to `10.5.5.0/24` and `192.168.0.0/24`, password authentication
is disabled, and the container loads public keys from
`https://github.com/dtavana.keys`. Change `PUBLIC_KEY_URL` in `values.yaml` if
another GitHub account should be trusted.

The existing 30Gi Longhorn claim is mounted at `/home/dev`. This keeps the
existing devpod data on the same claim while moving away from the LinuxServer
`/config` layout; inspect the claim before deleting any old files.

## Default repositories

The pod reads `DEFAULT_REPOSITORIES_JSON` at startup. The checked-in default
clones the homelab repository into `/home/dev/src/homelab` only when that path
does not already contain a Git checkout. Existing checkouts are never pulled,
reset, or overwritten. Configure additional repositories in
`apps/homelab/devpod/values.yaml` using objects with `url`, `path`, and optional
`ref` fields.

If a private repository cannot be cloned during startup, SSH remains available.
Authenticate GitHub and retry manually:

```sh
gh auth login
devpod-bootstrap
```

## Codex Desktop remote project

Codex Desktop starts the remote Codex app server through SSH, so `codex` is
installed globally and available to the login shell. Add this to the client
machine's `~/.ssh/config`:

```sshconfig
Host homelab-devpod
    HostName devpod.internal.dtavana.dev
    Port 2222
    User dev
    IdentityFile ~/.ssh/id_ed25519
```

Verify the connection:

```sh
ssh homelab-devpod 'codex --version && kubectl get nodes'
```

For first-time ChatGPT authentication on the headless pod, use device-code
login. The Codex auth cache lives under `/home/dev/.codex` on the persistent
volume; treat it as a credential and never commit it:

```sh
ssh homelab-devpod
codex login --device-auth
```

In Codex Desktop, open Settings → Connections → SSH, add `homelab-devpod`, and
select `/home/dev/src/homelab` as the project folder.

## Shared terminal session

Interactive SSH logins automatically attach to one tmux session named `work`.
The first login creates it, and later logins reconnect to the same session after
an SSH disconnect. Detach without stopping the session with `Ctrl-b d`:

```sh
ssh -t homelab-devpod
```

Noninteractive SSH commands continue to run directly. In particular, Codex
Desktop's remote `codex app-server` connection is not wrapped in tmux so its
machine-readable stdin and stdout remain unchanged.

## Antigravity CLI & Process Supervision

The Antigravity CLI (`agy`) is installed persistently at
`/home/dev/.local/bin/agy` on the Longhorn PVC rather than baked into the
container image. On startup, the entrypoint bootstraps `agy` if it is missing
and preserves updates across pod restarts and base-image rebuilds.

Container processes (`sshd`, `agy`, `agy-updater`, `haki-sync`, and
`issue-teamwork`) are managed by `supervisord` with the control socket owned by
`root:dev`, so user `dev` can inspect logs, restart the daemon, or trigger
updates without `sudo`:

```sh
supervisorctl status
supervisorctl tail -f agy
supervisorctl restart agy
devpod-agy-update
```

`devpod-agy-update` updates `/home/dev/.local/bin/agy` and restarts the
`agy` daemon only when the running process binary differs from the binary on
disk (`--force-restart` and `--no-restart` are also supported). Automatic
update checks are controlled by environment variables in
`apps/homelab/devpod/values.yaml`:

- `AGY_UPDATE_ON_START` (default `"true"`): check for `agy` updates when the
  daemon starts.
- `AGY_AUTO_UPDATE_ENABLED` (default `"true"`): run the background
  `agy-updater` schedule loop.
- `AGY_AUTO_UPDATE_HOUR` (default `"4"`): local hour (`0`–`23`, in `TZ`) for
  the daily `devpod-agy-update` check.

### Dotfiles & Haki Sync

`supervisord` also runs `haki-sync` (`/usr/local/bin/devpod-haki-sync`) on
startup and every `HAKI_SYNC_INTERVAL_SECONDS` (default `1800`, 30 minutes) to
keep `chezmoi` dotfiles (`DOTFILES_REPO`) and `haki` (`HAKI_DIR`) fast-forwarded
without restarting the running `agy` daemon:

- `HAKI_SYNC_ENABLED` (default `"true"`): enable or disable the periodic loop.
- `HAKI_SYNC_INTERVAL_SECONDS` (default `"1800"`): seconds between sync cycles.
- `DOTFILES_REPO`: `https://github.com/dtavana/dotfiles.git`
- `HAKI_DIR`: `/home/dev/src/haki`

Because `dtavana/haki` is private, perform a one-time GitHub login inside the
pod if `haki` is not yet cloned:

```sh
gh auth login && gh auth setup-git
jj git clone https://github.com/dtavana/haki.git ~/src/haki
```

### Autonomous Issue Teamwork

`supervisord` also runs `issue-teamwork` (`/usr/local/bin/devpod-issue-teamwork`)
on startup (after a short delay) and every `ISSUE_TEAMWORK_INTERVAL_SECONDS`
(default `300`, 5 minutes). It performs a zero-token `gh` pre-check directly
and, when `agent-ready` issues exist and `in-progress` capacity is free, spawns
a **separate top-level `agy` conversation per issue** (auto-titled
`Issue #<num>: <title>`) with clickable Antigravity Remote Control links, reading
`${HAKI_DIR}/skills/issue-teamwork/SKILL.md` so prompt/skill updates synced by
`haki-sync` take effect automatically without rebuilding the devpod image.

Deduplication prevents duplicate work across 5-minute polls using four checks:
skipping issues already labeled `in-progress`, skipping issues referenced by an
open PR, holding a per-issue `flock` lock file for each running worker, and
atomically claiming `agent-ready` → `in-progress` on GitHub before spawning
`agy`.

It also watches open non-draft PRs whose head branch starts with `issue-` or
that carry the `agent-iterate` label for unaddressed human review comments
(issue comments, inline diff comments, and non-`PENDING` reviews), waits for
`ISSUE_TEAMWORK_PR_DEBOUNCE_SECONDS`, and spawns a separate feedback
conversation following `${HAKI_DIR}/skills/issue-teamwork/pr-feedback-prompt.md`.
All agent comments append hidden HTML markers (`<!-- agent:issue-teamwork -->`
and `<!-- agent:issue-teamwork:addressed-through=<ts> -->` / `failed-at=<ts>`)
so single-account GitHub authorship never triggers self-loops. When those same
open non-draft PRs report `mergeable == false` (`dirty`) and have no pending
human feedback, the runner also checks the live base-branch tip commit, waits
for `ISSUE_TEAMWORK_PR_CONFLICT_DEBOUNCE_SECONDS`, and spawns a conflict
resolution conversation following
`${HAKI_DIR}/skills/issue-teamwork/pr-rebase-prompt.md` (deduplicated with
`rebased-onto=<base_sha>:<head_sha>` / `failed-rebase=<base_sha>:<head_sha>`
markers until either branch moves). Human replies on `needs-clarification`
issues automatically requeue `needs-clarification` → `agent-ready` after the
feedback debounce window. When a worker exits (including exit `0` on
`--print-timeout`), the runner cleans up any orphaned child processes matching
that worker's scratch path and recovers stuck `in-progress` issues (or missing
`addressed-through` / `rebased-onto` PR watermarks) automatically.

```sh
supervisorctl status issue-teamwork
supervisorctl tail -f issue-teamwork
supervisorctl restart issue-teamwork
```

Controlled by environment variables in `apps/homelab/devpod/values.yaml`:

- `ISSUE_TEAMWORK_ENABLED` (default `"true"`): enable or disable the polling loop.
- `ISSUE_TEAMWORK_INTERVAL_SECONDS` (default `"300"`): seconds between polls.
- `ISSUE_TEAMWORK_STARTUP_DELAY_SECONDS` (default `"30"`): initial boot delay.
- `ISSUE_TEAMWORK_REPO`: target GitHub repository (`dtavana/3d-print-queue`).
- `ISSUE_TEAMWORK_REPO_DIR`: local checkout path (`/home/dev/src/3d-print-queue`).
- `ISSUE_TEAMWORK_PROJECT_ID`: Antigravity project ID for spawned conversations.
- `ISSUE_TEAMWORK_MAX_CONCURRENCY` (default `"2"`): max parallel issue and PR workers combined.
- `ISSUE_TEAMWORK_PR_FEEDBACK_ENABLED` (default `"true"`): iterate on unaddressed human PR review comments.
- `ISSUE_TEAMWORK_PR_DEBOUNCE_SECONDS` (default `"45"`): seconds to wait after the latest human comment or clarification reply before dispatching.
- `ISSUE_TEAMWORK_PR_CONFLICT_RESOLVE_ENABLED` (default `"true"`): automatically rebase and resolve merge conflicts on open non-draft `issue-*` or `agent-iterate` PRs.
- `ISSUE_TEAMWORK_PR_CONFLICT_DEBOUNCE_SECONDS` (default `"60"`): seconds to wait after the base branch advances before dispatching conflict resolution.

## Kubernetes access

The pod uses the `devpod-admin` service account, which is intentionally bound
to `cluster-admin` for manual administration from the persistent SSH shell.
Codex runs as the same `dev` user and can technically use that access through
direct shell commands; the existing Kubernetes MCP server's confirmation rules
remain a soft safety boundary rather than a Kubernetes permission boundary.

Pod restarts preserve repositories, Codex credentials, SSH keys, and the
kubeconfig configuration, but terminate the `work` session and any other
in-flight process. The session persists across SSH disconnects, not pod
restarts.
