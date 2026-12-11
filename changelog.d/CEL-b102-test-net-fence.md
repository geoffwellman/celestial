### Changed
- The test suite runs with no network beyond each test's own loopback (a network namespace per test, through bubblewrap; a proxy fallback where bubblewrap cannot run, named in the run's log), so a test cannot reach a provider or any other host. `CEL_TEST_NET_FENCE` picks the mode; a test that really needs the network opts in by name in its own file, and none does.

### Fixed
- Tests no longer see the owner's logins or provider keys: each test has its own scratch home (the git identity is the only thing copied in), the provider and forge credentials are removed from the environment, the real home's agent, ssh, gh and cel-data paths are hidden, and every provider URL setting points at a dead loopback port unless the test sets its own stub.
