### Changed
- A turn that ends on an API error is shown as `error` on the host, with its reason (`429 rate_limit`, `400 invalid_request_error`), since when and the next try. Claude Code reports it through its StopFailure hook; omp and Pi report it when the turn ends. `cel agent list` shows the next try.
- Mail does not restart an agent whose turn ended on an error before its next try: 10, 20, 40, then 60 minutes from the end of the failed turn, plus a fixed spread of up to 5 minutes per agent. A reset time the error names replaces the pauses, up to an hour. Mail from the owner never waits, and one message of his wakes the agent once. A restart into the same conversation does not wait for the rest of the pause.
- A reason that does not pass by itself (a 400, 401, 403, a prompt too long) is not tried on its own: core is told at once. One that should pass and has not for an hour is reported to core too.
- omp's own retries of a failed turn count as one failed turn, settled when omp's last try has failed or after 120 seconds with no start.
- The pauses, the reasons and the sorting live in one table, `tools/hooks/turn-errors.json`.
- Restart, regroup and update wait for an error turn to be quiet, as they do for idle.

### Fixed
- omp and Pi: a turn that failed on an API error was written as idle on the host, so mail woke the agent at once into the same full account. It is written as an error with its reason and time.
- A state note that times out or is refused is kept and written again until it is written, with a pause that grows up to a minute; it no longer leaves the agent shown as working.
- The steward restarts an orchestrator with no working inbox hook when its last turn ended on an error, as it does when idle, and a recurring job goes on once its agent's errored turn is not tried again.
