### Changed
- Tests reach hosts only through the proxy the runner gives them. Every test runs with the proxy variables pointing at a dead port, so curl, python, bun, node's fetch and the cel commands that use them cannot reach a provider or any other host; a listener the test owns proves each client goes to the proxy. A test that really needs the network opts in by name and names the hosts it may reach, in its own file, and reaches only those. The one test that opts in, the vendored-skills CLI fetch, names registry.npmjs.org. Clients that ignore the proxy variables and raw sockets are not fenced.

### Fixed
- Tests no longer see the owner's provider keys or forge logins: each test has its own scratch home (only the git identity is copied in), the provider and forge credentials are removed from the environment, and every provider URL setting points at a dead loopback port unless the test sets its own stub. Loopback and the real home's files are not yet hidden from tests.
