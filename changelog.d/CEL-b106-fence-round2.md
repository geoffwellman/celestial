### Changed
- A test that opts in to a host beyond loopback (`# network:`) now runs in a network namespace of its own. The box's gateway, dashboard and other loopback services are refused to it, a raw socket to any host is refused, and its only way out is a proxy that serves the named hosts and no others. Before, such a test shared the box's whole network.
- Inside a test, the repo's whole git folder (refs, objects, config, hooks, packed refs, worktrees) is read only. Only the checkout's own record (its index and HEAD) stays writable. Before, only its worktrees were read only.
- The regression suite's shards run from a linked worktree of the checkout, as the box's runs do, so the git folder and worktree checks run live in CI.

### Fixed
- The test that checks the box's loopback services is refused now also checks the gateway, dashboard, pages and a2a ports wherever they answer, and it names the ports it checked.
