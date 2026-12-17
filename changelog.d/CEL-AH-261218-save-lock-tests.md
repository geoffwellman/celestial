### Fixed
- A sandbox's end of life no longer stops a sandbox whose save is still running. It leaves it alone, says so, and tries again on the next pass. The busy message now says the save that holds the lock runs for up to 120 s from the host's side. The save-lock tests wait until the lock is really held and no longer kill other processes on the box.
