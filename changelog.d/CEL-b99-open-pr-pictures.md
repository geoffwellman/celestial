### Added

- Pull requests and the PR page show a risk call previewed for every open PR, marked as a preview: worked out from its changed files alone, never recorded, and never a card for you. `cel checkpoint preview <repo>` gives the same answer.

### Fixed

- An open PR that changes a screen and has no pictures now says so. The dashboard only learned that a PR changes a screen from the risk check, which is written just before a merge.
- Recordings and builder screenshots taken at an earlier version of a PR stay on its page and its risk call, after the current ones and marked as older. They were dropped as soon as the PR moved, and the call then said there were none.
