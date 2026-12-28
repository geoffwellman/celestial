### Fixed
- `cel box offload` uses one sandbox for each repository again. Every worktree of a repo, and any throwaway checkout of it, shares that sandbox; a worktree no longer gets a sandbox of its own, which made up most of the sandboxes made.
- Daytona no longer deletes a repo's offload sandbox about ten minutes after a run stopped it. The next run finds it and resumes it, rather than making a new one.
- Worktrees of a repo share the sandbox but not their files: each has its own checkout in it, and its build output is kept for its own next run only.
- A stop Daytona makes at a repo's offload sandbox's idle time is this host's own limit, not the owner's: the next run of the repo resumes the sandbox, instead of every later run being refused until the owner resumes it by hand.
- A run's sandbox charge is paid by the agent that ran the command, not the agent that made the sandbox. The day's offload line and the monthly marks name each agent that spent, with its own amount, and mail that agent in its own workspace. The time between runs is the sandbox owner's.
- A command that is still running in a sandbox when its run ends no longer holds the repo's sandbox for the next run.
- A sandbox its owner stops while a run is under way stays stopped: the run does not stop it again, and the next run refuses it as it refuses any stop of the owner's.
- Once the month's sandbox spend is at the monthly ceiling, the half and three-quarters notices no longer follow it: the ceiling notice says it, and goes to the month's top spender as well as to root.
- A command that exits with status 124 is reported with that status. The run says it ran past its timeout only when it did.

### Changed
- A run that ends stops its repo's sandbox at once, so it stops billing compute while idle. The next run resumes it in a few seconds. A repo's sandbox now lives 24 hours past its last use, not two hours.
- Runs of one repo take turns in its sandbox. A run waits for the one under way, says how long it waited, and that wait is not counted against `--timeout`. A run that waits longer than its timeout gives up and runs here, as any other run the sandbox does not take.
- The last line of a sandbox run says what the run cost and what the repo's sandboxes have cost today.
- The spend of offloaded runs is told to root, and to the agent that ran them, once a day past `sandbox.offload_daily_usd` (USD 5 by default), and at half and three quarters of the monthly ceiling. Each message says who spent how much and on what.
