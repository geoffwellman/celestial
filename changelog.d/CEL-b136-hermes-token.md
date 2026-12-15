### Fixed
- `cel hermes` (b136): the Hermes token no longer passes through a file on the Hermes box. The token and the request body go down the connection as the curl config of the one call, so a call cut short leaves nothing behind, and a token containing a double quote or a backslash is sent exactly as written.
- `cel hermes send --continue <task>` works straight after a send whose reply passed the wait: the task's context is asked of Hermes first, instead of the send refusing with "recorded no context". A send known only by its key says to run `cel hermes get <key>` first.
- The guard refuses an agent's read or write of a Hermes peer token by any glob that matches it on disk, by a `?` pattern, by a relative path, or by a symlink to it, not only by the file's exact name.
