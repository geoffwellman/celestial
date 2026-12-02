### Changed
- `cel inbox` runs in the Rust runtime (`lib/rt.sh` hands it over; `docs/inbox.md`). Every subcommand's output and exit status are unchanged. The formats and locks both implementations follow are written down in `docs/mailbox-contract.md`, mailbox protocol version 1.
- `cel inbox watch … --parent N` is one process with no children: it sleeps on inotify for the mailbox and a pidfd for its parent, and exits the moment the parent does, instead of a `tail`/`jq`/shell tree that polled the parent every 5 seconds. Its lines, its desktop notices and its lock are unchanged.
- `cel inbox count` reads a per-mailbox unread index (`~/.cache/cel/inbox-index/`) instead of re-parsing the mailbox on every look.
- Claude's idle-mail checker asks `cel inbox count --json` once per check instead of starting a shell that sources `lib/inbox.sh` and runs `jq`.
- Reviewer retirement, run evidence, the steward's inbox-hook check, `cel doctor` and orphan cleanup recognise both the Rust watcher and a bash one still running from before the update; `cel doctor` counts watchers once per parent (it counted each bash watcher twice) and says how many bash watchers remain.

### Added
- `cel inbox count --json`: one object, `{state, reader, workspace, unread, items}`, with the reader's own unread records (as the idle-mail checker saw them before).

### Fixed
- A torn last line (a write still in progress under another process's lock) is no longer reported as a corrupt mailbox by `cel inbox` while that write can still finish.
- The steward's reminder supersede and its "ready" clear find and close their reminders under the mailbox lock, so a reminder sent at the same moment can no longer be left open beside the new one.
- `cel inbox resolve`, and mail to `owner` or of kind `decision`, wait for `cel decide`'s lock, so a question answered from the dashboard and resolved from the inbox at once is closed once.
- A desktop notice that hangs no longer stops `cel inbox watch` from announcing mail or from exiting on INT/TERM.
