### Changed
- Six steward steps are now native Rust (phase R1): the review sweep, stale mailboxes, ready tickets, API balances, inbox hooks and unledgered servers. Their messages, recipients, dedupe keys, windows and state files are unchanged. GitHub is asked once per gh account per tick for every repo's open PRs (one GraphQL query), and the ready-ticket sweep reads repo branches the same way instead of one `git ls-remote` per repo; Forgejo repos, and anything the query cannot answer, are read per repo as before.

### Added
- `cel steward --step <name>` runs one step of the tick now, under the tick's claim and without its interval stamp, to run or time it by hand.
