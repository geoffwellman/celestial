### Changed
- A product's Overview rows are as in the approved mock: each "Needs you" row has an Answer button that opens its card in the Inbox, and each "Ready to land" row has a Land button that opens cel's Land all for that one PR (owner-only, refused to an agent, as on Pull requests). Rows are one line, cut with an ellipsis, with the full text on hover; the action and status never shrink out of view.
- A product's "This week" shows the PRs it landed in the last seven days and the cost cel reports for its runs that week, instead of saying spend is not read yet.
- Agents: "Doing" names the agent's last message (or its PR or branch), never the tool its last step ran. "Recent" shows messages as plain text, without markdown marks. A model is named the same way everywhere (`claude-opus-5-5`); its gateway route is shown only in the detail.

### Fixed
- Home's At risk rows say each warning in full, on a second line that wraps: the figure, when it resets and what to do, rather than being cut by the ellipsis.
- Two At risk rows for one address say their provider and the pool or pools the address is in, so no two rows read alike.
