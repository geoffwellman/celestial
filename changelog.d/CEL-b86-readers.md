### Changed
- A reviewer or team member opened as a window of its product agent's Rex session comes back in its own window when it is restarted in place, beside its old terminal. Before, its restart opened a second Rex session under its name. Its receipt keeps the window and the host it was opened for.
- A shell in a Rex session that holds an agent's window is an agent's pane, not a person's, so `cel decide` no longer takes an answer from it as a person's.
- Groundwork for one Rex session per product (b86, part 2 of 4): a product session Celestial has recorded is closed once its last agent window closes and nothing else is in it, and kept while an owner's window is. New launches open exactly as before.

### Fixed
- Agents are found by their own Rex terminal block. The duplicate-runtime checks, the box diagnostics' build owner and the decide check no longer name a moved window's agent at the session it was started in; a copy of an agent running in its terminal is named at that terminal's current pane.
- A recorded product session counts as managed in a Rex upgrade, so a product whose agents have all stopped no longer blocks the upgrade.
