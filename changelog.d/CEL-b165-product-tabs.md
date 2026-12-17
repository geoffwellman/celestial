### Changed
- A product's Overview has the mock's six cards: Needs you, Building now, Ready to land, Agents, This week and Lead and builder (the product's two standing agents, with a link to Talk).
- This week shows the items the lead accepted in the last seven days and the items still rejected, each counted by its current verdict. A rejection that a later accept replaced is not counted.

### Fixed
- Lead and builder says "no lead" for a product that has none, instead of "not running".
- Lead and builder says the agents are unknown when the agent roster could not be read, instead of "not running".
- This week and Building say unknown, not zero, when the product's backlog could not be read or does not list the product.
- While the backlog is first being read, This week and Building say so, instead of saying it could not be read.
