FROM mcr.microsoft.com/devcontainers/base:ubuntu-24.04

USER root

ARG TARGETARCH
ARG CODEX_VERSION=0.154.0-alpha.6.2
# renovate: datasource=github-releases depName=kubernetes/kubernetes extractVersion=^v(?<version>.*)$
ARG KUBECTL_VERSION=1.34.1
# renovate: datasource=github-releases depName=helm/helm extractVersion=^v(?<version>.*)$
ARG HELM_VERSION=3.17.3
# renovate: datasource=github-releases depName=fluxcd/flux2 extractVersion=^v(?<version>.*)$
ARG FLUX_VERSION=2.10.1
# renovate: datasource=github-releases depName=kubernetes-sigs/kustomize extractVersion=^kustomize/v(?<version>.*)$
ARG KUSTOMIZE_VERSION=5.6.0
# renovate: datasource=github-releases depName=cli/cli extractVersion=^v(?<version>.*)$
ARG GH_VERSION=2.67.0
# renovate: datasource=github-releases depName=getsops/sops extractVersion=^v(?<version>.*)$
ARG SOPS_VERSION=3.13.3
# renovate: datasource=github-releases depName=FiloSottile/age extractVersion=^v(?<version>.*)$
ARG AGE_VERSION=1.4.0
# renovate: datasource=github-releases depName=mikefarah/yq extractVersion=^v(?<version>.*)$
ARG YQ_VERSION=4.45.1
# renovate: datasource=github-releases depName=jj-vcs/jj extractVersion=^v(?<version>.*)$
ARG JJ_VERSION=0.45.1
# renovate: datasource=github-releases depName=twpayne/chezmoi extractVersion=^v(?<version>.*)$
ARG CHEZMOI_VERSION=2.75.0

RUN apt-get update \
    && apt-get install --no-install-recommends --yes \
        build-essential \
        ca-certificates \
        curl \
        fd-find \
        golang-go \
        jq \
        nano \
        nodejs \
        npm \
        openssh-server \
        bubblewrap \
        python3-pip \
        python3-venv \
        ripgrep \
        supervisor \
        tmux \
        unzip \
        wget \
        zip \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    case "${TARGETARCH}" in \
        amd64) \
            helm_arch=amd64; \
            flux_arch=amd64; \
            kustomize_arch=amd64; \
            gh_arch=amd64; \
            sops_arch=amd64; \
            age_arch=amd64; \
            yq_arch=amd64; \
            jj_arch=x86_64; \
            chezmoi_arch=amd64; \
            ;; \
        arm64) \
            helm_arch=arm64; \
            flux_arch=arm64; \
            kustomize_arch=arm64; \
            gh_arch=arm64; \
            sops_arch=arm64; \
            age_arch=arm64; \
            yq_arch=arm64; \
            jj_arch=aarch64; \
            chezmoi_arch=arm64; \
            ;; \
        *) echo "Unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    install -d -m 0755 /usr/local/bin; \
    dl_dir="$(mktemp -d /tmp/devpod-dl.XXXXXX)"; \
    cd "$dl_dir"; \
    curl --fail --silent --show-error --location \
        "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
        --output kubectl; \
    kubectl_sha="$(curl --fail --silent --show-error --location \
        "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl.sha256" \
        | tr -d '[:space:]')"; \
    test -n "$kubectl_sha"; \
    printf '%s  kubectl\n' "$kubectl_sha" | sha256sum -c -; \
    install -m 0755 kubectl /usr/local/bin/kubectl; \
    curl --fail --silent --show-error --location \
        "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${helm_arch}.tar.gz" \
        --output "helm-v${HELM_VERSION}-linux-${helm_arch}.tar.gz"; \
    curl --fail --silent --show-error --location \
        "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${helm_arch}.tar.gz.sha256sum" \
        | sha256sum -c -; \
    tar -xzf "helm-v${HELM_VERSION}-linux-${helm_arch}.tar.gz" -C "$dl_dir"; \
    install -m 0755 "${dl_dir}/linux-${helm_arch}/helm" /usr/local/bin/helm; \
    curl --fail --silent --show-error --location \
        "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_linux_${flux_arch}.tar.gz" \
        --output "flux_${FLUX_VERSION}_linux_${flux_arch}.tar.gz"; \
    curl --fail --silent --show-error --location \
        "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_checksums.txt" \
        | grep "  flux_${FLUX_VERSION}_linux_${flux_arch}.tar.gz\$" \
        | sha256sum -c -; \
    tar -xzf "flux_${FLUX_VERSION}_linux_${flux_arch}.tar.gz" -C /usr/local/bin flux; \
    curl --fail --silent --show-error --location \
        "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${KUSTOMIZE_VERSION}/kustomize_v${KUSTOMIZE_VERSION}_linux_${kustomize_arch}.tar.gz" \
        --output "kustomize_v${KUSTOMIZE_VERSION}_linux_${kustomize_arch}.tar.gz"; \
    curl --fail --silent --show-error --location \
        "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${KUSTOMIZE_VERSION}/checksums.txt" \
        | grep "  kustomize_v${KUSTOMIZE_VERSION}_linux_${kustomize_arch}.tar.gz\$" \
        | sha256sum -c -; \
    tar -xzf "kustomize_v${KUSTOMIZE_VERSION}_linux_${kustomize_arch}.tar.gz" -C /usr/local/bin kustomize; \
    curl --fail --silent --show-error --location \
        "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${gh_arch}.tar.gz" \
        --output "gh_${GH_VERSION}_linux_${gh_arch}.tar.gz"; \
    curl --fail --silent --show-error --location \
        "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_checksums.txt" \
        | grep "  gh_${GH_VERSION}_linux_${gh_arch}.tar.gz\$" \
        | sha256sum -c -; \
    tar -xzf "gh_${GH_VERSION}_linux_${gh_arch}.tar.gz" -C "$dl_dir"; \
    install -m 0755 "${dl_dir}/gh_${GH_VERSION}_linux_${gh_arch}/bin/gh" /usr/local/bin/gh; \
    curl --fail --silent --show-error --location \
        "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.${sops_arch}" \
        --output "sops-v${SOPS_VERSION}.linux.${sops_arch}"; \
    curl --fail --silent --show-error --location \
        "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.checksums.txt" \
        | grep "  sops-v${SOPS_VERSION}.linux.${sops_arch}\$" \
        | sha256sum -c -; \
    install -m 0755 "sops-v${SOPS_VERSION}.linux.${sops_arch}" /usr/local/bin/sops; \
    curl --fail --silent --show-error --location \
        "https://github.com/FiloSottile/age/releases/download/v${AGE_VERSION}/age-v${AGE_VERSION}-linux-${age_arch}.tar.gz" \
        | tar -xz -C "$dl_dir"; \
    install -m 0755 "${dl_dir}/age/age" "${dl_dir}/age/age-keygen" /usr/local/bin/; \
    curl --fail --silent --show-error --location \
        "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${yq_arch}" \
        --output "yq_linux_${yq_arch}"; \
    yq_sha_col="$(curl --fail --silent --show-error --location \
        "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/checksums_hashes_order" \
        | awk '$0 == "SHA-256" {print NR + 1; exit}')"; \
    test -n "$yq_sha_col"; \
    yq_sha="$(curl --fail --silent --show-error --location \
        "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/checksums" \
        | awk -v col="$yq_sha_col" -v file="yq_linux_${yq_arch}" '$1 == file {print $col; exit}')"; \
    test -n "$yq_sha"; \
    printf '%s  yq_linux_%s\n' "$yq_sha" "${yq_arch}" | sha256sum -c -; \
    install -m 0755 "yq_linux_${yq_arch}" /usr/local/bin/yq; \
    mkdir -p "${dl_dir}/jj-release"; \
    curl --fail --silent --show-error --location \
        "https://github.com/jj-vcs/jj/releases/download/v${JJ_VERSION}/jj-v${JJ_VERSION}-${jj_arch}-unknown-linux-musl.tar.gz" \
        | tar -xz -C "${dl_dir}/jj-release"; \
    install -m 0755 "${dl_dir}/jj-release/jj" /usr/local/bin/jj; \
    mkdir -p "${dl_dir}/chezmoi-release"; \
    curl --fail --silent --show-error --location \
        "https://github.com/twpayne/chezmoi/releases/download/v${CHEZMOI_VERSION}/chezmoi_${CHEZMOI_VERSION}_linux_${chezmoi_arch}.tar.gz" \
        --output "chezmoi_${CHEZMOI_VERSION}_linux_${chezmoi_arch}.tar.gz"; \
    curl --fail --silent --show-error --location \
        "https://github.com/twpayne/chezmoi/releases/download/v${CHEZMOI_VERSION}/chezmoi_${CHEZMOI_VERSION}_checksums.txt" \
        | grep "  chezmoi_${CHEZMOI_VERSION}_linux_${chezmoi_arch}.tar.gz\$" \
        | sha256sum -c -; \
    tar -xzf "chezmoi_${CHEZMOI_VERSION}_linux_${chezmoi_arch}.tar.gz" -C "${dl_dir}/chezmoi-release"; \
    install -m 0755 "${dl_dir}/chezmoi-release/chezmoi" /usr/local/bin/chezmoi; \
    cd /; \
    rm -rf "$dl_dir"

RUN npm install --global "@openai/codex@${CODEX_VERSION}" \
    && command -v codex \
    && codex --version \
    && codex app-server --help >/dev/null \
    && command -v bwrap \
    && supervisord --version \
    && command -v supervisorctl \
    && tmux -V \
    && kubectl version --client \
    && helm version --short \
    && flux --version \
    && kustomize version \
    && gh --version \
    && sops --version \
    && age --version \
    && yq --version \
    && jj --version \
    && chezmoi --version

# Keep the existing SSH username and UID/GID used by the devpod deployment.
RUN usermod --login dev --home /home/dev --move-home vscode \
    && groupmod --new-name dev vscode \
    && printf 'dev ALL=(root) NOPASSWD:ALL\n' > /etc/sudoers.d/dev \
    && chmod 0440 /etc/sudoers.d/dev

COPY entrypoint.sh /usr/local/bin/devpod-entrypoint
COPY agy-daemon.sh /usr/local/bin/devpod-agy-daemon
COPY agy-update.sh /usr/local/bin/devpod-agy-update
COPY agy-updater.sh /usr/local/bin/devpod-agy-updater
COPY haki-sync.sh /usr/local/bin/devpod-haki-sync
COPY issue-teamwork.sh /usr/local/bin/devpod-issue-teamwork
COPY pr-previews.sh /usr/local/bin/devpod-pr-previews
RUN chmod 0755 \
        /usr/local/bin/devpod-entrypoint \
        /usr/local/bin/devpod-agy-daemon \
        /usr/local/bin/devpod-agy-update \
        /usr/local/bin/devpod-agy-updater \
        /usr/local/bin/devpod-haki-sync \
        /usr/local/bin/devpod-issue-teamwork \
        /usr/local/bin/devpod-pr-previews \
    && ln -s /usr/local/bin/devpod-entrypoint /usr/local/bin/devpod-bootstrap

ENV PUBLIC_KEY_URL=https://github.com/dtavana.keys

EXPOSE 2222

ENTRYPOINT ["/usr/local/bin/devpod-entrypoint"]
