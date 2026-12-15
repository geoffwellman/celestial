### Changed
- The dashboard's first open after a restart shows the last good answer saved before it, marked with the time it was read, and reads again behind it. Home's counts (needs you, agents running, open PRs, usage) no longer wait on every slow read to show.
- A saved answer is kept for the shape of the data it holds, not for the build that wrote it, so an update keeps the last good data. A screen whose data changed shape is read fresh.
- Home: "Reading decisions..." (and the same for the other reads) while a read is still going; "could not be read" only once it has failed. A count still being read keeps its last known value with the time it was read, instead of a question mark. Review approvals say which workspace they could not be read for, and carry the time of their last good read.
- The rail's counts keep their last good value and its time while a read is pending.
- A decision answer that cel does not confirm within 3 seconds puts the card back as it was and says so; the list is read again to show whether cel took the answer.
