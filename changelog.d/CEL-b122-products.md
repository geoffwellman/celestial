### Added
- Each product has its own page in the dashboard app, with tabs for Overview, Backlog, Runs, Pull requests, Agents, Pipeline and Settings. Each tab shows only that product's data; a product's page is opened from the rail's Products list.
- Give work: one box on every screen. Type what you want, pick where it goes (core routes it, or a product's pipeline), and press Enter. It replaces the Classic dashboard's composer, Pipelines' Start run and Decisions' Make a task as the one place to give work.
- Land all approved in the search: it names the PRs that cel finds approved at their head, asks you to confirm, then runs `cel pr land` for each in turn and shows cel's words for each. Refused from a dashboard an agent started.
- The Inbox filter for risk checks: the rail's Risk count opens the Inbox with only the risk-check cards.
- The rail's counts show their age when they are last-known values (for example "Inbox 50 · 2m"); "?" only when a count has never been read.

### Changed
- The Classic dashboard no longer has its composer. Give work in the app is the place to send work.
- Pipelines is the Pipeline tab of each product's page. `/pipelines` opens the first product's Pipeline tab (or the product named by `?pipeline=`), and the rail's Settings group no longer links to it.
- The product's Settings tab says plainly that it shows what the app reads from the workspace and cannot change it yet.
