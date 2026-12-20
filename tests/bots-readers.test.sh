# shellcheck shell=bash
# What a bot reads and when it runs (b163, host slice 2): the housekeeper's live readers, PR events once per
# transition, and the read-only view of a bot's folder.
test_bots_readers_events_and_read_only_store() {
  node --test "$CEL_ROOT/tests/bots-readers.test.mjs"
}
