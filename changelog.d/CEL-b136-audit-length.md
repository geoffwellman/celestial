### Changed
- `docs/hermes.md` states Hermes's audit summary length: the first 500 characters of a message. The longest alias and title put the task key within character 243, so `cel hermes send` and `get` find a slow task by its key.
