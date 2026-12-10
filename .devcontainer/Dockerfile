FROM mcr.microsoft.com/devcontainers/python:1-3.13-bookworm

COPY --from=ghcr.io/astral-sh/uv:0.11 /uv /uvx /usr/local/bin/

# The base image's Yarn apt repo has an expired signing key that fails apt-get update; Yarn isn't used.
RUN rm -f /etc/apt/sources.list.d/yarn.list \
  && apt-get update && apt-get install -y --no-install-recommends \
    iptables \
    ipset \
    iproute2 \
    dnsutils \
    aggregate \
    jq \
    chromium \
    fonts-liberation \
    fonts-noto-color-emoji \
  && apt-get clean && rm -rf /var/lib/apt/lists/*

# Claude Code and Antigravity CLI (agy) are installed at build time (rebuild the container
# to update them). Their config dirs live in volumes (see devcontainer.json), so they must
# exist with the right owner for the volumes to inherit.
USER vscode
RUN curl -fsSL https://claude.ai/install.sh | bash \
  && curl -fsSL https://antigravity.google/cli/install.sh | bash \
  && mkdir -p /home/vscode/.claude /home/vscode/.gemini
ENV PATH="/home/vscode/.local/bin:${PATH}"
USER root

# .venv and node_modules are volumes (see devcontainer.json), and a new volume takes its owner
# from the image's directory at the mount point. Without these, they'd be root-owned, and vscode
# no longer has the sudo to fix that. Must match workspaceFolder in devcontainer.json.
RUN mkdir -p /workspaces/st_vtt/.venv /workspaces/st_vtt/frontend/node_modules \
  && chown -R vscode:vscode /workspaces/st_vtt

# The base image grants vscode passwordless sudo for everything, which would let anything in
# the container flush the firewall. Replace that grant with one for the firewall script only.
COPY init-firewall.sh /usr/local/bin/
RUN chmod 0755 /usr/local/bin/init-firewall.sh \
  && echo "vscode ALL=(root) NOPASSWD: /usr/local/bin/init-firewall.sh" > /etc/sudoers.d/vscode \
  && chmod 0440 /etc/sudoers.d/vscode
