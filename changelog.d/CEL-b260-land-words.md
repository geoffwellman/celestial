### Fixed

- `cel pr land` no longer says a PR could not be read back when it was read and is merged with no head named: it says that instead, in its message and in its comment on the PR.
- A PR that `cel pr land` finds merged at another head than the one it checked gets a comment that says so. Before, its page ended on "Landing ... (attempting)".
