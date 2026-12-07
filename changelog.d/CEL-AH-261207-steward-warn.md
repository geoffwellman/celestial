### Fixed
- An unreadable public share record (`.share.json`) or a services down-count file the steward cannot write no longer ends the steward tick. Each is a warning naming the file (and, for the down counts, the error), said once while that cause lasts and again if it changes or comes back after a fix; the share is left in place, and every later step still runs.
