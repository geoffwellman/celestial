### Fixed
- QA recordings wait for dashboard data before taking screenshots or starting video. If a page still shows the dashboard's own loading messages or missing counts after 30 seconds, the PR reports which page and side did not finish loading instead of showing an unfinished screen. An ask, PR title or agent output that happens to start with "Reading" does not hold the recording.
