### Added
- Bots (first part): a standing bot is declared in its own file, and `cel bot validate` refuses a bad one with the field named (scheduled, heartbeat and triggered each checked). Includes the permission guard (read-only, propose, open PRs; never land; nothing outside the box unless the owner named it), one capped round with its own memory and the owner's stop, report-only-on-change, the housekeeper check, and seven templates that ship off (`cel bot templates`). The live runtime and the dashboard's Bots screen are not built yet; see docs/bots.md.

### Fixed
- A bot that may open PRs can write and open PRs only in its own product's repos, whatever it watches; with none named it writes nowhere.
- A damaged bot state file no longer clears the owner's stop: the round fails with "state unreadable" and the file is left alone. State updates are now locked, so rounds at once cannot lose a spend update.
- `cel bot list` shows a file with no usable id by its file name as invalid, instead of crashing.
- The housekeeper's "more than N days" compares exact time, so a PR idle 2.9 days is over 2 days.
- Every bot names the workspace it bills, a box bot too. A cleared findings list reports "nothing to report".
