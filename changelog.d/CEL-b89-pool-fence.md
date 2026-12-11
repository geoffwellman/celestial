### Added

- The gateway door (`cel-gateway-door`): once pools are applied, every agent reaches the model gateway through a loopback service with its workspace's own token, and a request naming another pool than its workspace's is refused before the gateway sees it ("acme's agents bill pool work; this request names personal/claude-opus-5-5"). A full pool's 429 names the pool; nothing overflows. Before pools are applied nothing changes. `cel gateway status` and `cel doctor` report the door, and the steward restarts it.
