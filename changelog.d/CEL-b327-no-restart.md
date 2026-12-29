### Fixed
- The steward no longer restarts the model gateway because a model left its list while it ran (refused by the provider, or its accounts at their limit): you get one notice instead. A gateway that started without its catalog is still restarted once, and core is told.
- The steward never restarts the gateway while an apply or an undo of the account pools runs or is cut off.
