### Added
- `cel inbox export` takes `--kind <kind[,kind...]>` (only the records of those kinds, one call for every workspace with `--all-workspaces`) and `--if-exists` (a workspace with no mailbox exports nothing instead of failing). Scripts read the mail through these; no script opens a mailbox file itself.

### Changed
- `cel decide list`, the decision bridge and `cel decide migrate` stop with an error naming the mailbox when a mailbox cannot be read. They used to show "no open owner decisions" for an unreadable mailbox.
- `cel inbox receipt` takes about 150 ms longer, because it asks the runtime for the mailboxes and their cursors. It no longer finds a message that prune has moved to the archive (it says no message is in any mailbox).
