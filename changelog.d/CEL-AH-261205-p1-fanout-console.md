### Removed
- The fan-out leftovers kept for one release after 2026-11-08: the `cel-fanout` stub, `cel work` and `cel history`, `cel run worker|scout|spike`, `cel mode <p> fleet`, and the guard's handling of processes still carrying a `worker`, `scout` or `spike` role. A product set to a mode other than `solo` is refused at launch as any unknown mode is.
- The `console` alias of core (`cel console`, `cel run console`), its mailbox identity (`CEL_ROLE=console`, the old console directory), its root-mail cursor (`<ws>.root.console.cursor`), its reserved `console` address and the guard's treatment of a console as core. Core (`cel core`, `cel run core`) reads root's mail as before.

### Changed
- The liveness and triage classifiers read their provider, model and key from the `classifier:` section of `~/.local/share/cel/config.yaml`. `cel update` renames an existing `console:` section to `classifier:` in place, once, keys and comments untouched; a file holding both is warned about and left alone.
