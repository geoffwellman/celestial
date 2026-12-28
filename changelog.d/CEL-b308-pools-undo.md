### Added
- `cel gateway pools --undo [--dry-run] [--json] [--yes]` puts the gateway's account pools back as they were before the last apply: each claude account gets back the prefix it had, the forced prefix is turned off, and the old names are served again. It says first what it will change, names an account changed, added or gone since the apply instead of guessing, works with no model, agent or dashboard, and a run cut short is finished by the next run. It names the agents to restart, core first, each with its own line respelled for the pools being off. It is the owner's, as the apply is.

### Fixed
- A re-apply while the pools are applied kept the pool it moved an account to as the account's prefix before the apply, so an undo could not return it to its first prefix. A re-apply now keeps each account's first prefix.
- `cel gateway pools --apply` refuses while an undo is in progress, and says so.
- The pools apply and undo now switch `force-model-prefix` on the running gateway through its management API, before the first prefix changes, and end on a read of the served names. A running gateway does not read a config file moved over its own, so an apply made by rewriting the file left plain claude ids served until the gateway restarted; the apply now says "not confirmed" and names the restart when the served names disagree with the pools.
