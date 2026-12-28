### Fixed
- The lines that the list before `cel gateway pools --apply` gives for the owner's Claude Code settings file are ones the gateway serves after the apply, whatever stood there: a provider another runtime puts before an id (`celgw/`, `ompgw-claude/`), an `omp/` before a pool's own id, and an alias with a thinking level (`opus(high)`) were left as they were.
- A settings file on an account pool that the gateway does not have is refused with that reason, not as a name that cel cannot read.
- The two blocks that list gives for the owner's settings file hold only the lines that change. The token, the key and the address are not in them, where dots stood that could be copied over a secret.
