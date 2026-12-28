### Fixed
- A cel command that needs a workspace, product or repo and cannot tell which now stops with a non-zero status and one line on standard error naming what it could not tell, instead of printing that on standard output (where a caller took it for an answer) or printing nothing.
