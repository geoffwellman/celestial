### Changed
- Dashboard Home: each card row is one line, cut with an ellipsis. The whole text is the row's title, so a pointer and a screen reader still get the part that is cut off.
- Dashboard rail: the colour scheme, the Classic dashboard link and the version fold under one Settings line, closed by default and opened by Enter or Space. Skills and Accounts stay in view; the workspace picker and the host card stay where they were.
- Dashboard Risk: each call that needs you shows its title, one line of what changed, one line of what set it off, and its answer buttons. The full text, every touch of the call and its screenshots sit behind More, closed by default.
- Dashboard Backlog under All products: the products with no items in the chosen state are named in one line after the list, instead of one line each before it. A product whose backlog could not be read keeps its own line.
- Dashboard Decisions: a group that cannot be answered together names the recommended label in its reason, for example `1 of 2 has "Upgrade" more than once`.

### Fixed
- The dashboard's Backlog keeps a saved copy older than its stale limit as loading while the live read is still running. After a restart it showed as unavailable at once; it is unavailable only once a live read has failed.
