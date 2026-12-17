### Added
- Task classes for subagent models: the box config's `subagents:` section names a Claude model for each kind of subagent work (scouting, routine tasks, planning, review, tiny jobs, vision), as a box default with per-workspace overrides. Every omp and Claude Code launch writes them into its own subagent setting in the workspace's pool, so a subagent bills its parent's pool. Pi subagents still use their parent's model.
- `cel subagents list|check|set|spend`: `set` checks that the pool serves the model, refuses a bad one by naming the class, writes nothing then, and is the owner's alone (`--check` is open to agents). `spend` says plainly that the gateway cannot split spend by task class.
- A Subagent models screen beside Accounts, to see and change each workspace's task classes.
- `cel subagents unset` (and clearing a cell on the screen) takes a class's model back out, and a box default is now checked against core's pool as well as each workspace's.

### Fixed
- `cel subagents list` reads the config once, not once per class and workspace: with three workspaces it takes about 0.4 s (it took 6 to 20 s), and a launch reads it once (about 0.1 s, was about 1.1 s).
- A workspace's pool is named as "set, not applied" until `cel gateway pools --apply` has run, on the list and the Subagent models screen; only an applied pool is said to pay for a workspace.
- `cel subagents unset` removes an override whose key is quoted in the config, and `set` replaces that line instead of writing a second one beside it. A workspace name is matched as written, not as a pattern.
- A sandboxed omp launch before pools apply says in one line that its class models are not carried into the sandbox, instead of dropping them silently.
- Saving on the Subagent models screen keeps the saved model on its cell until the list shows it, rather than showing the old model under "Saved".
- `cel help` names `cel subagents unset`.
