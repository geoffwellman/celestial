### Fixed
- Applying gateway pools now refuses while a pool that a workspace uses has no usable account (all its accounts disabled or needing login). It names the pool, its accounts and the workspaces that would be refused, and applies nothing. A pool that is only cooling or full for its window still applies.
- The Accounts screen shows that warning beside the pool before you press Apply, and Apply stays off until it is fixed.
