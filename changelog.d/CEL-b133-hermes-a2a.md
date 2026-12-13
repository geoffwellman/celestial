### Added
- `cel hermes send|get|list` (b133): a product hands a task to Hermes over A2A, and checks on it, instead of running the hermes CLI over ssh (whose sessions the owner's Hermes desktop client does not show).
  - `send --brief-file <file> [--title <t>] [--continue <task>]` starts a new Hermes session each time, titled "Task from <alias>: <title>", and prints the task id. `--continue` carries on one of the caller's own tasks in the same session.
  - `get <task>` says working, done (with Hermes's result, or where it is) or failed. A task that outlives Hermes's 900 s reply timeout is still followed: its result folder on the box is read first. `send` returns within about 30 s: a task Hermes has not answered by then is reported as working, its task id not yet known, and `get <key>` finds that id once Hermes has logged the message in its audit log.
  - `list` shows the caller's own tasks, from their local records.
  - The caller's Hermes token is the one for its own identity (`cel inbox whoami`, confirmed by its launch, which must name its mailbox). No flag or variable names another token or agent. The token reaches Hermes's curl through a 0600 config file made for one call and removed after, so it is on no command line; it never appears in output, a log or a record.
  - A brief over 50 KB is copied to the Hermes box whole, and the message points at it.
- The guard refuses an agent's reads and writes of a Hermes peer token, and of the owner's `~/.hermes` folder. `cel hermes` names result folders `a2a-results/<key>`, without the Hermes home in front.

### Changed
- The orchestrator and solo roles hand work to Hermes with `cel hermes send`, never the hermes CLI over ssh, and tell the owner the task id it prints.
