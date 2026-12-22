### Changed

- The test suite starts each test faster: the fence's fixed answers and the git identity are worked out once per run instead of once per test. A CI shard on main that runs past 10 minutes posts a warning naming the test files that grew against `tests/shard-times.txt`; it never fails the run.
