### Fixed
- The read-only repo rule reads a `#` after a process substitution as part of its word, as bash does, so a push after it is refused.
- A push to a read-only repo nested in a substitution, or in a backquote whose directory comes from an escaped backquote, is refused however its directory is spelled. A line nested over four substitutions that writes is refused where the workspace has a read-only repo; a nested read is never refused, at any depth, whatever words it holds (high, teams, instead and pushd are no gh, tea or push) (b192).
