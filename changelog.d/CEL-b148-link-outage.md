### Fixed
- A sandboxed agent whose turn ended on a lost model link is woken once its link is back, whether the error was seen while the link was down or only after it came back. Before, a turn first seen after its link returned was never woken, and it stayed dead until mail came.
