### Added
- The steward tells you once when it closes an empty product Rex session: one routine notice per tick that closed any (`cel decide notice` kind `session`), naming each session. A tick that closes nothing says nothing. Your Rex app being connected keeps no session open: it is connected to every session, and Rex keeps no per-session focus (b86).

### Changed
- After `cel agent regroup`, each product has one Rex session, named for it. When both the recorded product session and the orchestrator's `<product>-orch` session are there, every agent window moves into the recorded one and the emptied `<product>-orch` closes. An agent whose window also holds a pane of yours is skipped, and the warning names the session that stays. The dry run says, for each session the moves leave, whether it would close or be kept (b86).
- `cel agent regroup --undo` puts each moved window back into the session it left while Rex still lists it. A session the regroup closed is reopened once under its old label for every agent that left it, and the undo says its id is new; each receipt goes back to the scope and host it had (b86).
- Every window a product agent gets is named for the agent (`celestial-orch`, `celestial-lead`): a relaunch in place renames a window opened under an older label such as `celestial solo` (b86).

### Fixed
- Rex leaves a session's `windows` out when the session has no window. Celestial read that as "Rex did not answer", so a stale agent record was never placed, and an empty product session never closed. A missing `windows` is now an empty session everywhere; only a real failure to answer stops a pass.
- The steward's record pass goes on past a session that closes while it is read, and past an empty session, so every stale agent record that can be placed is placed; one it cannot place is named and left as it was.
- An empty product session is closed by the steward's next tick, as before, and a session holding an owner's window is still kept. A session whose windows Rex does not show in full, or a Rex list that is not a list, is never read as empty.
- A product agent with no product record joins its orchestrator's Rex session instead of opening a second session: the session the orchestrator's own receipt names, or the one named `<product>-orch` only when the orchestrator has no receipt. Another workspace's orchestrator is never joined. `cel agent regroup` still adopts that session and gives it the product's name.
- When Rex cannot be run at all (not installed, or refused by a test fence), a launch says so in Rex's own words instead of "Rex did not say", and a dry run still prints the launch line it would run, with that reason after it.
