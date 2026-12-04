### Added
- An agent in a sandbox wakes on mail: `cel-agent` carries the runtime's in-sandbox hooks (`cel-agent hooks write <runtime>`, the host's own files built in) and the launch loads them. For pi that is the host's inbox extension, waking the agent only while it is idle and its composer is empty, once per mail. It reports its state (`cel-agent sessions wake`), which the relay brings into the receipt (`wake`, `relayed_at`).
- `cel run … --sandbox … --restart` starts the runtime in its sandbox again from the current launch, in the same sandbox: its files stay, and nothing stops or destroys it.

### Changed
- The steward's inbox-hooks check judges an agent in a sandbox by its in-sandbox wake: one that has not reported `watching` within 10 minutes while the relay is current is told to root once, with its `--restart` line, which restarts only the runtime. A wake report that cannot be read on one relay pass keeps the last one. The one-time "not built yet" note is gone.
