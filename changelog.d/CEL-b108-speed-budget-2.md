### Changed
- The Skills feed no longer changes its bytes on every poll. Its answer is kept while its list, workspaces and loading state say the same, however often cel is read again, so an unchanged list is not compressed again, and the list no longer carries fields no part of the screen reads (`off_honoured_by`, the audit's `at`). Search over names and descriptions finds the same skills as before.

### Fixed
- A dashboard response is compressed only on a path the dashboard reads as a feed. A dotted or percent-encoded path to a picture or to the live stream is no longer compressed, and a stream that writes before it ends now sends its headers first, plain, so a bytes-without-headers response cannot happen.
