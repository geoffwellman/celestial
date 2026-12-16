### Fixed
- An agent in a sandbox whose Rex window is open, and which sits at its prompt, now idle-stops after `sandbox.idle_stop_min`, as one with no window does. Its window used to count as use, so the sandbox ran until its seven-day maximum lifetime.
- A Rex restore, or a retry of a resume it owed, no longer starts a stopped sandboxed lane again by relaunching its recorded line. That launch is held, and its row says the sandbox is stopped.

### Changed
- A lane's Rex window is `cel sandbox attach <id> --window`. It shows on the receipt as a `window` hold, which is not use. An untouched window does not count as activity, but keys typed in it do. A person's own `cel sandbox attach` still holds the sandbox while it runs.
- A window never resumes a stopped sandbox: it refuses one, and when a window ends, for any reason, it says what brings the sandbox back. Mail to the agent, a person's `cel sandbox attach`, or the agent's `cel agent start` line resumes a stopped sandbox, as before.
