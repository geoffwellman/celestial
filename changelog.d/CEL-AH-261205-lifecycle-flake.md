### Fixed
- `cel sandbox destroy` no longer exits 1 without a word when the provider's destroy fails: it says why (the reaper's errors) on stderr.
- A sandbox resumed after failed mail wakes no longer shows as running with those failures still counted while its runtime starts: the resume clears them in the same receipt write that marks it running.
