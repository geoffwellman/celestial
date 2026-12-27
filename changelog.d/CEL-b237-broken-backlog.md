### Fixed

- A product whose backlog file (or archive) cannot be read is now named, with its file, on stderr by `cel backlog list --all`, and the other products are still listed; the command ends 1, as `cel decide list` does for one unreadable workspace. The dashboard's Backlog page names that product in its fault lines, and shows its open and archived items again within 5 seconds of the file being mended, with no restart.
