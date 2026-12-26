### Changed

- A workspace switched to its mail store has its mailbox, archive and cursor files closed (mode 000) instead of read-only. A script that opens the mailbox file itself is refused with "Permission denied" instead of reading the mail as it was at the switch. `cel inbox export --workspace <ws>` reads the mail, `cel store back <ws>` gives the files back, and docs/inbox.md says how.
- A look by the steward closes a switched workspace's file that is still open: one a switch of an older build left read-only, or one a kill left at 0400. It says one line when it closes one.
