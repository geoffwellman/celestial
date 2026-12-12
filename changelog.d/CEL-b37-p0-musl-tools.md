### Changed
- `cel setup` also installs musl-tools when it is missing: the musl C compiler the release build will use for the C code in its crates (the coming SQLite store for mail and agent state, b37). CI's release and suite jobs install it too.
