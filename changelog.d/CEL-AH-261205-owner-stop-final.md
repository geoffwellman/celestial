### Changed
- An owner's stop of a sandbox is final. It is `cel sandbox stop` (or `stop --all`) from his own shell, or a stop its provider made on its own (his dashboard, or a limit he set), and is recorded as `life.stopped_by: owner`. Nothing of ours resumes it: not mail (whoever it says it is from), not an attach, not the lifecycle, not `cel sandbox resume`, not `cel run … --sandbox` or `--restart`. Mail to its agent queues, and root is told once per stop how the owner resumes it.
- The owner resumes it by pressing Start in the Daytona dashboard. The reaper finds the start, reads Daytona's audit log, and takes a start by a user with no API key as his resume (`life.resumed_by: owner (dashboard)`), starting the agent again. A start with the API key, or one the log does not show, is recorded (`life.provider_start`) but the agent is not started, and root is told once.
- `cel sandbox resume <id> --owner` from the owner's own terminal stays as a convenience, a best effort against mistakes; the guard refuses it to agents, along with `cel sandbox` run with a shed environment or under `script`, `unbuffer`, `socat`, `expect`, `setsid` and the like.
- An agent sandbox's idle stop now comes 5 minutes after its turn ends (`sandbox.idle_stop_min`, 15 before).
- Root gets one daily status line per workspace with sandbox time: each sandbox's running hours that day (UTC) and its USD that day and to date.

### Fixed
- `cel sandbox stop --all` and a stop at a sandbox's spend cap save an agent sandbox's work first, as every other stop does. A provider's own stop, which nothing could save before, is recorded as not saved.
