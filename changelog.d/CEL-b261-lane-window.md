### Fixed

- Sandboxes: a save its agent could work on after no longer counts as all its work. A sandbox saved while it ran and then stopped by its provider is kept when a destroy is asked for, and its later work with it; one destroyed with `--discard` says what it did after its last save may be lost. (b261)
- Rex: a sandbox lane's window closes by itself within two steward passes once its sandbox is destroyed and its work is saved; before, the finished terminal stayed. One whose sandbox failed or was lost, or whose work was not all saved, stays open and says which, and what to do. A stopped sandbox's window stays, says its lane is asleep, and attaches again when mail wakes it. (b261)
