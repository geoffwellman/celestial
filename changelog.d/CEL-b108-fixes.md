### Fixed
- Home says a source is still being read during its first read (decisions, runs, accounts, what happened since you last looked), just after the dashboard starts for example. It no longer says decisions could not be read, or calls the box quiet, before that read has finished.
- The Backlog, Runs and Pipelines pages, asked again while a change was still being read, could take the list from before it as the new one. They now say they are still reading until the new list is in.

### Changed
- A dashboard page shows the list it already has at once while a newer one is read, and says it is still reading. It used to hold that list back for up to a second, and the merged and closed pull requests for up to 20 seconds after a landing.
