### Added
- `cel store switch <ws>`, `cel store back <ws>` and `cel store reconcile <ws>` (core and the owner only): one workspace's mail moves into its SQLite store and back, and a line an old writer appended to the sealed files is taken once. Nothing is switched by this release; every workspace stays on its files until the switch is run.
- A workspace whose store is damaged, is empty beside sealed files, or has no record of its import is refused by name, and its files are not read in its place.

### Changed
- The mailbox protocol is 2. The protocol-2 golden is pinned in `tests/mailbox-golden.test.sh`.
