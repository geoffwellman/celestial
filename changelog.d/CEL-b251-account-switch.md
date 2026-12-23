### Added
- `cel gateway account on|off <id>` switches one gateway account on or off through the gateway's own management API, then reads the state back from the gateway. Before it changes anything it says what the switch starts or stops serving: for a pooled Claude account, every agent on the box before the pools are applied, or the pool's workspaces and core after. Codex accounts and Claude accounts in no pool are never pooled, so they say any agent on the box can use them, applied or not. `--check` reads the same and changes nothing, and is the only form an agent may run.
- The Accounts screen has an on/off switch per account (Claude and Codex). Each switch asks first, with the same sentences as the verb.
- Core has its own row on the Accounts screen with a pool picker. `cel gateway pools set` takes an optional `core_pool`; an absent key leaves `core.pool` as it is, and `null` clears it.
- `cel gateway pools --json` reports core's pool and where it comes from, whether or not pools are set.

### Changed
- `cel gateway pools --check` names a workspace that is not on the workspace map and falls to the box default pool, as a warning. It does not stop an apply.
- Where agents.yaml gives core its pool, the Accounts screen's core picker names that pool and what clearing core.pool does. Removing a pool that core bills says where core lands.

### Fixed
- A switch is reported as one of three true things: read back as asked, read back as not asked (with cel's words), or not read back, so the state is unknown and the page reads the gateway again. A timed-out switch that took effect reads back as asked.
- A save no longer clears a configured core.pool it did not change.
