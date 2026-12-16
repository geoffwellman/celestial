### Fixed
- A sandboxed agent whose turn ended on a lost model link is woken once its link is back, whether the error was seen while the link was down or only after it came back. Before, a turn first seen after its link returned was never woken, and it stayed dead until mail came.
- A sandboxed agent whose turn ended on an error shows as `error` in `cel agent list` and on the dashboard, with its message and when the turn ended, never as working. A sandboxed agent whose turn has not been seen yet shows as `unknown`, not working.
