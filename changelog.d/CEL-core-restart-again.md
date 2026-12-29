### Fixed
- A restart left to a waiter (`/cel-restart`, `cel mode`) tries again when the launch refuses it, for example within a minute of the last one; it used to give up without a word. If it does not come in the end, you get a card for core, and core gets a mail for any other agent, with the reason and the line to run. For core, `/cel-restart` also names that line at once.
