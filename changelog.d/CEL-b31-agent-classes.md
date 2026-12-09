### Added
- Agent classes (b31): `cel agent list` shows each agent's class beside its name, and `cel agent list --json` gives it as `class` - `core`, `product` (a product's own agent, its lead or a lane the owner started: it keeps its resumable session), `long-lived` (a recurring job's agent: its role, folder and memory file outlive its jobs, and each job is a fresh session) or `one-time` (made for one piece of work: a pipeline step's agent, a PR's reviewer or QA agent, a team member, a direct pane).

### Changed
- A one-time pipeline step's agent now leaves no record behind when its step ends - returned, failed or timed out: besides its session, sandbox, folder and worktrees, its Rex record's lock files, the markers of a launch that never finished (once Rex shows no session of it is left), and its row in the map `cel agent start` resumes sessions from all go. A recurring job's agent, like the product's agent and its lead, is never shut down by it.
