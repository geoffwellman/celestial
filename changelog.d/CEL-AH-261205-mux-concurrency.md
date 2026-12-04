### Fixed
- The sandbox model link (`cel-mux`) no longer tears down when several tasks open streams at once. An open kept waiting at the link's queue could send its OPEN after a later stream's, and the host then ended the link for ids out of order, failing every request on it (the CI failure on #394). A stream's id and its OPEN are now taken in one step.
- At 256 open streams, closing one and opening the next at once no longer ends the link. Both ends now free a stream's place when END has gone each way, or on a RESET, rather than when the host's own work for that stream has finished.
- A host stalled past the deadline (starved of CPU, swapped out) no longer declares a live sandbox link dead. Silence is counted in the host's own pings, not on the clock, and what has already arrived is read before the link is judged.

### Changed
- A pong is now the model link's proof of life: a sandbox side that keeps sending data but answers no ping for 45 seconds (three pings) is declared dead. Data no longer resets the count, except that an interval in which part of one large frame arrived, and no whole frame did, is not counted, so a single frame crawling over a slow link does not end it.
- The model relay protocol is now 2 (`CELMUX2`, `model_relay` 2 in `cel version --json`): the sandbox side now always answers a ping, ahead of anything queued, where version 1 could drop the pong on a busy link. A host on this version puts its own `cel-agent` into each sandbox before linking it, as for any relay protocol change.
