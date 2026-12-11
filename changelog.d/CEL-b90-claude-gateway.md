### Added
- A Claude Code profile can be served by the box gateway (`via: gateway` on `runtime: claude`). The launch points Claude Code at the gateway with its key, read at launch and never written to a file, and names the model the way the gateway serves it: the bare id until pools are applied, `<pool>/<id>` after. A pooled launch on a pool the gateway does not publish, or with no pool to name, is refused before a pane starts. The aliases `opus`, `sonnet`, `haiku` and `fable` name the same pool, so none leaves it.
- A gateway-routed Claude Code launch carries the gateway's session key (`x-session-id`), so the gateway balances it as it balances omp and pi.

### Changed
- A Claude Code launch keeps its hooks in one settings object: a gateway route adds its environment to that object, never a second `--settings`. Any other Claude Code launch is unchanged, byte for byte.
