### Changed
- Land all approved (b145) offers only the PRs approved at their current head whose checks are green. An approved PR whose checks failed, are still running or could not be read is not offered: the dialog names it and says why.
- Land all approved lands on the dashboard server, one PR at a time, and the dialog shows each PR's result as it comes. Closing the dialog or losing the connection stops nothing: reopened, it shows the running landing, or what the last one landed and what it did not. While one runs no second one starts. A landed PR's line says landed once, in cel's words.

### Fixed
- Land all approved is refused from a dashboard an agent started by the same test `cel decide` uses: an agent that dropped its own marks before starting the dashboard is still refused through its launch above it, and a dashboard you started with your reader named (`CEL_INBOX_ME`) is no longer refused.
- On a product page in All workspaces, picking a run on the Runs tab no longer switches the page to that run's workspace.
