### Fixed
- The guard reads a command's `$(...)` and backquote substitutions the way bash does: a parenthesis inside quotes or inside a backquote no longer ends the substitution early, so a write to a protected folder later on the same line is refused.
