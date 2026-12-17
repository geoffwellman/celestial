### Added
- `cel skills reads --scan` records when each skill was last read by any agent (omp, Claude and Pi), from their session logs, and `cel skills list` shows it as `last_read`. `cel skills audit` names the learned skills not read in 60 days and says how many prompt tokens the learned list costs each agent, before and after a clear-out.
- Once a month one card asks the owner about the learned skills not read in 60 days, with their count, a few examples and the token cost. One answer moves them all to the trash (restorable for 30 days), the other keeps them. Nothing moves before he answers.
- The Skills screen shows when each skill was last read, a "Not read in 60 days" filter, what the learned list costs each agent, and the trash with a one-click Restore. A skill read again after it went to the trash is marked.

### Fixed
- The Skills screen's Delete and Move bar acted on skills picked earlier that a new kind, search or Loaded by filter no longer showed. It now counts and acts only on what is shown, and drops the rest.
