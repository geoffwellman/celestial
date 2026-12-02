# THE ONE GENERAL SANDBOX IMAGE for the local-docker provider (docs/sandboxes.md).
# git, tmux and what the agent runtimes need; no Celestial code - cel-agent
# and the checkout are put in when a sandbox is created. It is built only by
# the tests and CI (tests/sandbox-docker.test.sh) and is never pushed anywhere.
FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git tmux python3 nodejs npm procps \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 --shell /bin/bash agent \
 && mkdir -p /cel \
 && chown agent:agent /cel \
 && git config --system user.name 'Sandbox Agent' \
 && git config --system user.email 'agent@sandbox.invalid' \
 && git config --system init.defaultBranch main \
 && git config --system --add safe.directory '*'

USER agent
WORKDIR /cel
CMD ["sleep", "infinity"]
