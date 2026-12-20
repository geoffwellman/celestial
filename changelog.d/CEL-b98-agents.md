### Added
- Dashboard Agents screen (b98): every agent on the box across workspaces (product and workspace orchestrators, lanes, leads, reviewers, team members and core), filtered by the workspace filter and by product, with its state, role, runtime and model. Selecting one shows what it is doing, where it runs (runtime, model, the box or its sandbox, its Rex window or Herdr pane), the gateway pool it bills, its memory, how long it has run and its recent activity. Attach, Talk, Message, Restart and Stop work from there, each the owner's; Attach on a Rex agent shows the command that opens its terminal, with a Copy button, as a run's page does. A product's Agents tab shows the same list for that product. It takes over the Classic dashboard's orchestrator room, its restart and its agent drawer.
- `cel agent list --all --json` lists every agent that has a conversation, and `cel agent tail` reads any of them, not only an orchestrator.
- `cel agent list --json --resources` gives each agent its model (from its conversation's latest assistant message, else its launch's `--model`), its memory, when it started and its gateway pool.

### Changed
- A dashboard an agent started refuses to focus a pane, as it already refuses every other owner act.
