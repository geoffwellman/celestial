### Changed
- `cel update` (b73) checks an agent `agents.yaml` pins on purpose against its pin, not the newest upstream release: OpenCode at 2.2.5 and agy at 1.5.14 are current at their pins, and a newer published release is one line under Pinned exceptions - the reason it is pinned, the release that is out, and where to bump the pin - never a failure. A pinned agent its updater leaves off the pin still fails. Each pin's reason is now beside it in `agents.yaml` (`update.pinned`), and `cel update --check --agents` compares pinned agents with their pins.
- When Celestial itself completed and only third-party CLIs (the coding agents) did not update, `cel update` ends with one plain line naming each and the version it stayed on, says Celestial itself completed, and exits 2. A failure in Celestial's own update still says "update incomplete" and exits 1.

### Fixed
- Every `cel update` ended "incomplete" only because OpenCode and agy stayed on the releases they are pinned to: their updaters reinstall the pin by design, and the check then compared them with the newest upstream release.
- An update that pulled new commits no longer prints its "update incomplete" summary twice (once from its agent step, once at the end).
