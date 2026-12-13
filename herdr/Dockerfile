# syntax=docker/dockerfile:1

# A workstation for AI coding agents: Herdr (terminal workspace that keeps agents running after you
# disconnect), Claude Code, git, gh and kubectl, reached through sshd on :2222.
# Everything runs as the unprivileged user `agent` (1000); sshd too, so it can only log in `agent`.
# /home/agent is a volume (apps/herdr/herdr.yaml): repositories, Herdr sessions and agent logins
# live there and survive new images.
FROM debian:trixie-slim

ARG TARGETARCH
# renovate: datasource=github-releases depName=herdrdev/herdr extractVersion=^v(?<version>.+)$
ARG HERDR_VERSION=0.9.5
# SHA-256 of the release asset; CI reads it from the GitHub release (.github/workflows/herdr.yml).
ARG HERDR_SHA256
# renovate: datasource=npm depName=@anthropic-ai/claude-code
ARG CLAUDE_CODE_VERSION=2.1.346
# Same minor as k3s (host/03-install-k3s.sh).
# renovate: datasource=github-releases depName=kubernetes/kubernetes
ARG KUBECTL_VERSION=v1.37.2

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl openssh-server openssh-client tini \
      git gh jq ripgrep less nano procps bash-completion \
      nodejs npm \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /etc/ssh/ssh_host_*            # the host keys are made on first start, in the volume

RUN case "$TARGETARCH" in arm64) h=aarch64 ;; amd64) h=x86_64 ;; *) echo "unsupported $TARGETARCH"; exit 1 ;; esac \
 && [[ -n "$HERDR_SHA256" ]] || { echo "HERDR_SHA256 build argument is missing"; exit 1; } \
 && curl -fsSLo /usr/local/bin/herdr "https://github.com/herdrdev/herdr/releases/download/v${HERDR_VERSION}/herdr-linux-${h}" \
 && echo "${HERDR_SHA256#sha256:}  /usr/local/bin/herdr" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/herdr \
 && curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && echo "$(curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl.sha256")  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/kubectl

# Installed globally and pinned: Renovate updates it, the auto-updater is off (DISABLE_AUTOUPDATER).
RUN npm install -g --no-audit --no-fund "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && npm cache clean --force

RUN groupadd -g 1000 agent \
 && useradd -u 1000 -g 1000 -m -d /home/agent -s /bin/bash agent

COPY --chmod=0644 sshd_config /etc/ssh/sshd_config.d/herdr.conf
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh

# Check the tools start, and the sshd config parses (with a throwaway host key).
RUN herdr --version && claude --version && kubectl version --client && gh --version \
 && ssh-keygen -q -t ed25519 -N '' -f /tmp/k && /usr/sbin/sshd -t -h /tmp/k && rm -f /tmp/k /tmp/k.pub

ENV DISABLE_AUTOUPDATER=1 \
    LANG=C.UTF-8 \
    TERM=xterm-256color

USER 1000:1000
WORKDIR /home/agent
EXPOSE 2222
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
