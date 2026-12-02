### Added
- `cel sandbox` (Rust): sandboxes on the free `local-docker` provider, through one provider interface (create, resolve, status, list, exec, put, get, stop, resume, destroy, cost) with a deadline on every call. `cel sandbox dispatch` runs a command against a git bundle of a commit in a fresh sandbox, brings back the listed result files, mails the result to the requester and destroys the sandbox; `cel sandbox collect` takes a branch out of a sandbox only after its branch, fast-forward, allowed paths and size checks pass.
- Every sandbox has a receipt (`~/.local/share/cel/sandbox/receipts/`), written before the provider is called, with its own lock and schema version; spend goes to an append-only ledger and each sandbox's USD cap is hard.
- Two installed user units, started by `cel setup` and `cel update`: `cel-sandbox-lifecycle` runs the reaper - the only code that destroys sandboxes; anything it cannot account for is kept and alerted on (`cel sandbox reap --once` runs it by hand) - and `cel-sandbox-proxy`, a 127.0.0.1-only model proxy holding only the gateway key, which checks each sandbox token's expiry, model allowlist and caps and writes an audit row before every upstream call.
- `cel doctor` shows both units, live sandboxes, month-to-date spend and sandbox alerts. See docs/sandboxes.md.

### Changed
- The guard refuses agent writes to sandbox receipts, the spend ledger and the units' key files, including through a wildcard from a nearby folder.
- Finishing a gateway key rotation refreshes the sandbox proxy's key file and restarts the proxy if it is running; `cel setup` and `cel update` restart a running proxy whose key file or unit changed.
