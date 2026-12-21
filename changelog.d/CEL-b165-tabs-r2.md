### Changed
- A product's page shows the real screens on its tabs, each narrowed to that product: Backlog, Runs, Pull requests, Agents, Pipeline and Settings. Settings is the product's own registry page, pipeline included, with no box controls.
- The tab is in the page's address, so a link or a reload opens the same tab, and keyboard selection changes the address.

### Fixed
- A run link under one product can no longer open another product's run.
- A product's pull requests that could not be read say so, instead of showing an empty list.
- A product's pull request groups show no count and no "None" while some of its repos cannot be read, since the repos not read may hold the missing PRs.
- A product's Backlog tab opened on another product's item keeps its own status filter.
- Opening a product by its bare name keeps the tab and the Pull requests filters and period in the address.
