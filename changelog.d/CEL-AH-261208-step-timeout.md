### Added
- Pipelines: a step has a `timeout` (`timeout: 2h` on an agent or script step; an hour when not set, or the run's active time when that is less). `cel pipeline validate` checks it: a duration of a minute or more, no more than the run's `limits.active_time`, and not on a decision step, each refusal naming the step.

### Changed
- Pipelines: a one-time step's agent is shut down when its step ends (returned, failed or timed out), once its start has finished: its session is closed, its sandbox destroyed once its work is saved to the host, and its folder and worktrees removed, with each worktree's uncommitted work kept in the repo as a commit under `refs/cel-step/`. Any other file in its folder, in no git worktree, is deleted. A shutdown that was lost (the box restarted) is started again, up to three times; one that left something behind is mailed to the product's agent once. A long-lived agent is never shut down by this.
- Pipelines: a one-time step's agent is started detached from the steward's tick, so a slow start no longer holds the tick; a later tick gives a started agent its task, or fails the step with the start's reason. Its session is always a Rex session, whatever the workspace's session backend.

### Fixed
- Pipelines: a step whose agent never hands over no longer stays running for ever, counting against the run's active time. Past its timeout it fails with a reason naming the step and the timeout, its command is stopped, and the run goes to the step's `unmatched` with its one card. A one-time agent whose process is gone fails its step at the next tick, without waiting for the timeout.
