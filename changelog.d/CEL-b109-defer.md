### Added
- `cel decide defer <id>... --until later|tomorrow|next-week|<ISO time>|landed:<repo>#<n>` puts an owner card off. It leaves the queue (`cel decide list --deferred` shows it and when it returns), the steward's tick brings it back as a new card, and the asker is told both times. A card that comes back ages from its return; when it was first asked is kept.
- `cel decide return <id>...` brings a deferred card back to the queue now, and tells its asker who did.
- `cel decide answer <id>... --recommended` takes the recommended option in one move; a card with no recommendation is refused.
- `cel decide defer`, `drop` and `answer --recommended` take several ids; each card is reported on its own line and one refusal does not stop the others.
