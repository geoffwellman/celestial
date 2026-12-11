### Added
- Gateway pools by workspace (b89): `gateway.workspace_pools` maps each workspace to a pool, and that workspace's agents bill that pool - orchestrators, leads, solo lanes, team members, reviewers and sandboxes alike. Pools are strict: a launch that names another pool (in its model, or its profile's `pool:`, the review block's `pool:` or `core.pool`) is refused by name before a pane spawns, and a mapped workspace never overflows into another pool.
- `cel gateway pools set` saves the pool settings as JSON, from `--file` or stdin. Only the gateway keys of the box config change, every other key and comment is kept, and invalid settings are refused with the words `cel gateway pools --check` gives, writing nothing. Once pools are applied a save re-applies and lists the accounts it moved. Owner only: `--check` and `--dry-run` are open to agents.
- `cel gateway pools --json` gives the dashboard everything it needs, read only: `applied`, every gateway account with its pool and whether it is usable, the pools with their members, and every workspace on the box with its mapped pool, the pool it gets and where that comes from (the map, the box default, or none).

### Changed
- `cel gateway pools --check` faults a workspace profile or review block whose `pool:` or `overflow:` names another pool than its workspace's mapped pool, naming both, and warns of a map entry for a workspace the box does not have.
- `cel gateway pools --apply` takes `--json` (`{ok, applied, changed, refused, faults}`) and refuses an agent, `--dry-run` included, as the guard does.
- The check's warnings in JSON are `{field, line}` objects, like its faults.
