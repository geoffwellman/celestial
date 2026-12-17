### Added
- Task classes for subagent models: the box config's `subagents:` section names a Claude model for each kind of subagent work (scouting, routine tasks, planning, review, tiny jobs, vision), as a box default with per-workspace overrides. Every omp and Claude Code launch writes them into its own subagent setting in the workspace's pool, so a subagent bills its parent's pool. Pi subagents still use their parent's model.
- `cel subagents list|check|set|spend`: `set` checks that the pool serves the model, refuses a bad one by naming the class, writes nothing then, and is the owner's alone (`--check` is open to agents). `spend` says plainly that the gateway cannot split spend by task class.
- A Subagent models screen beside Accounts, to see and change each workspace's task classes.
- `cel subagents unset` (and clearing a cell on the screen) takes a class's model back out, and a box default is now checked against core's pool as well as each workspace's.
