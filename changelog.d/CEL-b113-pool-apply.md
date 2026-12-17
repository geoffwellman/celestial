### Fixed
- Applying gateway pools now refuses while a pool that a workspace uses has no usable account (all its accounts disabled or needing login). It names the pool, its accounts and the workspaces that would be refused, and applies nothing. A pool that is only cooling or full for its window still applies.
- The Accounts screen shows that warning beside the pool before you press Apply, and Apply stays off until it is fixed.
- A needs-login account says how old its reading is and that `cel quota --refresh` re-reads it. A login that completes clears that account's needs-login reading at once, so the pools and the doctor line stop calling it dead.
- Core is checked against the pool it launches on (core.pool, else the agents.yaml default), not the box default pool, so a dead core pool is refused even while the box default pool works.
