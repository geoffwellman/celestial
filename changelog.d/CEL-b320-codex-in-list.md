### Fixed
- `cel gateway pools --apply` names the Codex agents it would refuse: an omp or pi agent on a gateway Codex id (`celgw-codex/`, `ompgw-codex/`) still holds the key it had before the apply, so it is listed as refused with its own launch words as its restart line, and a pipeline run's step on one is named the same way. `cel gateway pools --undo` names those agents too, after a completed apply only.
- The apply's list names each OpenCode profile that goes through the gateway, once per workspace it is in: OpenCode cannot start through the gateway after the apply yet.
- A profile on the box's own Claude login that a pipeline step uses is named with the file that holds its fix (`via: gateway`), in the apply's and `--check`'s words.
- Once pools are applied, a pi pipeline step in a sandbox whose model reaches the gateway as a Claude id (a bare id, `anthropic/`, `ompgw-claude/`, or a profile with `via: gateway`) goes on its workspace's pool. A model of another provider keeps its launch.
- A re-apply keeps the first apply's time as the clock for "started before the apply", so an agent started between two applies is not listed as stale at the second.
- A gateway launch's Claude Code settings no longer leave a plain Claude id from the owner's file in `ANTHROPIC_SMALL_FAST_MODEL` or `CLAUDE_CODE_SUBAGENT_MODEL`: the small fast model follows the haiku alias, and the subagent model is blanked when the box names no routine class.
- The confirm line an apply prints after a `--despite-hold` keeps the option, so the owner's next try is not refused once more.
- While the apply is on hold, the Accounts page no longer says "press Apply" after a Save, and a pool's own fault is said beside the hold.
