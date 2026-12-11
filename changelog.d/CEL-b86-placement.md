### Changed
- One Rex session per product (b86, part 3 of 4): a product's orchestrator, lead, lanes, PR reviewers and team members each open as a window named for the agent, in one session named for the product (`celestial`, or `<workspace>/<product>` when another workspace's product already has that name). Core, and root, keep a session of their own.
- Two first launches of one product share its session: a launch joins the session the product's record names, and a session with the same name that nothing recorded is never joined.
- A running agent is not moved. A restart brings an agent back where its terminal is, including an agent still in a session of its own; a relaunch whose terminal is gone opens in its product's session.
- Retiring an agent closes only its window. The product's session goes with its last agent window, and stays while an owner's window is in it.
