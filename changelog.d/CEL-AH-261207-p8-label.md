### Added
- The risk checkpoint's labels (factory plan P8, PR 2). For every recorded call the steward works out from the forge and git what happened to the head that was called, and records it beside the call as a line of kind `outcome`, never editing the call:
  - landed as it was: land;
  - changes asked for after the call, or a later head landed: ask;
  - closed, or its merge reverted within 14 days: block. A revert of a revert (a re-land) does not count.

  A landed outcome becomes final after 14 days without a revert.
- Once a day per product, the steward files one grouped decision card (`cel decide`, group key `checkpoint-labels:<product>`). It holds every call made before today whose outcome is final and that has not been on a card yet, each prefilled with that outcome.
  - "Confirm all" (the recommended answer) labels every call on the card.
  - Typed text labels only the calls it names, with the label it clearly gives each one. "confirm" on its own, or followed by "all", a comma or "except", also confirms the rest: `confirm, except widget#12 block, #14 skip`. "confirm nothing, they are all wrong" confirms nothing.
  - A negated label ("should not be land") is never that label. A call the answer names without a clear label stays unlabelled, the answer's record line names it, and the next day's card asks about it again.
  - Each label records `by` and `via`. Unlabelled calls count for nothing.
- The labelling step (`checkpoint_labels`) runs hourly (`CEL_STEWARD_CHECKPOINT_LABELS_SECS`) within a 60-second budget shared by all workspaces (`CEL_CHECKPOINT_LABELS_BUDGET`). It stops at the first forge or git read that runs out of time, and the next run starts with the calls tried longest ago. It never merges, closes or holds a PR.
- `cel checkpoint labels [--product p] [--json]` shows the labelled set from the last 90 days and the counts the gate will use:
  - matches;
  - cautious misses (all, and within the last 50 labelled);
  - unsafe misses;
  - risky PRs caught, score-decided and floor-caught;
  - correct blocks;
  - unlabelled calls.

  See the "Labels" section of docs/checkpoint.md.
