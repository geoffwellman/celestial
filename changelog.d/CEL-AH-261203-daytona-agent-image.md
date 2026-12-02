### Added
- `cel sandbox image push --provider daytona`: registers the agent image with Daytona by sending `docker/sandbox-base/Dockerfile` to be built there (no registry, no registry credentials, nothing uploaded beside it), named `cel-agent-<the Dockerfile's sha256>`. A push with an unchanged Dockerfile reuses the registered image and builds nothing. It prints one JSON object (name, id, sha256, reused, status) and remembers the name in `~/.local/share/cel/sandbox/daytona-agent-image.json`. See docs/sandboxes.md "The agent image".
- The sandbox image now carries `pi` (`@earendil-works/pi-coding-agent`, the version agents.yaml pins), checked against its registry integrity like `claude`.

### Changed
- An agent sandbox on Daytona boots the pushed agent image unless `--image` or `CEL_SANDBOX_DAYTONA_IMAGE` names one; with no image pushed, an agent create is refused with the push command. Jobs keep the platform's default image.
