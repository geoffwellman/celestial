### Fixed
- `cel inbox watch` and `cel inbox wait` announce each message once and in the order it was sent, even when mail is pruned, moved into the store, or brought back between two looks. Before, a prune could make a watch skip a message, print half of one, or announce a message pruned before it looked; a store switch could make it announce all the old mail again.
- A watch that cannot tell where it was (its mail could not be read when it began) announces what is still unread for its reader, rather than nothing, and never half a message.
- An archive whose last line had no newline no longer has its next pruned record joined onto that line, in the files and in the store.
- A late archive line taken while a bring-back is open is recorded, so the next reconcile does not take it a second time.
- An idle `cel inbox watch` or `cel inbox wait` reads nothing while its mail is unchanged: `wait` no longer reads the whole mailbox every 30 seconds, and a store-kept mailbox is no longer re-read on each look.
