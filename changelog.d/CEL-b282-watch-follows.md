### Fixed
- `cel inbox watch --all-workspaces` keeps to the registry while it runs. A workspace added after the watch started is followed from the moment it was added, so its first message is announced; before, it was not announced until the agent's next restart. A workspace removed is let go without a word. A registry that cannot be read changes nothing until it can.
- A mailbox that could not be read and was then deleted is said to be gone, by a watch and by a wait, not to be readable again.
- `cel inbox open` says when nothing is open, on stderr, and fails naming a mailbox it cannot read; before, both printed nothing and exited 0.
- `cel inbox open` and `cel inbox read` with `--all-workspaces` fail and name the registry when it cannot be read, in place of saying that there is nothing in any workspace.
