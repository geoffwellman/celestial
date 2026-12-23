### Added

- The palette's **Defer all for <product>** puts off that product's asks and to-dos until tomorrow, in the same bulk defer the Inbox's picked cards use.
- `g` then `p` opens Pull requests.
- The Bots page's **Add from template** asks which workspace the bot belongs to and cannot be sent without one. `cel bot add <template> --workspace <ws>` writes it; a workspace the registry does not name is refused.
- The Bots page says, above its table, when gateway pools are set but not applied: no bot can start until they are, with a link to Accounts.

### Changed

- The palette opens an agent on Agents, not Home, and a PR on its own PR page, not the forge.

### Fixed

- Runs, Activity and Agents no longer scroll the whole page sideways on a phone: the Runs table scrolls inside its own box, and the Activity filters and the Agents detail wrap or stack.
