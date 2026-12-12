### Fixed

- `cel pr land` reads a workspace's review verdicts through a file, not a jq argument: past 128 KiB (one argument's limit, about 480 PRs) every land would have been refused for want of a readable approval. `cel team status` and the steward's team check read a team's events and verdicts the same way, and a backlog restore stops before writing if any of its steps fails.
