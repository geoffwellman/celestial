### Changed
- The steward closes a product's Rex session that no agent is in: an empty one, or one holding only a dead agent's restored idle shell, goes, and its product record goes with it. A session with an owner's own window, a live agent, or a launch in progress is kept, and a session no product record names is never closed, whatever it holds.
- A steward tick makes fewer Rex calls: it asks about only the sessions a product owns, and a block it has already named as in no session is not searched for again while its session is gone.

### Fixed
- A window Rex moved by hand no longer leaves its agent's record naming the old session. Every steward tick follows each agent's window to its block, so restart, stop and reviewer retirement all find it where it is now.
- A block that is in no Rex session is named once in the steward's log, and its record is left as it was. The note no longer reaches the steward's own reading of a tick.
- A dry run of a reviewer retirement writes nothing, and a retirement that is refused after following a moved window leaves the reviewer's record exactly as it was.
- A session-scoped record no longer gains a window when its block moves.
- The steward no longer closes a product's Rex session while an agent is being restarted into it or a new agent is opening its window there. A restart moving its agent's terminal aside, and a launch opening a window under the product's record lock, both keep the session for that tick, and every close is checked again under the record's lock.
