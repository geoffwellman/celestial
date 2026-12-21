### Fixed
- The sandbox test suite's hourly relay test no longer fails when its run crosses the top of a clock hour. The relay's clock is pinned to the middle of the current hour for that test, so its budget of messages per hour holds. The relay's own hourly budget is unchanged.
