### Fixed
- The steward's ready-ticket sweep reads a repo's branches with the workspace's `GH_TOKEN` from `env.local` again, as before the move to Rust. It does this only when the workspace declares no `github.user`, whose own token still wins. No other `env.local` variable reaches gh.
