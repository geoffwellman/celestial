### Added
- `cel run solo|orchestrator|root … --sandbox <provider> --sandbox-models a,b`: the agent's runtime runs in a sandbox - `cel-agent` put in as its `cel` (sha256-checked against the host's copy), a git bundle of the checkout on its branch, the agent in a tmux session - and a Rex window on the host is attached to it. Reconnecting (a dropped client, a Rex restart, the same line again) finds the same sandbox, resumes it if stopped and restarts the agent only if its session ended; it never makes a second.
- `cel sandbox attach <id> [-- argv]`: a terminal in a sandbox on this one (raw, resized with it); on `local-docker` through the Engine API's exec with a TTY.
- `cel sandbox collect … --pr --forge-repo NAME --title T`: after the bundle checks, the branch is pushed with the host's git and its PR opened with `cel forge pr create`; a bundle that fails a check pushes nothing.
- Model access from a sandbox: the proxy also listens on a unix socket, mounted read-only into each sandbox with a model token; the container keeps no network, so the proxy is the only thing it can reach. See docs/sandboxes.md "Model access".

### Changed
- The `local-docker` image (docker/sandbox-base) carries Node, npm, socat and the `claude` CLI, each its own layer; CI builds it once before the suite and the docker tests reuse it.
- Files `cel sandbox put` copies into a `local-docker` sandbox belong to the container's own user.
