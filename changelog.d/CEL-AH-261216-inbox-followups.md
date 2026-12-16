### Fixed
- "Go with the recommendation" (the R key and the selection bar) answers only the option and label you were shown. If the question was re-asked since - its recommendation moved, or its options did - nothing is recorded: the card shows the new recommendation and why cel refused. `cel decide answer --option <n> --label <text> --if-recommended <n>` gives the same check from a shell.
- Home's "All N in Inbox" counts what the rail counts: a group of asks is one entry.
- Home, Product and Risk show the Inbox's own feed, so the rail and the screens update together after an answer; the old /decisions address opens the Inbox without showing Home first.
- The rail's Backlog count keeps the last count it read, with its age, once the Backlog is stale; it no longer shows ? after a restart or a failed read.
- A selection of more than 100 cards is answered in batches of 100, with the count sent shown as each batch lands.
- A batch's "not for me" on an owner to-do is refused with the reason it needs, as the page says.
- The Risk skip button no longer says "label skip": skipping records no label.
