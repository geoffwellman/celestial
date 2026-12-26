### Added
- `cel store copy` keeps a checked copy of each workspace's mail store, one file per workspace in `copies/` in the inbox folder. The steward runs it every hour, and skips a store that has not changed. A store that is damaged is not copied: its last good copy stays, and root is told.
- `cel store restore <ws>` puts that copy in the place of a store that is damaged or gone. It keeps what was there, and names the messages that are newer than the copy. It refuses a store that reads whole, and one that it cannot show to be damaged.
- The steward takes mail that a late writer put in a switched workspace's sealed files into the store. It looks at those files each tick and runs `cel store reconcile` only when one changed.
