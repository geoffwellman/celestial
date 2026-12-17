### Fixed

- CI: the nightly every-ref publication scan - the only check of every ref's history against the private vocabulary - runs in its own concurrency group. It ran on main, so the next land on main cancelled it; it had not finished since 13 Dec.
