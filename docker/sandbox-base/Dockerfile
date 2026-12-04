# THE ONE GENERAL SANDBOX IMAGE for the local-docker provider, and the agent
# image on Daytona (docs/sandboxes.md). git, tmux and the basics agent
# runtimes build on, Python with pip and venv, a C toolchain, Node, and the
# agent CLIs (claude, pi); no Celestial code
# - cel-agent and the checkout are put in when a sandbox is created. socat
# carries the agent's model requests from 127.0.0.1:8318 to the proxy's
# socket mounted at /cel/run. It is built by
# cel setup and cel update (lib/install.sh) and by the tests and CI
# (tests/lib/sandbox-image.sh); `cel sandbox image push --provider daytona`
# sends this file's text to Daytona to build there, so it copies no file
# from the host. Each tool is its own layer, the slowest last, so a change
# to one rebuilds only what follows it.
FROM node:22-bookworm-slim@sha256:be979e5523c76fa4d5ca4ebd3099078f220aa47ec39c48ad5b5df9314debd6eb AS node

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git tmux procps socat \
      python3 python3-pip python3-venv build-essential unzip jq openssh-client \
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

# The agent CLI of runtime `pi`, pinned as agents.yaml pins it: an exact
# version, its tarball checked against the integrity the registry published
# for it, installed without its install scripts.
ARG PI_VERSION=1.4.0
ARG PI_INTEGRITY=sha512-Z41LpZ3yYHSC/UUps6Mr39UMFPwH8elhJBG9DY1P7kuzsE5qSK/6eMj2EHzO5evJRQWLbKSqUMw+4nCNtIyiQg==
RUN cd /tmp \
 && npm pack --silent "@earendil-works/pi-coding-agent@${PI_VERSION}" >/tmp/pack.name \
 && got="sha512-$(node -e 'process.stdout.write(require("crypto").createHash("sha512").update(require("fs").readFileSync(process.argv[1])).digest("base64"))' "/tmp/$(cat /tmp/pack.name)")" \
 && [ "$got" = "$PI_INTEGRITY" ] || { echo "pi-coding-agent tarball integrity $got is not $PI_INTEGRITY" >&2; exit 1; } \
 && npm install -g --ignore-scripts --no-fund --no-audit "/tmp/$(cat /tmp/pack.name)" \
 && rm -f /tmp/*.tgz /tmp/pack.name && npm cache clean --force \
 && pi --version

# The agent CLI `cel run … --sandbox` starts (runtime `claude`): an exact
# version, its tarball checked against the integrity the registry published
# for it before anything of it is installed.
ARG CLAUDE_CODE_VERSION=2.1.334
ARG CLAUDE_CODE_INTEGRITY=sha512-yMCkuvXBNicF9La9cXZyo2J1Szz1tbiihk5Bu9bGf5+QkC+xvd7ECx5UEuHVFY/f8w+pVN90HRKyWYtyMZuHRw==
RUN cd /tmp \
 && npm pack --silent "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" >/tmp/pack.name \
 && got="sha512-$(node -e 'process.stdout.write(require("crypto").createHash("sha512").update(require("fs").readFileSync(process.argv[1])).digest("base64"))' "/tmp/$(cat /tmp/pack.name)")" \
 && [ "$got" = "$CLAUDE_CODE_INTEGRITY" ] || { echo "claude-code tarball integrity $got is not $CLAUDE_CODE_INTEGRITY" >&2; exit 1; } \
 && npm install -g --no-fund --no-audit "/tmp/$(cat /tmp/pack.name)" \
 && rm -f /tmp/*.tgz /tmp/pack.name && npm cache clean --force \
 && claude --version

# `pip install --user` works for the agent: Debian marks its Python as
# externally managed, and the user's scripts are on PATH. /home/agent is
# the agent user's home; /home/daytona is the home of Daytona's own user,
# in case a Daytona sandbox runs its commands as that.
ENV PIP_BREAK_SYSTEM_PACKAGES=1 \
    PATH=/home/agent/.local/bin:/home/daytona/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

USER agent
WORKDIR /cel
CMD ["sleep", "infinity"]
