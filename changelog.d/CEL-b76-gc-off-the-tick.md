### Changed
- gc (b76) runs on a timer of its own, `cel-steward-gc.timer`, at the tick's interval and two minutes after it, instead of near the start of every steward tick: the tick's other steps (dead agents, the review and solo sweeps, mail, memory, servers) no longer wait behind it. gc still runs as often as before, and never at the same moment as a tick: both take the tick's claim, so a tick that finds gc running waits for it (up to 300 s, `CEL_STEWARD_CLAIM_WAIT`) and then runs every step, and gc waits for a running tick. Without the new timer - not installed yet, stopped, or no systemd - the tick runs gc itself, as before.
- `cel steward --install` writes, starts and (`--remove`) removes gc's timer with the tick's; `cel doctor` and `cel update` add it beside a tick installed before, and doctor fails a gc timer that last ran over three intervals ago. Three failed gc runs in a row file one notice to root, as three failed ticks do.
- `cel steward --step <name> --wait` waits for a running tick instead of exiting 75; gc's timer runs `--step gc --wait`.

### Fixed
- A gc sweep spent most of its time (well over a minute on a busy box) re-reading every retained reviewer retirement packet once for each long-settled review checkout. It reads them once per sweep now; what it keeps and removes is unchanged, and a checkout is still asked about alone right before it is removed.
