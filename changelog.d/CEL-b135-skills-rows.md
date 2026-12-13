### Fixed
- The Skills screen is readable at every width: each skill is one row with its full name, its kind and age, and two lines of its description; "Loaded by" is in the skill's own pane. The list no longer runs under the pane.
- The Skills screen opens at once, after a dashboard restart too: the dashboard keeps the last skills list on disk and serves it while it reads the new one in the background.
- `cel skills`: a refused change touches nothing on disk (no trash pruned, no leftover download folder), a trash entry that does not read is kept and named, a delete can always be undone even if it stops partway, and a skill added from a URL stops at the size cap whether or not the server says its size.
