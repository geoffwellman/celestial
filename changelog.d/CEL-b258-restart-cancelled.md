### Fixed

- An agent the steward asked to stop for a memory restart is told when no restart is coming: its memory fell back under the limit, memory restarts were turned off, or its product was switched off on the box. It is told to carry on, root hears it is over, and a message that cannot be sent is tried again on the next tick. Before, the steward said so only in its own output, and the agent stayed stopped. (b258)
- An agent asked to stop that has been idle for 30 minutes without its restart is named to root once, with what the restart waits on. (b258)
