### Added
- `cel gateway pools --undo [--dry-run] [--json] [--yes]` puts the gateway's account pools back as they were before the last apply: each claude account gets back the prefix it had, the forced prefix is turned off, and the old names are served again. It says first what it will change, names an account changed, added or gone since the apply instead of guessing, works with no model, agent or dashboard, and a run cut short is finished by the next run. It names the agents to restart, core first, each with its own line respelled for the pools being off. It is the owner's, as the apply is.

### Fixed
- A re-apply while the pools are applied kept the pool it moved an account to as the account's prefix before the apply, so an undo could not return it to its first prefix. A re-apply now keeps each account's first prefix.
- `cel gateway pools --apply` refuses while an undo is in progress, and says so.
