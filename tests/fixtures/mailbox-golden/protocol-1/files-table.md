## Files

All files live in one directory, the **inbox directory**:
`$CEL_INBOX_DIR`, else `${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox`.

| File | What it is |
|---|---|
| `<ws>.jsonl` | The mailbox of workspace `<ws>`: one JSON object per line |
| `<ws>.<recipient>.cursor` | The recipient's own read position |
| `<ws>.<recipient>.<reader>.cursor` | The position of another reader of that mailbox (the console reading `root`, a monitor reading on a recipient's behalf) |
| `<ws>.archive.jsonl` | Lines `prune` removed, appended verbatim |
| `<ws>.migrate.pending` | The journal of an unfinished `migrate --apply` |
| `<ws>.generation` | One decimal number, moved by every rewrite in place (written to `<ws>.generation.tmp`, then renamed) |
| `migrate-backup/<ws>.<epoch>/` | The mailbox and cursors as they were before a migration |

Names (`<ws>`, `<recipient>`, `<reader>`) never contain a dot. Recipients and
readers are aliases normalised by `cel_alias_norm`: lowercase `[a-z0-9_-]`,
starting with a letter, at most 32 characters, trailing dashes trimmed when
shorter than 32.

