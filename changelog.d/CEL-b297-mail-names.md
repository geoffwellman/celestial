### Added
- `cel inbox strays` lists the mail waiting in mailboxes that no registered workspace is named by: how many messages are unread, since when, and who has not read them. It only reads; no message text is printed, and it exits 1 when a mailbox cannot be read.
- `cel doctor` warns once for each such mailbox, with the command that reads it (`cel inbox read --for <who> --workspace <name>`). The warning goes once that mail is read, and doctor's exit status does not change for it.

### Fixed
- A send with no workspace named no longer goes into a mailbox called `default` that no workspace is registered under. Root's mail waits in the first registered workspace, which is where core reads it. Mail to anyone else is refused, with one line on standard error that asks for `--workspace <name>`, and nothing is queued.
- A send to a name no workspace is registered under is still queued, and it now says so on standard error, suggesting the registered name when one plainly means it.
- The disk monitor's alerts no longer go to a workspace that must be named `plane`: root's wait in the first registered workspace, where core reads them, and the clean-up lane's in the workspace the lane runs in.
- `cel sandbox dispatch` to anyone but root with no `--workspace` (and standing in none) is refused before the job runs, so a result is never made that cannot be mailed. The result mail names the job's workspace when one is given.
