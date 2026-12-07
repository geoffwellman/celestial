### Changed
- The steward's process and server steps (`memory`, `orphans`, `services`, `suite_lock`, `servers`, `orphan_servers`, `serve_sweep`, `preview_sweep`, `build_daemons`) run natively in the Rust tick instead of as bash functions through the bridge; what each says, mails, records, stops and reaps is unchanged.

### Fixed
- `cel steward --step <name>` (and so `cel agent rex-upgrade`) refused because a steward tick is running exits 75 instead of 0, so a caller knows nothing ran. A timer's tick that finds another running still exits 0.
- A blocked rex upgrade whose open item names a session or agent that has since gone, with live reviewers now all that stand in the way, has that item updated once to say so; a session or agent appearing where root was told only of reviewers is said again.
- The steward's report of older launch lines no longer fails the tick when its marker cannot be written: it says so and the tick goes on (the report may be repeated next tick).
- The steward's "unledgered preview/dev servers" report no longer names the Rex server (the rex binary running `server run`/`server start`, or the pid `rex server status` names - its tailnet listener runs in whatever directory Rex was started from), the A2A service (the cel-a2a unit), the decide bridge, or a box service declared in services.d running its declared command. They are known by what they are, never by the port: a `cel` or `node` process that is none of them is still reported.
- The steward's orphan-server, suite-lock and build-daemon steps read the real `/proc` outside this checkout's own test suite: `CEL_SERVE_PROC_ROOT` is a test seam, honoured only under `tests/run.sh`, since these steps stop what they find.
