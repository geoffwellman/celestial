### Changed
- A sandbox found running is counted from the start Daytona v2 gives for it (`started_at`), not from the last reading that saw it stopped. The reaper books a sandbox's cost at the stop it sees, so the run before a stop ends there.
- Where a sandbox's time comes partly from a gap (no start or stop from the provider between two readings), its charge is booked at its highest, with `measured_usd` in the spend ledger for the part that was measured. Rows without it are wholly measured, and rows already booked are not changed.
- `cel sandbox cost` only shows: it books nothing and leaves the meter as it was, so asking twice gives the same answer. Its JSON keeps its keys and adds `month_measured_usd` and `month_at_most_usd`.
- The paid-sandbox ceiling counts the highest figure, and its refusal gives both figures when they differ.
- `cel sandbox status` shows the start the provider gives (`provider_started_at`), where it gives one.

### Fixed
- When root's ceiling notice went but another reader could not be reached, root was mailed again at every booking and the day's offload line was never sent. A reader that cannot be reached is now an error of the booking, and holds nothing back.
