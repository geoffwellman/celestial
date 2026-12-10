### Fixed
- **End** on the card about a halted run's record now records that you ended it, as every other way of ending a run does: a `stopped` event naming you, the card, how you answered and why you were asked (b80). The run stays halted for good, its record otherwise as it was; an app's task for it reads `CANCELED`. A run ended this way before still reads as it did.
