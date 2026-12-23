### Added
- `cel gateway account on|off <id>` switches one gateway account on or off through the gateway's own management API, then reads the state back from the gateway and reports that. It names the pool and the workspaces and core that bill it before it changes anything, and warns when turning off the last usable account of a pool would refuse them. `--check` reads the same and changes nothing, and is the only form an agent may run.
- The Accounts screen has an on/off switch per account (Claude and Codex). Each switch asks first, showing what the account starts or stops serving; turning an account on while the pools are not applied warns that every agent on the box can use it until they are.
- Core has its own row on the Accounts screen with a pool picker. `cel gateway pools set` takes an optional `core_pool`; an absent key leaves `core.pool` as it is, and `null` clears it.
- `cel gateway pools --json` reports core's pool and where it comes from.

### Changed
- `cel gateway pools --check` names a workspace that is not on the workspace map and falls to the box default pool, as a warning. It does not stop an apply.

### Fixed
- A switch the gateway does not keep is reported as the state the gateway still reads, never as the change that was asked for.
