FROM registry.opensuse.org/opensuse/tumbleweed:latest

RUN zypper --non-interactive refresh && \
    zypper --non-interactive install --no-recommends \
      git ripgrep curl tar gzip openssh-clients \
      findutils diffutils patch file which gawk less \
      jq yq \
      unzip zip bzip2 zstd \
      tree fd sqlite3 \
      lsof iproute2 psmisc socat rsync \
      gh ast-grep ShellCheck shfmt just git-delta \
      nodejs nodejs-npm && \
    zypper clean --all

ENV OPENCODE_INSTALL_DIR=/usr/local/bin

RUN curl -fsSL https://opencode.ai/v2/install -o /tmp/install.sh && \
    bash /tmp/install.sh && \
    install -m 0755 /root/.opencode/bin/opencode /usr/local/bin/opencode && \
    rm -rf /root/.opencode /tmp/install.sh && \
    opencode --version

# Claude Code: native installer puts a symlink in ~/.local/bin pointing at the
# real binary under ~/.local/share; copy the binary itself, then clean up.
# Disable auto-updates before installing so the env var applies during install.
ENV DISABLE_AUTOUPDATER=1

RUN curl -fsSL https://claude.ai/install.sh -o /tmp/claude-install.sh && \
    bash /tmp/claude-install.sh && \
    install -m 0755 "$(readlink -f /root/.local/bin/claude)" /usr/local/bin/claude && \
    rm -rf /root/.local /root/.claude /root/.claude.json /root/.cache /tmp/claude-install.sh && \
    claude --version

RUN useradd -m -u 1000 -s /bin/bash agent

USER agent
WORKDIR /work

CMD ["bash"]
