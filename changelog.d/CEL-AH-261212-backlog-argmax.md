### Fixed

- A backlog larger than 128 KiB (one argument's limit) is archived, searched and shown again: `cel backlog archive` (and its dry run), `search`, `show` of an archived item and `list --archived` read the documents through files, not jq arguments. A step of the archive pass that fails or answers nothing stops it before anything is written, and a search whose archive cannot be read says so instead of answering without it.
