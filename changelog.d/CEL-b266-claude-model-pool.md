### Fixed
- Once the gateway pools are applied, a Claude Code agent on the gateway started with `--model`, or a lane with a remembered model, runs on its workspace's pool; it used to start on an id the gateway refuses. A Claude lane may name a pool (`<pool>/<id>`), and the restart line an apply prints for such an agent works as printed (b266).
