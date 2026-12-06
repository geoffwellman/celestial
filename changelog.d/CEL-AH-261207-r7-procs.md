### Changed
- The steward's process and server steps (`memory`, `orphans`, `services`, `suite_lock`, `servers`, `orphan_servers`, `serve_sweep`, `preview_sweep`, `build_daemons`) run natively in the Rust tick instead of as bash functions through the bridge; what each says, mails, records, stops and reaps is unchanged.

### Fixed
- `cel steward --step <name>` (and so `cel agent rex-upgrade`) refused because a steward tick is running exits 75 instead of 0, so a caller knows nothing ran. A timer's tick that finds another running still exits 0.
- A blocked rex upgrade whose open item names a session or agent that has since gone, with live reviewers now all that stand in the way, has that item updated once to say so; a session or agent appearing where root was told only of reviewers is said again.
- The steward's report of older launch lines no longer fails the tick when its marker cannot be written: it says so and the tick goes on (the report may be repeated next tick).
