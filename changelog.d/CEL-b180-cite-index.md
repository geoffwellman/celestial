### Changed
- The guard now refuses agent writes to retirement records and their index. Cleanup can read indexes up to 256 MiB, warns when one is too large and removes unfinished saves left by stopped processes.
