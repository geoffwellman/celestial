### Fixed
- The dashboard now reads each open Forgejo PR's checks from the status at its head, so a Forgejo PR shows green, red, running or none, and Land all approved offers it when it is approved and green. A PR whose checks cannot be read, or are for another head, still reads as unknown and is held back.
