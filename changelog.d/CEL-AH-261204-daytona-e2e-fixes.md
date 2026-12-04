### Fixed
- The reaper no longer errors on a Daytona sandbox right after `cel sandbox destroy`. Daytona's delete only marks the sandbox (`desiredState` `destroyed`, a change pending) and keeps its state for a while, and a second delete is 409 "Sandbox state change in progress". Such a sandbox now lists as `destroying`, and a delete refused as busy is pending: no error, no alert, asked again on later passes, and alerted on once if it is still there 10 minutes later.
- Daytona stop and resume ask again while Daytona answers 409 for another change in progress, instead of failing.
- `tests/manual/daytona-e2e.sh`: the job clones its bundle with `-b main` (the bundle has no HEAD), compares stdout by whole lines, and says when the model link check passes.
