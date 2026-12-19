### Fixed
- Rex leaves a session's `windows` out when the session has no window. Celestial read that as "Rex did not answer", so a stale agent record was never placed, and an empty product session never closed. A missing `windows` is now an empty session everywhere; only a real failure to answer stops a pass.
- The steward's record pass goes on past a session that closes while it is read, and past an empty session, so every stale agent record that can be placed is placed; one it cannot place is named and left as it was.
- An empty product session is closed by the steward's next tick, as before, and a session holding an owner's window is still kept.
- A product agent with no product record joins its orchestrator's Rex session (the one named `<product>-orch`) instead of opening a second session, and its window is named for the agent. `cel agent regroup` still adopts that session and gives it the product's name.
