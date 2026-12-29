### Fixed
- The Accounts page no longer ends an apply or a save of the gateway pools while cel is still running it: the apply goes on when the page is closed, a second press starts no other, and past the page's wait the page says cel was not ended and shows its state. cel does not restart the dashboard while an apply or an undo of the pools runs; the restart waits and is done once it has ended.
