# syntax=docker/dockerfile:1.7

ARG BUN_IMAGE=oven/bun:1-debian
ARG CCS_REPO=https://github.com/Lexus2016/claude-code-studio.git
ARG CCS_REF=main

# Keep the agent/tool versions overrideable from CI.
ARG CLAUDE_CODE_VERSION=latest
ARG CODEX_VERSION=latest
# Pinned: a floating ref changed the image under us once already (tokless
# moved its npm tools from npm to Bun between two weekly builds). Renovate
# (renovate.json) proposes the bumps; CI's verify.sh gates every one.
# renovate: datasource=github-releases depName=HoangP8/tokless
ARG TOKLESS_VERSION=v1.0.28
# OpenMemory publishes no releases: pin a commit of main.
# renovate: datasource=git-refs depName=https://github.com/mem0ai/openmemory.git currentValue=main
ARG OPENMEMORY_REF=2df78cc48e5f688a771fee5b39899325accc2450
# renovate: datasource=pypi depName=headroom-ai
ARG HEADROOM_VERSION=0.46.0

# -----------------------------------------------------------------------------
# Builder: fetch and build CCS from the upstream repository.
# -----------------------------------------------------------------------------
FROM ${BUN_IMAGE} AS ccs-builder

ARG CCS_REPO
ARG CCS_REF

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    python3 \
    make \
    g++ \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY scripts/ccs-fetch.sh /usr/local/bin/ccs-fetch.sh

# One definition of "a runnable CCS tree" — the entrypoint's startup updater
# runs the same script, so a self-updated container and a rebuilt image are the
# same code.
# CCS_COMMIT is only a cache key: CI passes the commit CCS_REF points at, so
# this layer is rebuilt when upstream moves and reused when it has not.
ARG CCS_COMMIT=
RUN chmod 0755 /usr/local/bin/ccs-fetch.sh \
    && ccs-fetch.sh /src "${CCS_REPO}" "${CCS_REF}"


# -----------------------------------------------------------------------------
# Runtime
# -----------------------------------------------------------------------------
FROM ${BUN_IMAGE} AS runtime

ARG CLAUDE_CODE_VERSION
ARG CODEX_VERSION
ARG TOKLESS_VERSION
ARG OPENMEMORY_REF
ARG HEADROOM_VERSION
ARG CCS_REPO
ARG CCS_REF

ENV DEBIAN_FRONTEND=noninteractive
ENV NODE_ENV=production
ENV PORT=3000
ENV HOST=0.0.0.0
ENV WORKDIR=/app/workspace
ENV CCS_CONFIG_PATH=/app/data/config.json
ENV CCS_ENV_PATH=/app/data/.env
# Every Claude session spawns its own Python/Node MCP servers; glibc's default
# of 8 malloc arenas per core inflates the RSS of each one for no gain here.
ENV MALLOC_ARENA_MAX=2
# What the startup updater tracks. A build pinned to a tag stays on that tag:
# the updater only reinstalls when the ref resolves to a different commit.
ENV CCS_REPO=${CCS_REPO}
ENV CCS_REF=${CCS_REF}
ENV HOME=/home/bun
ENV PATH=/home/bun/.local/bin:/home/bun/.bun/bin:${PATH}:/opt/agent-tools/bin
# The oven/bun base sets BUN_INSTALL_BIN=/usr/local/bin, which only root can
# write: `bun add -g` as bun then fails with EACCES at the link step, so
# tokless's Bun install path cannot work. Link global bins into bun's home.
ENV BUN_INSTALL_BIN=/home/bun/.bun/bin

# libatomic1: the Node.js that tokless downloads (v26) links against
# libatomic.so.1. Without it every tokless npm install (codegraph,
# context-mode) fails while tokless itself still exits 0.
# gh comes from GitHub's own apt repository: Debian's package lags by a year.
# gh authenticates from GH_TOKEN at runtime; the system credential helper lets
# plain `git push/clone` over https://github.com use the same token.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && curl -fsSL -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
         https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
         > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends \
    libatomic1 \
    git \
    jq \
    tmux \
    ripgrep \
    gh \
    sqlite3 \
      openssh-client \
      procps \
      gosu \
      tini \
      python3 \
      python3-venv \
    && rm -rf /var/lib/apt/lists/* \
    && git config --system credential.https://github.com.helper '!/usr/bin/gh auth git-credential'

# Copy the complete CCS runtime tree. The builder already installed production
# dependencies; retaining the upstream layout avoids accidentally omitting a
# runtime module as CCS evolves.
WORKDIR /app
COPY --from=ccs-builder /src/ ./
COPY scripts/ccs-fetch.sh /usr/local/bin/ccs-fetch.sh
RUN chmod 0755 /usr/local/bin/ccs-fetch.sh

# Install agent CLIs as the non-root runtime user. npm itself is available in
# the Bun image and the executables are placed in /usr/local/bin.
RUN bun install -g \
      @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} \
      @openai/codex@${CODEX_VERSION}

# Plugin hooks and `#!/usr/bin/env node` shebangs (codex's launcher among them)
# call `node`, which the Bun image does not ship. Bun answers under its
# Node-compatibility mode; a real node is only needed for native addons.
RUN ln -s /usr/local/bin/bun /usr/local/bin/node

# Headroom's stdio MCP server. Keep it in an image-owned venv so persistent
# user config volumes cannot hide or replace its runtime. headroom-ai depends
# on ast-grep-cli, so `ast-grep` (structural code search) lands on PATH too. ProjectMem is
# installed and wired by tokless (see TOKLESS_TOOLS below).
RUN python3 -m venv /opt/agent-tools \
    && /opt/agent-tools/bin/pip install --no-cache-dir \
         "headroom-ai[mcp]==${HEADROOM_VERSION}"

# Debian's /etc/profile resets PATH, so login shells (tmux panes, `bash -l`)
# would lose the ENV PATH above. Re-export it from profile.d.
RUN echo "export PATH=\"${PATH}\"" > /etc/profile.d/ccs-path.sh

# Prepare user-scoped directories while still root so ownership can be set.
RUN mkdir -p \
      /home/bun/.local/bin \
      /home/bun/.local/lib \
      /home/bun/.claude/skills \
      /home/bun/.codex \
      /home/bun/.bun \
      /home/bun/.config \
      /home/bun/.cache \
      /home/bun/.openmemory \
      /home/bun/.local/share/openmemory \
      /home/bun/.projectmem \
      /home/bun/.headroom \
      /app/data \
      /app/workspace \
      /app/skills \
    && chown -R bun:bun \
      /home/bun \
      /app/

# Switch to bun before running user-scoped installers.
USER bun

# Claude Code plugins bundled into the image. The CLI clones marketplaces over
# SSH first and falls back to HTTPS, which is what happens here (no keys).
RUN claude plugin marketplace add DietrichGebert/ponytail \
    && claude plugin install ponytail@ponytail --yes \
    && claude plugin marketplace add forrestchang/andrej-karpathy-skills \
    && claude plugin install andrej-karpathy-skills@karpathy-skills --yes \
    && claude plugin marketplace add JuliusBrussee/caveman \
    && claude plugin install caveman@caveman --yes

# The same three plugins for Codex, which keeps its own marketplace snapshots
# and plugin cache under /home/bun/.codex.
RUN codex plugin marketplace add DietrichGebert/ponytail \
    && codex plugin add ponytail@ponytail \
    && codex plugin marketplace add forrestchang/andrej-karpathy-skills \
    && codex plugin add andrej-karpathy-skills@karpathy-skills \
    && codex plugin marketplace add JuliusBrussee/caveman \
    && codex plugin add caveman@caveman

# OpenMemory is currently distributed as a source checkout and runs under Bun.
# Install Bun, clone the selected OpenMemory ref, install production runtime
# dependencies, and create the same launcher shape as the upstream installer.
ARG OPENMEMORY_REF
RUN git init -q /home/bun/.local/lib/openmemory/src \
    && cd /home/bun/.local/lib/openmemory/src \
    && git fetch -q --depth 1 https://github.com/mem0ai/openmemory.git "${OPENMEMORY_REF}" \
    && git checkout -q FETCH_HEAD \
    && rm -rf .git \
    && cd cli \
    && bun install --production \
    && printf '%s\n' \
         '#!/bin/sh' \
         '# Managed by the CCS full image.' \
         'cd "$HOME/.local/lib/openmemory/src/cli"' \
         'exec /usr/local/bin/bun src/cli.ts "$@"' \
         > /home/bun/.local/bin/openmemory \
    && chmod 0755 /home/bun/.local/bin/openmemory \
    && bun pm cache rm

# tokless binary, pinned and checked against the release's own SHA256SUMS.
# The upstream installer always takes the LATEST release whatever ref it is
# fetched from, and ends by opening /dev/tty, which fails under docker build;
# so download the pinned asset directly. tokless itself still installs the
# latest release of each tool it manages — verify.sh is the gate for those.
# TOKLESS_TOOLS is an explicit list so a tool added upstream never lands in the
# image unchosen; the entrypoint re-wires the same list on every start.
# - headroom is left out: its tokless integration is proxy-only (routes all
#   traffic through 127.0.0.1:8787); this image runs Headroom as MCP only.
# - ponytail is left out: the bundled ponytail plugin already injects the same
#   rules on Claude and Codex, so a second copy in CLAUDE.md/AGENTS.md would
#   only double the per-session token cost.
ARG TOKLESS_VERSION
ENV TOKLESS_TOOLS=rtk,caveman,principles,codegraph,context-mode,projectmem
RUN case "$(uname -m)" in x86_64) arch=x64 ;; aarch64) arch=arm64 ;; *) exit 1 ;; esac \
    && base="https://github.com/HoangP8/tokless/releases/download/${TOKLESS_VERSION}" \
    && cd /tmp \
    && curl -fsSL -o "tokless-linux-${arch}" "${base}/tokless-linux-${arch}" \
    && curl -fsSL -o SHA256SUMS "${base}/SHA256SUMS" \
    && grep " tokless-linux-${arch}\$" SHA256SUMS | sha256sum -c - \
    && install -m 0755 "tokless-linux-${arch}" /home/bun/.local/bin/tokless \
    && rm -f "tokless-linux-${arch}" SHA256SUMS \
    && mkdir -p /home/bun/.local/share/tokless \
    && printf '{"method":"install script","path":"/home/bun/.local/bin/tokless","version":"%s","at":"%s"}\n' \
         "$(tokless --version)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > /home/bun/.local/share/tokless/install.json \
    && tokless --agents claude,codex --tools "${TOKLESS_TOOLS}"

# rtk 1.2.0 and later ship an x86_64 musl binary whose bundled mimalloc uses
# AVX without checking the CPU (rtk-ai/rtk#5043): it dies with SIGILL on CPUs
# and VMs without AVX, e.g. a QEMU guest on the default CPU model. Keep the
# last baseline release next to it; the entrypoint swaps it in only when the
# installed rtk crashes that way. arm64 is not affected.
ARG RTK_BASELINE_VERSION=1.1.0
ARG RTK_BASELINE_SHA256=9454ad1b9489daa57ab0a9f4ebe2faaf4dc82b8a0f26c9e5135151abd7c9378d
RUN if [ "$(uname -m)" = x86_64 ]; then \
      mkdir -p /home/bun/.local/lib/rtk-baseline \
      && curl -fsSL -o /tmp/rtk.tar.gz "https://github.com/rtk-ai/rtk/releases/download/v${RTK_BASELINE_VERSION}/rtk-x86_64-unknown-linux-musl.tar.gz" \
      && echo "${RTK_BASELINE_SHA256}  /tmp/rtk.tar.gz" | sha256sum -c - \
      && tar -xzf /tmp/rtk.tar.gz -C /home/bun/.local/lib/rtk-baseline rtk \
      && rm -f /tmp/rtk.tar.gz \
      && /home/bun/.local/lib/rtk-baseline/rtk --version; \
    fi

# tokless's installer skips a TTY-dependent setup step in an unattended
# `docker build` (it logs "/dev/tty: No such device or address"), so skills
# bundled inside the packages it installs — e.g. context-mode's ctx-doctor,
# ctx-stats, etc. — are left under node_modules and never linked into
# ~/.claude/skills, where Claude Code (and the mirror step below) look for
# them. Link them in ourselves.
RUN for pkg_skills in /home/bun/.local/lib/node_modules/*/skills/* \
                      /home/bun/.bun/install/global/node_modules/*/skills/*; do \
      [ -d "$pkg_skills" ] || continue; \
      ln -s "$pkg_skills" "/home/bun/.claude/skills/$(basename "$pkg_skills")"; \
    done 2>/dev/null || true

# CCS scans /app/skills while Claude Code scans ~/.claude/skills. Mirror any
# tokless-generated Claude skills so the CCS-level system prompt sees them too.
RUN if [ -d /home/bun/.claude/skills ]; then \
      cp -a /home/bun/.claude/skills/. /app/skills/ 2>/dev/null || true; \
    fi

# Seed persistent directories and a conventional config location. CCS's own
# compose file redirects config/env persistence to /app/data.
RUN touch /app/data/config.json \
    && chmod 600 /app/data/config.json \
    && touch /home/bun/.claude/.keep /home/bun/.codex/.keep

# Build-time smoke test. Every tool must resolve from PATH in both a plain
# shell (CCS, docker exec) and a login shell (tmux, `bash -l`).
RUN check='for t in claude codex node tokless rtk codegraph context-mode openmemory tmux pjm headroom ast-grep gh sqlite3; do command -v "$t" >/dev/null || { echo "not on PATH: $t" >&2; exit 1; }; done' \
    && sh -c "$check" \
    && bash -lc "$check" \
    && pjm --help >/dev/null \
    && headroom --version \
    && headroom mcp serve --help >/dev/null \
    && test -f /app/server.js \
    && test -s /app/.ccs-revision

VOLUME ["/app/data", "/app/workspace", "/app/skills", "/home/bun/.claude", "/home/bun/.codex", "/home/bun/.config", "/home/bun/.openmemory", "/home/bun/.local/share/openmemory", "/home/bun/.projectmem", "/home/bun/.headroom"]

EXPOSE 3000

# Unauthenticated liveness endpoint of CCS. The start period covers a startup
# that reinstalls CCS (CCS_AUTO_UPDATE=1) before the server listens.
HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --retries=3 \
  CMD ["sh", "-c", "curl -fsS \"http://127.0.0.1:${PORT:-3000}/api/health\" >/dev/null"]

# The container starts as root so the entrypoint can fix ownership of bind-mounted
# host volumes (Docker creates missing bind-mount dirs as root) before dropping to
# bun via gosu. USER bun above only scoped the preceding build-time RUN steps.
USER root

COPY scripts/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod 0755 /usr/local/bin/docker-entrypoint.sh

# tini reaps zombies (bun does not, and every session spawns MCP/git/tmux
# children). Baked in because not every orchestrator offers `init: true`
# (Cosmos does not); -s keeps it a working subreaper when one does add an init.
ENTRYPOINT ["tini", "-s", "--", "docker-entrypoint.sh"]
CMD ["bun", "server.js"]
