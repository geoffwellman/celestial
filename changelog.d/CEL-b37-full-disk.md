### Changed
- `cel store back <ws>` makes the files writable again after a switch that stopped once it had sealed them. It left them alone before, and nobody could send to that workspace until a second switch.
- Mail kept in the store can be read on a full disk. `cel inbox count`, `open`, `export`, `cursors` and the dashboard no longer fail with "disk I/O error" when there is no room for SQLite's shared memory file. A command that has to write says that there is no room.
- `cel update --rollback` stops before a build that cannot read the store while any workspace's mail is kept in one. It names the `cel store back <ws>` to run first.
