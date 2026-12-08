### Added
- Talk to a product's orchestrator: the Talk screen's "Talk to" choice now offers the product's lead (still the default), its orchestrator (`<product>-orch`) or core. The orchestrator's voice reads that product only (its backlog, its pull requests with their review and CI, what is in flight and your decision cards about it), changes nothing, and notes what you ask the orchestrator to do. When the talk ends, that orchestrator gets the transcript and your requests in one message, and its `cel talk reply` shows on the Talk screen beside the talk. Only the orchestrator the talk was with can answer it: not another product's, not a lane, not the lead or core. It counts toward the same monthly voice cap as every other talk (USD 20 by default).
- The voice's list of open pull requests now says each one's CI state as well as its review.

### Changed
- A product with no lead is talked about with its orchestrator unless you pick core.

### Fixed
- In a talk with a lead, the list of decision cards said the first card could not be answered by voice when it could.
