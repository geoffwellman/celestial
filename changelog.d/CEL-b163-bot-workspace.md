### Added

- `cel bot set-workspace <id> <ws>` changes the one workspace a bot belongs to. The name must be one the registry names, and a run in progress refuses the change until it ends. Only the workspace value in the bot's file changes; its comments and the rest stay as they were, and a bot that is on stays on, a bot that is off stays off.
- The Bots page says so on a bot whose workspace cel does not register: the row names the workspace and says the bot cannot run or bill until one is chosen, and its next run is not shown. Every declared bot's row has the same workspace picker that Add uses and a **Set workspace** button.

### Fixed

- `cel bot enable`, `disable`, `run` and `add` are now refused by the guard for an agent, as the verbs already refused one; before, only the verbs did.
