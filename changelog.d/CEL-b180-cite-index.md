### Changed
- The guard refuses agent edits and common shell writes to retirement records and their index, including inline Node and Python commands naming that folder. It does not stop a move or deletion of the parent folder. Cleanup can read indexes up to 256 MiB, warns when one is too large and removes unfinished saves left by stopped processes.
