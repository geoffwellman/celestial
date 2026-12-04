### Fixed
- docs/sandboxes.md no longer says a firewall blocks package installs in a Daytona sandbox: since sandboxes got the normal network, an agent can install with npm, pip or git. The sandbox image test skips only its pip-install check when the host has no python3 to build its test wheel.
