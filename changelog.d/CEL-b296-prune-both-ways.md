### Fixed
- `cel inbox prune` keeps what a kept record refers to, as well as what refers to it. An old ask that a young unread update answers was archived while the update stayed, so the update pointed at nothing. Now the ask, and its resolution with it, stay until the update is read or older than 30 days, when they all go.
