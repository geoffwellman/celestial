### Added
- Named account pools in the box config: `gateway.pools` (each pool a list of account ids), with `gateway.default_pool` and `gateway.default_overflow` (b89). `cel gateway pools --check [--json]` lists each pool's accounts with their organisation, and refuses, one line per fault naming its field, an account that is not in the vault, an organisation id given as an account, an account in two pools, and a default pool or overflow that is no pool (or an overflow that is the default pool itself). A box with no pools is fine and is told pools are not set; `cel doctor` shows the same in one line. Nothing is applied to the gateway yet: agents are served as before.

### Changed
- `cel gateway status` names each account by its own id (ACCOUNT), with its organisation beside it (ORG) and its pool once pools are set (POOL). Two seats of one organisation used to show the same id; now each has its own (b89).

### Fixed
- `cel gateway logout <provider> <id>` drops exactly one account. Before, the id was the organisation's, so naming it dropped every seat of that organisation; an organisation id that names two seats is now refused, naming both account ids (b89).
