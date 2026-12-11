### Changed
- The runtime pins in `agents.yaml` now match the versions the box runs: Claude Code 2.1.345, oh-my-pi 19.5.0 and Pi 1.9.1. The Claude Code and oh-my-pi release assets carry the SHA-256 digests published for those versions. Setup keeps an installed runtime at whatever version it has; updates still come from each runtime's own updater.
