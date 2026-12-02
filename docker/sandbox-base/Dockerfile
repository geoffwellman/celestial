# THE ONE GENERAL SANDBOX IMAGE for the local-docker provider (docs/sandboxes.md).
# git, tmux and the basics agent runtimes build on, Node, and the agent CLI;
# no Celestial code - cel-agent and the checkout are put in when a sandbox is
# created. socat carries the agent's model requests from 127.0.0.1:8318 to the
# proxy's socket mounted at /cel/run (the container has no network). It is
# built by the tests and CI only (tests/lib/sandbox-image.sh) and is never
# pushed anywhere. Each tool is its own layer, the slowest last, so a change
# to one rebuilds only what follows it.
FROM node:22-bookworm-slim AS node

FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git tmux procps socat \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 --shell /bin/bash agent \
 && mkdir -p /cel \
 && chown agent:agent /cel \
 && git config --system user.name 'Sandbox Agent' \
 && git config --system user.email 'agent@sandbox.invalid' \
 && git config --system init.defaultBranch main \
 && git config --system --add safe.directory '*'

# Node and npm from the official image, not Debian's node stack.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
 && node --version && npm --version

# The agent CLI `cel run … --sandbox` starts (runtime `claude`).
ARG CLAUDE_CODE_VERSION=2.1.334
RUN npm install -g --no-fund --no-audit "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && npm cache clean --force \
 && claude --version

USER agent
WORKDIR /cel
CMD ["sleep", "infinity"]
