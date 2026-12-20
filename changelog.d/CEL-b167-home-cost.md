### Fixed
- An open Home page no longer re-reads the backlog, pipelines and workspace names on every poll: each command-line read waits until its own inputs change, so one live Home page starts about 6 processes a minute instead of nearly 50.
