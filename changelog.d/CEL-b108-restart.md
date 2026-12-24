### Changed
- After the dashboard restarts, Home, Inbox, Activity, Agents, Product and Pipelines show the last good answer they had before the restart, at once. The answer is marked with the time it was made ("Reading the box again; this is the answer from HH:MM:SS"), and the live read carries on behind it. The mark goes once the live answer is in.
- When one source is slow after a restart, only its part of the page is from before, named and with its time. Everything else is live.
- A saved answer never shows a repo the dashboard withholds, also when it was made just after the repo was withheld.
- A live read that fails after a restart says so, and gives the time of the last good answer.
- Saving a pipeline file is held while the page shows a saved copy of it. Save is offered again once the file is read live.
- When the agent roster is slow to read, Home, Agents and a product's page keep the agents they had, and Home says the agents are still being read. Before, the older list was given as if it were current.
- Activity with no saved copy answers at once with an empty list, and says it is still reading what happened.
- The saved copies are kept on this box only, in the dashboard's private state folder, for the owner's account. A copy is always marked as a copy, and no action is taken from one.
