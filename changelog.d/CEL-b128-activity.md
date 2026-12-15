### Added
- Activity in the dashboard app: what landed, what was built, items added, incidents, asks and notices, newest first. A marker says "Since you last looked" above what is new, Mark as seen clears it, and the rail shows how many rows are new. Filter by product and by kind; each row opens its PR, item, run or decision card. `g` then `a` opens it.
- The dashboard server has a new feed, `/api/v2/news`, that Activity and the Home card read.

### Changed
- The Home card "Since you last looked" shows the same rows as Activity and links to it.
