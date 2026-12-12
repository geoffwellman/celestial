### Fixed
- An agent whose Rex window was moved (by `cel agent regroup` or by hand) is still found where it now is: restarting it, stopping it, and retiring a finished PR's reviewer follow its window to the session that holds it, instead of looking in the session its record named and refusing. A reviewer whose window is gone from every session is still refused, and named.
- `cel agent regroup` stops an agent's move if its record cannot be written, and says so, rather than moving it unrecorded.
