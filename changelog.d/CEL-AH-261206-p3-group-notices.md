### Added
- `cel decide notice <kind> --title ...` (and `cel inbox notice`, its one writer): a routine notice for the owner - a PR landed, a branch rebased, a restart, a spend step - filed as a `cel decide` record with `routine: true` and `notice: <kind>` and no options. It never asks him to choose and never counts as needing him; he closes it with `cel decide drop` ("already done", "no longer needed"). The same title while it is open updates it, which also turns the sender's own open question of that title into a notice; an ask under it turns it back.
- `cel decide list` shows asks in one workspace that share a `--group-key` as one entry: a line with their count, each ask under it, then the newest ask's card. `--json` gives each such record `group: {key, count, ids}` and keeps the group together. A notice reads `NOTICE (<kind>)`.

### Changed
- A Rex restart or upgrade that brought every agent back is a routine notice for the owner (`restart`), not an escalation to root; one that left an agent down still goes to root as a blocker.
- Sandbox spend passing another USD 50 is a routine notice for the owner (`spend`, one group per month) instead of an escalation to root; reaching the monthly ceiling still escalates to root.
- The steward's daily "open owner decision(s)" line and its stale-decision reminder skip routine notices, and the reminder says asks sharing a group key as one line with their count and ids. A routine notice no longer holds an orchestrator alert as if it were a card asking the owner.
- The Focus Flow decide bridge does not mirror routine notices (they would flood the owner's Inbox), and withdraws the card of a question turned into one.
- The classic dashboard keeps routine notices out of needs-you and its counts, in a folded "routine notices" section whose cards carry only the two one-click closes.
