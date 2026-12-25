### Added
- `cel inbox export` takes `--kind <kind[,kind...]>` (only the records of those kinds, one call for every workspace with `--all-workspaces`), `--id <id>` (only that record) and `--if-exists` (a workspace with no mailbox exports nothing instead of failing). Scripts read the mail through these; no script opens a mailbox file itself.

### Changed
- When a mailbox cannot be read, `cel decide` says which one, shows the decisions of the others and exits 1. It used to leave that workspace's decisions out without a word.
- `cel inbox receipt` no longer finds a message that prune has moved to the archive; it says the message is in no mailbox.
