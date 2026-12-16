### Fixed
- A sandboxed agent whose turn ended on a lost model link is woken once its link is back, whether the error was seen while the link was down or only after it came back. Before, a turn first seen after its link returned was never woken, and it stayed dead until mail came.
- A sandboxed agent whose turn ended on an error shows as `error` in `cel agent list` and on the dashboard, with its message and when the turn ended, never as working. A sandboxed agent whose turn has not been seen yet shows as `unknown`, not working.
- A sandboxed agent whose turn ended on an error idles like any other agent at its prompt, so it stops after its idle time instead of running to its full lifetime. A turn that ended on a lost link is held running for up to 30 minutes while its wake is still owed, so the link can bring it back.
- A sandboxed agent whose runtime retries a failed request shows as working while the retry runs, not as the error it is retrying.
- A lost-link wake is sent only once the turn has stood for 60 seconds, so the runtime's own retries finish first. The check runs on every relay pass, so a wake that could not be sent is tried again on a later pass.
- A lost-link wake is sent once. Whichever check finds it due first claims it, and a send that fails gives the claim back.
- An agent whose turn ends on a lost link is woken at most three times in a row, with no turn that ended well (idle) between - a woken turn notes working, so working does not count. After that root is told once that its model calls keep failing, and the agent is left at its prompt.
- `cel doctor` reports mail as unread for a sandboxed agent whose last turn ended on an error, as it already did for an idle one.
