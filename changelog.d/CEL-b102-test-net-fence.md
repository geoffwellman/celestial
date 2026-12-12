### Changed
- The test suite runs each test in a systemd scope that drops every connection to a host other than this machine, so a test cannot reach a provider or any other host (raw sockets included). Where the user manager cannot do this the run falls back to a proxy and says so in its log; `CEL_TEST_NET_FENCE` picks the mode. A test that really needs the network opts in by name in its own file, and none does.

### Fixed
- Tests no longer see the owner's provider keys or forge logins: each test has its own scratch home (only the git identity is copied in), the provider and forge credentials are removed from the environment, and every provider URL setting points at a dead loopback port unless the test sets its own stub. Loopback and the real home's files are not yet hidden from tests.
