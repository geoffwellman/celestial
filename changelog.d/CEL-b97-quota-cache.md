### Changed
- `cel quota` answers from the last reading at once and says how old that reading is ("read 3 min ago"). The providers are read behind the answer when the reading is a minute old, never two reads at once; `cel quota --refresh` waits for a read, and `cel quota --cached` starts none. Before, every answer waited on every provider: about 11 seconds with `--cached`, 30 seconds or more without.
- The Factory usage card draws from the same reading, and the dashboard asks for it every 15 seconds, so a read that finishes shows within a few seconds.
- The steward asks for that read once a tick, and only when there is no reading or it is a minute old. Reading the pools no longer starts one, so an answer that is only a read never has a side effect.

### Added
- Each window shows when it resets as a local time and as the time left (`resets 15:30, in 2h 14m`), in `cel quota` and on the Factory usage card.
- The plan's renewal date reads `plan renewal not known` on every account: none of the usage reads on this box carries one.
- A refresh that fails keeps the last good windows with the time they were read, and says the refresh failed in cel's own words.

### Fixed
- `cel quota --cached` was read as a provider name, which added a balance row for a provider called `--cached`.
