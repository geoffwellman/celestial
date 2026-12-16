### Fixed
- The steward's memory restart no longer resumes a sandboxed agent whose sandbox is stopped: it is refused and its runtime keeps running, as a Rex restore already held it.
- A sandbox's state is read with a time limit (`CEL_REX_SANDBOX_STATUS_SECS`, 5 seconds), and a state that cannot be read holds the relaunch rather than letting it resume the sandbox. A sandbox reported running or starting is not held.
- A lane's standing Rex window no longer ends when its sandbox stops: it stays on the terminal, says so once, and attaches again when the sandbox runs (never resuming it), so the lane stays on the agent list. An attach that drops while the sandbox runs is attached again after a short wait, and a destroyed sandbox ends the window with a line saying so.
- A resize of a lane's window reaches the program in it: the sandbox's terminal is sized first, then the program is signalled, so it reads the new size at once.
- SIGTERM or SIGHUP to a lane's window puts the owner's terminal back before the window ends.
- A destroyed, failed or lost sandbox is held with its own line (`a restore does not relaunch it - cel agent start ... --sandbox makes a new one`), not the unreadable-state line.

### Changed
- Keys typed in a lane's standing window count as use: the sandbox's idle stop waits for an owner who is drafting in it. An open window nobody types in is still not use, and keys in the first second of an attach do not count, since the terminal's own replies arrive then.
