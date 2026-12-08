### Added
- `cel sandbox image refresh --provider daytona`: builds the snapshot of the installed sandbox image (`docker/sandbox-base/Dockerfile`) at Daytona, boots one sandbox from it, runs `claude`, `pi` and `cargo` there, and only then makes it the default for new agent and offload sandboxes. A failed build or test leaves the default as it was. `cel update` starts it by itself, in the background with its own log (`~/.local/share/cel/sandbox/image-refresh.log`), whenever the image it installed is not the default's - only when Daytona is configured and a workspace allows Daytona sandboxes - says what it costs (about USD 0.01), and tells root once if it fails.
- `cel sandbox image status --provider daytona`: the installed image's snapshot, the default one, and whether they are the same.
- `cel box offload --allow-local`: lets a `--heavy` command run on this box when the sandbox cannot take it.

### Changed
- `cel box offload --heavy` now insists on the sandbox: when the command cannot run there (no sandbox could be made, Daytona not set up, uncommitted changes, a command that needs this box), nothing runs on this box and the exit code is 125, unless `--allow-local` is given. `bash tests/run.sh --offload` therefore fails rather than run the whole suite on the box.
- Any other `cel box offload` run that falls back to this box says so on a line of its own (`FALLBACK - ...`, with the reason), before the command's output and again after it.
- A new Daytona sandbox that is still being made after the usual 120 seconds is waited on for up to 10 minutes (`CEL_SANDBOX_BOOT_SECS`) instead of being given up: the first boot from a new snapshot takes that long.

### Fixed
- A change to the sandbox image that `cel update` installed never reached Daytona: sandboxes and `cel box offload` kept booting the snapshot pushed before it. The update now builds, tests and switches to the new one.
- A sandbox or offload run that boots a snapshot built from an older image than the installed one says so in one line, naming both and the command that brings it up to date; so does an offload run whose `--image` is not the one its warm sandbox was made from.
