### Changed
- CI runs the regression suite as six shards instead of four, and the guard's cases are split by subject over `tests/guard-*.test.sh` (sharing `tests/lib/guard-fixture.sh`), so no single file sets a shard's floor: the slowest shard took 14-16 minutes.
- The `Shard plan and coverage` job runs `tests/run.sh --check-shards <n>`, which also fails on any file under `tests/` that no shard would run (another name, another folder, another language) unless `tests/run.sh` says how it runs.
- A shard builds the sandbox image when one of its tests uses `tests/lib/sandbox-image.sh` through another helper too, not only directly (`tests/run.sh --list --using <file>`).

### Fixed
- Guard tests timed out now and then on a loaded box or runner (the backlog verbs one in CI): four cases each ran hundreds of classifications, 100 s or more, against the 120 s per-test limit. Each is now one test per role or pane, as the reviewer's cases already were.
- Two sandbox proxy tests failed now and then on a loaded runner: their 30 and 700 requests could straddle a minute's end, which rightly gives the per-minute audit and failed-auth budgets a second minute. The proxy's clock is pinned for them.
