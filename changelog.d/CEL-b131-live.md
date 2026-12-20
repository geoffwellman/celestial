### Added
- The dashboard updates live. Each open page holds one live feed to the dashboard; when a feed it shows changes (a new ask, a PR, a run's step, an agent's state, a skill, a backlog item, a decision), the page reads it again at once, with no reload. A small dot in the top bar says "Live", and says so plainly when the feed drops and is being reconnected. Polling still runs underneath.
- A PR that `cel pr land`, `cel pr open` or `cel pr close` changed shows on an open page within a few seconds: each marks the change once the forge has taken it, and the dashboard's PR lists are read again past that mark.

### Fixed
- A change made outside the dashboard (a skill changed with `cel skills`, say) shows on an open Skills page within a few seconds, and a Skills page opened after it never shows the list from before.
