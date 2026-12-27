# THE ONE GENERAL SANDBOX IMAGE for the local-docker provider, and the agent
# and offload image on Daytona (docs/sandboxes.md). git, tmux and the basics
# agent runtimes build on, Python with pip and venv, a C toolchain, jq and yq,
# gh, Node, Rust at rust/rust-toolchain.toml's version, and the agent CLIs
# (claude, pi): enough to build and test Celestial itself, with the results
# CI gives (tests/fixtures/sandbox-image-needs.sh, run in CI). No Celestial code
# - cel-agent and the checkout are put in when a sandbox is created, and
# cel-agent carries the agent's model requests to the host. It is built by
# cel setup and cel update (lib/install.sh) and by the tests and CI
# (tests/lib/sandbox-image.sh); `cel sandbox image push --provider daytona`
# sends this file's text to Daytona to build there, so it copies no file
# from the host. Each tool is its own layer, the ones whose pins change most
# often last, so a change to one rebuilds only what follows it.
FROM node:24-bookworm-slim@sha256:57701ab7c5e907b8a28c043c4ae5dad66156fc2016bc05602f07d688cf2c0202 AS node

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

# gawk, since Debian's own awk (mawk) prints no whole number over 2147483647;
# bubblewrap, which the test suite fences each test with; bsdextrautils for
# column, which cel's own tables are printed with.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git tmux procps iproute2 \
      python3 python3-pip python3-venv build-essential musl-tools unzip yq openssh-client ncurses-term \
      gawk bubblewrap bsdextrautils \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 --shell /bin/bash agent \
 && mkdir -p /cel \
 && chown agent:agent /cel \
 && git config --system user.name 'Sandbox Agent' \
 && git config --system user.email 'agent@sandbox.invalid' \
 && git config --system init.defaultBranch main \
 && git config --system --add safe.directory '*'

# jq as agents.yaml pins it (base_tools), not the 1.6 Debian 12 has, which yq
# brings with it: cel needs 1.7 or newer (lib/common.sh JQ_MIN). It stands in
# for Debian's too, so a command run with /usr/bin alone on PATH gets it; the
# diversion keeps an apt upgrade in a product's image from putting that back.
ARG JQ_VERSION=1.8.1
ARG JQ_SHA256=020468de7539ce70ef1bceaf7cde2e8c4f2ca6c3afb84642aabc5c97d9fc2a0d
RUN curl -fsSLo /tmp/jq "https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}/jq-linux-amd64" \
 && echo "${JQ_SHA256}  /tmp/jq" | sha256sum -c - \
 && install -m 0755 /tmp/jq /usr/local/bin/jq && rm -f /tmp/jq \
 && dpkg-divert --local --rename --add /usr/bin/jq && ln -s /usr/local/bin/jq /usr/bin/jq \
 && [ "$(/usr/bin/jq --version)" = "jq-${JQ_VERSION}" ]

# gh as agents.yaml pins it (base_tools): cel's steward and PR commands stop
# without it. It is signed in to nothing here.
ARG GH_VERSION=2.100.0
ARG GH_SHA256=e4d4bb4498e8d007abe545b6568926793ace1b6447da598294a610018cb164be
RUN curl -fsSLo /tmp/gh.tgz "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz" \
 && echo "${GH_SHA256}  /tmp/gh.tgz" | sha256sum -c - \
 && tar -xzf /tmp/gh.tgz -C /tmp "gh_${GH_VERSION}_linux_amd64/bin/gh" \
 && install -m 0755 "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh \
 && rm -rf /tmp/gh.tgz "/tmp/gh_${GH_VERSION}_linux_amd64" \
 && gh --version

# Node and npm from the official image, not Debian's node stack.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
 && node --version && npm --version

# Rust, exactly as rust/rust-toolchain.toml names it - its channel, profile,
# components and targets (the musl target is the runtime build's) - so a
# cargo build of Celestial fetches no toolchain; tests/sandbox-image.test.sh
# holds these lines to that file. rustup-init is checked against its pinned
# sha256, and rustup checks each component it fetches against the channel's
# own hashes. Installed for every user, as the official rust image is:
# cargo's caches under CARGO_HOME are anyone's to write.
ARG RUSTUP_VERSION=1.29.3
ARG RUSTUP_SHA256=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
ARG RUST_VERSION=1.98.1
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo
RUN curl -fsSLo /tmp/rustup-init "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/x86_64-unknown-linux-gnu/rustup-init" \
 && echo "${RUSTUP_SHA256}  /tmp/rustup-init" | sha256sum -c - \
 && chmod 0755 /tmp/rustup-init \
 && /tmp/rustup-init -y --no-modify-path --default-toolchain "${RUST_VERSION}" \
      --profile minimal -c clippy -c rustfmt -t x86_64-unknown-linux-musl \
 && rm -f /tmp/rustup-init \
 && rm -rf "$RUSTUP_HOME/downloads" "$RUSTUP_HOME/tmp" \
 && chmod -R a+w "$RUSTUP_HOME" "$CARGO_HOME" \
 && "$CARGO_HOME/bin/rustc" --version && "$CARGO_HOME/bin/cargo" --version

# The agent CLI of runtime `pi`, pinned as agents.yaml pins it: an exact
# version, its tarball checked against the integrity the registry published
# for it, installed without its install scripts.
ARG PI_VERSION=1.9.1
ARG PI_INTEGRITY=sha512-IAzHs+gTRro5W8vYKXeiP2MX6XgfjcTdTO/bflQQRRdlYz5j3cQHAS1wpJne1/kBCOyTxnGMxqmk5DpQHZkmLw==
RUN cd /tmp \
 && npm pack --silent "@earendil-works/pi-coding-agent@${PI_VERSION}" >/tmp/pack.name \
 && got="sha512-$(node -e 'process.stdout.write(require("crypto").createHash("sha512").update(require("fs").readFileSync(process.argv[1])).digest("base64"))' "/tmp/$(cat /tmp/pack.name)")" \
 && [ "$got" = "$PI_INTEGRITY" ] || { echo "pi-coding-agent tarball integrity $got is not $PI_INTEGRITY" >&2; exit 1; } \
 && npm install -g --ignore-scripts --no-fund --no-audit "/tmp/$(cat /tmp/pack.name)" \
 && rm -f /tmp/*.tgz /tmp/pack.name && npm cache clean --force \
 && pi --version

# The agent CLI `cel agent start … --sandbox` starts (runtime `claude`): an exact
# version, its tarball checked against the integrity the registry published
# for it before anything of it is installed.
ARG CLAUDE_CODE_VERSION=2.1.345
ARG CLAUDE_CODE_INTEGRITY=sha512-mwifXFrbs/WOR1o1l8ID+yRf4WJX8NHnsJa9ptIXQ6fa0x3V2daTM+reUH+1TweENbxwLVa05UwdPDbCiiL3cg==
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
# in case a Daytona sandbox runs its commands as that. The locale is the box's
# and CI's: with none, a program counts a letter such as é as two.
ENV PIP_BREAK_SYSTEM_PACKAGES=1 \
    LANG=C.UTF-8 \
    PATH=/home/agent/.local/bin:/home/daytona/.local/bin:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

USER agent
WORKDIR /cel
CMD ["sleep", "infinity"]
