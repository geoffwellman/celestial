# THE TOOLS LAYER of a product's agent image (docs/agent-images.md): the
# sandbox base image (docker/sandbox-base, built by cel update as
# cel-sandbox-base:local) plus what every product's one-time steps share -
# gh, omp and bun, rustup with no toolchain of its own, the warm script the
# dependencies layer runs, and, for the platform variant only, Playwright with
# Chromium. `cel image build` (lib/image.sh) builds it as
# cel/tools-<variant>:<hash>, the hash naming this folder's files, the base
# image's id and every build argument, so a changed base, pin or line here is
# a new tag and an unchanged one is never rebuilt. No key, login or agy goes
# in: lib/image.sh inspects the built image and refuses one that has any.
# Each tool is its own layer, so a change to one rebuilds only what follows.
ARG BASE=cel-sandbox-base:local
FROM ${BASE}

USER root

# gh, pinned as agents.yaml pins it (base_tools.gh): lib/image.sh passes the
# release tarball's url, sha256 and member for this host's architecture.
ARG GH_URL
ARG GH_SHA256
ARG GH_MEMBER
RUN curl -fsSLo /tmp/gh.tgz "$GH_URL" \
 && echo "$GH_SHA256  /tmp/gh.tgz" | sha256sum -c - \
 && tar -xOzf /tmp/gh.tgz "$GH_MEMBER" >/usr/local/bin/gh \
 && chmod 0755 /usr/local/bin/gh \
 && rm -f /tmp/gh.tgz \
 && gh --version

# omp, pinned as agents.yaml pins it (agents.omp). Its --version runs with a
# throwaway home, so no state of its own is left in the image.
ARG OMP_URL
ARG OMP_SHA256
RUN curl -fsSLo /usr/local/bin/omp "$OMP_URL" \
 && echo "$OMP_SHA256  /usr/local/bin/omp" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/omp \
 && h="$(mktemp -d)" && HOME="$h" omp --version && rm -rf "$h"

# bun at agents.yaml's version (base_tools.bun; tests/image.test.sh holds the
# two together), its release zip checked against the release's SHASUMS256.txt.
ARG BUN_VERSION=1.4.2
ARG BUN_SHA256_X64=36368faef7527875d5ffa52e53cd48021741f2a83eb6208a8dd64068d422a913
ARG BUN_SHA256_AARCH64=54328bbc2d9c8e0c9f892c544d66c57a83b84139e34909e5ee81758f1ac8fda7
RUN case "$(uname -m)" in \
      x86_64) a=x64 s="$BUN_SHA256_X64" ;; \
      aarch64) a=aarch64 s="$BUN_SHA256_AARCH64" ;; \
      *) echo "no pinned bun for $(uname -m)" >&2; exit 1 ;; \
    esac \
 && curl -fsSLo /tmp/bun.zip "https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-linux-$a.zip" \
 && echo "$s  /tmp/bun.zip" | sha256sum -c - \
 && unzip -q /tmp/bun.zip -d /tmp/bun \
 && install -m 0755 "/tmp/bun/bun-linux-$a/bun" /usr/local/bin/bun \
 && ln -sf bun /usr/local/bin/bunx \
 && rm -rf /tmp/bun /tmp/bun.zip \
 && bun --version

# rustup, unless the base already has it, with no toolchain: a product's
# dependencies layer installs the one its rust-toolchain file names when it
# warms cargo's registry. The same homes as the base's, writable by anyone,
# as the official rust image has them. rustup-init is checked against its
# pinned sha256; rustup checks each component it fetches.
ARG RUSTUP_VERSION=1.29.3
ARG RUSTUP_SHA256_X86_64=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
ARG RUSTUP_SHA256_AARCH64=9f608c142e0e38a78957d0661ba1dfaf0b6fb37184cfaa4b9a0aa57af6184282
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:${PATH}
RUN if command -v rustup >/dev/null 2>&1; then rustup --version; else \
      m="$(uname -m)" \
      && case "$m" in x86_64) s="$RUSTUP_SHA256_X86_64" ;; aarch64) s="$RUSTUP_SHA256_AARCH64" ;; \
           *) echo "no pinned rustup for $m" >&2; exit 1 ;; esac \
      && curl -fsSLo /tmp/rustup-init "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/$m-unknown-linux-gnu/rustup-init" \
      && echo "$s  /tmp/rustup-init" | sha256sum -c - \
      && chmod 0755 /tmp/rustup-init \
      && /tmp/rustup-init -y --no-modify-path --default-toolchain none --profile minimal \
      && rm -f /tmp/rustup-init \
      && chmod -R a+w "$RUSTUP_HOME" "$CARGO_HOME" \
      && rustup --version; \
    fi

# Playwright with Chromium, for the platform variant only (QA and nightly
# QA drive the app in a browser). The package's tarball is checked against
# the integrity the registry published for it; its browsers live where every
# user finds them.
ARG VARIANT=code
ARG PLAYWRIGHT_VERSION=1.65.2
ARG PLAYWRIGHT_INTEGRITY=sha512-Bfg9lfUnqknFzjWrvz2GMckl656TWYwDHiR+T8MQK1V+Sp1D+ODuxpcsnMQ31BYH+LBiKs6kXRMInesqO8F41w==
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
RUN if [ "$VARIANT" = platform ]; then \
      cd /tmp \
      && npm pack --silent "playwright@${PLAYWRIGHT_VERSION}" >/tmp/pack.name \
      && got="sha512-$(node -e 'process.stdout.write(require("crypto").createHash("sha512").update(require("fs").readFileSync(process.argv[1])).digest("base64"))' "/tmp/$(cat /tmp/pack.name)")" \
      && { [ "$got" = "$PLAYWRIGHT_INTEGRITY" ] || { echo "playwright tarball integrity $got is not $PLAYWRIGHT_INTEGRITY" >&2; exit 1; }; } \
      && npm install -g --ignore-scripts --no-fund --no-audit "/tmp/$(cat /tmp/pack.name)" \
      && rm -f /tmp/*.tgz /tmp/pack.name && npm cache clean --force \
      && playwright install --with-deps chromium \
      && rm -rf /var/lib/apt/lists/* \
      && chmod -R a+rX "$PLAYWRIGHT_BROWSERS_PATH"; \
    fi

COPY warm.sh /usr/local/lib/cel/warm.sh

USER agent
WORKDIR /cel
