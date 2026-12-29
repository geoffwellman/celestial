### Fixed
- After `cel gateway pools --undo`, a Claude Code settings file that still named a pool (`personal/claude-opus-5-6`) was refused with a 400 and nothing said so. The undo now names the lines to put back (and the address and key of a file on the door), says what the open sessions need, and the Accounts page shows the same notice while the pools are not applied.
