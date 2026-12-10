### Changed
- The reviewer reconcile's docs now say which processes it cannot see as still carrying a dead reviewer's launch: one whose environment cannot be read (another user's) and one started with its environment cleared (`env -i`). Such a process does not hold the reconcile back; only the registry row goes, never the session.
