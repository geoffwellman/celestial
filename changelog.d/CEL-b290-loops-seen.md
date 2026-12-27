### Added
- A `/loop` that is on in an agent is now seen. The steward tells root once while it goes on when an agent repeats a message you typed after its `/loop`, or when any message reaches one agent five times within ten minutes with no loop to explain it: which agent, how often, since when, what the turns it started have cost, and how to turn it off (a bare `/loop`). The word is taken back when the repeats stop.
- A loop you turned on with its request gets one routine notice when it starts and one when it ends, with how often it ran and what the turns it started cost. A loop that was already over when cel first looked gets no notice.
- The Agents page shows on an agent's row while a loop is on: until when (a bounded loop), how often it ran and what it has cost, for example "Loop on until 08:30 tomorrow, 12 runs, $3.10", or "Loop on by accident, 57 repeats, $7.50".
- Cel's own mail to an agent is never counted as a repeat, and no message text is kept, logged or mailed by the loop check.
- `cel steward --step loops --replay-days <n>` (n from 1 to 30) prints what the loop rules would have said over the last n days, tick by tick, and changes nothing: no state, no mail, no notice.
